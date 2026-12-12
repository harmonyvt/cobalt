import CobaltKit
import Foundation
import SwiftUI
import UIKit

// Process-lifetime Apple TV handoff receiver (`CobaltTV`):
// - Advertises live presence over Bonjour (`_capystore-tv._tcp`) via `TVHandoffAdvertiser` so iPhone/Mac sees
//   this Apple TV online with its current mode (`Wallpaper`, `Watch lobby`, `Watching xQc + 1`, `Account`).
// - Listens for instant LAN handoffs and also checks the optional cloud pending queue (`GET /tv/handoff?consume=1`)
//   on launch, sign-in, and foreground resume so handoffs queued while the Apple TV app was closed open immediately.
// - Conforms to `LifecycleAware` (`apple/ARCHITECTURE.md` rule 9) and keeps all network/JSON work in the actor.

@MainActor @Observable
final class TVHandoffReceiver: LifecycleAware {
    let deviceId: String
    let deviceName: String

    private(set) var isAdvertising = false
    private(set) var lastBannerMessage: String?

    @ObservationIgnored var onHandoff: ((TVHandoffPayload) -> Void)?
    @ObservationIgnored var onControl: ((TVRemoteControlCommand) -> TVPresenceStatus)?

    @ObservationIgnored private let advertiser: TVHandoffAdvertiser
    @ObservationIgnored private var started = false
    @ObservationIgnored private var listenTask: Task<Void, Never>?
    @ObservationIgnored private var statusTask: Task<Void, Never>?
    @ObservationIgnored private var bannerTask: Task<Void, Never>?
    @ObservationIgnored private var client: (any CobaltClient)?
    @ObservationIgnored private var isSignedIn = false
    @ObservationIgnored private var lastPresence: TVPresenceStatus
    @ObservationIgnored private var lastBannerAt: ContinuousClock.Instant?

    private enum Keys {
        static let deviceId = "tv.handoff.deviceId"
    }

