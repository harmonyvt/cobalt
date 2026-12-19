@preconcurrency import AVFoundation
@preconcurrency import AVKit
import CobaltKit
import CoreMedia
import Observation
import SwiftUI
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

// Dedicated `AVPlayer` host for Twitch VOD playback (separate from live `TwitchPlayerHost`).
//
// Process-lifetime singleton registered with `AppLifecycle` (`.media`) and `Purgeable`:
//   - Mutual audio isolation with live `TwitchPlayerHost` via `AudioSessionCoordinator.shared`.
//   - Supports quality switching (including `audio_only`), `0.5×–2.0×` playback rate with pitch correction,
//     `±10s` skip, preview range looping `[in, out]`, AirPlay, native Picture-in-Picture,
//     automatic token refresh on playback failure, and VOD `TwitchNowPlayingController` remote commands.

@MainActor @Observable
final class TwitchVODPlayerHost: NSObject, LifecycleAware, Purgeable {
    static let shared = TwitchVODPlayerHost()

    static let supportedRates: [Double] = [0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0]
    private static let audioClaimID = "cobalt.twitch.vod.player"

    private(set) var vodID: String?
    private(set) var resolved: TwitchResolvedVOD?
    private(set) var selectedVariantID: String?
    private(set) var isPlaying = false
    private(set) var isBuffering = false
    private(set) var isMuted = false
    private(set) var playbackRate: Double = 1.0
    private(set) var currentTime: Double = 0
    private(set) var duration: Double = 0
    private(set) var isPiPActive = false
    private(set) var isPiPPossible = false
    private(set) var playbackError: String?
    private(set) var previewLoopRange: ClosedRange<Double>?
    private(set) var recording: TwitchVODRecording?

    var isAudioOnly: Bool {
        selectedVariant?.isAudioOnly == true
    }

    var selectedVariant: TwitchVariant? {
        guard let resolved else { return nil }
        if let id = selectedVariantID, let hit = resolved.variants.first(where: { $0.id == id }) {
            return hit
        }
        return resolved.defaultVariant
    }

    var isInMutedSegment: Bool {
        resolved?.info.isMuted(at: currentTime) == true
    }

    @ObservationIgnored let player = AVPlayer()
    #if os(macOS)
    // AVKit's PiP controller is tied to a specific layer. Reparent it when the user
    // switches Watch, Dock and Browse so the system window stays on the same source.
    @ObservationIgnored let macLayer = AVPlayerLayer()
    @ObservationIgnored weak var restorationPane: Pane?
    #endif
    @ObservationIgnored private weak var attachedLayer: AVPlayerLayer?
    @ObservationIgnored private var pipController: AVPictureInPictureController?
    @ObservationIgnored private var timeObserver: Any?
    @ObservationIgnored private var itemStatusObservation: NSKeyValueObservation?
    @ObservationIgnored private var timeControlObservation: NSKeyValueObservation?
    @ObservationIgnored private var pipPossibleObservation: NSKeyValueObservation?
    @ObservationIgnored private var endObserver: NSObjectProtocol?
    @ObservationIgnored private var failedObserver: NSObjectProtocol?
    @ObservationIgnored private weak var boundStore: TwitchVODStore?
    @ObservationIgnored private var didRefreshTokenForCurrentItem = false
    @ObservationIgnored private var isRefreshingToken = false
    @ObservationIgnored private var wasPlayingBeforeBackground = false
    @ObservationIgnored private var audioSuppressionTokens = Set<UUID>()
    @ObservationIgnored private var watchSettings: (muted: Bool, rate: Double)?
    @ObservationIgnored private var lastNowPlayingPushAt: ContinuousClock.Instant?

    private override init() {
        super.init()
        player.allowsExternalPlayback = true
        player.preventsDisplaySleepDuringVideoPlayback = true
        player.actionAtItemEnd = .pause
        AppLifecycle.shared.register(self, order: .media)
        AppLifecycle.shared.register(purgeable: self)
        installPlayerObservers()
    }

