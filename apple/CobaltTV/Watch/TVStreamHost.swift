@preconcurrency import AVFoundation
import CobaltKit
import QuartzCore
import SwiftUI
import UIKit

// Native multi-stream playback host for Apple TV (`1...4` concurrent live streams).
// Uses `CobaltKit`'s pure-Swift `TwitchNativeEngine` (`AVSampleBufferDisplayLayer` + `AVSampleBufferAudioRenderer`)
// for Twitch, Kick, and YouTube Live with sub-2s latency, zero WebKit dependency, and equal-power audio mixing
// via `TwitchMultiAudioMixer`.

typealias TVStageLayoutMode = TVHandoffLayoutMode

extension TVHandoffLayoutMode {
    var toggled: TVStageLayoutMode { next }

    func label(streamCount: Int) -> String {
        label(forStreamCount: streamCount)
    }

    var symbol: String { symbolName }
}

struct TVStreamSlotState: Equatable, Sendable {
    var channel: String? = nil
    var delay: Double? = nil
    var isPlaying: Bool = false
    var isLoading: Bool = false
    var isBuffering: Bool = false
    var isOffline: Bool = false
    var hasError: Bool = false
    var errorMessage: String? = nil
    var variants: [TwitchVariant] = []
    var selectedVariantID: String? = nil

    var selectedVariant: TwitchVariant? {
        variants.first { $0.id == selectedVariantID }
    }
}

/// UIView backed directly by `AVSampleBufferDisplayLayer` for hardware-decoded native stream video.
final class TVNativeVideoView: UIView {
    override class var layerClass: AnyClass { AVSampleBufferDisplayLayer.self }

    var displayLayer: AVSampleBufferDisplayLayer {
        layer as! AVSampleBufferDisplayLayer
    }

    override var canBecomeFocused: Bool { false }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        isUserInteractionEnabled = false
        displayLayer.videoGravity = .resizeAspect
        displayLayer.backgroundColor = UIColor.black.cgColor
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        displayLayer.frame = bounds
        CATransaction.commit()
    }
}

/// SwiftUI bridge mounting a persistent `TVNativeVideoView` owned by `TVStreamHost` for one slot.
/// Uses per-surface ownership + `dismantleUIView` + window guards + `recoverVideoRenderer()` on reparenting
/// so switching layouts or adding/removing streams never drops frames or leaves a black surface.
struct TVStreamSlotSurface: UIViewRepresentable {
    let host: TVStreamHost
    let slot: TwitchStreamSlot

    func makeUIView(context: Context) -> ContainerView {
        let container = ContainerView()
        container.host = host
        container.slot = slot
        host.registerActiveSurface(container.surfaceID, for: slot)
        container.attachTargetIfEligible()
        return container
    }

    func updateUIView(_ uiView: ContainerView, context: Context) {
        guard !uiView.isDismantled else { return }
        if uiView.host !== host || uiView.slot != slot {
            uiView.host?.unregisterSurface(uiView.surfaceID, for: uiView.slot)
            uiView.host = host
            uiView.slot = slot
            host.registerActiveSurface(uiView.surfaceID, for: slot)
        }
        uiView.attachTargetIfEligible()
    }

    static func dismantleUIView(_ uiView: ContainerView, coordinator: ()) {
        uiView.isDismantled = true
        uiView.host?.unregisterSurface(uiView.surfaceID, for: uiView.slot)
    }

    final class ContainerView: UIView {
        let surfaceID = UUID()
        weak var host: TVStreamHost?
        var slot: TwitchStreamSlot = .a
        var isDismantled = false

        override var canBecomeFocused: Bool { false }

        override init(frame: CGRect) {
            super.init(frame: frame)
            backgroundColor = .black
            clipsToBounds = true
            isUserInteractionEnabled = false
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window != nil, !isDismantled else { return }
            attachTargetIfEligible()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            for sub in subviews where sub.frame != bounds {
                sub.frame = bounds
            }
            CATransaction.commit()
            if window != nil, !isDismantled, subviews.isEmpty {
                attachTargetIfEligible()
            }
        }

        func attachTargetIfEligible() {
            guard !isDismantled, let host else { return }
            guard host.isActiveSurface(surfaceID, for: slot) else { return }

            let video = host.videoView(for: slot)
            for sub in subviews where sub !== video {
                sub.removeFromSuperview()
            }

            if video.superview !== self {
                // Never yank a live display layer out of an on-screen superview while this container is off-window;
                // `didMoveToWindow()` will adopt it once mounted.
                if window == nil && video.superview?.window != nil {
                    return
                }
                video.removeFromSuperview()
                video.translatesAutoresizingMaskIntoConstraints = true
                video.autoresizingMask = [.flexibleWidth, .flexibleHeight]
                video.frame = bounds
                addSubview(video)
                host.notifyVideoViewReparented(for: slot)
            }

            if video.frame != bounds {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                video.frame = bounds
                CATransaction.commit()
            }
        }
    }
}

@MainActor @Observable
final class TVStreamHost: LifecycleAware, TwitchMultiAudioTarget {
    static let maxStreams = 4
    private nonisolated static let audioSessionClaimID = "tv.cobalt.multistream.stage"

    private(set) var activeChannels: [String] = []
    private(set) var slotStates: [TwitchStreamSlot: TVStreamSlotState] = [:]
    private(set) var isPaused = false
    private(set) var isMuted = false
    var layoutMode: TVStageLayoutMode = .spotlight
    private(set) var preferredShowChat = true
    private(set) var currentChatFilter: TVHandoffChatFilter = .all
    private(set) var handoffRevision = 0
    private(set) var stateRevision: Int = 0

    @ObservationIgnored var onStateChanged: (() -> Void)?

    let audioMixer = TwitchMultiAudioMixer()

