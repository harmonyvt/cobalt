import CobaltKit
import Foundation
import Observation
#if os(iOS)
import UIKit
#endif

// Process-lifetime Apple TV multi-stream handoff controller for iPhone, iPad, and Mac (`Cobalt`).
// - Discovers online Apple TVs running `CobaltTV` over Bonjour (`_capystore-tv._tcp`) via `TVHandoffBrowser`.
// - Pushes 1–4 streams + spotlight focus + layout mode + merged chat filter in <100ms over LAN TCP.
// - Falls back cleanly to `PUT /tv/handoff` (10-minute TTL) when Apple TV's app is currently closed and the
//   user is signed in, so launching Capystore on Apple TV opens straight into those streams.
// - Registered with `AppLifecycle.shared` (`apple/ARCHITECTURE.md` rule 9); keeps all network/JSON work off main.

struct TwitchTVHandoffContext {
    let channels: [String]
    let focusedChannel: String?
    let layoutMode: TVHandoffLayoutMode
    let chatFilter: TVHandoffChatFilter
    let showChat: Bool
    let audioMixAll: Bool
    let channelVolumes: [String: Float]
    let channelDisplayNames: [String: String]
    let canUseCloudFallback: Bool
    let client: any CobaltClient
    let appModel: AppModel?
    let onPauseLocal: (() -> Void)?
    let onChatOnlyLocal: (() -> Void)?

    init(
        channels: [String],
        focusedChannel: String?,
        layoutMode: TVHandoffLayoutMode,
        chatFilter: TVHandoffChatFilter,
        showChat: Bool,
        audioMixAll: Bool,
        channelVolumes: [String: Float] = [:],
        channelDisplayNames: [String: String],
        canUseCloudFallback: Bool,
        client: any CobaltClient,
        appModel: AppModel? = nil,
        onPauseLocal: (() -> Void)?,
        onChatOnlyLocal: (() -> Void)? = nil
    ) {
        self.channels = channels
        self.focusedChannel = focusedChannel
        self.layoutMode = layoutMode
        self.chatFilter = chatFilter
        self.showChat = showChat
        self.audioMixAll = audioMixAll
        self.channelVolumes = channelVolumes
        self.channelDisplayNames = channelDisplayNames
        self.canUseCloudFallback = canUseCloudFallback
        self.client = client
        self.appModel = appModel
        self.onPauseLocal = onPauseLocal
        self.onChatOnlyLocal = onChatOnlyLocal
    }

    func displayName(for channel: String) -> String {
        channelDisplayNames[channel] ?? StreamAddress.displayLabel(for: channel)
    }
}

@MainActor @Observable
final class TwitchTVHandoff: LifecycleAware {
    static let shared = TwitchTVHandoff()

    private(set) var state = TVHandoffStateMachine()
    private(set) var remoteStatus: TVPresenceStatus?
    private(set) var isSyncingRemote = false
    private(set) var lastControlError: String?

    var peers: [TVHandoffPeer] { state.peers }
    var preferredPeer: TVHandoffPeer? { state.preferredPeer }
    var selectedPeerID: String? { state.selectedPeerID }
    var hasOnlineTV: Bool { state.hasOnlineTV }
    var phase: TVHandoffDeliveryPhase { state.phase }

    var isSending: Bool {
        if case .sending = state.phase { return true }
        return false
    }

    @ObservationIgnored private let browser = TVHandoffBrowser()
    @ObservationIgnored private var observerCount = 0
    @ObservationIgnored private var isInBackground = false
    @ObservationIgnored private var peerStreamTask: Task<Void, Never>?
    @ObservationIgnored private var sendTask: Task<Void, Never>?
    @ObservationIgnored private var remoteSyncPeerID: String?
    @ObservationIgnored private var remoteSyncTask: Task<Void, Never>?
    @ObservationIgnored private var controlTask: Task<Void, Never>?
    @ObservationIgnored private var volumeThrottleTask: Task<Void, Never>?
    @ObservationIgnored private var pendingVolumeByChannel: [String: Float] = [:]
    @ObservationIgnored private var lastVolumeSendInstant: ContinuousClock.Instant?
    @ObservationIgnored private var lastSeenPeerState: [String: PeerSyncFingerprint] = [:]