    // MARK: - Load & Transport

    func load(resolved: TwitchResolvedVOD, startAt seconds: Double, store: TwitchVODStore) {
        // Mutual audio isolation: tear down live stream audio before starting VOD playback.
        TwitchPlayerHost.shared.stop()
        boundStore = store

        let sameVOD = (self.vodID == resolved.info.id && player.currentItem != nil)
        self.vodID = resolved.info.id
        self.resolved = resolved
        self.duration = sameVOD ? max(resolved.info.durationSeconds, duration) : resolved.info.durationSeconds
        self.playbackError = nil
        endPreview()
        self.didRefreshTokenForCurrentItem = false

        if sameVOD {
            if abs(currentTime - seconds) > 2 {
                seek(to: seconds, immediate: true)
            }
            return
        }

        recording = nil
        let targetVariant = resolved.defaultVariant
        selectedVariantID = targetVariant?.id
        currentTime = max(0, min(max(1, resolved.info.durationSeconds), seconds))
        loadItem(
            url: targetVariant?.url ?? resolved.masterURL,
            seekTo: currentTime,
            autoplay: true
        )
        if let variantURL = targetVariant?.url {
            store.refreshMutedSegmentsFromPlaylist(variantURL: variantURL)
        }
        wireNowPlayingCommands()
        pushNowPlaying(force: true)
    }

    func selectVariant(_ variant: TwitchVariant) {
        guard resolved != nil else { return }
        guard recording == nil || !variant.isAudioOnly else { return }
        guard selectedVariantID != variant.id else { return }
        #if os(macOS)
        if variant.isAudioOnly && isPiPActive { pipController?.stopPictureInPicture() }
        #endif
        let resumeAt = currentTime
        let shouldPlay = isPlaying
        selectedVariantID = variant.id
        didRefreshTokenForCurrentItem = false
        loadItem(url: variant.url, seekTo: resumeAt, autoplay: shouldPlay)
        boundStore?.refreshMutedSegmentsFromPlaylist(variantURL: variant.url)
    }

    func play() {
        guard player.currentItem != nil else { return }
        TwitchPlayerHost.shared.stop()
        AudioSessionCoordinator.shared.claim(Self.audioClaimID, kind: .playback(allowsPiP: true))
        if let loop = previewLoopRange, currentTime < loop.lowerBound || currentTime >= loop.upperBound {
            seek(to: loop.lowerBound)
        } else if previewLoopRange == nil && duration > 0 && currentTime >= duration - 0.5 {
            seek(to: 0, immediate: true)
        }
        player.playImmediately(atRate: Float(playbackRate))
        isPlaying = true
        wireNowPlayingCommands()
        pushNowPlaying(force: true)
    }

    func pause() {
        player.pause()
        isPlaying = false
        if let info = resolved?.info {
            boundStore?.recordProgress(for: info, positionSeconds: currentTime, force: true)
        }
        pushNowPlaying(force: true)
    }

    func togglePlayPause() {
        if isPlaying { pause() } else { play() }
    }

    func seek(to seconds: Double, immediate: Bool = true) {
        // A jump (including a Now Playing command) would include unwatched footage.
        guard recording == nil else { return }
        let cap = duration > 0 ? duration : (resolved?.info.durationSeconds ?? max(seconds, 1))
        let lower = previewLoopRange?.lowerBound ?? 0
        let upper = previewLoopRange?.upperBound ?? cap
        let target = max(lower, min(upper, seconds))
        currentTime = target
        let cm = CMTime(seconds: target, preferredTimescale: 600)
        player.seek(to: cm, toleranceBefore: .zero, toleranceAfter: .zero)
        boundStore?.seekChat(to: target, immediate: immediate)
        if let info = resolved?.info {
            boundStore?.recordProgress(for: info, positionSeconds: target, force: false)
        }
        pushNowPlaying(force: true)
    }

