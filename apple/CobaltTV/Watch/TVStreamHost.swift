@preconcurrency import AVFoundation
import CobaltKit
import QuartzCore
import SwiftUI
import UIKit

// Native multi-stream playback host for Apple TV (`1...4` concurrent live streams).
// Uses `CobaltKit`'s pure-Swift `TwitchNativeEngine` (`AVSampleBufferDisplayLayer` + `AVSampleBufferAudioRenderer`)
// for Twitch, Kick, and YouTube Live with sub-2s latency, zero WebKit dependency, and equal-power audio mixing
// via `TwitchMultiAudioMixer`.

enum TVStageLayoutMode: String, CaseIterable, Equatable, Sendable {
    /// 2 streams: hero + 16:9 corner inset. 3-4 streams: hero spotlight + right/bottom dock.
    case spotlight
    /// 2 streams: 50/50 side-by-side split. 3 streams: 1+2 mosaic. 4 streams: 2x2 quad grid.
    case grid

    var toggled: TVStageLayoutMode { self == .spotlight ? .grid : .spotlight }

    func label(streamCount: Int) -> String {
        if streamCount == 2 {
            return self == .spotlight ? "Focus + Inset" : "50 / 50 Split"
        }
        return self == .spotlight ? "Spotlight" : "Grid"
    }

    var symbol: String {
        self == .spotlight ? "rectangle.inset.bottomright.filled" : "square.grid.2x2.fill"
    }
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

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        displayLayer.videoGravity = .resizeAspect
        displayLayer.backgroundColor = UIColor.black.cgColor
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
}

/// SwiftUI bridge mounting a persistent `TVNativeVideoView` owned by `TVStreamHost` for one slot.
struct TVStreamSlotSurface: UIViewRepresentable {
    let host: TVStreamHost
    let slot: TwitchStreamSlot

    func makeUIView(context: Context) -> ContainerView {
        let container = ContainerView()
        let video = host.videoView(for: slot)
        container.attach(video)
        return container
    }

    func updateUIView(_ uiView: ContainerView, context: Context) {
        let video = host.videoView(for: slot)
        uiView.attach(video)
    }

    final class ContainerView: UIView {
        private weak var attached: TVNativeVideoView?

        override init(frame: CGRect) {
            super.init(frame: frame)
            backgroundColor = .black
            clipsToBounds = true
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        func attach(_ video: TVNativeVideoView) {
            if attached === video && video.superview === self { return }
            video.removeFromSuperview()
            video.translatesAutoresizingMaskIntoConstraints = false
            addSubview(video)
            NSLayoutConstraint.activate([
                video.leadingAnchor.constraint(equalTo: leadingAnchor),
                video.trailingAnchor.constraint(equalTo: trailingAnchor),
                video.topAnchor.constraint(equalTo: topAnchor),
                video.bottomAnchor.constraint(equalTo: bottomAnchor),
            ])
            attached = video
        }
    }
}

@MainActor @Observable
final class TVStreamHost: LifecycleAware, TwitchMultiAudioTarget {
    static let maxStreams = 4

    private(set) var activeChannels: [String] = []
    private(set) var slotStates: [TwitchStreamSlot: TVStreamSlotState] = [:]
    private(set) var isPaused = false
    private(set) var isMuted = false
    var layoutMode: TVStageLayoutMode = .spotlight
    private(set) var preferredShowChat = true
    private(set) var handoffRevision = 0

    let audioMixer = TwitchMultiAudioMixer()

    @ObservationIgnored private var engines: [TwitchStreamSlot: TwitchNativeEngine] = [:]
    @ObservationIgnored private var videoViews: [TwitchStreamSlot: TVNativeVideoView] = [:]
    @ObservationIgnored private var activeAuthToken: String?
    @ObservationIgnored private weak var twitchStore: TwitchStore?

    var activeSlots: [TwitchStreamSlot] {
        TwitchStreamSlot.slots(forCount: activeChannels.count)
    }

    var spotlightSlot: TwitchStreamSlot {
        audioMixer.spotlightSlot
    }

    var focusedChannel: String? {
        channel(for: audioMixer.spotlightSlot) ?? activeChannels.first
    }

    init() {
        audioMixer.target = self
        AppLifecycle.shared.register(self, order: .media)
    }

    func state(for slot: TwitchStreamSlot) -> TVStreamSlotState {
        slotStates[slot] ?? TVStreamSlotState()
    }