    @ObservationIgnored private var engines: [TwitchStreamSlot: TwitchNativeEngine] = [:]
    @ObservationIgnored private var videoViews: [TwitchStreamSlot: TVNativeVideoView] = [:]
    @ObservationIgnored private var activeSurfaceIDBySlot: [TwitchStreamSlot: UUID] = [:]
    @ObservationIgnored private var lastReparentInstantBySlot: [TwitchStreamSlot: ContinuousClock.Instant] = [:]
    @ObservationIgnored private var reparentRecoveryTaskBySlot: [TwitchStreamSlot: Task<Void, Never>] = [:]
    @ObservationIgnored private var audioApplyTask: Task<Void, Never>?
    @ObservationIgnored private var activeAuthToken: String?
    @ObservationIgnored private weak var twitchStore: TwitchStore?
    @ObservationIgnored private var slotStartTimes: [TwitchStreamSlot: ContinuousClock.Instant] = [:]
    @ObservationIgnored private var slotReportedPlaying: Set<TwitchStreamSlot> = []

    var activeSlots: [TwitchStreamSlot] {
        TwitchStreamSlot.slots(forCount: activeChannels.count)
    }

    var spotlightSlot: TwitchStreamSlot {
        audioMixer.spotlightSlot
    }

    var focusedChannel: String? {
        channel(for: audioMixer.spotlightSlot) ?? activeChannels.first
    }

    var isFollowFocusAudio: Bool {
        if case .followSpotlight = audioMixer.mode { return true }
        return false
    }

    var isMixAllActive: Bool {
        let slots = activeSlots
        guard slots.count >= 2 else { return false }
        guard case .multi = audioMixer.mode else { return false }
        return audioMixer.audibleSlots.count == slots.count
            && slots.allSatisfy { abs(audioMixer.weight(for: $0) - 1.0) < 0.05 }
    }

    var is7525Active: Bool {
        let slots = activeSlots
        guard !isMuted, slots.count >= 2 else { return false }
        guard case .multi = audioMixer.mode else { return false }
        let spot = spotlightSlot
        guard audioMixer.weight(for: spot) >= 0.95 else { return false }
        let companions = slots.filter { $0 != spot }
        return !companions.isEmpty && companions.allSatisfy { abs(audioMixer.weight(for: $0) - 0.35) < 0.06 }
    }

    var remoteAudioMode: TVRemoteAudioMode {
        if isMuted || audioMixer.audibleSlots.isEmpty { return .muted }
        if isMixAllActive { return .mixAll }
        switch audioMixer.mode {
        case .followSpotlight:
            return .followFocus
        case .pinned:
            return .solo
        case .multi:
            return .custom
        }
    }

    private func bumpStateRevision() {
        stateRevision &+= 1
        onStateChanged?()
    }

    init() {
        audioMixer.target = self
        AppLifecycle.shared.register(self, order: .media)
    }

    deinit {
        AudioSessionCoordinator.shared.release(Self.audioSessionClaimID)
    }

    func state(for slot: TwitchStreamSlot) -> TVStreamSlotState {
        slotStates[slot] ?? TVStreamSlotState()
    }

    func channel(for slot: TwitchStreamSlot) -> String? {
        guard slot.rawValue < activeChannels.count else { return nil }
        return activeChannels[slot.rawValue]
    }

    func effectiveGain(for slot: TwitchStreamSlot) -> Float {
        guard !isMuted else { return 0 }
        return audioMixer.gains.gain(for: slot)
    }

    func slotVolume(for slot: TwitchStreamSlot) -> Float {
        guard !isMuted else { return 0 }
        return audioMixer.weight(for: slot)
    }

    func isSlotAudible(_ slot: TwitchStreamSlot) -> Bool {
        !isMuted && !audioMixer.gains.isMuted(slot) && audioMixer.gains.gain(for: slot) > 0.001
    }

    func isSlotSolo(_ slot: TwitchStreamSlot) -> Bool {
        !isMuted && audioMixer.mode == .pinned(slot)
    }

    func videoView(for slot: TwitchStreamSlot) -> TVNativeVideoView {
        if let existing = videoViews[slot] { return existing }
        let view = TVNativeVideoView()
        videoViews[slot] = view
        if let engine = engines[slot] {
            let box = TwitchVideoRendererBox(view.displayLayer.sampleBufferRenderer)
            Task { await engine.attach(videoRenderer: box) }
        }
        return view
    }

    // MARK: - Surface Ownership & Renderer Recovery

    func registerActiveSurface(_ surfaceID: UUID, for slot: TwitchStreamSlot) {
        activeSurfaceIDBySlot[slot] = surfaceID
    }

    func unregisterSurface(_ surfaceID: UUID, for slot: TwitchStreamSlot) {
        if activeSurfaceIDBySlot[slot] == surfaceID {
            activeSurfaceIDBySlot.removeValue(forKey: slot)
        }
    }

    func isActiveSurface(_ surfaceID: UUID, for slot: TwitchStreamSlot) -> Bool {
        guard let current = activeSurfaceIDBySlot[slot] else { return true }
        return current == surfaceID
    }