    func skip(by delta: Double) {
        seek(to: currentTime + delta, immediate: true)
    }

    func setRate(_ rate: Double) {
        let clamped = max(0.5, min(2.0, rate))
        playbackRate = clamped
        if isPlaying {
            player.rate = Float(clamped)
        }
        pushNowPlaying(force: true)
    }

    func setMuted(_ muted: Bool) {
        isMuted = muted
        applyEffectiveMute()
    }

    func toggleMute() {
        setMuted(!isMuted)
    }

    func setPreviewLoop(_ range: ClosedRange<Double>?, muted: Bool = false) {
        guard recording == nil else { return }
        endPreview()
        guard let range else { return }
        // A deliberate "play selection" auditions the clip with its source sound.
        // Restore watch mute when leaving the preview and respect other audio owners.
        watchSettings = (isMuted, playbackRate)
        setMuted(muted)
        playbackRate = 1
        previewLoopRange = range
        player.currentItem?.forwardPlaybackEndTime = CMTime(seconds: range.upperBound, preferredTimescale: 600)
        seek(to: range.lowerBound, immediate: true)
        play()
    }

    private func endPreview() {
        guard previewLoopRange != nil else { return }
        player.pause()
        isPlaying = false
        player.currentItem?.forwardPlaybackEndTime = .invalid
        previewLoopRange = nil
        if let watchSettings {
            setMuted(watchSettings.muted)
            playbackRate = watchSettings.rate
        }
        watchSettings = nil
        pushNowPlaying(force: true)
    }

    var canRecord: Bool {
        recordingInterval(at: currentTime) != nil
    }

    private func recordingInterval(at position: Double) -> TwitchVODRecording? {
        guard let resolved, recording == nil, !isAudioOnly, playbackError == nil, !isBuffering,
              player.currentItem?.status == .readyToPlay else { return nil }
        return TwitchVODRecording(playhead: position, duration: min(duration, resolved.info.durationSeconds))
    }

    func startRecording() {
        // The published time can trail the player by a periodic-observer tick.
        let position = player.currentTime().seconds
        let start = position.isFinite ? max(currentTime, position) : currentTime
        guard let interval = recordingInterval(at: start) else { return }
        endPreview()
        recording = interval
        player.currentItem?.forwardPlaybackEndTime = CMTime(seconds: interval.limit, preferredTimescale: 600)
        if !isPlaying { play() }
    }

    func cancelRecording() {
        guard recording != nil else { return }
        player.currentItem?.forwardPlaybackEndTime = .invalid
        recording = nil
    }

    func finishRecording() -> ClosedRange<Double>? {
        let now = player.currentTime().seconds
        let end = now.isFinite ? max(currentTime, now) : currentTime
        guard let clip = recording?.clip(endingAt: end) else { return nil }
        cancelRecording()
        return clip
    }

    @discardableResult
    func beginAudioSuppression(token: UUID = UUID()) -> UUID {
        audioSuppressionTokens.insert(token)
        applyEffectiveMute()
        return token
    }

    func endAudioSuppression(token: UUID) {
        audioSuppressionTokens.remove(token)
        applyEffectiveMute()
    }

    func togglePiP() {
        guard let pipController else { return }
        if pipController.isPictureInPictureActive {
            pipController.stopPictureInPicture()
        } else if pipController.isPictureInPicturePossible {
            AudioSessionCoordinator.shared.claim(Self.audioClaimID, kind: .playback(allowsPiP: true))
            pipController.startPictureInPicture()
        }
    }

    func stop() {
        endPreview()
        if let info = resolved?.info {
            boundStore?.recordProgress(for: info, positionSeconds: currentTime, force: true)
        }
        if pipController?.isPictureInPictureActive == true {
            pipController?.stopPictureInPicture()
        }
        clearItemObservers()
        player.pause()
        player.replaceCurrentItem(with: nil)
        isPlaying = false
        isBuffering = false
        isPiPActive = false
        recording = nil
        vodID = nil
        resolved = nil
        selectedVariantID = nil
        playbackError = nil
        currentTime = 0
        duration = 0
        AudioSessionCoordinator.shared.release(Self.audioClaimID)
        TwitchNowPlayingController.shared.clear()
    }