    init() {
        let resolvedDeviceId: String
        if let saved = UserDefaults.standard.string(forKey: Keys.deviceId), !saved.isEmpty {
            resolvedDeviceId = saved
        } else {
            let fresh = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(16)).lowercased()
            UserDefaults.standard.set(fresh, forKey: Keys.deviceId)
            resolvedDeviceId = fresh
        }
        let rawName = UIDevice.current.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedName = rawName.isEmpty ? "Apple TV" : rawName
        self.deviceId = resolvedDeviceId
        self.deviceName = resolvedName
        self.lastPresence = TVPresenceStatus(deviceId: resolvedDeviceId, deviceName: resolvedName, mode: .wallpaper)
        self.advertiser = TVHandoffAdvertiser(deviceId: resolvedDeviceId, deviceName: resolvedName, initialMode: .wallpaper)
        AppLifecycle.shared.register(self, order: .work)
    }

    func start(client: (any CobaltClient)?, isSignedIn: Bool) {
        self.client = client
        self.isSignedIn = isSignedIn
        guard !started else {
            if isSignedIn {
                checkCloudPending()
            }
            return
        }
        started = true

        let adv = advertiser
        statusTask = Task { [weak self] in
            for await status in await adv.statusStream() {
                guard let self, !Task.isCancelled else { return }
                let active = status.running && status.bonjourAdvertising
                if self.isAdvertising != active {
                    self.isAdvertising = active
                }
            }
        }

        listenTask = Task { [weak self] in
            for await payload in await adv.incomingHandoffs() {
                guard let self, !Task.isCancelled else { return }
                self.deliver(payload)
            }
        }

        startAdvertising()
        if isSignedIn {
            checkCloudPending()
        }
    }

    func updateAuth(client: (any CobaltClient)?, isSignedIn: Bool) {
        self.client = client
        let becameSignedIn = isSignedIn && !self.isSignedIn
        self.isSignedIn = isSignedIn
        if becameSignedIn {
            checkCloudPending()
        }
    }

    /// Publishes a rich live playback status snapshot to Bonjour TXT and `GET /status`.
    func updatePresence(_ status: TVPresenceStatus) {
        var comparableLast = lastPresence
        comparableLast.updatedAtMs = status.updatedAtMs
        guard status != comparableLast else { return }
        lastPresence = status
        let adv = advertiser
        Task {
            await adv.updatePresence(status)
        }
    }

    func updatePresence(mode: TVPresenceMode, channels: [String]) {
        guard mode != lastPresence.mode || channels != lastPresence.channels else { return }
        var next = lastPresence
        next.mode = mode
        next.channels = Array(channels.prefix(TVHandoffConstants.maxChannels))
        if mode != .watching {
            next.isPaused = false
            next.isMuted = false
            next.audibleChannels = []
            next.channelVolumes = [:]
            next.soloChannel = nil
            next.focusedChannel = nil
        }
        lastPresence = next
        let adv = advertiser
        Task {
            await adv.updatePresence(mode: mode, channels: channels)
        }
    }

    func checkCloudPending() {
        guard isSignedIn, let client else { return }
        let adv = advertiser
        Task { [weak self] in
            guard let payload = try? await client.fetchPendingTVHandoff(consume: true) else { return }
            let accepted = await adv.markApplied(payload)
            guard accepted, let self else { return }
            self.deliver(payload)
        }
    }

    // MARK: - LifecycleAware

    func lifecycle(_ event: LifecycleEvent, snapshot: LifecycleSnapshot) {
        guard started else { return }
        let adv = advertiser
        switch event {
        case .didEnterBackground:
            Task { await adv.stop() }
        case .becameActive:
            startAdvertising()
            checkCloudPending()
        default:
            break
        }
    }

    // MARK: - Helpers

    private func startAdvertising() {
        let adv = advertiser
        let snapshot = lastPresence
        let fallbackID = deviceId
        let fallbackName = deviceName
        Task { [weak self] in
            await adv.setControlHandler { [weak self] command in
                await MainActor.run {
                    guard let self else {
                        return TVPresenceStatus(deviceId: fallbackID, deviceName: fallbackName, mode: .wallpaper)
                    }
                    return self.handleRemoteControl(command)
                }
            }
            await adv.updatePresence(snapshot)
            _ = try? await adv.start(advertiseBonjour: true)
        }
    }

    private func handleRemoteControl(_ command: TVRemoteControlCommand) -> TVPresenceStatus {
        let updated = onControl?(command) ?? lastPresence
        lastPresence = updated
        if let banner = remoteBannerText(for: command) {
            showBanner(banner, durationSeconds: 2.2, throttle: true)
        }
        return updated
    }

    private func remoteBannerText(for command: TVRemoteControlCommand) -> String? {
        let sender = command.senderName?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .nonEmpty ?? "Remote"
        switch command.action {
        case .setPaused(true):
            return "Paused from \(sender)"
        case .setPaused(false):
            return "Resumed from \(sender)"
        case .setLayout:
            return "Layout updated from \(sender)"
        case .setAudioFollowFocus, .setAudioMixAll, .setMuted, .toggleChannelAudio, .soloChannel:
            return "Audio mix updated from \(sender)"
        case .setChannelVolume, .setChannelVolumes:
            // Avoid spamming banners while the user drags a live volume slider.
            return nil
        case .focusChannel:
            return "Spotlight updated from \(sender)"
        case .setShowChat(let show):
            return show ? "Chat shown from \(sender)" : "Chat hidden from \(sender)"
        case .setChatFilter:
            return "Chat filter updated from \(sender)"
        case .addChannel:
            return "Stream added from \(sender)"
        case .removeChannel:
            return "Stream removed from \(sender)"
        case .jumpToLive:
            return "Synced to live from \(sender)"
        case .stopAll:
            return "Playback stopped from \(sender)"
        case .wallpaper(let action):
            switch action {
            case .setLayout(let style):
                return "Wallpaper: \(style.title)"
            case .setPaused(true):
                return "Wallpaper paused from \(sender)"
            case .setPaused(false):
                return "Wallpaper resumed from \(sender)"
            case .setSourceSearch(let q):
                return "Wallpaper search: \(q)"
            case .setSourceCollection(_, let name), .setSourceGroup(_, let name):
                return "Wallpaper: \(name)"
            case .setSourceAll:
                return "Wallpaper: Whole Library"
            case .shuffle, .nextItem, .setPureFullscreen, .setSpotlightSound, .setDensity, .setTileSeconds, .setKindFilter:
                return nil
            }
        case .switchMode(let mode):
            switch mode {
            case .wallpaper: return "Switched to Wallpaper from \(sender)"
            case .gallery: return "Opened Gallery from \(sender)"
            case .sevenTv: return "Opened 7TV from \(sender)"
            case .watchLobby, .watching: return "Opened Watch from \(sender)"
            case .account: return nil
            }
        }
    }

    private func deliver(_ payload: TVHandoffPayload) {
        onHandoff?(payload)
        let count = payload.channels.count
        let streamPhrase = count == 1 ? "stream" : "\(count) streams"
        if let sender = payload.senderName, !sender.isEmpty {
            showBanner("Playing \(streamPhrase) from \(sender)", durationSeconds: 4.5, throttle: false)
        } else {
            showBanner("Playing \(streamPhrase) on Apple TV", durationSeconds: 4.5, throttle: false)
        }
    }

    private func showBanner(_ message: String, durationSeconds: Double = 4.5, throttle: Bool = false) {
        let now = ContinuousClock.now
        if throttle, let last = lastBannerAt, (now - last) < .milliseconds(900), lastBannerMessage == message {
            return
        }
        lastBannerAt = now
        bannerTask?.cancel()
        lastBannerMessage = message
        bannerTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(durationSeconds))
            guard let self, !Task.isCancelled else { return }
            self.lastBannerMessage = nil
        }
    }
}

private extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}