    private struct PeerSyncFingerprint: Equatable {
        let mode: TVPresenceMode
        let channels: [String]
        let revision: Int
        let isPaused: Bool
    }

    private init() {
        AppLifecycle.shared.register(self, order: .work)
    }

    // MARK: - Discovery Lifecycle

    func beginObserving() {
        observerCount += 1
        if observerCount == 1 {
            startPeerStreamIfNeeded()
            if !isInBackground {
                let b = browser
                Task { await b.startBrowsing() }
            }
        }
    }

    func endObserving() {
        observerCount = max(0, observerCount - 1)
        if observerCount == 0 {
            endRemoteSync()
            peerStreamTask?.cancel()
            peerStreamTask = nil
            let b = browser
            Task { await b.stopBrowsing() }
        }
    }

    func selectPeer(_ id: String?) {
        apply(.selectPeer(id))
        if let activeID = state.preferredPeer?.id, remoteSyncPeerID != nil {
            beginRemoteSync(peerID: activeID)
        }
    }

    func resetStatus() {
        if state.phase != .idle {
            apply(.resetStatus)
        }
        if lastControlError != nil {
            lastControlError = nil
        }
    }

    // MARK: - Live Remote Sync & Bidirectional Control

    func beginRemoteSync(peerID: String) {
        let switchingPeer = remoteSyncPeerID != peerID
        remoteSyncPeerID = peerID
        if switchingPeer {
            remoteStatus = nil
            lastControlError = nil
            pendingVolumeByChannel.removeAll()
            volumeThrottleTask?.cancel()
            volumeThrottleTask = nil
        }
        startRemoteSyncLoopIfNeeded(peerID: peerID)
    }

    func endRemoteSync() {
        remoteSyncPeerID = nil
        remoteSyncTask?.cancel()
        remoteSyncTask = nil
        volumeThrottleTask?.cancel()
        volumeThrottleTask = nil
        pendingVolumeByChannel.removeAll()
        if isSyncingRemote {
            isSyncingRemote = false
        }
    }

    func sendControl(_ action: TVRemoteControlAction, peerID: String? = nil) {
        let targetID = peerID ?? remoteSyncPeerID ?? state.preferredPeer?.id
        guard let targetID else {
            lastControlError = "No online Apple TV selected."
            return
        }

        lastControlError = nil
        applyOptimisticRemoteAction(action)

        let command = TVRemoteControlCommand(
            action: action,
            senderName: Self.localDeviceName()
        )
        let b = browser
        controlTask = Task { [weak self] in
            do {
                let ack = try await b.sendControl(command, toPeerID: targetID)
                guard !Task.isCancelled, let self else { return }
                self.acceptRemoteStatus(ack.status, forPeerID: targetID)
                if self.lastControlError != nil {
                    self.lastControlError = nil
                }
            } catch {
                guard !Task.isCancelled, let self else { return }
                self.lastControlError = error.localizedDescription
                await self.fetchRemoteStatusOnce(peerID: targetID)
            }
        }
    }