    func channel(for slot: TwitchStreamSlot) -> String? {
        guard slot.rawValue < activeChannels.count else { return nil }
        return activeChannels[slot.rawValue]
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

    // MARK: - Starting & Updating Streams

    func start(
        channels rawChannels: [String],
        store: TwitchStore,
        focusedChannel: String? = nil,
        layoutMode desiredLayout: TVStageLayoutMode? = nil,
        chatFilter: TVHandoffChatFilter? = nil,
        audioMixAll: Bool? = nil,
        showChat: Bool? = nil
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
        activeChannels = normalized
        isPaused = false

        // Reserve hardware decoders against PlayerPool.
        PlayerPool.shared.reserveExternalDecoders(id: "tv.twitch.streams", count: normalized.count)
        MotionBudget.shared.setActiveStreamCount(normalized.count)

        let slotsToRun = TwitchStreamSlot.slots(forCount: normalized.count)

        // Stop any extra slots no longer active.
        for slot in TwitchStreamSlot.allCases where !slotsToRun.contains(slot) {
            stopSlot(slot)
        }

        // Start or keep each active slot.
        for (idx, ch) in normalized.enumerated() {
            let slot = slotsToRun[idx]
            let unchanged = idx < previous.count && previous[idx] == ch && engines[slot] != nil
            if !unchanged {
                startSlot(slot, channel: ch, totalCount: normalized.count)
            }
        }

        // Resolve desired spotlight slot from explicit focusedChannel (if present) or existing spotlight.
        let desiredSpotlight: TwitchStreamSlot
        if let rawFocus = focusedChannel {
            let focusKey = StreamAddress.canonicalKey(for: rawFocus)
            if let idx = normalized.firstIndex(of: focusKey), idx < slotsToRun.count {
                desiredSpotlight = slotsToRun[idx]
            } else {
                desiredSpotlight = .a
            }
        } else {
            desiredSpotlight = slotsToRun.contains(audioMixer.spotlightSlot) ? audioMixer.spotlightSlot : .a
        }

        // Configure equal-power audio mixer.
        audioMixer.configure(slotCount: normalized.count, spotlight: desiredSpotlight, animated: false)
        if let audioMixAll, normalized.count >= 2 {
            isMuted = false
            if audioMixAll {
                audioMixer.mixAllEqually(animated: false)
            } else {
                audioMixer.followSpotlight(animated: false)
            }
        }
        audioMixer.syncToTarget(animated: false)

        // Sync TwitchStore live chat (single or merged combined chat).
        if normalized.count == 1 {
            store.open(normalized[0])
        } else {
            store.openMulti(channels: normalized, focusedChannel: channel(for: desiredSpotlight))
            if let chatFilter {
                store.combinedChat.setFilter(chatFilter.asChatFilter)
            }
        }
    }

    /// Applies an incoming multi-stream handoff payload from iPhone or Mac.
    func applyHandoff(_ payload: TVHandoffPayload, store: TwitchStore) {
        guard let normalized = payload.normalized() else { return }
        isMuted = false
        start(
            channels: normalized.channels,
            store: store,
            focusedChannel: normalized.focusedChannel,
            layoutMode: normalized.layoutMode == .grid ? .grid : .spotlight,
            chatFilter: normalized.chatFilter,
            audioMixAll: normalized.audioMixAll,
            showChat: normalized.showChat
        )
        handoffRevision &+= 1
    }

    func stopAll() {
        for slot in TwitchStreamSlot.allCases {
            stopSlot(slot)
        }
        activeChannels = []
        isPaused = false
        PlayerPool.shared.releaseExternalDecoders(id: "tv.twitch.streams")
        MotionBudget.shared.setActiveStreamCount(0)
        twitchStore?.close()
    }

    func focus(_ slot: TwitchStreamSlot) {
        guard activeSlots.contains(slot) else { return }
        audioMixer.setSpotlight(slot, animated: true)
        if let ch = channel(for: slot) {
            twitchStore?.updateCombinedChatFocus(ch)
        }
    }

    func cycleFocus() {
        let slots = activeSlots
        guard slots.count >= 2 else { return }
        let idx = slots.firstIndex(of: audioMixer.spotlightSlot) ?? 0
        let next = slots[(idx + 1) % slots.count]
        focus(next)
    }

    func cycleAudioMode() {
        guard activeSlots.count >= 2 else {
            toggleMute()
            return
        }
        switch audioMixer.mode {
        case .followSpotlight:
            isMuted = false
            audioMixer.mixAllEqually(animated: true)
        case .multi:
            toggleMute()
            if !isMuted {
                audioMixer.followSpotlight(animated: true)
            }
        case .pinned:
            isMuted = false
            audioMixer.followSpotlight(animated: true)
        }
    }

    func audioModeLabel() -> String {
        if isMuted { return "Muted" }
        if activeSlots.count <= 1 { return "Sound On" }
        switch audioMixer.mode {
        case .followSpotlight:
            return "Audio: Focus"
        case .multi:
            return "Audio: Mix All"
        case .pinned(let slot):
            return "Audio: Slot \(slot.label)"
        }
    }

    func toggleMute() {
        isMuted.toggle()
        if isMuted {
            for slot in activeSlots {
                if let eng = engines[slot] {
                    Task { await eng.setMuted(true) }
                }
            }
        } else {
            audioMixer.syncToTarget(animated: true)
        }
    }

    func togglePlayPause() {
        isPaused.toggle()
        let paused = isPaused
        for slot in activeSlots {
            if let eng = engines[slot] {
                Task { await eng.setPaused(paused) }
            }
        }
    }

    func jumpAllToLive() {
        for slot in activeSlots {
            if let eng = engines[slot] {
                Task { await eng.jumpToLive(refreshStream: false) }
            }
        }
    }

    func retrySlot(_ slot: TwitchStreamSlot) {
        guard let ch = channel(for: slot) else { return }
        startSlot(slot, channel: ch, totalCount: activeChannels.count)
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
            start(channels: remaining, store: store)
        }
    }