    // MARK: - Layer & PiP Attachment

    func attach(layer: AVPlayerLayer) {
        if attachedLayer === layer { return }
        attachedLayer = layer
        layer.player = player
        layer.videoGravity = .resizeAspect
        setupPiP(on: layer)
    }

    private func setupPiP(on layer: AVPlayerLayer) {
        pipPossibleObservation = nil
        pipController = nil
        guard AVPictureInPictureController.isPictureInPictureSupported() else {
            isPiPPossible = false
            return
        }
        let controller = AVPictureInPictureController(playerLayer: layer)
        controller?.delegate = self
        #if os(iOS)
        controller?.canStartPictureInPictureAutomaticallyFromInline = true
        #endif
        pipController = controller
        isPiPPossible = controller?.isPictureInPicturePossible == true
        pipPossibleObservation = controller?.observe(\.isPictureInPicturePossible, options: [.initial, .new]) { [weak self] ctrl, _ in
            let possible = ctrl.isPictureInPicturePossible
            Task { @MainActor [weak self] in
                self?.isPiPPossible = possible
            }
        }
    }

    // MARK: - Internal Item Loading & Token Refresh

    private func loadItem(url: URL, seekTo startSeconds: Double, autoplay: Bool) {
        clearItemObservers()
        playbackError = nil
        isBuffering = true

        let item = AVPlayerItem(url: url)
        if let upper = previewLoopRange?.upperBound ?? recording?.limit {
            item.forwardPlaybackEndTime = CMTime(seconds: upper, preferredTimescale: 600)
        }
        item.audioTimePitchAlgorithm = .timeDomain
        item.preferredForwardBufferDuration = 12
        player.replaceCurrentItem(with: item)
        applyEffectiveMute()

        itemStatusObservation = item.observe(\.status, options: [.initial, .new]) { [weak self] observed, _ in
            let status = observed.status
            let errText = observed.error?.localizedDescription
            let dur = observed.duration.seconds
            Task { @MainActor [weak self] in
                guard let self, self.player.currentItem === observed else { return }
                switch status {
                case .readyToPlay:
                    if dur.isFinite, dur > 0 {
                        self.duration = dur
                    }
                    self.isBuffering = false
                    self.pushNowPlaying(force: true)
                case .failed:
                    self.isBuffering = false
                    self.handleItemFailure(message: errText)
                case .unknown:
                    break
                @unknown default:
                    break
                }
            }
        }

        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self, weak item] _ in
            Task { @MainActor [weak self, weak item] in
                guard let item else { return }
                guard let self, self.player.currentItem === item else { return }
                if let loop = self.previewLoopRange {
                    self.seek(to: loop.lowerBound, immediate: true)
                    self.play()
                } else if let recording = self.recording {
                    // The page finishes the clip as soon as it observes the limit,
                    // including when the last periodic tick falls just short of it.
                    self.currentTime = recording.limit
                    self.isPlaying = false
                } else if self.duration - item.currentTime().seconds < 0.5 {
                    self.currentTime = self.duration
                    self.isPlaying = false
                    if let info = self.resolved?.info {
                        self.boundStore?.recordProgress(for: info, positionSeconds: self.duration, force: true)
                    }
                    self.pushNowPlaying(force: true)
                }
            }
        }

        failedObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemFailedToPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] note in
            let err = (note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error)?.localizedDescription
            Task { @MainActor [weak self] in
                self?.handleItemFailure(message: err)
            }
        }

        if startSeconds > 0.5 {
            let cm = CMTime(seconds: startSeconds, preferredTimescale: 600)
            player.seek(to: cm, toleranceBefore: .zero, toleranceAfter: .zero)
        }

        if autoplay {
            AudioSessionCoordinator.shared.claim(Self.audioClaimID, kind: .playback(allowsPiP: true))
            player.playImmediately(atRate: Float(playbackRate))
            isPlaying = true
        }
    }

    private func handleItemFailure(message: String?) {
        guard !isRefreshingToken else { return }
        if !didRefreshTokenForCurrentItem, let vodID {
            didRefreshTokenForCurrentItem = true
            isRefreshingToken = true
            let resumeAt = currentTime
            let preferredVariantID = selectedVariantID
            let shouldPlay = isPlaying
            Task { @MainActor [weak self] in
                defer { self?.isRefreshingToken = false }
                let auth = await TwitchPlayerHost.shared.currentTwitchAuthToken()
                do {
                    let fresh = try await TwitchVODResolver().resolveVOD(id: vodID, authToken: auth)
                    guard let self, self.vodID == vodID else { return }
                    self.resolved = fresh
                    let chosen = preferredVariantID.flatMap { id in fresh.variants.first(where: { $0.id == id }) }
                        ?? fresh.defaultVariant
                    self.selectedVariantID = chosen?.id
                    self.loadItem(url: chosen?.url ?? fresh.masterURL, seekTo: resumeAt, autoplay: shouldPlay)
                } catch {
                    guard let self, self.vodID == vodID else { return }
                    self.playbackError = error.localizedDescription
                    self.isPlaying = false
                }
            }
        } else {
            playbackError = message ?? "vod playback interrupted"
            isPlaying = false
        }
    }

    private func installPlayerObservers() {
        let interval = CMTime(seconds: 0.1, preferredTimescale: 600)
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            let sec = time.seconds
            Task { @MainActor [weak self] in
                guard let self, self.vodID != nil, sec.isFinite, sec >= 0 else { return }
                self.currentTime = sec
                self.boundStore?.updatePlayhead(sec, playbackRate: self.playbackRate)
                if let info = self.resolved?.info {
                    self.boundStore?.recordProgress(for: info, positionSeconds: sec, force: false)
                }
                self.pushNowPlaying(force: false)
            }
        }

        timeControlObservation = player.observe(\.timeControlStatus, options: [.new]) { [weak self] p, _ in
            let status = p.timeControlStatus
            Task { @MainActor [weak self] in
                guard let self else { return }
                switch status {
                case .playing:
                    self.isPlaying = true
                    self.isBuffering = false
                case .waitingToPlayAtSpecifiedRate:
                    self.isBuffering = true
                case .paused:
                    self.isPlaying = false
                    self.isBuffering = false
                @unknown default:
                    break
                }
            }
        }
    }

    private func clearItemObservers() {
        itemStatusObservation = nil
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        endObserver = nil
        if let failedObserver { NotificationCenter.default.removeObserver(failedObserver) }
        failedObserver = nil
    }

    private func applyEffectiveMute() {
        player.isMuted = isMuted || !audioSuppressionTokens.isEmpty
    }

    // MARK: - Now Playing & Lifecycle

    private func wireNowPlayingCommands() {
        let np = TwitchNowPlayingController.shared
        np.onPlay = { [weak self] in self?.play() }
        np.onPause = { [weak self] in self?.pause() }
        np.onTogglePlayPause = { [weak self] in self?.togglePlayPause() }
        np.onSeekTo = { [weak self] pos in self?.seek(to: pos, immediate: true) }
        np.onSkipForward = { [weak self] in self?.skip(by: 10) }
        np.onSkipBackward = { [weak self] in self?.skip(by: -10) }
        np.onNextTrack = nil
        np.onPreviousTrack = nil
    }

    private func pushNowPlaying(force: Bool) {
        guard let info = resolved?.info else { return }
        let now = ContinuousClock.now
        if !force, let last = lastNowPlayingPushAt, last.duration(to: now) < .seconds(5) {
            return
        }
        lastNowPlayingPushAt = now
        TwitchNowPlayingController.shared.update(.init(
            channel: info.channelLogin,
            displayName: info.channelDisplayName,
            title: info.title,
            game: info.gameName,
            artworkURL: info.thumbnailURL ?? info.channelAvatarURL,
            isPlaying: isPlaying,
            isLive: false,
            duration: duration > 0 ? duration : info.durationSeconds,
            elapsedTime: currentTime,
            playbackRate: playbackRate
        ))
    }

    func lifecycle(_ event: LifecycleEvent, snapshot: LifecycleSnapshot) {
        boundStore?.setPowerPolicy(snapshot.power)
        switch event {
        case .didEnterBackground:
            if let info = resolved?.info {
                boundStore?.recordProgress(for: info, positionSeconds: currentTime, force: true)
            }
            // Keep audio playing in background / PiP if active; record state otherwise.
            wasPlayingBeforeBackground = isPlaying
        case .willEnterForeground:
            if wasPlayingBeforeBackground && !isPlaying && isPiPActive {
                play()
            }
        case .willTerminate:
            if let info = resolved?.info {
                boundStore?.recordProgress(for: info, positionSeconds: currentTime, force: true)
            }
        default:
            break
        }
    }

    func purge(_ level: PurgeLevel) {
        // Keep active VOD player alive during background audio; storyboard cache purges itself separately.
    }
}