    /// Updates a single stream's remote volume on Apple TV with ~80ms coalescing during slider drags
    /// and immediate dispatch on drag end so sliding feels instant without flooding TCP.
    func setRemoteChannelVolume(
        channel rawChannel: String,
        volume rawVolume: Float,
        immediate: Bool = false,
        peerID: String? = nil
    ) {
        let key = StreamAddress.canonicalKey(for: rawChannel)
        guard !key.isEmpty else { return }
        let clamped = max(0, min(1, rawVolume.isFinite ? rawVolume : 0))
        let targetID = peerID ?? remoteSyncPeerID ?? state.preferredPeer?.id
        guard let targetID else { return }

        applyOptimisticRemoteAction(.setChannelVolume(channel: key, volume: clamped))
        pendingVolumeByChannel[key] = clamped

        if immediate {
            volumeThrottleTask?.cancel()
            volumeThrottleTask = nil
            flushPendingRemoteVolumes(targetID: targetID)
            return
        }

        let now = ContinuousClock.now
        if let last = lastVolumeSendInstant, (now - last) >= .milliseconds(80) {
            volumeThrottleTask?.cancel()
            volumeThrottleTask = nil
            flushPendingRemoteVolumes(targetID: targetID)
            return
        }

        if volumeThrottleTask == nil {
            volumeThrottleTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(80))
                guard let self, !Task.isCancelled else { return }
                self.volumeThrottleTask = nil
                self.flushPendingRemoteVolumes(targetID: targetID)
            }
        }
    }

    /// Applies the 75/25 spotlight + companion commentary mix preset on Apple TV.
    func applyRemote7525Preset(peerID: String? = nil) {
        guard let status = remoteStatus, status.channels.count >= 2 else { return }
        let focus = status.focusedChannel ?? status.channels[0]
        var weights: [String: Float] = [:]
        for ch in status.channels {
            weights[ch] = (ch == focus) ? 1.0 : 0.35
        }
        sendControl(.setChannelVolumes(weights), peerID: peerID)
    }

    private func flushPendingRemoteVolumes(targetID: String) {
        guard !pendingVolumeByChannel.isEmpty else { return }
        let batch = pendingVolumeByChannel
        pendingVolumeByChannel.removeAll()
        lastVolumeSendInstant = .now

        if batch.count == 1, let (ch, vol) = batch.first {
            sendControl(.setChannelVolume(channel: ch, volume: vol), peerID: targetID)
        } else {
            sendControl(.setChannelVolumes(batch), peerID: targetID)
        }
    }

    private func startRemoteSyncLoopIfNeeded(peerID: String) {
        remoteSyncTask?.cancel()
        guard !isInBackground else {
            isSyncingRemote = false
            return
        }
        isSyncingRemote = true
        remoteSyncTask = Task { [weak self] in
            // Event-driven Bonjour TXT `rev` changes trigger immediate fetches; this gentle 4s conditional
            // `If-None-Match` backstop returns empty `304 Not Modified` when nothing changed on Apple TV.
            var first = true
            while !Task.isCancelled {
                guard let self, self.remoteSyncPeerID == peerID, !self.isInBackground else { return }
                await self.fetchRemoteStatusOnce(peerID: peerID, conditional: !first)
                first = false
                try? await Task.sleep(for: .seconds(4))
            }
        }
    }

    private func refreshRemoteStatusNow(peerID: String) {
        guard !isInBackground, remoteSyncPeerID == peerID else { return }
        Task { [weak self] in
            await self?.fetchRemoteStatusOnce(peerID: peerID, conditional: true)
        }
    }

    private func fetchRemoteStatusOnce(peerID: String, conditional: Bool = false) async {
        let b = browser
        let knownRev: Int? = conditional && remoteStatus?.deviceId == peerID ? remoteStatus?.revision : nil
        do {
            let status = try await b.fetchStatusIfChanged(forPeerID: peerID, ifNoneMatchRevision: knownRev)
            guard !Task.isCancelled, remoteSyncPeerID == peerID else { return }
            if let status {
                acceptRemoteStatus(status, forPeerID: peerID)
            }
        } catch {
            guard !Task.isCancelled, remoteSyncPeerID == peerID else { return }
            if !state.peers.contains(where: { $0.id == peerID }), remoteStatus != nil {
                remoteStatus = nil
            }
        }
    }

    private func acceptRemoteStatus(_ status: TVPresenceStatus, forPeerID peerID: String) {
        guard remoteSyncPeerID == peerID || remoteSyncPeerID == nil else { return }
        if remoteStatus != status {
            remoteStatus = status
        }
    }

    private func applyOptimisticRemoteAction(_ action: TVRemoteControlAction) {
        guard var current = remoteStatus else { return }
        switch action {
        case .setPaused(let paused):
            current.isPaused = paused
        case .setLayout(let layout):
            current.layoutMode = layout
        case .focusChannel(let ch):
            let key = StreamAddress.canonicalKey(for: ch)
            if current.channels.contains(key) {
                current.focusedChannel = key
                if current.audioMode == .followFocus && !current.isMuted {
                    current.audibleChannels = [key]
                    current.channelVolumes = Dictionary(uniqueKeysWithValues: current.channels.map { ($0, $0 == key ? 1.0 : 0.0) })
                }
            }
        case .setAudioFollowFocus:
            current.isMuted = false
            current.audioMode = .followFocus
            current.soloChannel = nil
            let focus = current.focusedChannel ?? current.channels.first
            current.audibleChannels = focus.map { [$0] } ?? []
            current.channelVolumes = Dictionary(uniqueKeysWithValues: current.channels.map { ($0, $0 == focus ? 1.0 : 0.0) })
        case .setAudioMixAll:
            current.isMuted = false
            current.audioMode = current.channels.count >= 2 ? .mixAll : .followFocus
            current.soloChannel = nil
            current.audibleChannels = current.channels
            current.channelVolumes = Dictionary(uniqueKeysWithValues: current.channels.map { ($0, 1.0) })
        case .setMuted(let muted):
            current.isMuted = muted
            if muted {
                current.audioMode = .muted
                current.audibleChannels = []
            } else if current.audibleChannels.isEmpty, let focus = current.focusedChannel ?? current.channels.first {
                current.audioMode = .followFocus
                current.audibleChannels = [focus]
            }
        case .toggleChannelAudio(let ch):
            let key = StreamAddress.canonicalKey(for: ch)
            if current.channels.contains(key) {
                let wasAudible = !current.isMuted && (current.channelVolumes[key] ?? (current.audibleChannels.contains(key) ? 1.0 : 0.0)) > 0.01
                var volumes = current.channelVolumes
                if volumes.isEmpty {
                    for c in current.channels {
                        volumes[c] = current.audibleChannels.contains(c) ? 1.0 : 0.0
                    }
                }
                volumes[key] = wasAudible ? 0.0 : 1.0
                let audible = current.channels.filter { (volumes[$0] ?? 0) > 0.01 }
                current.channelVolumes = volumes
                current.audibleChannels = audible
                current.isMuted = audible.isEmpty
                current.soloChannel = nil
                current.audioMode = audible.isEmpty ? .muted : (audible.count == current.channels.count && current.channels.allSatisfy { (volumes[$0] ?? 0) >= 0.95 } ? .mixAll : .custom)
            }
        case .soloChannel(let ch):
            let key = StreamAddress.canonicalKey(for: ch)
            if current.channels.contains(key) {
                if !current.isMuted && current.soloChannel == key {
                    current.soloChannel = nil
                    current.audioMode = .followFocus
                    let focus = current.focusedChannel ?? current.channels.first
                    current.audibleChannels = focus.map { [$0] } ?? []
                    current.channelVolumes = Dictionary(uniqueKeysWithValues: current.channels.map { ($0, $0 == focus ? 1.0 : 0.0) })
                } else {
                    current.isMuted = false
                    current.soloChannel = key
                    current.audioMode = .solo
                    current.audibleChannels = [key]
                    current.channelVolumes = Dictionary(uniqueKeysWithValues: current.channels.map { ($0, $0 == key ? 1.0 : 0.0) })
                }
            }
        case .setChannelVolume(let ch, let vol):
            let key = StreamAddress.canonicalKey(for: ch)
            guard current.channels.contains(key) else { return }
            let clamped = max(0, min(1, vol))
            var volumes = current.channelVolumes
            if volumes.isEmpty {
                for c in current.channels {
                    volumes[c] = (!current.isMuted && current.audibleChannels.contains(c)) ? 1.0 : 0.0
                }
            }
            volumes[key] = clamped
            let audible = current.channels.filter { (volumes[$0] ?? 0) > 0.01 }
            current.channelVolumes = volumes
            current.audibleChannels = audible
            current.isMuted = audible.isEmpty
            current.soloChannel = nil
            current.audioMode = audible.isEmpty ? .muted : .custom
        case .setChannelVolumes(let incoming):
            var volumes = current.channelVolumes
            for (rawKey, rawVol) in incoming {
                let key = StreamAddress.canonicalKey(for: rawKey)
                guard current.channels.contains(key) else { continue }
                volumes[key] = max(0, min(1, rawVol))
            }
            let audible = current.channels.filter { (volumes[$0] ?? 0) > 0.01 }
            current.channelVolumes = volumes
            current.audibleChannels = audible
            current.isMuted = audible.isEmpty
            current.soloChannel = nil
            current.audioMode = audible.isEmpty ? .muted : .custom
        case .setShowChat(let show):
            current.showChat = show
        case .setChatFilter(let filter):
            current.chatFilter = filter
        case .addChannel(let ch):
            let key = StreamAddress.canonicalKey(for: ch)
            if !key.isEmpty, !current.channels.contains(key), current.channels.count < TVHandoffConstants.maxChannels {
                current.channels.append(key)
            }
        case .removeChannel(let ch):
            let key = StreamAddress.canonicalKey(for: ch)
            current.channels.removeAll { $0 == key }
            current.audibleChannels.removeAll { $0 == key }
            current.channelVolumes.removeValue(forKey: key)
            if current.channels.isEmpty {
                current.mode = .watchLobby
                current.isPaused = false
            } else if current.focusedChannel == key {
                current.focusedChannel = current.channels.first
            }
        case .jumpToLive:
            current.isPaused = false
        case .stopAll:
            current.mode = .watchLobby
            current.channels = []
            current.audibleChannels = []
            current.channelVolumes = [:]
            current.focusedChannel = nil
            current.soloChannel = nil
            current.isPaused = false
        case .wallpaper(let wpAction):
            current.mode = .wallpaper
            var wp = current.wallpaper ?? TVWallpaperRemoteState()
            switch wpAction {
            case .setLayout(let style): wp.layout = style
            case .setPaused(let paused): wp.isPaused = paused
            case .setPureFullscreen(let pure): wp.isPureFullscreen = pure
            case .setSpotlightSound(let sound): wp.spotlightSound = sound
            case .setDensity(let density): wp.density = density
            case .setTileSeconds(let secs): wp.tileSeconds = secs
            case .setKindFilter(let kind): wp.kindFilter = kind
            case .setSourceAll:
                wp.sourceKind = "all"
                wp.sourceID = nil
                wp.sourceLabel = "Whole Library"
            case .setSourceSearch(let q):
                wp.sourceKind = "search"
                wp.sourceID = q
                wp.sourceLabel = "Search: \(q)"
            case .setSourceCollection(let id, let name):
                wp.sourceKind = "collection"
                wp.sourceID = id
                wp.sourceLabel = name
            case .setSourceGroup(let id, let name):
                wp.sourceKind = "group"
                wp.sourceID = id
                wp.sourceLabel = name
            case .shuffle, .nextItem:
                break
            }
            current.wallpaper = wp
        case .switchMode(let mode):
            current.mode = mode
        }
        if current != remoteStatus {
            remoteStatus = current
        }
    }

    // MARK: - Handoff Execution

    func send(
        context: TwitchTVHandoffContext,
        targetPeerID: String? = nil,
        forceCloudQueue: Bool = false
    ) {
        sendTask?.cancel()
        apply(.setCloudQueueAvailable(context.canUseCloudFallback))

        let rawPayload = TVHandoffPayload(
            channels: context.channels,
            focusedChannel: context.focusedChannel,
            layoutMode: context.layoutMode,
            chatFilter: context.chatFilter,
            showChat: context.showChat,
            audioMixAll: context.audioMixAll,
            channelVolumes: context.channelVolumes,
            senderName: Self.localDeviceName()
        )
        guard let payload = rawPayload.normalized() else {
            apply(.sendFailed("no active streams to send"))
            return
        }

        let targetPeer: TVHandoffPeer?
        if forceCloudQueue {
            targetPeer = nil
        } else if let explicitID = targetPeerID {
            targetPeer = state.peers.first(where: { $0.id == explicitID }) ?? state.preferredPeer
        } else {
            targetPeer = state.preferredPeer
        }

        let targetName = targetPeer?.deviceName ?? "Apple TV"
        apply(.beginSend(targetName: targetName))

        let b = browser
        let client = context.client
        let allowCloud = context.canUseCloudFallback
        let count = payload.channels.count

        sendTask = Task { [weak self] in
            if let peer = targetPeer {
                do {
                    let ack = try await b.send(payload, toPeerID: peer.id)
                    guard !Task.isCancelled, let self else { return }
                    let ackName = ack.deviceName.isEmpty ? peer.deviceName : ack.deviceName
                    self.apply(.lanSucceeded(targetName: ackName, channelCount: ack.appliedChannels.count, at: Date()))
                    // Immediately fetch live TV state so the Remote Control section reflects the newly launched session.
                    if self.remoteSyncPeerID == peer.id {
                        await self.fetchRemoteStatusOnce(peerID: peer.id)
                        try? await Task.sleep(for: .milliseconds(220))
                        guard !Task.isCancelled else { return }
                        await self.fetchRemoteStatusOnce(peerID: peer.id)
                    }
                    return
                } catch {
                    guard !Task.isCancelled, let self else { return }
                    if allowCloud {
                        await self.queueInCloud(payload: payload, client: client, count: count)
                    } else {
                        self.apply(.sendFailed(error.localizedDescription))
                    }
                    return
                }
            }

            guard let self else { return }
            if allowCloud {
                await self.queueInCloud(payload: payload, client: client, count: count)
            } else {
                self.apply(.sendFailed(Copy.Twitch.appleTVOfflineNoAccount))
            }
        }
    }

    private func queueInCloud(payload: TVHandoffPayload, client: any CobaltClient, count: Int) async {
        do {
            let expiresAt = try await client.putTVHandoff(payload)
            guard !Task.isCancelled else { return }
            apply(.cloudQueued(channelCount: count, expiresAt: expiresAt))
        } catch {
            guard !Task.isCancelled else { return }
            apply(.sendFailed(error.localizedDescription))
        }
    }

    // MARK: - LifecycleAware

    func lifecycle(_ event: LifecycleEvent, snapshot: LifecycleSnapshot) {
        let b = browser
        switch event {
        case .didEnterBackground:
            isInBackground = true
            remoteSyncTask?.cancel()
            remoteSyncTask = nil
            volumeThrottleTask?.cancel()
            volumeThrottleTask = nil
            if isSyncingRemote {
                isSyncingRemote = false
            }
            Task { await b.stopBrowsing() }
        case .becameActive:
            isInBackground = false
            if observerCount > 0 {
                startPeerStreamIfNeeded()
                Task { await b.startBrowsing() }
            }
            if let syncPeerID = remoteSyncPeerID {
                startRemoteSyncLoopIfNeeded(peerID: syncPeerID)
            }
        default:
            break
        }
    }

    // MARK: - Helpers

    private func startPeerStreamIfNeeded() {
        guard peerStreamTask == nil else { return }
        let b = browser
        peerStreamTask = Task { [weak self] in
            for await nextPeers in await b.peersStream() {
                guard let self, !Task.isCancelled else { return }
                self.handlePeersUpdated(nextPeers)
            }
        }
    }

    private func handlePeersUpdated(_ nextPeers: [TVHandoffPeer]) {
        apply(.peersUpdated(nextPeers))

        var updatedFingerprints: [String: PeerSyncFingerprint] = [:]
        for peer in nextPeers {
            let fp = PeerSyncFingerprint(
                mode: peer.mode,
                channels: peer.activeChannels,
                revision: peer.revision,
                isPaused: peer.isPaused
            )
            updatedFingerprints[peer.id] = fp
            if peer.id == remoteSyncPeerID, lastSeenPeerState[peer.id] != fp {
                refreshRemoteStatusNow(peerID: peer.id)
            }
        }
        lastSeenPeerState = updatedFingerprints

        if let syncPeerID = remoteSyncPeerID, updatedFingerprints[syncPeerID] == nil {
            if remoteStatus?.deviceId == syncPeerID {
                remoteStatus = nil
            }
        }
    }

    private func apply(_ event: TVHandoffEvent) {
        var next = state
        next.apply(event)
        if next != state {
            state = next
        }
    }

    private static func localDeviceName() -> String {
        #if os(iOS)
        let name = UIDevice.current.name.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? "iPhone" : name
        #else
        let name = Host.current().localizedName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return name.isEmpty ? "Mac" : name
        #endif
    }
}