    /// Triggers immediate `AVSampleBufferVideoRenderer` recovery after view reparenting or layout transition
    /// so decoded video resumes with zero black frames, coalescing rapid bursts per slot.
    func notifyVideoViewReparented(for slot: TwitchStreamSlot) {
        guard let engine = engines[slot] else { return }
        let renderer = videoView(for: slot).displayLayer.sampleBufferRenderer
        let needsImmediate = renderer.status == .failed || renderer.requiresFlushToResumeDecoding
        let now = ContinuousClock.now
        let recentlyReparented: Bool = {
            guard let last = lastReparentInstantBySlot[slot] else { return false }
            return (now - last) < .milliseconds(150)
        }()

        if !needsImmediate && recentlyReparented {
            reparentRecoveryTaskBySlot[slot]?.cancel()
            reparentRecoveryTaskBySlot[slot] = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(100))
                guard let self, !Task.isCancelled, let settledEngine = self.engines[slot] else { return }
                self.reparentRecoveryTaskBySlot.removeValue(forKey: slot)
                let settledRenderer = self.videoView(for: slot).displayLayer.sampleBufferRenderer
                guard settledRenderer.status == .failed || settledRenderer.requiresFlushToResumeDecoding else { return }
                self.lastReparentInstantBySlot[slot] = .now
                await settledEngine.recoverVideoRenderer()
            }
            return
        }

        reparentRecoveryTaskBySlot[slot]?.cancel()
        reparentRecoveryTaskBySlot.removeValue(forKey: slot)
        lastReparentInstantBySlot[slot] = now
        Task {
            await engine.recoverVideoRenderer()
        }
    }

    // MARK: - Starting & Updating Streams

    func start(
        channels rawChannels: [String],
        store: TwitchStore,
        focusedChannel: String? = nil,
        layoutMode desiredLayout: TVStageLayoutMode? = nil,
        chatFilter: TVHandoffChatFilter? = nil,
        audioMixAll: Bool? = nil,
        channelVolumes: [String: Float]? = nil,
        showChat: Bool? = nil,
        preservePaused: Bool = false
    ) {
        twitchStore = store
        activeAuthToken = store.session?.accessToken

        var normalized: [String] = []
        var seen = Set<String>()
        for raw in rawChannels {
            let key = StreamAddress.canonicalKey(for: raw)
            guard !key.isEmpty, seen.insert(key).inserted else { continue }
            normalized.append(key)
            if normalized.count == Self.maxStreams { break }
        }

        guard !normalized.isEmpty else {
            stopAll()
            return
        }

        if let desiredLayout {
            layoutMode = desiredLayout
        }
        if let showChat {
            preferredShowChat = showChat
        }

        let previous = activeChannels
        let previousSpotlightChannel = self.focusedChannel
        let wasMixingAll = !previous.isEmpty && isMixAllActive
        let wasPaused = isPaused

        // Snapshot currently live engines/views/states by canonical channel so adding or removing a stream
        // shifts surviving slots cleanly with zero restart and zero black flash.
        struct LiveSlotBundle {
            let oldSlot: TwitchStreamSlot
            let engine: TwitchNativeEngine
            let view: TVNativeVideoView?
            let state: TVStreamSlotState
        }
        var liveByChannel: [String: LiveSlotBundle] = [:]
        for (idx, oldCh) in previous.enumerated() {
            guard let oldSlot = TwitchStreamSlot(rawValue: idx), let eng = engines[oldSlot] else { continue }
            liveByChannel[oldCh] = LiveSlotBundle(
                oldSlot: oldSlot,
                engine: eng,
                view: videoViews[oldSlot],
                state: slotStates[oldSlot] ?? TVStreamSlotState(channel: oldCh)
            )
        }

        let normalizedSet = Set(normalized)
        for (oldCh, bundle) in liveByChannel where !normalizedSet.contains(oldCh) {
            let eng = bundle.engine
            Task { await eng.stop() }
            bundle.view?.displayLayer.sampleBufferRenderer.flush(removingDisplayedImage: true)
            bundle.view?.removeFromSuperview()
            reparentRecoveryTaskBySlot.removeValue(forKey: bundle.oldSlot)?.cancel()
        }

        let slotsToRun = TwitchStreamSlot.slots(forCount: normalized.count)
        var nextEngines: [TwitchStreamSlot: TwitchNativeEngine] = [:]
        var nextVideoViews: [TwitchStreamSlot: TVNativeVideoView] = [:]
        var nextStates: [TwitchStreamSlot: TVStreamSlotState] = [:]
        var slotsToStart: [(TwitchStreamSlot, String)] = []
        var reboundSlots: [(TwitchStreamSlot, String, TwitchNativeEngine)] = []

        for (idx, ch) in normalized.enumerated() {
            let targetSlot = slotsToRun[idx]
            if let existing = liveByChannel[ch] {
                nextEngines[targetSlot] = existing.engine
                if let view = existing.view {
                    nextVideoViews[targetSlot] = view
                }
                nextStates[targetSlot] = existing.state
                if existing.oldSlot != targetSlot {
                    reboundSlots.append((targetSlot, ch, existing.engine))
                }
            } else {
                slotsToStart.append((targetSlot, ch))
            }
        }

        // Flush any unused cached views so stale frames never appear later.
        for slot in TwitchStreamSlot.allCases where !slotsToRun.contains(slot) {
            reparentRecoveryTaskBySlot.removeValue(forKey: slot)?.cancel()
            if let leftover = videoViews[slot], !nextVideoViews.values.contains(where: { $0 === leftover }) {
                leftover.displayLayer.sampleBufferRenderer.flush(removingDisplayedImage: true)
                leftover.removeFromSuperview()
            }
        }

        let stayPaused = preservePaused && wasPaused && !previous.isEmpty && slotsToStart.isEmpty

        activeChannels = normalized
        engines = nextEngines
        videoViews = nextVideoViews
        slotStates = nextStates
        isPaused = stayPaused
        if previous.isEmpty {
            isMuted = false
        }

        // Hold a host-level playback audio session claim while any stream is live so adding/removing
        // streams never drops AVAudioSession mid-session on tvOS.
        if !stayPaused {
            AudioSessionCoordinator.shared.claim(Self.audioSessionClaimID, kind: .playback(allowsPiP: false))
        }
        PlayerPool.shared.reserveExternalDecoders(id: "tv.twitch.streams", count: normalized.count)
        MotionBudget.shared.setActiveStreamCount(normalized.count)

        // Resolve desired spotlight slot from explicit focusedChannel (if present), otherwise follow
        // the previously focused channel if still active, or keep the current spotlight slot.
        let desiredSpotlight: TwitchStreamSlot = {
            if let rawFocus = focusedChannel {
                let focusKey = StreamAddress.canonicalKey(for: rawFocus)
                if let idx = normalized.firstIndex(of: focusKey), idx < slotsToRun.count {
                    return slotsToRun[idx]
                }
            }
            if let prevCh = previousSpotlightChannel,
               let newIdx = normalized.firstIndex(of: prevCh),
               newIdx < slotsToRun.count {
                return slotsToRun[newIdx]
            }
            return slotsToRun.contains(audioMixer.spotlightSlot) ? audioMixer.spotlightSlot : .a
        }()

        // Configure equal-power audio mixer BEFORE starting fresh engines so every new engine
        // receives its exact initial gain & mute state before decoding begins.
        if previous.isEmpty {
            audioMixer.reset(slotCount: normalized.count, spotlight: desiredSpotlight, animated: false)
        } else {
            audioMixer.configure(slotCount: normalized.count, spotlight: desiredSpotlight, animated: false)
        }

        if let volumes = channelVolumes, !volumes.isEmpty {
            var anyAudible = false
            for (idx, ch) in normalized.enumerated() {
                let slot = slotsToRun[idx]
                let vol = max(0, min(1, volumes[ch] ?? 0))
                if vol > 0.01 { anyAudible = true }
                audioMixer.setMultiWeight(vol, for: slot, scrubbing: false)
            }
            isMuted = !anyAudible
        } else if let audioMixAll {
            isMuted = false
            if normalized.count >= 2 {
                if audioMixAll {
                    audioMixer.mixAllEqually(animated: false)
                } else {
                    audioMixer.followSpotlight(animated: false)
                }
            }
        } else if !previous.isEmpty {
            if wasMixingAll && normalized.count >= 2 {
                audioMixer.mixAllEqually(animated: false)
            } else if !isMuted && audioMixer.audibleSlots.isEmpty {
                audioMixer.followSpotlight(animated: false)
            }
        }

        // Rebind event handlers for any surviving engines whose slot index shifted.
        for (slot, ch, engine) in reboundSlots {
            Task { [weak self] in
                let host = self
                await engine.setEventHandler { [weak host] event in
                    Task { @MainActor [weak host] in
                        host?.handle(event: event, for: slot, channel: ch)
                    }
                }
                await engine.recoverVideoRenderer()
            }
        }

        // Start newly added slots with their exact mixer-computed initial gain.
        for (slot, ch) in slotsToStart {
            startSlot(slot, channel: ch, totalCount: normalized.count, initialGain: effectiveGain(for: slot))
        }

        // Apply one serialized audio sync across all active engines.
        audioMixer.syncToTarget(animated: false)

        // Sync TwitchStore live chat (single or merged combined chat).
        // Set chat visibility BEFORE opening chat engines so engines never start suspended when chat is visible.
        store.setChatVisible(preferredShowChat)
        if normalized.count == 1 {
            currentChatFilter = .all
            store.open(normalized[0])
        } else {
            store.openMulti(channels: normalized, focusedChannel: channel(for: desiredSpotlight))
            if let chatFilter {
                let resolved: TVHandoffChatFilter
                if case .channel(let key) = chatFilter, normalizedSet.contains(key) {
                    resolved = .channel(key)
                } else {
                    resolved = .all
                }
                currentChatFilter = resolved
                store.combinedChat.setFilter(resolved.asChatFilter)
            } else if case .channel(let existingKey) = currentChatFilter, !normalizedSet.contains(existingKey) {
                currentChatFilter = .all
                store.combinedChat.setFilter(.all)
            }
        }

        let platforms = Array(Set(normalized.map { StreamAddress.platform(for: $0).rawValue })).sorted().joined(separator: ",")
        TVAnalytics.event("tv_stream_started", values: [
            "streamCount": .int(normalized.count),
            "layoutMode": .string(layoutMode.rawValue),
            "platforms": .string(platforms),
        ])
        Telemetry.log(.info, .live, "tv stream started", data: [
            "streamCount": .int(normalized.count),
            "layoutMode": .string(layoutMode.rawValue),
            "platforms": .string(platforms),
        ])
        bumpStateRevision()
    }

    /// Applies an incoming multi-stream handoff payload from iPhone or Mac.
    func applyHandoff(_ payload: TVHandoffPayload, store: TwitchStore) {
        guard let normalized = payload.normalized() else { return }
        isMuted = false
        start(
            channels: normalized.channels,
            store: store,
            focusedChannel: normalized.focusedChannel,
            layoutMode: normalized.layoutMode,
            chatFilter: normalized.chatFilter,
            audioMixAll: normalized.audioMixAll,
            channelVolumes: normalized.channelVolumes.isEmpty ? nil : normalized.channelVolumes,
            showChat: normalized.showChat
        )
        handoffRevision &+= 1
    }

    func stopAll() {
        audioApplyTask?.cancel()
        audioApplyTask = nil
        for task in reparentRecoveryTaskBySlot.values {
            task.cancel()
        }
        reparentRecoveryTaskBySlot.removeAll()
        lastReparentInstantBySlot.removeAll()

        for slot in TwitchStreamSlot.allCases {
            stopSlot(slot)
            videoViews[slot]?.displayLayer.sampleBufferRenderer.flush(removingDisplayedImage: true)
        }
        activeChannels = []
        isPaused = false
        isMuted = false
        currentChatFilter = .all
        AudioSessionCoordinator.shared.release(Self.audioSessionClaimID)
        PlayerPool.shared.releaseExternalDecoders(id: "tv.twitch.streams")
        MotionBudget.shared.setActiveStreamCount(0)
        twitchStore?.close()
        bumpStateRevision()
    }

    // MARK: - Focus & Multi-Stream Audio Controls

    func focus(_ slot: TwitchStreamSlot) {
        guard activeSlots.contains(slot) else { return }
        audioMixer.setSpotlight(slot, animated: true)
        if let ch = channel(for: slot) {
            // Preserve merged `.all` chat on Apple TV when moving spotlight focus between streams;
            // only follow focus into a single-channel filter when the user explicitly chose single-channel chat.
            let followFilter = currentChatFilter != .all
            twitchStore?.updateCombinedChatFocus(ch, followFilter: followFilter)
            if followFilter {
                currentChatFilter = .channel(ch)
            }
        }
        bumpStateRevision()
    }

    func cycleFocus() {
        let slots = activeSlots
        guard slots.count >= 2 else { return }
        let idx = slots.firstIndex(of: audioMixer.spotlightSlot) ?? 0
        let next = slots[(idx + 1) % slots.count]
        focus(next)
    }

    func setLayoutMode(_ mode: TVStageLayoutMode) {
        guard layoutMode != mode else { return }
        layoutMode = mode
        TVAnalytics.event("tv_layout_changed", values: [
            "layoutMode": .string(layoutMode.rawValue),
            "streamCount": .int(activeChannels.count),
        ])
        bumpStateRevision()
    }

    func toggleLayoutMode() {
        setLayoutMode(layoutMode.toggled)
    }

    /// Routes 100% audio to whichever stream currently has spotlight focus (and unmutes).
    func setAudioFollowFocus() {
        let wasMuted = isMuted
        isMuted = false
        if audioMixer.isPinned {
            audioMixer.followSpotlight(animated: true)
        } else if wasMuted || audioMixer.audibleSlots.isEmpty {
            audioMixer.syncToTarget(animated: true)
        }
        reportAudioModeChanged()
        bumpStateRevision()
    }

    /// Mixes all active streams simultaneously with equal-power normalization (`sum(g_i^2) == 1`) and unmutes.
    func setAudioMixAll() {
        isMuted = false
        if activeSlots.count >= 2 {
            audioMixer.mixAllEqually(animated: true)
        } else {
            audioMixer.syncToTarget(animated: true)
        }
        reportAudioModeChanged()
        bumpStateRevision()
    }

    /// Sets a balanced spotlight + companion commentary mix (100% spotlight, 35% companion streams).
    func setAudio7525() {
        guard activeSlots.count >= 2 else {
            setMuted(false)
            return
        }
        isMuted = false
        let spot = spotlightSlot
        audioMixer.setMultiWeight(1.0, for: spot, scrubbing: false)
        for slot in activeSlots where slot != spot {
            audioMixer.setMultiWeight(0.35, for: slot, scrubbing: false)
        }
        reportAudioModeChanged()
        bumpStateRevision()
    }

    /// Granularly sets an individual stream's mixer weight (`0.0...1.0`), even with 2 active streams.
    func setSlotVolume(_ slot: TwitchStreamSlot, to rawVolume: Float, scrubbing: Bool = false) {
        guard activeSlots.contains(slot) else { return }
        let clamped = max(0, min(1, rawVolume.isFinite ? rawVolume : 0))
        if clamped > 0.01 {
            isMuted = false
        }
        audioMixer.setMultiWeight(clamped, for: slot, scrubbing: scrubbing)
        if audioMixer.audibleSlots.isEmpty {
            isMuted = true
        }
        reportAudioModeChanged()
        bumpStateRevision()
    }

    /// Nudges an individual stream's mixer weight by `delta` (snapped cleanly to 5% increments).
    func nudgeSlotVolume(_ slot: TwitchStreamSlot, delta: Float) {
        let current = slotVolume(for: slot)
        let snapped = ((current + delta) * 20).rounded() / 20
        setSlotVolume(slot, to: max(0, min(1, snapped)), scrubbing: false)
    }

    /// Toggles one stream in or out of the multi-stream audio mix without disrupting other audible streams.
    func toggleSlotAudio(_ slot: TwitchStreamSlot) {
        guard activeSlots.contains(slot) else { return }
        if activeSlots.count <= 1 {
            toggleMute()
            return
        }
        if isMuted {
            isMuted = false
            audioMixer.pinAudio(to: slot, animated: true)
            reportAudioModeChanged()
            bumpStateRevision()
            return
        }
        audioMixer.toggleInMix(slot, animated: true)
        if audioMixer.audibleSlots.isEmpty {
            isMuted = true
        }
        reportAudioModeChanged()
        bumpStateRevision()
    }

    /// Pins exclusive audio to `slot` regardless of visual spotlight. Calling again on the already-solo'd slot
    /// returns cleanly to Follow Focus.
    func soloSlot(_ slot: TwitchStreamSlot) {
        guard activeSlots.contains(slot) else { return }
        if !isMuted && audioMixer.mode == .pinned(slot) {
            setAudioFollowFocus()
        } else {
            isMuted = false
            audioMixer.pinAudio(to: slot, animated: true)
            reportAudioModeChanged()
            bumpStateRevision()
        }
    }

    /// Cycles between Follow Focus -> Mix All -> Muted -> Follow Focus with zero task races.
    func cycleAudioMode() {
        guard activeSlots.count >= 2 else {
            toggleMute()
            return
        }
        if isMuted {
            setAudioFollowFocus()
        } else if isMixAllActive {
            toggleMute()
        } else if isFollowFocusAudio {
            setAudioMixAll()
        } else {
            setAudioFollowFocus()
        }
    }

    func audioModeLabel() -> String {
        if isMuted || audioMixer.audibleSlots.isEmpty { return "Muted" }
        if activeSlots.count <= 1 { return "Sound On" }
        if isMixAllActive { return "Mix All (\(activeSlots.count))" }
        if is7525Active { return "75 / 25 Mix" }
        switch audioMixer.mode {
        case .followSpotlight:
            return "Follow Focus"
        case .pinned(let slot):
            return "Solo \(slot.label)"
        case .multi:
            return "Custom Mix (\(audioMixer.audibleSlots.count)/\(activeSlots.count))"
        }
    }

    func setMuted(_ muted: Bool) {
        guard isMuted != muted else { return }
        if !muted {
            isMuted = false
            if audioMixer.audibleSlots.isEmpty {
                audioMixer.followSpotlight(animated: true)
            } else {
                audioMixer.syncToTarget(animated: true)
            }
        } else {
            isMuted = true
            applyMultiAudioRamp(
                gains: [:],
                duration: 0.08,
                curve: .equalPower,
                updateMuteOnEndpoints: true
            )
        }
        reportAudioModeChanged()
        bumpStateRevision()
    }

    func toggleMute() {
        setMuted(!isMuted)
    }

    private func reportAudioModeChanged() {
        let mode: String
        if isMuted {
            mode = "muted"
        } else {
            switch audioMixer.mode {
            case .followSpotlight: mode = "follow_spotlight"
            case .multi: mode = "multi"
            case .pinned: mode = "pinned"
            }
        }
        TVAnalytics.event("tv_audio_mode_changed", values: [
            "mode": .string(mode),
            "muted": .bool(isMuted),
            "streamCount": .int(activeChannels.count),
            "spotlightSlot": .string(audioMixer.spotlightSlot.label),
        ])
    }

    func setPaused(_ paused: Bool) {
        guard isPaused != paused else { return }
        isPaused = paused
        if paused {
            AudioSessionCoordinator.shared.release(Self.audioSessionClaimID)
            for slot in activeSlots {
                if let eng = engines[slot] {
                    Task { await eng.setPaused(true) }
                }
            }
        } else {
            if !activeChannels.isEmpty {
                AudioSessionCoordinator.shared.claim(Self.audioSessionClaimID, kind: .playback(allowsPiP: false))
                AudioSessionCoordinator.shared.reactivateIfNeeded()
            }
            for slot in activeSlots {
                if let eng = engines[slot] {
                    Task {
                        // `jumpToLive` cleanly unpauses paused engines straight onto the live edge
                        // without a double restart or stale buffered frames.
                        await eng.jumpToLive(refreshStream: false)
                    }
                }
            }
            audioMixer.syncToTarget(animated: false)
        }
        bumpStateRevision()
    }

    func togglePlayPause() {
        setPaused(!isPaused)
    }

    func setShowChat(_ show: Bool) {
        guard preferredShowChat != show else { return }
        preferredShowChat = show
        twitchStore?.setChatVisible(show)
        bumpStateRevision()
    }

    func setChatFilter(_ filter: TVHandoffChatFilter, store: TwitchStore) {
        twitchStore = store
        let resolved: TVHandoffChatFilter
        switch filter {
        case .all:
            resolved = .all
        case .channel(let raw):
            let key = StreamAddress.canonicalKey(for: raw)
            resolved = activeChannels.contains(key) ? .channel(key) : .all
        }
        currentChatFilter = resolved
        if activeChannels.count >= 2 {
            store.combinedChat.setFilter(resolved.asChatFilter)
        }
        bumpStateRevision()
    }

    func jumpAllToLive() {
        if isPaused {
            setPaused(false)
            return
        }
        for slot in activeSlots {
            if let eng = engines[slot] {
                Task { await eng.jumpToLive(refreshStream: false) }
            }
        }
        bumpStateRevision()
    }

    func retrySlot(_ slot: TwitchStreamSlot) {
        guard let ch = channel(for: slot) else { return }
        startSlot(slot, channel: ch, totalCount: activeChannels.count, initialGain: effectiveGain(for: slot))
    }

    func selectVariant(id: String, for slot: TwitchStreamSlot) {
        guard let eng = engines[slot] else { return }
        Task { await eng.selectVariant(id: id) }
    }

    func removeChannel(_ ch: String, store: TwitchStore) {
        let key = StreamAddress.canonicalKey(for: ch)
        let remaining = activeChannels.filter { $0 != key }
        if remaining.isEmpty {
            stopAll()
        } else {
            start(channels: remaining, store: store, preservePaused: isPaused)
        }
    }

    func addChannel(_ rawChannel: String, store: TwitchStore) {
        let key = StreamAddress.canonicalKey(for: rawChannel)
        guard !key.isEmpty, !activeChannels.contains(key), activeChannels.count < Self.maxStreams else { return }
        start(channels: activeChannels + [key], store: store)
    }

    // MARK: - Live Presence Snapshot & Bidirectional Remote Control

    func buildPresenceStatus(
        deviceId: String,
        deviceName: String,
        mode: TVPresenceMode,
        wallpaper: TVWallpaperRemoteState? = nil,
        revisionOverride: Int? = nil
    ) -> TVPresenceStatus {
        let watching = mode == .watching && !activeChannels.isEmpty
        let channels = watching ? activeChannels : []
        let focused = watching ? focusedChannel : nil
        let audible: [String] = watching
            ? activeSlots.compactMap { slot in isSlotAudible(slot) ? channel(for: slot) : nil }
            : []
        let solo: String? = {
            guard watching, !isMuted, case .pinned(let slot) = audioMixer.mode else { return nil }
            return channel(for: slot)
        }()
        let volumes: [String: Float] = watching
            ? Dictionary(uniqueKeysWithValues: activeSlots.compactMap { slot -> (String, Float)? in
                guard let ch = channel(for: slot) else { return nil }
                return (ch, slotVolume(for: slot))
            })
            : [:]
        let filter: TVHandoffChatFilter = {
            guard watching, activeChannels.count >= 2 else { return .all }
            if let store = twitchStore {
                return TVHandoffChatFilter(chatFilter: store.combinedChat.filter)
            }
            return currentChatFilter
        }()

        return TVPresenceStatus(
            deviceId: deviceId,
            deviceName: deviceName,
            mode: mode,
            channels: channels,
            focusedChannel: focused,
            layoutMode: layoutMode,
            audioMode: watching ? remoteAudioMode : .followFocus,
            audibleChannels: audible,
            soloChannel: solo,
            channelVolumes: volumes,
            isMuted: watching ? isMuted : false,
            isPaused: watching ? isPaused : false,
            showChat: preferredShowChat,
            chatFilter: filter,
            wallpaper: wallpaper,
            revision: revisionOverride ?? stateRevision
        )
    }

    /// Applies a live remote control command from iPhone/Mac without tearing down surviving streams.
    /// Returns `true` if streams remain active, or `false` if playback stopped (`stopAll` or last stream removed).
    @discardableResult
    func applyRemoteControl(_ command: TVRemoteControlCommand, store: TwitchStore) -> Bool {
        twitchStore = store
        switch command.action {
        case .setPaused(let paused):
            setPaused(paused)
        case .setLayout(let layout):
            setLayoutMode(layout)
        case .focusChannel(let rawCh):
            if let slot = slot(forChannel: rawCh) {
                focus(slot)
            }
        case .setAudioFollowFocus:
            setAudioFollowFocus()
        case .setAudioMixAll:
            setAudioMixAll()
        case .setMuted(let muted):
            setMuted(muted)
        case .toggleChannelAudio(let rawCh):
            if let slot = slot(forChannel: rawCh) {
                toggleSlotAudio(slot)
            }
        case .soloChannel(let rawCh):
            if let slot = slot(forChannel: rawCh) {
                soloSlot(slot)
            }
        case .setChannelVolume(let rawCh, let volume):
            if let slot = slot(forChannel: rawCh) {
                setSlotVolume(slot, to: volume, scrubbing: false)
            }
        case .setChannelVolumes(let volumes):
            var anyApplied = false
            var anyAudible = false
            for (rawCh, rawVol) in volumes {
                guard let slot = slot(forChannel: rawCh) else { continue }
                let clamped = max(0, min(1, rawVol.isFinite ? rawVol : 0))
                if clamped > 0.01 { anyAudible = true }
                audioMixer.setMultiWeight(clamped, for: slot, scrubbing: false)
                anyApplied = true
            }
            if anyApplied {
                isMuted = !anyAudible || audioMixer.audibleSlots.isEmpty
                reportAudioModeChanged()
                bumpStateRevision()
            }
        case .setShowChat(let show):
            setShowChat(show)
        case .setChatFilter(let filter):
            setChatFilter(filter, store: store)
        case .addChannel(let rawCh):
            addChannel(rawCh, store: store)
        case .removeChannel(let rawCh):
            removeChannel(rawCh, store: store)
        case .jumpToLive:
            jumpAllToLive()
        case .stopAll:
            stopAll()
        case .wallpaper, .switchMode:
            break
        }
        return !activeChannels.isEmpty
    }

    private func slot(forChannel rawChannel: String) -> TwitchStreamSlot? {
        let key = StreamAddress.canonicalKey(for: rawChannel)
        guard !key.isEmpty, let idx = activeChannels.firstIndex(of: key) else { return nil }
        return TwitchStreamSlot(rawValue: idx)
    }

    // MARK: - Slot Engine Management

    private func startSlot(
        _ slot: TwitchStreamSlot,
        channel: String,
        totalCount: Int,
        initialGain: Float
    ) {
        let previousEngine = engines.removeValue(forKey: slot)
        stopSlot(slot)
        let engine = TwitchNativeEngine()
        engines[slot] = engine
        slotStartTimes[slot] = .now
        slotReportedPlaying.remove(slot)

        var initial = TVStreamSlotState()
        initial.channel = channel
        initial.isLoading = true
        slotStates[slot] = initial

        let view = videoView(for: slot)
        view.displayLayer.sampleBufferRenderer.flush(removingDisplayedImage: true)
        let rendererBox = TwitchVideoRendererBox(view.displayLayer.sampleBufferRenderer)
        let token = activeAuthToken
        let budget = qualityBudget(for: slot, totalCount: totalCount)
        let powerPolicy = AppLifecycle.shared.snapshot.power

        Task { [weak self] in
            if let previousEngine {
                await previousEngine.stop()
            }
            guard let self, self.engines[slot] === engine else { return }
            let host = self
            await engine.setEventHandler { [weak host] event in
                Task { @MainActor [weak host] in
                    host?.handle(event: event, for: slot, channel: channel)
                }
            }
            await engine.setPowerPolicy(powerPolicy)
            await engine.attach(videoRenderer: rendererBox)
            // Apply initial gain & mute state atomically BEFORE starting playback so secondary streams
            // never briefly blast audio on join and Mix All streams start unmuted at their equal-power gain.
            await engine.rampVolume(
                to: initialGain,
                duration: .zero,
                curve: .equalPower,
                updateMuteOnEndpoints: true
            )
            await engine.start(
                channel: channel,
                authToken: token,
                slotTag: "tv-\(slot.label.lowercased())",
                budgetHint: budget
            )
        }
    }

    private func stopSlot(_ slot: TwitchStreamSlot) {
        reparentRecoveryTaskBySlot.removeValue(forKey: slot)?.cancel()
        if let eng = engines.removeValue(forKey: slot) {
            Task { await eng.stop() }
        }
        slotStartTimes.removeValue(forKey: slot)
        slotReportedPlaying.remove(slot)
        slotStates[slot] = nil
    }

    private func syncSingleSlotAudio(_ slot: TwitchStreamSlot) {
        guard let engine = engines[slot] else { return }
        let targetGain = effectiveGain(for: slot)
        if !isPaused && targetGain > 0.001 {
            AudioSessionCoordinator.shared.reactivateIfNeeded()
        }
        Task {
            await engine.rampVolume(
                to: targetGain,
                duration: .zero,
                curve: .equalPower,
                updateMuteOnEndpoints: true
            )
        }
    }

    private func qualityBudget(for slot: TwitchStreamSlot, totalCount: Int) -> TwitchQualityBudgetHint {
        let thermal = AppLifecycle.shared.snapshot.thermal
        let throttled = thermal == .serious || thermal == .critical
        return TwitchQualityBudgetHint(
            streamCount: totalCount,
            isSpotlight: totalCount <= 1 || slot == audioMixer.spotlightSlot,
            isThermalThrottled: throttled
        )
    }

    private func handle(event: TwitchNativeEvent, for slot: TwitchStreamSlot, channel: String) {
        guard self.channel(for: slot) == channel else { return }
        var st = slotStates[slot] ?? TVStreamSlotState(channel: channel)
        var becamePlaying = false
        let platform = StreamAddress.platform(for: channel).rawValue
        switch event {
        case .loading:
            st.isLoading = true
            st.isOffline = false
            st.hasError = false
            st.errorMessage = nil
        case .streamURL:
            break
        case .variants(let variants, let selectedID):
            st.variants = variants
            st.selectedVariantID = selectedID
        case .playing:
            becamePlaying = !st.isPlaying
            st.isLoading = false
            st.isPlaying = true
            st.isBuffering = false
            st.isOffline = false
            st.hasError = false
            if slotReportedPlaying.insert(slot).inserted {
                let startupMs = slotStartTimes[slot].map(Self.elapsedMilliseconds(since:)) ?? 0
                var values: [String: TelemetryValue] = [
                    "slot": .string(slot.label),
                    "startupMs": .int(startupMs),
                    "streamCount": .int(activeChannels.count),
                    "platform": .string(platform),
                ]
                if let delay = st.delay, delay.isFinite {
                    values["delay"] = .double((delay * 100).rounded() / 100)
                }
                TVAnalytics.event("tv_stream_playing", values: values)
            }
        case .paused:
            st.isPlaying = false
        case .userPausedChanged:
            break
        case .offline:
            let wasOffline = st.isOffline
            st.isLoading = false
            st.isPlaying = false
            st.isBuffering = false
            st.isOffline = true
            if !wasOffline {
                TVAnalytics.event("tv_stream_offline", values: [
                    "slot": .string(slot.label),
                    "streamCount": .int(activeChannels.count),
                    "platform": .string(platform),
                ])
            }
        case .stats(let stats):
            st.delay = stats.delay
            st.isBuffering = stats.isBuffering
        case .failed(let reason):
            st.isLoading = false
            st.isPlaying = false
            st.isBuffering = false
            st.hasError = true
            st.errorMessage = reason
            let cleanReason = TVAnalytics.sanitizedReason(reason)
            let values: [String: TelemetryValue] = [
                "slot": .string(slot.label),
                "reason": .string(cleanReason),
                "streamCount": .int(activeChannels.count),
                "platform": .string(platform),
            ]
            TVAnalytics.event("tv_stream_failed", values: values)
            Telemetry.log(.warn, .live, "tv stream failed", data: values)
        }
        if st != slotStates[slot] {
            slotStates[slot] = st
        }
        if becamePlaying {
            syncSingleSlotAudio(slot)
        }
    }

    private static func elapsedMilliseconds(since start: ContinuousClock.Instant) -> Int {
        let elapsed = start.duration(to: .now)
        let (seconds, attoseconds) = elapsed.components
        return max(0, Int(seconds * 1000) + Int(attoseconds / 1_000_000_000_000_000))
    }

    // MARK: - TwitchMultiAudioTarget

    func applyMultiAudioRamp(
        gains: [TwitchStreamSlot: Float],
        duration: TimeInterval,
        curve: TwitchVolumeRampCurve,
        updateMuteOnEndpoints: Bool
    ) {
        // Cancel any in-flight ramp dispatch so rapid mode changes never race on the engine actors.
        audioApplyTask?.cancel()

        let rampDuration: Duration = duration > 0.001 ? .seconds(duration) : .zero
        let pairs: [(TwitchNativeEngine, Float)] = activeSlots.compactMap { slot in
            guard let engine = engines[slot] else { return nil }
            let targetGain: Float = isMuted ? 0.0 : (gains[slot] ?? 0.0)
            return (engine, targetGain)
        }

        if !isPaused && pairs.contains(where: { $0.1 > 0.001 }) {
            AudioSessionCoordinator.shared.claim(Self.audioSessionClaimID, kind: .playback(allowsPiP: false))
            AudioSessionCoordinator.shared.reactivateIfNeeded()
        }

        audioApplyTask = Task {
            await withTaskGroup(of: Void.self) { group in
                for (engine, targetGain) in pairs {
                    group.addTask {
                        await engine.rampVolume(
                            to: targetGain,
                            duration: rampDuration,
                            curve: curve,
                            updateMuteOnEndpoints: updateMuteOnEndpoints
                        )
                    }
                }
            }
        }
    }

    func setMultiSlotSuspended(_ slot: TwitchStreamSlot, suspended: Bool) {
        guard let engine = engines[slot] else { return }
        Task {
            await engine.setVideoOutputEnabled(!suspended)
            if suspended { await engine.setMuted(true) }
        }
    }

    // MARK: - LifecycleAware

    func lifecycle(_ event: LifecycleEvent, snapshot: LifecycleSnapshot) {
        switch event {
        case .didEnterBackground:
            AudioSessionCoordinator.shared.release(Self.audioSessionClaimID)
            for slot in activeSlots {
                if let eng = engines[slot] {
                    Task { await eng.setPaused(true) }
                }
            }
        case .becameActive where !isPaused && !activeChannels.isEmpty:
            AudioSessionCoordinator.shared.claim(Self.audioSessionClaimID, kind: .playback(allowsPiP: false))
            AudioSessionCoordinator.shared.reactivateIfNeeded()
            for slot in activeSlots {
                if let eng = engines[slot] {
                    Task {
                        await eng.setPaused(false)
                        await eng.recoverVideoRenderer()
                    }
                }
            }
            audioMixer.syncToTarget(animated: false)
        case .memoryWarning, .memoryPressureCleared, .thermalChanged, .lowPowerModeChanged, .powerPreferenceChanged:
            let policy = snapshot.power
            for slot in activeSlots {
                if let eng = engines[slot] {
                    Task { await eng.setPowerPolicy(policy) }
                }
            }
        default:
            break
        }
    }
}