extension TwitchVODPlayerHost: AVPictureInPictureControllerDelegate {
    #if os(macOS)
    nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void
    ) {
        nonisolated(unsafe) let finish = completionHandler
        Task { @MainActor [weak self] in
            guard let self, let id = self.vodID, let pane = self.restorationPane,
                  pane.holds(.twitchVOD(id)) else {
                finish(false)
                return
            }
            MacWindows.reveal()
            pane.open(.twitchVOD(id))
            pane.showPlayback(docked: false)
            finish(true)
        }
    }
    #endif

    nonisolated func pictureInPictureControllerDidStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        Task { @MainActor [weak self] in
            self?.isPiPActive = true
        }
    }

    nonisolated func pictureInPictureControllerDidStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        Task { @MainActor [weak self] in
            self?.isPiPActive = false
        }
    }
}

// MARK: - Platform AVPlayerLayer Surface

#if os(iOS)
struct TwitchVODVideoView: UIViewRepresentable {
    let host: TwitchVODPlayerHost

    final class PlayerContainerView: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    }

    func makeUIView(context: Context) -> PlayerContainerView {
        let v = PlayerContainerView()
        v.backgroundColor = .black
        host.attach(layer: v.playerLayer)
        return v
    }

    func updateUIView(_ uiView: PlayerContainerView, context: Context) {
        host.attach(layer: uiView.playerLayer)
    }
}
#else
struct TwitchVODVideoView: NSViewRepresentable {
    let host: TwitchVODPlayerHost

    final class PlayerContainerView: NSView {
        let playerLayer: AVPlayerLayer
        init(playerLayer: AVPlayerLayer) {
            self.playerLayer = playerLayer
            super.init(frame: .zero)
            wantsLayer = true
            layer?.backgroundColor = NSColor.black.cgColor
        }
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard window != nil, playerLayer.superlayer !== layer else { return }
            playerLayer.removeFromSuperlayer()
            layer?.addSublayer(playerLayer)
            needsLayout = true
        }
        override func layout() {
            super.layout()
            guard playerLayer.superlayer === layer else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            playerLayer.frame = bounds
            CATransaction.commit()
        }
    }

    func makeNSView(context: Context) -> PlayerContainerView {
        let v = PlayerContainerView(playerLayer: host.macLayer)
        host.attach(layer: v.playerLayer)
        return v
    }

    func updateNSView(_ nsView: PlayerContainerView, context: Context) {
        host.attach(layer: nsView.playerLayer)
    }
}
#endif
