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
    private(set) var isAdvertising = false
    private(set) var lastBannerMessage: String?

    @ObservationIgnored var onHandoff: ((TVHandoffPayload) -> Void)?

    @ObservationIgnored private let advertiser: TVHandoffAdvertiser
    @ObservationIgnored private var started = false
    @ObservationIgnored private var listenTask: Task<Void, Never>?
    @ObservationIgnored private var statusTask: Task<Void, Never>?
    @ObservationIgnored private var bannerTask: Task<Void, Never>?
    @ObservationIgnored private var client: (any CobaltClient)?
    @ObservationIgnored private var isSignedIn = false
    @ObservationIgnored private var lastMode: TVPresenceMode = .wallpaper
    @ObservationIgnored private var lastChannels: [String] = []

    private enum Keys {
        static let deviceId = "tv.handoff.deviceId"
    }

    init() {
        let deviceId: String
        if let saved = UserDefaults.standard.string(forKey: Keys.deviceId), !saved.isEmpty {
            deviceId = saved
        } else {
            let fresh = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(16)).lowercased()
            UserDefaults.standard.set(fresh, forKey: Keys.deviceId)
            deviceId = fresh
        }
        let rawName = UIDevice.current.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let deviceName = rawName.isEmpty ? "Apple TV" : rawName
        self.advertiser = TVHandoffAdvertiser(deviceId: deviceId, deviceName: deviceName, initialMode: .wallpaper)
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

    func updatePresence(mode: TVPresenceMode, channels: [String]) {
        guard mode != lastMode || channels != lastChannels else { return }
        lastMode = mode
        lastChannels = channels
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
        let mode = lastMode
        let channels = lastChannels
        Task {
            await adv.updatePresence(mode: mode, channels: channels)
            _ = try? await adv.start(advertiseBonjour: true)
        }
    }

    private func deliver(_ payload: TVHandoffPayload) {
        onHandoff?(payload)
        let count = payload.channels.count
        let streamPhrase = count == 1 ? "stream" : "\(count) streams"
        if let sender = payload.senderName, !sender.isEmpty {
            showBanner("Playing \(streamPhrase) from \(sender)")
        } else {
            showBanner("Playing \(streamPhrase) on Apple TV")
        }
    }

    private func showBanner(_ message: String) {
        bannerTask?.cancel()
        lastBannerMessage = message
        bannerTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4.5))
            guard let self, !Task.isCancelled else { return }
            self.lastBannerMessage = nil
        }
    }
}