    func addChannel(_ rawChannel: String, store: TwitchStore) {
        let key = StreamAddress.canonicalKey(for: rawChannel)
        guard !key.isEmpty, !activeChannels.contains(key), activeChannels.count < Self.maxStreams else { return }
        start(channels: activeChannels + [key], store: store)
    }

    // MARK: - Slot Engine Management

    private func startSlot(_ slot: TwitchStreamSlot, channel: String, totalCount: Int) {
        stopSlot(slot)
        let engine = TwitchNativeEngine()
        engines[slot] = engine

        var initial = TVStreamSlotState()
        initial.channel = channel
        initial.isLoading = true
        slotStates[slot] = initial

        let view = videoView(for: slot)
        let rendererBox = TwitchVideoRendererBox(view.displayLayer.sampleBufferRenderer)
        let token = activeAuthToken
        let budget = qualityBudget(for: slot, totalCount: totalCount)

        Task { [weak self] in
            let host = self
            await engine.setEventHandler { [weak host] event in
                Task { @MainActor [weak host] in
                    host?.handle(event: event, for: slot, channel: channel)
                }
            }
            await engine.attach(videoRenderer: rendererBox)
            await engine.start(
                channel: channel,
                authToken: token,
                slotTag: "tv-\(slot.label.lowercased())",
                budgetHint: budget
            )
        }
    }

    private func stopSlot(_ slot: TwitchStreamSlot) {
        if let eng = engines.removeValue(forKey: slot) {
            Task { await eng.stop() }
        }
        slotStates[slot] = nil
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
            st.isLoading = false
            st.isPlaying = true
            st.isBuffering = false
            st.isOffline = false
            st.hasError = false
        case .paused:
            st.isPlaying = false
        case .userPausedChanged:
            break
        case .offline:
            st.isLoading = false
            st.isPlaying = false
            st.isBuffering = false
            st.isOffline = true
        case .stats(let stats):
            st.delay = stats.delay
            st.isBuffering = stats.isBuffering
        case .failed(let reason):
            st.isLoading = false
            st.isPlaying = false
            st.isBuffering = false
            st.hasError = true
            st.errorMessage = reason
        }
        if st != slotStates[slot] {
            slotStates[slot] = st
        }
    }

    // MARK: - TwitchMultiAudioTarget

    func applyMultiAudioRamp(
        gains: [TwitchStreamSlot: Float],
        duration: TimeInterval,
        curve: TwitchVolumeRampCurve,
        updateMuteOnEndpoints: Bool
    ) {
        for slot in activeSlots {
            guard let engine = engines[slot] else { continue }
            let targetGain: Float = isMuted ? 0 : (gains[slot] ?? 0)
            let muted = isMuted || targetGain < 0.001
            Task {
                if duration > 0.001 {
                    await engine.rampVolume(
                        to: targetGain,
                        duration: .seconds(duration),
                        curve: curve,
                        updateMuteOnEndpoints: updateMuteOnEndpoints
                    )
                } else {
                    await engine.setVolume(targetGain)
                    if updateMuteOnEndpoints {
                        await engine.setMuted(muted)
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
        if event == .didEnterBackground {
            for slot in activeSlots {
                if let eng = engines[slot] {
                    Task { await eng.setPaused(true) }
                }
            }
        } else if event == .becameActive && !isPaused {
            for slot in activeSlots {
                if let eng = engines[slot] {
                    Task { await eng.setPaused(false) }
                }
            }
        }
    }
}
