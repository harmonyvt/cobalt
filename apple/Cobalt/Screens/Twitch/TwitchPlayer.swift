@preconcurrency import AVFoundation
import CobaltKit
import QuartzCore
import SwiftUI
import WebKit

// The stream (APP-API-CONTRACT 70, 70.4): two playback engines share one app-wide host (`TwitchPlayerHost.shared`), and the
// owner can switch between them at any time:
//
// 1. Low latency (default): pure-Swift `#EXT-X-TWITCH-PREFETCH` -> MPEG-TS demuxer -> `AVSampleBufferDisplayLayer` +
//    `AVSampleBufferAudioRenderer` (`TwitchNativeEngine`). Zero third-party deps, sub-2 s latency, and automatic fallback to
//    the Twitch embed if a channel needs an unsupported codec or Twitch enforces an integrity check.
// 2. Twitch embed: Twitch's interactive `Twitch.Player` (`embed/v1.js`) in a `WKWebView`, loaded first-party as
//    `www.twitch.tv` so WebKit shares sign-in cookies (falling back to the web app's domain if first-party doesn't come up
//    within `firstPartyWait`).
//
// One player for the whole app (`TwitchPlayerHost.shared`): a `TwitchPlayer` view adopts the active view (native display layer
// or web view), so moving the stream between layouts or to the TV window reparents it without a reload.
//
// The app leaving the screen (iOS background, Mac hidden) stops the stream unless capystore's TV window is showing it; it
// starts again on return if a view still wants it. Five minutes stopped with no view wanting it, or a memory warning, lets
// unused views go (rebuilt on the next claim). The Twitch sign-in stays in the default website data store, so it survives
// both restarts and mode switches (and native playback reads its `auth-token` cookie when present).

enum TwitchPlayerMode: String, CaseIterable, Sendable {
    case lowLatency
    case embed
}

enum TwitchEmbed {
    /// Where the page is loaded as: first party to Twitch, so the embed sees the sign-in's cookies.
    static let firstParty = URL(string: "https://www.twitch.tv/")!
    /// The fallback: the web app's domain. Plays, but the embed can never be signed in there (third-party cookies).
    static let fallback = URL(string: "https://cobalt.capybaraharmony.com/")!
    static let handler = "twitch"
    /// How long the embed may take to say it is ready on the first-party page before the app falls back.
    static let firstPartyWait: Duration = .seconds(15)

    static func safe(_ channel: String) -> String {
        let trimmed = channel.trimmingCharacters(in: .whitespacesAndNewlines)
        if let parsed = StreamAddress.parse(trimmed) {
            return parsed.canonicalKey
        }
        return trimmed.lowercased().filter { $0.isLetter || $0.isNumber || $0 == "_" }
    }

    /// The player page for `channel`, to load with `baseURL: base` (`parent` must be the page's own domain).
    static func html(channel: String, base: URL, muted: Bool = false) -> String {
        let c = safe(channel)
        let parent = base.host() ?? "localhost"
        let mutedLiteral = muted ? "true" : "false"
        return """
        <!doctype html><html><head><meta name="viewport" content="width=device-width,initial-scale=1,maximum-scale=1">
        <style>html,body{margin:0;padding:0;height:100%;background:#000;overflow:hidden}
        #p,#p iframe{border:0;position:absolute;inset:0;width:100%;height:100%}</style></head><body>
        <div id="p"></div>
        <script src="https://player.twitch.tv/js/embed/v1.js"></script>
        <script>
        (function () {
          var ch = "\(c)", player = null, muted = \(mutedLiteral);
          function post(m) { try { window.webkit.messageHandlers.\(handler).postMessage(m); } catch (e) {} }
          function build() {
            document.getElementById("p").innerHTML = "";
            player = new Twitch.Player("p", { channel: ch, parent: ["\(parent)"], width: "100%", height: "100%",
                                              autoplay: true, muted: muted });
            var E = Twitch.Player;
            player.addEventListener(E.READY, function () {
              try { player.setMuted(muted); } catch (e) {}
              post({ e: "ready" });
            });
            player.addEventListener(E.PLAYING, function () {
              try { player.setMuted(muted); } catch (e) {}
              post({ e: "playing" });
            });
            player.addEventListener(E.PAUSE, function () { post({ e: "paused" }); });
            player.addEventListener(E.OFFLINE, function () { post({ e: "offline" }); });
            player.addEventListener(E.ONLINE, function () { post({ e: "online" }); });
          }
          setInterval(function () {
            if (!player) return;
            try {
              var s = player.getPlaybackStats() || {};
              post({ e: "stats", delay: Number(s.hlsLatencyBroadcaster) || 0, buffer: Number(s.bufferSize) || 0,
                     paused: !!player.isPaused() });
            } catch (e) {}
          }, 1000);
          // Live has no seek: a pause and play lands on the live edge; a rebuild is the stronger step.
          window.cobaltJumpToLive = function () {
            if (!player) return;
            player.pause();
            setTimeout(function () { player.play(); }, 150);
          };
          window.cobaltPause = function () { if (player) player.pause(); };
          window.cobaltPlay = function () { if (player) player.play(); };
          window.cobaltSetMuted = function (m) {
            muted = !!m;
            if (player) { try { player.setMuted(muted); } catch (e) {} }
          };
          window.cobaltRebuild = build;
          window.cobaltSetChannel = function (c) { ch = c; if (player) { player.setChannel(c); } else { build(); } };
          if (window.Twitch && Twitch.Player) { build(); } else { post({ e: "noembed" }); }
        })();
        </script>
        </body></html>
        """
    }

    /// The persistent `.default()` data store keeps the Twitch sign-in's cookies when the web view is let go and rebuilt.
    @MainActor static func configuration(handler proxy: WKScriptMessageHandler) -> WKWebViewConfiguration {
        let config = WKWebViewConfiguration()
        config.mediaTypesRequiringUserActionForPlayback = []
        #if os(iOS)
        config.allowsInlineMediaPlayback = true
        config.allowsPictureInPictureMediaPlayback = true
        #endif
        config.websiteDataStore = .default()
        config.userContentController.add(proxy, name: handler)
        return config
    }
}

/// Platform view backed by an `AVSampleBufferDisplayLayer` for low-latency native playback.
#if os(iOS)
final class TwitchNativeVideoView: UIView {
    override class var layerClass: AnyClass { AVSampleBufferDisplayLayer.self }

    var displayLayer: AVSampleBufferDisplayLayer {
        // Guaranteed by `layerClass`.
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

/// Platform view backed by an `AVPlayerLayer` for Video-Only AirPlay handoff while in low-latency mode.
final class TwitchAirPlayVideoView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }

    var playerLayer: AVPlayerLayer {
        // Guaranteed by `layerClass`.
        layer as! AVPlayerLayer
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        playerLayer.videoGravity = .resizeAspect
        playerLayer.backgroundColor = UIColor.black.cgColor
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
}
#else
final class TwitchNativeVideoView: NSView {
    let displayLayer = AVSampleBufferDisplayLayer()

    override init(frame: CGRect) {
        super.init(frame: frame)
        let root = CALayer()
        root.backgroundColor = NSColor.black.cgColor
        displayLayer.videoGravity = .resizeAspect
        displayLayer.backgroundColor = NSColor.black.cgColor
        root.addSublayer(displayLayer)
        layer = root
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        displayLayer.frame = bounds
        CATransaction.commit()
    }
}
#endif

/// Observable playback and quality state for one stream slot (A–D).
struct TwitchSlotState: Equatable, Sendable {
    var channel: String? = nil
    var delay: Double? = nil
    var isPlaying: Bool = false
    var isLoading: Bool = false
    var isBuffering: Bool = false
    var isOffline: Bool = false
    var hasPlaybackError: Bool = false
    var variants: [TwitchVariant] = []
    var selectedVariantID: String? = nil

    var selectedVariant: TwitchVariant? {
        variants.first { $0.id == selectedVariantID }
    }
}

/// The app's one Twitch player. Views adopt its active surface with `TwitchPlayer(channel:)`; the latest view to appear holds
/// it, and when that view goes the one before it takes it back (the TV window can borrow the stream from the phone this way).
/// With no view left the stream stops.
@MainActor @Observable
final class TwitchPlayerHost: LifecycleAware, Purgeable, TwitchDualAudioTarget, TwitchMultiAudioTarget {
    static let shared = TwitchPlayerHost()

    /// How long a stopped stream with no view wanting it keeps its views (and WebKit's page process) around.
    static let releaseAfter: Duration = .seconds(300)

    /// How far behind its best the stream may drift before it counts as behind (seconds).
    static let behindBy: Double = 2.5
    /// Seconds in a row the stream must be behind before an automatic jump to live.
    static let autoAfterSeconds: TimeInterval = 8
    /// Least time between two automatic jumps (seconds).
    static let autoCooldown: TimeInterval = 45

    private static let modeKey = "twitch.player.mode"
    private static let qualityKey = "twitch.player.quality"
    private static let poolReservationID = "twitch.streams"

    /// The owner's chosen mode, persisted across runs.
    private(set) var preferredMode: TwitchPlayerMode
    /// The engine actually running for the current channel (differs from `preferredMode` only during auto-fallback).
    private(set) var activeMode: TwitchPlayerMode
    /// True when low-latency playback failed on this channel and the host automatically switched to the Twitch embed.
    private(set) var fellBackToEmbed = false

    /// Ordered list of all active channel logins (1...4), empty while stopped.
    private(set) var activeChannels: [String] = []
    /// The primary channel playing now (Slot A), nil while stopped.
    private(set) var channel: String?
    /// The secondary channel playing in 2+ stream mode (Slot B), nil in single-stream mode.
    private(set) var secondaryChannel: String?
    /// Number of currently active streams (`0...4`).
    var streamCount: Int { activeChannels.count }
    /// True when two or more concurrent Twitch streams are active.
    var isDualStream: Bool { channel != nil && secondaryChannel != nil }
    /// True when three or four concurrent Twitch streams are active.
    var isMultiStream: Bool { activeChannels.count >= 3 }
    /// Dual-stream visual layout mode (Focus + Inset default, plus 50/50, 70/30, Stacked, Cinema + Strip) for N = 2.
    var dualStageMode: TwitchDualStageMode = .focusInset {
        didSet {
            guard dualStageMode != oldValue else { return }
            let mapped = dualStageMode.multiStageMode
            if multiStageMode != mapped {
                multiStageMode = mapped
            }
            syncDualPiPLayout()
            applyQualityBudget()
            Breadcrumbs.add("twitch.stage.layout", [
                "streams": .int(activeChannels.count),
                "mode": .string(dualStageMode.rawValue),
            ])
            scheduleSurfaceHealthCheck(reason: "dual_layout")
        }
    }
    /// Multi-stream visual layout mode (Spotlight, Grid, 70/30, Stacked, Cinema + Strip) for N = 3...4.
    var multiStageMode: TwitchMultiStageMode = .spotlight {
        didSet {
            guard multiStageMode != oldValue else { return }
            let mapped = multiStageMode.dualStageMode
            if dualStageMode != mapped {
                dualStageMode = mapped
            }
            Breadcrumbs.add("twitch.stage.layout", [
                "streams": .int(activeChannels.count),
                "mode": .string(multiStageMode.rawValue),
            ])
            scheduleSurfaceHealthCheck(reason: "multi_layout")
        }
    }
    /// Equal-power audio crossfader + follow-focus pin state machine for N = 2.
    let dualMixer = TwitchDualAudioMixer()
    /// Equal-power N-channel audio mixer for N = 2...4.
    let multiMixer = TwitchMultiAudioMixer()
    /// Guards against recursive sync callbacks between `dualMixer` and `multiMixer` in 2-stream mode.
    @ObservationIgnored private var isSyncingAudioMixers = false
    /// Observable state for extra slots (`.c` and `.d`).
    private(set) var extraSlotStates: [TwitchStreamSlot: TwitchSlotState] = [:]
    /// Currently visually focused / spotlighted channel login.
    var focusedChannel: String? {
        if activeChannels.count >= 3 {
            return channel(for: multiMixer.spotlightSlot) ?? channel
        }
        guard isDualStream else { return channel }
        return dualMixer.focusedSlot == .primary ? channel : secondaryChannel
    }

    /// Latency to the broadcaster in seconds, nil until the stream plays.
    private(set) var delay: Double?
    /// The lowest delay seen on this channel: what this stream can do.
    private(set) var bestDelay: Double?
    private(set) var isPlaying = false
    /// Explicit user-requested pause state (distinct from transient buffering; reported to PiP & Now Playing).
    private(set) var userPaused = false
    private(set) var isLoading = false
    private(set) var isBuffering = false
    private(set) var isOffline = false
    private(set) var hasPlaybackError = false
    /// User's explicit mute toggle (preserved across temporary clip-editor audio suppression).
    private(set) var isMuted = false
    /// True while a modal workflow (e.g. `TwitchClipEditorView`) temporarily suppresses live stream audio.
    private(set) var isAudioSuppressed = false
    /// Effective mute state applied to all active playback engines (`isMuted || isAudioSuppressed`).
    var isEffectivelyMuted: Bool { isMuted || isAudioSuppressed }
    @ObservationIgnored private var audioGate = TwitchAudioSuppressionGate()
    private(set) var isLowLatencyStream = false
    /// True from a jump to live until the delay settles.
    private(set) var isCatchingUp = false
    /// Available quality variants when running in low-latency native mode.
    private(set) var variants: [TwitchVariant] = []
    private(set) var selectedVariantID: String?

    // MARK: secondary stream (Slot B) observable state

    private(set) var secondaryDelay: Double?
    private(set) var secondaryIsPlaying = false
    private(set) var secondaryIsLoading = false
    private(set) var secondaryIsBuffering = false
    private(set) var secondaryIsOffline = false
    private(set) var secondaryHasPlaybackError = false
    private(set) var secondaryVariants: [TwitchVariant] = []
    private(set) var secondarySelectedVariantID: String?
    /// True while streams have been stepped down under `AppLifecycle.snapshot.shouldThrottle` or power conservation.
    private(set) var isThermalThrottled = false
    /// True while iOS Low Power Mode is active (`AppLifecycle.snapshot.isLowPowerMode`).
    private(set) var isLowPowerModeActive = false
    /// Active resolved power policy propagated from `AppLifecycle.shared.snapshot.power`.
    private(set) var powerPolicy: PowerPolicy
    private(set) var thermalThrottledSlot: TwitchDualSlot?
    /// True while the owner has manually overridden quality on at least one slot.
    private(set) var hasManualQualityOverrides = false

    /// True when low-latency native mode has handed video off to an AirPlay TV via `AVPlayer`.
    private(set) var isAirPlayingVideo = false
    /// True while probing an AirPlay route/picker with a muted `AVPlayer` before external playback activates.
    private(set) var isAirPlayProbing = false
    /// True while Picture-in-Picture (single, iOS dual PiP, or macOS floating panel) is active.
    private(set) var isPiPActive = false
    /// True while Picture-in-Picture is transitioning from `willStart` to `didStart`.
    private(set) var isPiPStarting = false
    /// True whenever PiP owns the live `AVSampleBufferDisplayLayer` views (during start transition OR while active).
    var isPiPOwningViews: Bool { isPiPActive || isPiPStarting || hasPiPClaim }
    /// True when the system reports single-stream PiP can start on the attached display layer.
    private(set) var isPiPPossible = false
    /// True when dual-stream PiP (iOS `AVPictureInPictureVideoCallViewController` or macOS floating panel) can start.
    private(set) var isDualPiPPossible = false
    /// The view holding the player surface now.
    private(set) var holder: UUID?
    /// Jump to live by itself when the stream drifts behind (on by default).
    var autoCatchUp = true
    /// Guard hook for Wave 2 dual-stream mode: disables the parallel muted `AVPlayer` AirPlay probe when false.
    var allowAirPlayProbe = true {
        didSet {
            #if os(iOS)
            if !allowAirPlayProbe && (isAirPlayProbing || isAirPlayingVideo) {
                stopAirPlay(reason: "probe_disabled", resumeNative: true)
            }
            #endif
        }
    }
    /// The popup the embed opened (Twitch's sign-in), shown in a sheet by the holding view.
    private(set) var popup: TwitchPopup?

    var selectedVariant: TwitchVariant? {
        variants.first { $0.id == selectedVariantID }
    }

    var isAudioOnly: Bool {
        activeMode == .lowLatency && !isAirPlayingVideo && selectedVariant?.isAudioOnly == true
    }

    var hasAudioOnlyVariant: Bool {
        activeMode == .lowLatency && !isAirPlayingVideo && variants.contains(where: \.isAudioOnly)
    }

    var canTogglePiP: Bool {
        #if os(macOS)
        if isPiPOwningViews { return true }
        guard channel != nil, !activeChannels.isEmpty, !isAirPlayingVideo else { return false }
        // The Mac panel adopts the live surface directly. It doesn't need AVKit to accept
        // a sample-buffer source, and also works with the embedded Twitch player.
        if activeMode == .embed { return activeChannels.count == 1 }
        if isDualStream { return true }
        return !isAudioOnly && !isOffline && !hasPlaybackError
        #else
        if activeChannels.count >= 3 {
            guard activeMode == .lowLatency else { return false }
            let st = slotState(for: multiMixer.spotlightSlot)
            return !st.isOffline && !st.hasPlaybackError && (isPiPPossible || isPiPActive)
        }
        if isDualStream {
            guard activeMode == .lowLatency, channel != nil, secondaryChannel != nil else { return false }
            return isDualPiPPossible || isPiPActive
        }
        return activeMode == .lowLatency && !isAirPlayingVideo && !isAudioOnly
            && channel != nil && !isOffline && !hasPlaybackError && (isPiPPossible || isPiPActive)
        #endif
    }

    /// Seconds behind live more than this stream's best, nil until known.
    var behind: Double? {
        guard let delay, let bestDelay else { return nil }
        return max(0, delay - bestDelay)
    }
    var isBehind: Bool { (behind ?? 0) >= Self.behindBy }

    private static let pipAudioClaimID = "twitch.pip"
    private static let airPlayAudioClaimID = "twitch.airplay"

    /// Runtime handles for extra stream slots (`.c` and `.d`) beyond the primary/secondary pair.
    private final class ExtraSlotRuntime {
        var channel: String?
        var madeView: TwitchNativeVideoView?
        var engine: TwitchNativeEngine?
        var sessionID: UInt64 = 0
        var lifecycleTask: Task<Void, Never>?
        var eventTask: Task<Void, Never>?
        var eventContinuation: AsyncStream<TwitchNativeEvent>.Continuation?
        var startInstant: ContinuousClock.Instant?
    }

    /// The web view while there is one; `webView` builds it on demand.
    @ObservationIgnored private var made: WKWebView?
    /// The primary native display-layer view while there is one; `nativeView` builds it on demand.
    @ObservationIgnored private var madeNative: TwitchNativeVideoView?
    @ObservationIgnored private var nativeEngine: TwitchNativeEngine?
    @ObservationIgnored private var nativeSessionID: UInt64 = 0
    /// Strictly serializes `stop` and `start` calls into `TwitchNativeEngine` so a stale stop can never cancel a newer start.
    @ObservationIgnored private var nativeLifecycleTask: Task<Void, Never>?
    /// Single MainActor consumer reading `TwitchNativeEvent`s in guaranteed FIFO order.
    @ObservationIgnored private var nativeEventTask: Task<Void, Never>?
    @ObservationIgnored private var nativeEventContinuation: AsyncStream<TwitchNativeEvent>.Continuation?
    @ObservationIgnored private var nativeStartInstant: ContinuousClock.Instant?
    @ObservationIgnored private var lastLoggedBuffering = false
    @ObservationIgnored private var hasLoggedVariants = false
    @ObservationIgnored private var resolvedMasterURL: URL?
    @ObservationIgnored private var preferredQualityID: String?

    /// The secondary native display-layer view (Slot B) for dual/multi-stream mode.
    @ObservationIgnored private var madeSecondaryNative: TwitchNativeVideoView?
    @ObservationIgnored private var secondaryNativeEngine: TwitchNativeEngine?
    @ObservationIgnored private var secondaryNativeSessionID: UInt64 = 0
    @ObservationIgnored private var secondaryNativeLifecycleTask: Task<Void, Never>?
    @ObservationIgnored private var secondaryNativeEventTask: Task<Void, Never>?
    @ObservationIgnored private var secondaryNativeEventContinuation: AsyncStream<TwitchNativeEvent>.Continuation?
    @ObservationIgnored private var secondaryStartInstant: ContinuousClock.Instant?
    /// Extra native display-layer slots (`.c` and `.d`) for 3- and 4-stream mode.
    @ObservationIgnored private var extraSlots: [TwitchStreamSlot: ExtraSlotRuntime] = [
        .c: ExtraSlotRuntime(),
        .d: ExtraSlotRuntime(),
    ]
    @ObservationIgnored private var manualQualityOverrides: Set<TwitchStreamSlot> = []
    @ObservationIgnored private var activeSurfaceIDBySlot: [TwitchStreamSlot: UUID] = [:]
    @ObservationIgnored private var surfaceHealthTask: Task<Void, Never>?
    @ObservationIgnored private var lastReparentInstantBySlot: [TwitchStreamSlot: ContinuousClock.Instant] = [:]
    @ObservationIgnored private var reparentRecoveryTaskBySlot: [TwitchStreamSlot: Task<Void, Never>] = [:]
    @ObservationIgnored private var preThrottleVariantID: String?
    @ObservationIgnored private var preBudgetVariantIDs: [TwitchStreamSlot: String] = [:]
    @ObservationIgnored private var preBackgroundVariantIDs: [TwitchStreamSlot: String] = [:]
    @ObservationIgnored private var preBarVariantIDs: [TwitchStreamSlot: String] = [:]
    @ObservationIgnored private var prePiPVariantIDs: [TwitchStreamSlot: String] = [:]
    @ObservationIgnored private var extremeAudioOnlyPreVariants: [TwitchStreamSlot: String] = [:]
    @ObservationIgnored private var extremeDecoderSuspendedSlots: Set<TwitchStreamSlot> = []
    @ObservationIgnored private var preAudioOnlyVariantID: String?
    @ObservationIgnored private var isMinimizedBarMode = false
    @ObservationIgnored private var pipQualityCapHeight: Int? = nil
    @ObservationIgnored private var isSampleTapAttached = false
    @ObservationIgnored private var budgetRestoreTask: Task<Void, Never>?
    @ObservationIgnored private var extraSlotDelays: [TwitchStreamSlot: Double] = [:]
    @ObservationIgnored private var lastThermalShouldThrottle = false
    @ObservationIgnored private var resumeSecondaryChannel: String?
    @ObservationIgnored private var resumeChannels: [String] = []

    @ObservationIgnored private let pipController = TwitchPiPController()
    #if os(iOS)
    @ObservationIgnored private let dualPiPController = TwitchDualPiPController()
    @ObservationIgnored private weak var dualPiPSourceView: UIView?
    #else
    @ObservationIgnored private let floatingPanel = TwitchFloatingPanel()
    #endif
    @ObservationIgnored private let nowPlaying = TwitchNowPlayingController.shared
    /// Held from PiP willStart through didStop so closing/replacing UI never tears down active PiP.
    @ObservationIgnored private var hasPiPClaim = false
    @ObservationIgnored private var isInBackground = false
    @ObservationIgnored private var backgroundVideoOffTask: Task<Void, Never>?
    @ObservationIgnored var restoreHandler: ((String) -> Void)?
    @ObservationIgnored var restoreDualHandler: ((String, String) -> Void)?
    @ObservationIgnored var restoreMultiHandler: (([String]) -> Void)?
    #if os(macOS)
    /// Also registered by the bar when the scene was restored without opening Watch.
    @ObservationIgnored weak var playbackPane: Pane?
    #endif
    @ObservationIgnored private weak var attachedModel: AppModel?
    @ObservationIgnored private var observingModel = false
    @ObservationIgnored private var observingChat = false

    // MARK: on-device clip & chat recording
    private(set) var clipCapture: TwitchClipCaptureState = .idle
    private(set) var clipCaptureError: String?
    var canCaptureLocally: Bool {
        activeMode == .lowLatency && channel != nil && !isOffline && !isAudioOnly
    }
    @ObservationIgnored private let clipRecorder = TwitchClipRecorder()
    @ObservationIgnored private var clipStateTask: Task<Void, Never>?
    @ObservationIgnored private var clipErrorClearTask: Task<Void, Never>?

    #if os(iOS)
    @ObservationIgnored private var madeAirPlay: TwitchAirPlayVideoView?
    @ObservationIgnored private var airPlayPlayer: AVPlayer?
    @ObservationIgnored private var airPlayExternalObs: NSKeyValueObservation?
    @ObservationIgnored private var airPlayTimeControlObs: NSKeyValueObservation?
    @ObservationIgnored private var airPlayItemStatusObs: NSKeyValueObservation?
    @ObservationIgnored private var airPlayProbeTask: Task<Void, Never>?
    @ObservationIgnored private var airPlayResolveTask: Task<Void, Never>?
    @ObservationIgnored private var airPlayPickerOpen = false
    @ObservationIgnored private var ignoredAudioOnlyAirPlayUID: String?
    @ObservationIgnored private var airPlayRefreshAttempted = false
    #endif

    @ObservationIgnored private let proxy: TwitchMessageProxy
    @ObservationIgnored private var releaseTask: Task<Void, Never>?
    /// The app is off screen and the stream was stopped for it.
    @ObservationIgnored private var suspended = false
    /// The channel to play again when the app is back (the one stopped for the background, or one asked for meanwhile).
    @ObservationIgnored private var resumeChannel: String?
    @ObservationIgnored private var claims: [UUID] = []
    @ObservationIgnored private var behindSince: Date?
    @ObservationIgnored private var lastJump: Date = .distantPast
    @ObservationIgnored private var jumpCheck: Task<Void, Never>?
    @ObservationIgnored private var stopTask: Task<Void, Never>?
    @ObservationIgnored private var pageLoaded = false
    /// The page is loaded as Twitch's own site (signed-in embed) until that once fails to come up in this run.
    @ObservationIgnored private var firstParty = true
    /// The embed said it is ready since the page last loaded.
    @ObservationIgnored private var embedReady = false
    @ObservationIgnored private var readyCheck: Task<Void, Never>?
    /// Cached Twitch `auth-token` cookie so channel switches start instantly without waiting on WebKit XPC.
    @ObservationIgnored private var cachedAuthToken: String?
    @ObservationIgnored private var hasCachedAuthToken = false

    private init() {
        let savedMode = UserDefaults.standard.string(forKey: Self.modeKey)
            .flatMap(TwitchPlayerMode.init(rawValue:)) ?? .lowLatency
        self.preferredMode = savedMode
        self.activeMode = savedMode
        self.preferredQualityID = UserDefaults.standard.string(forKey: Self.qualityKey)
        let snap = AppLifecycle.shared.snapshot
        self.lastThermalShouldThrottle = snap.shouldThrottle
        self.isLowPowerModeActive = snap.isLowPowerMode
        self.powerPolicy = snap.power
        self.isThermalThrottled = snap.shouldThrottle || (snap.power.tier >= .balanced && snap.thermal != .nominal)

        let proxy = TwitchMessageProxy()
        self.proxy = proxy
        proxy.host = self
        dualMixer.target = self
        multiMixer.target = self
        configurePiPAndNowPlaying()
        AppLifecycle.shared.register(self, order: .media)
        AppLifecycle.shared.register(purgeable: self)
        let recorder = clipRecorder
        let initialPolicy = snap.power
        Task { await recorder.setPowerPolicy(initialPolicy) }
    }

    private func configurePiPAndNowPlaying() {
        pipController.onPossibleChange = { [weak self] possible in
            self?.isPiPPossible = possible
        }
        pipController.onWillStart = { [weak self] in
            guard let self else { return }
            self.isPiPStarting = true
            self.hasPiPClaim = true
            self.stopTask?.cancel()
            self.stopTask = nil
            self.releaseTask?.cancel()
            self.releaseTask = nil
            self.backgroundVideoOffTask?.cancel()
            self.backgroundVideoOffTask = nil
            self.restoreBackgroundAudioVariantsIfNeeded()
            self.setPiPQualityCap(maxHeight: 480)
            AudioSessionCoordinator.shared.claim(Self.pipAudioClaimID, kind: .playback(allowsPiP: true))
            if self.activeChannels.count >= 3 {
                // Spotlight PiP (iOS 3–4 streams): keep Spotlight video decoding, pause off-screen video outputs.
                let spotlight = self.multiMixer.spotlightSlot
                let engines = TwitchStreamSlot.slots(forCount: self.activeChannels.count).map { ($0, self.engine(for: $0)) }
                Task {
                    for (slot, eng) in engines {
                        await eng?.setVideoOutputEnabled(slot == spotlight)
                    }
                }
            } else {
                let engine = self.nativeEngine
                Task { await engine?.setVideoOutputEnabled(true) }
            }
        }
        pipController.onDidStart = { [weak self] in
            guard let self else { return }
            self.isPiPStarting = false
            self.isPiPActive = true
            let pipSlot: TwitchStreamSlot = self.activeChannels.count >= 3 ? self.multiMixer.spotlightSlot : .a
            self.notifyNativeViewReparented(for: pipSlot)
            self.publishEnergyPlayback()
            Breadcrumbs.add("twitch.pip.start", ["multi_spotlight": .bool(self.activeChannels.count >= 3)])
        }
        pipController.onFailedToStart = { [weak self] _ in
            guard let self else { return }
            self.isPiPStarting = false
            self.hasPiPClaim = false
            self.isPiPActive = false
            self.setPiPQualityCap(maxHeight: nil)
            AudioSessionCoordinator.shared.release(Self.pipAudioClaimID)
            if self.activeChannels.count >= 3 {
                self.restoreForegroundVideoOutputs()
            }
            self.publishEnergyPlayback()
            Breadcrumbs.add("twitch.pip.failed")
        }
        pipController.onDidStop = { [weak self] restoredUI in
            guard let self else { return }
            self.isPiPStarting = false
            self.isPiPActive = false
            self.hasPiPClaim = false
            self.setPiPQualityCap(maxHeight: nil)
            AudioSessionCoordinator.shared.release(Self.pipAudioClaimID)
            Breadcrumbs.add("twitch.pip.stop", ["restored": .bool(restoredUI)])
            if !restoredUI {
                if self.claims.isEmpty {
                    self.stop()
                } else {
                    self.setPaused(true)
                }
            }
            self.publishEnergyPlayback()
            if restoredUI || !self.claims.isEmpty {
                self.restoreForegroundVideoOutputs()
                for slot in TwitchStreamSlot.slots(forCount: self.activeChannels.count) {
                    self.notifyNativeViewReparented(for: slot)
                }
            }
            self.syncPiPAndNowPlaying()
        }
        pipController.onSetPlaying = { [weak self] playing in
            self?.setPaused(!playing)
        }
        pipController.onRestoreUI = { [weak self] completion in
            guard let self else {
                completion(true)
                return
            }
            self.invokeRestoreUI()
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(120))
                completion(true)
            }
        }

        #if os(iOS)
        dualPiPController.onPossibleChange = { [weak self] possible in
            self?.isDualPiPPossible = possible
        }
        dualPiPController.onQualityCapChange = { [weak self] maxHeight in
            self?.setPiPQualityCap(maxHeight: maxHeight)
        }
        dualPiPController.onViewsAdopted = { [weak self] in
            guard let self else { return }
            self.notifyNativeViewReparented(for: .a)
            self.notifyNativeViewReparented(for: .b)
        }
        dualPiPController.onWillStart = { [weak self] in
            guard let self else { return }
            self.isPiPStarting = true
            self.hasPiPClaim = true
            self.stopTask?.cancel()
            self.stopTask = nil
            self.releaseTask?.cancel()
            self.releaseTask = nil
            self.backgroundVideoOffTask?.cancel()
            self.backgroundVideoOffTask = nil
            self.restoreBackgroundAudioVariantsIfNeeded()
            self.dualMixer.handleForegrounded()
            AudioSessionCoordinator.shared.claim(Self.pipAudioClaimID, kind: .playback(allowsPiP: true))
            let primaryEngine = self.nativeEngine
            let secondaryEngine = self.secondaryNativeEngine
            Task {
                await primaryEngine?.setVideoOutputEnabled(true)
                await secondaryEngine?.setVideoOutputEnabled(true)
            }
        }
        dualPiPController.onDidStart = { [weak self] in
            guard let self else { return }
            self.isPiPStarting = false
            self.isPiPActive = true
            let primaryEngine = self.nativeEngine
            let secondaryEngine = self.secondaryNativeEngine
            Task {
                await primaryEngine?.setVideoOutputEnabled(true)
                await secondaryEngine?.setVideoOutputEnabled(true)
            }
            self.notifyNativeViewReparented(for: .a)
            self.notifyNativeViewReparented(for: .b)
            self.publishEnergyPlayback()
            Breadcrumbs.add("twitch.dual.pip.start")
        }
        dualPiPController.onFailedToStart = { [weak self] _ in
            guard let self else { return }
            self.isPiPStarting = false
            self.hasPiPClaim = false
            self.isPiPActive = false
            AudioSessionCoordinator.shared.release(Self.pipAudioClaimID)
            self.publishEnergyPlayback()
            Breadcrumbs.add("twitch.dual.pip.failed")
        }
        dualPiPController.onDidStop = { [weak self] restoredUI in
            guard let self else { return }
            self.isPiPStarting = false
            self.isPiPActive = false
            self.hasPiPClaim = false
            AudioSessionCoordinator.shared.release(Self.pipAudioClaimID)
            Breadcrumbs.add("twitch.dual.pip.stop", ["restored": .bool(restoredUI)])
            if !restoredUI {
                if self.claims.isEmpty {
                    self.stop()
                } else {
                    self.setPaused(true)
                }
            }
            // If a background layout swap replaced `dualPiPSourceView` while PiP was active, re-bind now that PiP stopped.
            if self.activeChannels.count == 2, let source = self.dualPiPSourceView, source.window != nil {
                self.dualPiPController.attach(
                    sourceView: source,
                    primaryView: self.nativeView,
                    secondaryView: self.secondaryNativeView,
                    focusedSlot: self.dualMixer.focusedSlot,
                    layoutMode: self.dualStageMode
                )
            }
            if restoredUI || !self.claims.isEmpty {
                self.notifyNativeViewReparented(for: .a)
                self.notifyNativeViewReparented(for: .b)
            }
            self.syncPiPAndNowPlaying()
        }
        dualPiPController.onRestoreUI = { [weak self] completion in
            guard let self else {
                completion(true)
                return
            }
            self.invokeRestoreUI()
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(120))
                completion(true)
            }
        }
        #else
        isDualPiPPossible = true
        floatingPanel.onDidOpen = { [weak self] in
            guard let self else { return }
            self.isPiPStarting = false
            self.hasPiPClaim = true
            self.isPiPActive = true
            self.stopTask?.cancel()
            self.stopTask = nil
            self.releaseTask?.cancel()
            self.releaseTask = nil
            self.dualMixer.handleForegrounded()
            self.multiMixer.handleForegrounded()
            // Opening from Browse must undo thumbnail-only decoding for every visible slot.
            self.applyDisplaySleepPolicy()
            self.restoreMinimizedBarVariantsAndVideo()
            AudioSessionCoordinator.shared.claim(Self.pipAudioClaimID, kind: .playback(allowsPiP: true))
            self.publishEnergyPlayback()
            Breadcrumbs.add("twitch.panel.open", ["streams": .int(self.activeChannels.count)])
        }
        floatingPanel.onDidClose = { [weak self] restoredUI in
            guard let self else { return }
            self.isPiPStarting = false
            self.isPiPActive = false
            self.hasPiPClaim = false
            AudioSessionCoordinator.shared.release(Self.pipAudioClaimID)
            Breadcrumbs.add("twitch.panel.close", ["restored": .bool(restoredUI)])
            if !restoredUI {
                if self.claims.isEmpty {
                    self.stop()
                    return
                }
                self.setPaused(true)
            }
            self.applyDisplaySleepPolicy()
            self.restoreForegroundVideoOutputs()
            self.syncPiPAndNowPlaying()
            self.publishEnergyPlayback()
        }
        floatingPanel.onRestoreUI = { [weak self] in
            self?.invokeRestoreUI()
        }
        #endif

        nowPlaying.onPlay = { [weak self] in
            self?.setPaused(false)
        }
        nowPlaying.onPause = { [weak self] in
            self?.setPaused(true)
        }
        nowPlaying.onTogglePlayPause = { [weak self] in
            guard let self else { return }
            self.setPaused(!self.userPaused)
        }

        let recorder = clipRecorder
        clipStateTask = Task { @MainActor [weak self] in
            for await state in recorder.states {
                guard let self, !Task.isCancelled else { break }
                self.clipCapture = state
                self.attachedModel?.twitchClips.capture = state
            }
        }
    }

    private func invokeRestoreUI() {
        #if os(macOS)
        if let pane = playbackPane, let item = PaneItem.streams(activeChannels) {
            pane.open(item)
            pane.showPlayback(docked: false)
            return
        }
        #endif
        if activeChannels.count >= 3 {
            if let restoreMultiHandler {
                restoreMultiHandler(activeChannels)
            } else if let primary = channel, let secondary = secondaryChannel {
                restoreDualHandler?(primary, secondary)
            }
        } else if let primary = channel, let secondary = secondaryChannel {
            restoreDualHandler?(primary, secondary)
        } else if let ch = channel {
            restoreHandler?(ch)
        }
    }

    /// Whether the rolling clip recorder should receive live demuxed media & chat samples.
    /// Disabled when `powerPolicy.clipBufferSeconds == 0` (unless actively recording), in multi-stream
    /// (clip UI hidden), or while backgrounded to save CPU and RAM.
    private var shouldFeedClipRecorder: Bool {
        guard activeMode == .lowLatency, channel != nil else { return false }
        if clipCapture.isRecording { return true }
        guard activeChannels.count <= 1 else { return false }
        guard !isInBackground else { return false }
        guard powerPolicy.clipBufferSeconds > 0 else { return false }
        return true
    }

    private func syncClipRecorderTap() {
        let want = shouldFeedClipRecorder
        if let engine = nativeEngine {
            if want {
                if !isSampleTapAttached {
                    isSampleTapAttached = true
                    let recorder = clipRecorder
                    Task {
                        await engine.setSampleTap { samples in
                            recorder.enqueueSamples(samples)
                        }
                    }
                }
            } else if isSampleTapAttached {
                isSampleTapAttached = false
                Task {
                    await engine.setSampleTap(nil)
                }
            }
        } else {
            isSampleTapAttached = false
        }
        if want && attachedModel != nil && !observingChat {
            observingChat = true
            observeChatForClipRecorder()
        }
    }

    /// Attaches the shared `AppModel` so Lock Screen / Control Center Now Playing and clip/chat capture reflect live stream metadata.
    func attachModel(_ model: AppModel) {
        let changed = attachedModel !== model
        attachedModel = model
        model.twitchClips.capture = clipCapture
        syncNowPlaying()
        if changed || !observingModel {
            observingModel = true
            observeAttachedModel()
        }
        if (changed || !observingChat) && shouldFeedClipRecorder {
            observingChat = true
            observeChatForClipRecorder()
        }
    }

    private func observeChatForClipRecorder() {
        guard let model = attachedModel, shouldFeedClipRecorder else {
            observingChat = false
            return
        }
        let snapshot = model.twitch.chat
        let currentDelay = delay
        let recorder = clipRecorder
        Task {
            await recorder.updateStreamDelay(currentDelay)
            if let snapshot {
                await recorder.ingestChatSnapshot(snapshot)
            }
        }
        withObservationTracking {
            _ = model.twitch.chat
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.observeChatForClipRecorder()
            }
        }
    }

    private func setClipCaptureError(_ message: String?) {
        clipErrorClearTask?.cancel()
        clipErrorClearTask = nil
        clipCaptureError = message
        guard message != nil else { return }
        clipErrorClearTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled else { return }
            self?.clipCaptureError = nil
        }
    }

    private static func friendlyClipError(_ error: Error) -> String {
        if let rec = error as? TwitchClipRecorderError {
            switch rec {
            case .noBufferedVideo: return Copy.Twitch.waitingForBuffer
            case .alreadyRecording: return Copy.Twitch.recordingPill
            case .alreadySaving: return Copy.Twitch.savingDraft
            case .notRecording: return Copy.Twitch.clipFailed
            case .missingFormatDescription: return Copy.Twitch.waitingForBuffer
            case .writerFailed(let detail): return detail
            }
        }
        return error.localizedDescription
    }

    /// Flushes the last `seconds` (30 or 60) from the rolling H.264/AAC buffer + synced chat into a local draft.
    func saveInstantClip(seconds: Int, model: AppModel) async {
        guard let ch = channel else { return }
        setClipCaptureError(nil)
        let displayName = model.twitch.displayName(for: ch)
        let streamTitle = model.twitch.stream?.title
        let title = Self.defaultClipTitle(channel: displayName, streamTitle: streamTitle)
        do {
            let result = try await clipRecorder.saveInstantClip(
                requestedSeconds: Double(seconds),
                channel: ch,
                title: title,
                destinationDir: model.twitchClips.directory
            )
            model.twitchClips.recordSaved(result)
        } catch {
            setClipCaptureError(Self.friendlyClipError(error))
        }
    }

    /// Toggles continuous video + synced chat recording on the active stream.
    func toggleClipRecording(model: AppModel) async {
        guard let ch = channel else { return }
        setClipCaptureError(nil)
        if clipCapture.isRecording {
            let displayName = model.twitch.displayName(for: ch)
            let streamTitle = model.twitch.stream?.title
            let title = Self.defaultClipTitle(channel: displayName, streamTitle: streamTitle)
            do {
                let result = try await clipRecorder.stopRecording(title: title)
                model.twitchClips.recordSaved(result)
            } catch {
                setClipCaptureError(Self.friendlyClipError(error))
            }
            syncClipRecorderTap()
        } else {
            // Ensure the sample tap and chat observer are attached before starting continuous recording even in Extreme mode.
            if let engine = nativeEngine, !isSampleTapAttached {
                isSampleTapAttached = true
                let recorder = clipRecorder
                await engine.setSampleTap { samples in
                    recorder.enqueueSamples(samples)
                }
            }
            do {
                try await clipRecorder.startRecording(
                    channel: ch,
                    destinationDir: model.twitchClips.directory
                )
                if attachedModel != nil && !observingChat {
                    observingChat = true
                    observeChatForClipRecorder()
                }
            } catch {
                setClipCaptureError(Self.friendlyClipError(error))
                syncClipRecorderTap()
            }
        }
    }

    private static func defaultClipTitle(channel: String, streamTitle: String?) -> String {
        let base = StreamAddress.displayLabel(for: channel)
        if let streamTitle {
            let clean = streamTitle.trimmingCharacters(in: .whitespacesAndNewlines)
            if !clean.isEmpty {
                let short = String(clean.prefix(34)).trimmingCharacters(in: .whitespacesAndNewlines)
                return "\(base) · \(short)"
            }
        }
        return "\(base) clip"
    }

    /// Registers how single-stream PiP's restore button re-opens the stream pane when the user returns to the app.
    func registerRestoreHandler(_ handler: @escaping (String) -> Void) {
        restoreHandler = handler
    }

    /// Registers how dual-stream PiP's restore button re-opens `.dualStream(primary:secondary:)` in the pane.
    func registerRestoreDualHandler(_ handler: @escaping (String, String) -> Void) {
        restoreDualHandler = handler
    }

    /// Registers how multi-stream PiP's restore button re-opens `.multiStream(channels:)` in the pane.
    func registerRestoreMultiHandler(_ handler: @escaping ([String]) -> Void) {
        restoreMultiHandler = handler
    }

    #if os(iOS)
    /// Registers the active `TwitchDualStage` host view as the source for iOS dual-stream VideoCall PiP.
    /// Switches between single-stream and dual-stream PiP strictly while PiP is inactive.
    func registerDualPiPSourceView(_ view: UIView?) {
        dualPiPSourceView = view
        guard activeChannels.count == 2, let view, !isPiPOwningViews else { return }
        pipController.setAutoStartFromInline(false)
        dualPiPController.attach(
            sourceView: view,
            primaryView: nativeView,
            secondaryView: secondaryNativeView,
            focusedSlot: dualMixer.focusedSlot,
            layoutMode: dualStageMode
        )
        syncPiPAndNowPlaying()
    }
    #endif

    private func syncDualPiPLayout() {
        #if os(iOS)
        guard activeChannels.count == 2 else { return }
        dualPiPController.updateLayout(focusedSlot: dualMixer.focusedSlot, layoutMode: dualStageMode)
        #endif
    }

    private func observeAttachedModel() {
        guard let model = attachedModel else {
            observingModel = false
            return
        }
        withObservationTracking {
            _ = model.twitch.activeChannels
            _ = model.twitch.channel
            _ = model.twitch.stream
            _ = model.twitch.channelInfo
            _ = model.twitch.secondaryChannel
            _ = model.twitch.secondaryStream
            _ = model.twitch.secondaryChannelInfo
            _ = model.twitch.streamInfos
            _ = model.twitch.channelInfos
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.syncNowPlaying()
                self.observeAttachedModel()
            }
        }
    }

    func togglePiP() {
        #if os(macOS)
        if floatingPanel.isOpen {
            floatingPanel.close(restoredUI: true)
        } else if canTogglePiP {
            floatingPanel.open(host: self)
        }
        #else
        if activeChannels.count >= 3 {
            if pipController.isActive {
                pipController.stop()
            } else if dualPiPController.isActive {
                dualPiPController.stop()
            } else if canTogglePiP {
                let targetLayer = nativeView(for: multiMixer.spotlightSlot).displayLayer
                pipController.attach(to: targetLayer)
                pipController.setUserPaused(userPaused)
                pipController.start()
            }
            return
        }

        if isDualStream {
            if dualPiPController.isActive {
                dualPiPController.stop()
            } else if pipController.isActive {
                pipController.stop()
            } else if let source = dualPiPSourceView {
                pipController.setAutoStartFromInline(false)
                dualPiPController.attach(
                    sourceView: source,
                    primaryView: nativeView,
                    secondaryView: secondaryNativeView,
                    focusedSlot: dualMixer.focusedSlot,
                    layoutMode: dualStageMode
                )
                dualPiPController.start()
            }
            return
        }

        if isPiPActive {
            if dualPiPController.isActive {
                dualPiPController.stop()
            } else {
                pipController.stop()
            }
        } else if canTogglePiP {
            pipController.attach(to: nativeView.displayLayer)
            pipController.setUserPaused(userPaused)
            pipController.start()
        }
        #endif
    }

    /// Used when a source becomes audio-only, offline or otherwise loses its video.
    private func endSinglePiP() {
        #if os(macOS)
        floatingPanel.close(restoredUI: true)
        #else
        pipController.stop()
        #endif
    }

    private func syncPiPAndNowPlaying() {
        pipController.setUserPaused(userPaused)
        let allowSingleAutoPiP: Bool
        let allowDualAutoPiP: Bool
        #if os(iOS)
        if activeChannels.count >= 3 {
            let spotlightSlot = multiMixer.spotlightSlot
            if !isPiPOwningViews {
                pipController.attach(to: nativeView(for: spotlightSlot).displayLayer)
            }
            let spotState = slotState(for: spotlightSlot)
            allowSingleAutoPiP = activeMode == .lowLatency && !userPaused
                && !spotState.isOffline && !spotState.hasPlaybackError && !TwitchTV.shared.onTV
            allowDualAutoPiP = false
        } else if isDualStream {
            allowSingleAutoPiP = false
            allowDualAutoPiP = activeMode == .lowLatency && channel != nil && secondaryChannel != nil
                && !userPaused && !TwitchTV.shared.onTV
        } else {
            allowSingleAutoPiP = activeMode == .lowLatency && !isAirPlayingVideo && !isAudioOnly
                && channel != nil && !userPaused && !isOffline && !hasPlaybackError && !TwitchTV.shared.onTV
            allowDualAutoPiP = false
        }
        dualPiPController.setAutoStartFromInline(allowDualAutoPiP)
        #else
        floatingPanel.syncStreamCount(host: self)
        allowSingleAutoPiP = false
        allowDualAutoPiP = false
        _ = allowDualAutoPiP
        #endif
        pipController.setAutoStartFromInline(allowSingleAutoPiP)
        syncNowPlaying()
    }

    /// Publishes current playback workload (stream count, native vs embed backend, PiP, background audio) to
    /// `EnergySampler`. Pass `backgrounding` from `AnalyticsLifecycle` so PiP/background-audio flags update before
    /// `EnergySampler.setLifecycle(isForeground: false, ...)` evaluates session end.
    func publishEnergyPlayback(backgrounding: Bool? = nil) {
        let inBg = backgrounding ?? isInBackground
        let activeCount: Int
        if channel == nil || suspended || userPaused {
            activeCount = 0
        } else if inBg && !keepsAliveInBackground {
            activeCount = 0
        } else {
            activeCount = max(1, activeChannels.count)
        }
        let mode: EnergyPlayerMode
        if activeCount == 0 {
            mode = .none
        } else {
            mode = activeMode == .lowLatency ? .native : .embed
        }
        let pip = activeCount > 0 && isPiPOwningViews
        let bgAudio = inBg && activeCount > 0 && !pip && keepsAliveInBackground
        Analytics.setActiveStreams(activeCount)
        EnergySampler.shared.setPlayback(streams: activeCount, mode: mode, pip: pip, bgAudio: bgAudio)
    }

    private func syncNowPlaying() {
        publishEnergyPlayback()
        guard let ch = channel, (activeMode == .lowLatency || isAirPlayingVideo) else {
            nowPlaying.onNextTrack = nil
            nowPlaying.onPreviousTrack = nil
            nowPlaying.clear()
            return
        }

        if activeChannels.count >= 3 {
            nowPlaying.onNextTrack = { [weak self] in
                self?.cycleAudioFocusFromRemote(forward: true)
            }
            nowPlaying.onPreviousTrack = { [weak self] in
                self?.cycleAudioFocusFromRemote(forward: false)
            }
            let twitch = attachedModel?.twitch
            let activeSlots = TwitchStreamSlot.slots(forCount: activeChannels.count)
            let louder = multiMixer.louderSlot ?? multiMixer.spotlightSlot
            let audioChannel = channel(for: louder) ?? ch
            let louderName = twitch?.displayName(for: audioChannel) ?? StreamAddress.displayLabel(for: audioChannel)
            let othersCount = max(0, activeChannels.count - 1)
            let combinedTitle = "🔊 \(louderName) +\(othersCount)"
            let info = twitch?.streamInfo(for: audioChannel)
            let channelMeta = twitch?.channelInfo(for: audioChannel)
            let activePlaying = !userPaused && activeSlots.contains { slot in
                let st = slotState(for: slot)
                return st.isPlaying || st.isLoading || st.isBuffering
            }
            nowPlaying.update(.init(
                channel: audioChannel,
                displayName: combinedTitle,
                title: combinedTitle,
                game: info?.game,
                artworkURL: info?.thumbnail ?? channelMeta?.avatar,
                isPlaying: activePlaying,
                isLive: true
            ))
            return
        }

        if let sec = secondaryChannel {
            // Dual-stream Now Playing: wire next/previous track buttons to swap audio focus A <-> B.
            nowPlaying.onNextTrack = { [weak self] in
                self?.swapDualAudioFocusFromRemote()
            }
            nowPlaying.onPreviousTrack = { [weak self] in
                self?.swapDualAudioFocusFromRemote()
            }
            let twitch = attachedModel?.twitch
            let nameA = twitch?.displayName(for: ch) ?? StreamAddress.displayLabel(for: ch)
            let nameB = twitch?.displayName(for: sec) ?? StreamAddress.displayLabel(for: sec)
            let louder = dualMixer.louderSlot
            let combinedTitle: String
            switch louder {
            case .primary:
                combinedTitle = "🔊 \(nameA) · \(nameB)"
            case .secondary:
                combinedTitle = "\(nameA) · 🔊 \(nameB)"
            case nil:
                combinedTitle = "\(nameA) · \(nameB)"
            }
            let audioChannel = (louder ?? dualMixer.focusedSlot) == .primary ? ch : sec
            let info = twitch?.streamInfo(for: audioChannel)
            let channelMeta = twitch?.channelInfo(for: audioChannel)
            let game = info?.game
            let artworkURL = info?.thumbnail ?? channelMeta?.avatar
            let activePlaying = !userPaused && (isPlaying || secondaryIsPlaying || isLoading || secondaryIsLoading || isBuffering || secondaryIsBuffering)
            nowPlaying.update(.init(
                channel: audioChannel,
                displayName: combinedTitle,
                title: combinedTitle,
                game: game,
                artworkURL: artworkURL,
                isPlaying: activePlaying,
                isLive: true
            ))
            return
        }

        nowPlaying.onNextTrack = nil
        nowPlaying.onPreviousTrack = nil
        guard !isOffline else {
            nowPlaying.clear()
            return
        }
        var displayName = StreamAddress.displayLabel(for: ch)
        var title: String?
        var game: String?
        var artworkURL: URL?
        if let twitch = attachedModel?.twitch, twitch.channel == ch {
            displayName = twitch.stream?.displayName ?? twitch.channelInfo?.displayName ?? StreamAddress.displayLabel(for: ch)
            title = twitch.stream?.title
            game = twitch.stream?.game
            artworkURL = twitch.stream?.thumbnail ?? twitch.channelInfo?.avatar
        }
        let activePlaying = !userPaused && (isPlaying || isLoading || isBuffering)
        nowPlaying.update(.init(
            channel: ch,
            displayName: displayName,
            title: title,
            game: game,
            artworkURL: artworkURL,
            isPlaying: activePlaying,
            isLive: true
        ))
    }

    /// The app's one player web view, built on first need and again after it was let go (`releaseResources`).
    var webView: WKWebView {
        if let made { return made }
        let view = WKWebView(frame: .zero, configuration: TwitchEmbed.configuration(handler: proxy))
        view.uiDelegate = proxy
        #if os(iOS)
        view.isOpaque = false
        view.backgroundColor = .black
        view.scrollView.isScrollEnabled = false
        view.scrollView.contentInsetAdjustmentBehavior = .never
        #else
        view.setValue(false, forKey: "drawsBackground")
        #endif
        made = view
        return view
    }

    #if os(iOS)
    /// Borrow only an existing, visible native frame. Leave the recorder's compressed sample tap alone.
    func displayedFrame(for login: String) -> CVPixelBuffer? {
        guard channel == login, activeMode == .lowLatency, streamCount == 1,
              let madeNative, madeNative.window != nil else { return nil }
        return madeNative.displayLayer.sampleBufferRenderer.displayedPixelBuffer()
    }
    #endif

    /// The primary native sample-buffer video view (Slot A), built on first need and again after `releaseResources`.
    var nativeView: TwitchNativeVideoView {
        if let madeNative { return madeNative }
        let view = TwitchNativeVideoView(frame: .zero)
        view.displayLayer.preventsDisplaySleepDuringVideoPlayback = !limitsVideoToBar
        madeNative = view
        return view
    }

    /// The secondary native sample-buffer video view (Slot B) for dual/multi-stream mode.
    var secondaryNativeView: TwitchNativeVideoView {
        if let madeSecondaryNative { return madeSecondaryNative }
        let view = TwitchNativeVideoView(frame: .zero)
        view.displayLayer.preventsDisplaySleepDuringVideoPlayback = !limitsVideoToBar
        madeSecondaryNative = view
        return view
    }

    /// Returns the live `TwitchNativeVideoView` for the requested dual-stream slot.
    func nativeView(for slot: TwitchDualSlot) -> TwitchNativeVideoView {
        switch slot {
        case .primary: nativeView
        case .secondary: secondaryNativeView
        }
    }

    /// Returns the live `TwitchNativeVideoView` for any stream slot (`.a`, `.b`, `.c`, `.d`).
    func nativeView(for slot: TwitchStreamSlot) -> TwitchNativeVideoView {
        switch slot {
        case .a:
            return nativeView
        case .b:
            return secondaryNativeView
        case .c, .d:
            let runtime = extraSlotRuntime(for: slot)
            if let existing = runtime.madeView { return existing }
            let view = TwitchNativeVideoView(frame: .zero)
            view.displayLayer.preventsDisplaySleepDuringVideoPlayback = !limitsVideoToBar
            runtime.madeView = view
            return view
        }
    }

    private func extraSlotRuntime(for slot: TwitchStreamSlot) -> ExtraSlotRuntime {
        if let existing = extraSlots[slot] { return existing }
        let created = ExtraSlotRuntime()
        extraSlots[slot] = created
        return created
    }

    /// Returns the active channel login in `slot`, or nil if inactive.
    func channel(for slot: TwitchStreamSlot) -> String? {
        switch slot {
        case .a: return channel
        case .b: return secondaryChannel
        case .c, .d: return extraSlotStates[slot]?.channel ?? extraSlots[slot]?.channel
        }
    }

    /// Finds the active slot currently playing `rawChannel`.
    func slot(forChannel rawChannel: String) -> TwitchStreamSlot? {
        let safe = TwitchEmbed.safe(rawChannel)
        guard !safe.isEmpty else { return nil }
        for slot in TwitchStreamSlot.slots(forCount: activeChannels.count) {
            if channel(for: slot) == safe { return slot }
        }
        return nil
    }

    /// Returns unified observable playback & quality state for any slot `.a`...`.d`.
    /// By default omits `delay` so layout containers like `TwitchDualStage` don't invalidate on telemetry ticks.
    func slotState(for slot: TwitchStreamSlot, includeDelay: Bool = false) -> TwitchSlotState {
        switch slot {
        case .a:
            return TwitchSlotState(
                channel: channel,
                delay: includeDelay ? delay : nil,
                isPlaying: isPlaying,
                isLoading: isLoading,
                isBuffering: isBuffering,
                isOffline: isOffline,
                hasPlaybackError: hasPlaybackError,
                variants: variants,
                selectedVariantID: selectedVariantID
            )
        case .b:
            return TwitchSlotState(
                channel: secondaryChannel,
                delay: includeDelay ? secondaryDelay : nil,
                isPlaying: secondaryIsPlaying,
                isLoading: secondaryIsLoading,
                isBuffering: secondaryIsBuffering,
                isOffline: secondaryIsOffline,
                hasPlaybackError: secondaryHasPlaybackError,
                variants: secondaryVariants,
                selectedVariantID: secondarySelectedVariantID
            )
        case .c, .d:
            var st = extraSlotStates[slot] ?? TwitchSlotState()
            if includeDelay {
                st.delay = extraSlotDelays[slot]
            }
            return st
        }
    }

    private func engine(for slot: TwitchStreamSlot) -> TwitchNativeEngine? {
        switch slot {
        case .a: return nativeEngine
        case .b: return secondaryNativeEngine
        case .c, .d: return extraSlots[slot]?.engine
        }
    }

    #if os(iOS)
    /// The app's one `AVPlayerLayer` view used during Video-Only AirPlay handoff from low-latency mode.
    var airPlayView: TwitchAirPlayVideoView {
        if let madeAirPlay { return madeAirPlay }
        let view = TwitchAirPlayVideoView(frame: .zero)
        madeAirPlay = view
        return view
    }
    #endif

    // MARK: holders

    /// A view wants a single stream. The newest claim holds the player surface.
    func claim(_ id: UUID, channel: String) {
        stopTask?.cancel()
        stopTask = nil
        releaseTask?.cancel()
        releaseTask = nil
        claims.removeAll { $0 == id }
        claims.append(id)
        holder = id
        if isDualStream || activeChannels.count > 1 {
            demoteToSingle(keeping: channel)
        } else {
            play(channel)
        }
    }

    /// A view wants two simultaneous streams (Zero-Flash promotion when `primary` is already running in Slot A).
    func claimDual(_ id: UUID, primary: String, secondary: String) {
        stopTask?.cancel()
        stopTask = nil
        releaseTask?.cancel()
        releaseTask = nil
        claims.removeAll { $0 == id }
        claims.append(id)
        holder = id
        playDual(primary: primary, secondary: secondary)
    }

    /// A view wants 1...4 simultaneous streams (Zero-Flash reconciliation across all surviving slots).
    func claimMulti(_ id: UUID, channels: [String]) {
        stopTask?.cancel()
        stopTask = nil
        releaseTask?.cancel()
        releaseTask = nil
        claims.removeAll { $0 == id }
        claims.append(id)
        holder = id
        playMulti(channels: channels)
    }

    /// A view went. The claim before it takes the player back; with none left (and no active PiP claim) the stream stops
    /// shortly after (a layout change removes one view and adds another in the same moment, so this waits a beat).
    func release(_ id: UUID) {
        claims.removeAll { $0 == id }
        holder = claims.last
        guard claims.isEmpty && !hasPiPClaim else { return }
        stopTask?.cancel()
        stopTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            guard let self, !Task.isCancelled, self.claims.isEmpty, !self.hasPiPClaim else { return }
            self.stop()
        }
    }

    // MARK: mode & playback controls

    /// Switch between native low-latency playback and Twitch's embed, persisting the choice.
    func setMode(_ mode: TwitchPlayerMode) {
        if mode == .embed, let current = channel, !StreamAddress.platform(for: current).supportsEmbedFallback {
            return
        }
        preferredMode = mode
        UserDefaults.standard.set(mode.rawValue, forKey: Self.modeKey)
        fellBackToEmbed = false

        guard activeMode != mode else { return }
        let current = channel
        if activeMode == .lowLatency {
            #if os(iOS)
            if isPiPActive { pipController.stop() }
            #endif
            stopNative()
        } else {
            // Destroy the sticky WKWebView process immediately when returning to native low-latency mode.
            destroyWebView()
        }
        activeMode = mode
        reset()
        if let current {
            startActive(current)
        }
        syncPiPAndNowPlaying()
    }

    func selectVariant(_ id: String) {
        guard activeMode == .lowLatency else { return }
        let pickingAudioOnly = variants.first(where: { $0.id == id })?.isAudioOnly == true
        if pickingAudioOnly, !isAudioOnly, let current = selectedVariantID {
            preAudioOnlyVariantID = current
        } else if !pickingAudioOnly {
            preAudioOnlyVariantID = nil
        }
        preferredQualityID = id
        UserDefaults.standard.set(id, forKey: Self.qualityKey)
        manualQualityOverrides.insert(.a)
        hasManualQualityOverrides = true
        preBudgetVariantIDs.removeValue(forKey: .a)
        preBackgroundVariantIDs.removeValue(forKey: .a)
        preBarVariantIDs.removeValue(forKey: .a)
        prePiPVariantIDs.removeValue(forKey: .a)
        extremeAudioOnlyPreVariants.removeValue(forKey: .a)
        selectedVariantID = id
        if isAudioOnly && isPiPActive {
            endSinglePiP()
        }
        syncPiPAndNowPlaying()
        if isAirPlayingVideo { return }
        let engine = nativeEngine
        Task { await engine?.selectVariant(id: id) }
    }

    /// Quick Audio Only toggle for the player quality menu (restores previous video variant or auto budget on toggle off).
    func toggleAudioOnly() {
        guard activeMode == .lowLatency, !isAirPlayingVideo else { return }
        if isAudioOnly {
            let restoreTarget = preAudioOnlyVariantID
            preAudioOnlyVariantID = nil
            if let target = restoreTarget, variants.contains(where: { $0.id == target && !$0.isAudioOnly }) {
                selectVariant(target)
                return
            }
            manualQualityOverrides.remove(.a)
            hasManualQualityOverrides = !manualQualityOverrides.isEmpty
            if let autoVideo = TwitchQualityBudgetPolicy.preferredVariant(
                from: variants,
                streamCount: max(1, activeChannels.count),
                isSpotlight: true,
                powerTier: powerPolicy.tier,
                dualStageMode: dualStageMode
            ) {
                selectedVariantID = autoVideo.id
                let eng = nativeEngine
                Task { await eng?.selectVariant(id: autoVideo.id) }
            }
            syncPiPAndNowPlaying()
        } else if let audio = variants.first(where: \.isAudioOnly) {
            selectVariant(audio.id)
        }
    }

    func setMuted(_ muted: Bool) {
        let effectiveChanged = audioGate.setUserMuted(muted)
        isMuted = audioGate.userMuted
        if effectiveChanged {
            applyEffectiveAudioMute()
        }
    }

    func toggleMute() {
        setMuted(!isMuted)
    }

    /// Temporarily mutes all active live stream audio (single, dual, multi, AirPlay, and embed) without
    /// altering the user's saved `isMuted` preference. Pair with `endAudioSuppression(token:)`.
    @discardableResult
    func beginAudioSuppression(token: UUID = UUID()) -> UUID {
        let effectiveChanged = audioGate.beginSuppression(token: token)
        isAudioSuppressed = audioGate.isSuppressed
        if effectiveChanged {
            applyEffectiveAudioMute()
        }
        return token
    }

    /// Releases a previously acquired audio suppression token and restores live stream audio strictly
    /// according to the user's `isMuted` preference once no tokens remain.
    func endAudioSuppression(token: UUID) {
        let effectiveChanged = audioGate.endSuppression(token: token)
        isAudioSuppressed = audioGate.isSuppressed
        if effectiveChanged {
            applyEffectiveAudioMute()
        }
    }

    private func applyEffectiveAudioMute() {
        let muted = isEffectivelyMuted
        #if os(iOS)
        if isAirPlayingVideo {
            airPlayPlayer?.isMuted = muted
            return
        }
        #endif
        // The multi mixer also owns the granular weights of a two-channel mix.
        // Rebuilding them from the crossfader on master mute would change slider values.
        if activeChannels.count >= 2 {
            multiMixer.syncToTarget(animated: false)
            return
        }
        if activeMode == .lowLatency {
            let engine = nativeEngine
            Task { await engine?.setMuted(muted) }
        } else {
            applyEmbedMute(muted)
        }
    }

    private func applyEmbedMute(_ muted: Bool) {
        guard activeMode == .embed, pageLoaded else { return }
        let arg = muted ? "true" : "false"
        made?.evaluateJavaScript("window.cobaltSetMuted && window.cobaltSetMuted(\(arg))")
    }

    private func syncSystemResourceBudgets(streamCount: Int) {
        if streamCount > 0 {
            PlayerPool.shared.reserveExternalDecoders(id: Self.poolReservationID, count: streamCount)
        } else {
            PlayerPool.shared.releaseExternalDecoders(id: Self.poolReservationID)
        }
        MotionBudget.shared.setActiveStreamCount(streamCount)
        MotionBudget.shader.setActiveStreamCount(streamCount)
    }

    func play(_ channel: String) {
        TwitchVODPlayerHost.shared.stop()
        let c = TwitchEmbed.safe(channel)
        guard !c.isEmpty else { return }
        if isDualStream || activeChannels.count > 1 {
            demoteToSingle(keeping: c)
            return
        }
        // off screen: nothing plays until the app is back, then this channel does
        if suspended {
            resumeChannel = c
            resumeSecondaryChannel = nil
            resumeChannels = [c]
            return
        }
        if c == self.channel {
            activeChannels = [c]
            syncSystemResourceBudgets(streamCount: 1)
            // Self-heal if this channel was re-claimed after a layout swap or teardown left no active native session.
            if activeMode == .lowLatency, !isAirPlayingVideo, !userPaused, !isOffline,
               (nativeEngine == nil || nativeEventTask == nil) {
                reset()
                startNative(c)
            }
            return
        }
        // Switching to a fresh channel resets any per-channel fallback so the owner's preferred mode runs again
        // (and Kick / YouTube channels always use native HLS playback).
        let targetMode: TwitchPlayerMode = StreamAddress.platform(for: c).supportsEmbedFallback ? preferredMode : .lowLatency
        if fellBackToEmbed || activeMode != targetMode {
            fellBackToEmbed = false
            if activeMode != targetMode {
                if activeMode == .embed { stopEmbed() } else { stopNative() }
                activeMode = targetMode
            }
        }
        allowAirPlayProbe = true
        self.channel = c
        self.activeChannels = [c]
        syncSystemResourceBudgets(streamCount: 1)
        resolvedMasterURL = nil
        reset()
        startActive(c)
    }

    /// Called when `TwitchPlayerSlot` or `TwitchNativeSlotSurface` reparents a live `TwitchNativeVideoView`
    /// across containers (e.g. fold/unfold `layout.swap`, `span`, or `pane.bar -> pane.screen`).
    func notifyNativeViewReparented(for slot: TwitchDualSlot = .primary) {
        notifyNativeViewReparented(for: slot == .primary ? TwitchStreamSlot.a : .b)
    }

    /// Called when a live `TwitchNativeVideoView` for any slot (`.a`...`.d`) is reparented across containers.
    /// Coalesces rapid fold/unfold reparent bursts per slot so animations never spam breadcrumbs or renderer recovery
    /// tasks while the `AVSampleBufferDisplayLayer` is healthy, while still recovering immediately if failed/flushed.
    func notifyNativeViewReparented(for slot: TwitchStreamSlot) {
        guard activeMode == .lowLatency, !isAirPlayingVideo else { return }
        guard let engine = engine(for: slot) else { return }

        let renderer = nativeView(for: slot).displayLayer.sampleBufferRenderer
        let needsImmediateRecovery = renderer.status == .failed || renderer.requiresFlushToResumeDecoding
        let now = ContinuousClock.now
        let recentlyReparented: Bool = {
            guard let last = lastReparentInstantBySlot[slot] else { return false }
            return (now - last) < .milliseconds(150)
        }()

        if !needsImmediateRecovery && recentlyReparented {
            // Coalesce burst reparents during a fold/unfold transition into one lightweight post-settle check.
            reparentRecoveryTaskBySlot[slot]?.cancel()
            reparentRecoveryTaskBySlot[slot] = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(100))
                guard let self, !Task.isCancelled else { return }
                self.reparentRecoveryTaskBySlot.removeValue(forKey: slot)
                guard self.activeMode == .lowLatency, !self.isAirPlayingVideo,
                      let settledEngine = self.engine(for: slot) else { return }
                let settledRenderer = self.nativeView(for: slot).displayLayer.sampleBufferRenderer
                guard settledRenderer.status == .failed || settledRenderer.requiresFlushToResumeDecoding else { return }
                self.lastReparentInstantBySlot[slot] = .now
                await settledEngine.recoverVideoRenderer()
            }
            return
        }

        reparentRecoveryTaskBySlot[slot]?.cancel()
        reparentRecoveryTaskBySlot.removeValue(forKey: slot)
        lastReparentInstantBySlot[slot] = now
        Breadcrumbs.add("twitch.surface.reparent", [
            "slot": .string(slot.letter),
            "streams": .int(activeChannels.count),
        ])
        Task {
            await engine.recoverVideoRenderer()
        }
    }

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

    private var activeLayoutTag: String {
        switch activeChannels.count {
        case ...1: return "single"
        case 2: return dualStageMode.rawValue
        default: return multiStageMode.rawValue
        }
    }

    /// Runs a lightweight post-layout check after stage transitions to detect detached, zero-sized, hidden, or failed
    /// display layers on any playing slot and emit a non-PII `twitch_surface_anomaly` event to PostHog.
    func scheduleSurfaceHealthCheck(reason: String) {
        surfaceHealthTask?.cancel()
        surfaceHealthTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(350))
            guard let self, !Task.isCancelled else { return }
            guard self.activeMode == .lowLatency, !self.isInBackground, !self.isPiPOwningViews,
                  !self.isAirPlayingVideo, !self.claims.isEmpty, !self.activeChannels.isEmpty else { return }

            let activeSlots = TwitchStreamSlot.slots(forCount: self.activeChannels.count)
            for slot in activeSlots {
                let state = self.slotState(for: slot)
                guard state.isPlaying, !state.isOffline, !state.hasPlaybackError else { continue }
                let view = self.nativeView(for: slot)
                let detached = view.window == nil
                let emptyBounds = view.bounds.width < 2 || view.bounds.height < 2
                #if os(iOS)
                let hidden = view.isHidden || view.alpha < 0.01
                #else
                let hidden = view.isHidden || view.alphaValue < 0.01
                #endif
                let layerFailed = view.displayLayer.sampleBufferRenderer.status == .failed
                guard detached || emptyBounds || hidden || layerFailed else { continue }

                let payload: [String: TelemetryValue] = [
                    "reason": .string(reason),
                    "slot": .string(slot.letter),
                    "streams": .int(self.activeChannels.count),
                    "layout": .string(self.activeLayoutTag),
                    "detached": .bool(detached),
                    "empty_bounds": .bool(emptyBounds),
                    "hidden": .bool(hidden),
                    "layer_failed": .bool(layerFailed),
                ]
                Analytics.event("twitch_surface_anomaly", values: payload)
                Telemetry.log(.warn, .live, "twitch.surface.anomaly", data: payload)
                if layerFailed {
                    self.notifyNativeViewReparented(for: slot)
                }
            }
        }
    }

    /// Starts or reconciles 1...4 simultaneous native streams with zero black flash on every surviving channel.
    func playMulti(channels rawChannels: [String]) {
        var seen = Set<String>()
        var normalized: [String] = []
        for raw in rawChannels {
            let safe = TwitchEmbed.safe(raw)
            guard !safe.isEmpty, seen.insert(safe).inserted else { continue }
            normalized.append(safe)
            if normalized.count == PaneItem.maxSimultaneousStreams { break }
        }

        guard !normalized.isEmpty else {
            stop()
            return
        }
        if normalized.count == 1 {
            demoteToSingle(keeping: normalized[0])
            return
        }
        TwitchVODPlayerHost.shared.stop()
        if normalized.count == 2 {
            // If coming down from 3–4 streams where one of the 2 survivors lives in Slot C or D,
            // reconcile via zero-flash slot relocation before handing off to dual-stream mode.
            let hasExtra = extraSlots[.c]?.engine != nil || extraSlots[.d]?.engine != nil
                || extraSlotStates[.c]?.channel != nil || extraSlotStates[.d]?.channel != nil
            if hasExtra {
                reconcileAllSlotsZeroFlash(to: normalized)
                withAudioMixerSyncSuppressed {
                    multiMixer.reset(slotCount: 2, spotlight: .a, animated: false)
                }
                dualMixer.reset(focused: .primary, animated: false)
                #if os(iOS)
                if !isPiPOwningViews, let source = dualPiPSourceView {
                    pipController.setAutoStartFromInline(false)
                    dualPiPController.attach(
                        sourceView: source,
                        primaryView: nativeView,
                        secondaryView: secondaryNativeView,
                        focusedSlot: dualMixer.focusedSlot,
                        layoutMode: dualStageMode
                    )
                }
                #endif
                applyQualityBudget()
                attachedModel?.twitch.updateCombinedChatFocus(focusedChannel)
                syncPiPAndNowPlaying()
                return
            }
            playDual(primary: normalized[0], secondary: normalized[1])
            return
        }

        // 3 or 4 simultaneous streams
        if suspended {
            resumeChannels = normalized
            resumeChannel = normalized[0]
            resumeSecondaryChannel = normalized[1]
            return
        }

        allowAirPlayProbe = false
        if activeMode != .lowLatency {
            destroyWebView()
            fellBackToEmbed = false
            activeMode = .lowLatency
        }

        // Already running this exact list with live engines in every slot: sync mixer/PiP/quality only.
        if activeChannels == normalized {
            let allLive = TwitchStreamSlot.slots(forCount: normalized.count).allSatisfy { engine(for: $0) != nil }
            if allLive {
                applyQualityBudget()
                syncPiPAndNowPlaying()
                attachedModel?.twitch.updateCombinedChatFocus(focusedChannel)
                return
            }
        }

        // Preserve spotlight channel across add/remove transitions when it survives.
        let previousFocusedChannel = focusedChannel
        reconcileAllSlotsZeroFlash(to: normalized)

        let preservedSpotlight: TwitchStreamSlot
        if let prev = previousFocusedChannel, let idx = normalized.firstIndex(of: prev), let slot = TwitchStreamSlot(rawValue: idx) {
            preservedSpotlight = slot
        } else {
            preservedSpotlight = .a
        }

        multiMixer.configure(slotCount: normalized.count, spotlight: preservedSpotlight, animated: false)
        // Mirror spotlight into dualMixer if it maps to A/B so any dual-facing observer stays consistent.
        if let ds = preservedSpotlight.dualSlot {
            dualMixer.reset(focused: ds, animated: false)
        }

        #if os(iOS)
        if !isPiPOwningViews {
            dualPiPController.detach()
            pipController.attach(to: nativeView(for: multiMixer.spotlightSlot).displayLayer)
        }
        #endif

        applyQualityBudget()
        syncClipRecorderTap()
        if isMinimizedBarMode {
            applyMinimizedBarSlotGating()
        }
        attachedModel?.twitch.updateCombinedChatFocus(focusedChannel)
        syncPiPAndNowPlaying()
        scheduleSurfaceHealthCheck(reason: "multi_start")
        Breadcrumbs.add("twitch.multi.start", ["count": .int(normalized.count)])
    }

    /// Reconciles slots `.a`...`.d` against `targetChannels` (2...4 unique safe logins) without dropping frames
    /// on any surviving channel, regardless of which slot it previously occupied.
    private func reconcileAllSlotsZeroFlash(to targetChannels: [String]) {
        struct LiveSlotSnapshot {
            let channel: String
            let view: TwitchNativeVideoView?
            let engine: TwitchNativeEngine
            let state: TwitchSlotState
            let manualQuality: Bool
        }

        var liveByChannel: [String: LiveSlotSnapshot] = [:]
        if let ch = channel, let eng = nativeEngine, !isOffline, !hasPlaybackError {
            liveByChannel[ch] = LiveSlotSnapshot(
                channel: ch,
                view: madeNative,
                engine: eng,
                state: slotState(for: .a, includeDelay: true),
                manualQuality: manualQualityOverrides.contains(.a)
            )
        }
        if let ch = secondaryChannel, let eng = secondaryNativeEngine, !secondaryIsOffline, !secondaryHasPlaybackError {
            liveByChannel[ch] = LiveSlotSnapshot(
                channel: ch,
                view: madeSecondaryNative,
                engine: eng,
                state: slotState(for: .b, includeDelay: true),
                manualQuality: manualQualityOverrides.contains(.b)
            )
        }
        for slot in [TwitchStreamSlot.c, .d] {
            if let runtime = extraSlots[slot], let ch = runtime.channel, let eng = runtime.engine,
               !(extraSlotStates[slot]?.isOffline ?? false),
               !(extraSlotStates[slot]?.hasPlaybackError ?? false) {
                liveByChannel[ch] = LiveSlotSnapshot(
                    channel: ch,
                    view: runtime.madeView,
                    engine: eng,
                    state: slotState(for: slot, includeDelay: true),
                    manualQuality: manualQualityOverrides.contains(slot)
                )
            }
        }

        let targetSet = Set(targetChannels)

        // Stop engines whose channels are leaving the active set (cancelling their event streams first).
        for (ch, snap) in liveByChannel where !targetSet.contains(ch) {
            let eng = snap.engine
            Task { await eng.stop() }
        }
        // Also cancel any in-flight event streams/tasks from old slot assignments; surviving engines will be rebound.
        nativeSessionID &+= 1
        nativeEventContinuation?.finish()
        nativeEventContinuation = nil
        nativeEventTask?.cancel()
        nativeEventTask = nil
        secondaryNativeSessionID &+= 1
        secondaryNativeEventContinuation?.finish()
        secondaryNativeEventContinuation = nil
        secondaryNativeEventTask?.cancel()
        secondaryNativeEventTask = nil
        for slot in [TwitchStreamSlot.c, .d] {
            if let runtime = extraSlots[slot] {
                runtime.sessionID &+= 1
                runtime.eventContinuation?.finish()
                runtime.eventContinuation = nil
                runtime.eventTask?.cancel()
                runtime.eventTask = nil
            }
        }

        var nextManualOverrides: Set<TwitchStreamSlot> = []
        var slotsToStart: [(TwitchStreamSlot, String)] = []

        // Clear all slot bindings before re-seating so no two slots ever alias the same view or engine.
        channel = nil
        secondaryChannel = nil
        madeNative = nil
        nativeEngine = nil
        madeSecondaryNative = nil
        secondaryNativeEngine = nil
        for slot in [TwitchStreamSlot.c, .d] {
            let runtime = extraSlotRuntime(for: slot)
            runtime.channel = nil
            runtime.madeView = nil
            runtime.engine = nil
            extraSlotStates[slot] = nil
            extraSlotDelays[slot] = nil
        }

        for (idx, ch) in targetChannels.enumerated() {
            guard let slot = TwitchStreamSlot(rawValue: idx) else { break }
            if let snap = liveByChannel[ch] {
                if snap.manualQuality {
                    nextManualOverrides.insert(slot)
                }
                seatLiveSlot(slot, channel: ch, view: snap.view, engine: snap.engine, state: snap.state)
            } else {
                assignFreshSlotChannel(slot, channel: ch)
                slotsToStart.append((slot, ch))
            }
        }

        manualQualityOverrides = nextManualOverrides
        hasManualQualityOverrides = !nextManualOverrides.isEmpty
        activeChannels = targetChannels
        syncSystemResourceBudgets(streamCount: targetChannels.count)

        for (slot, ch) in slotsToStart {
            startNative(channel: ch, in: slot)
        }
    }

    private func seatLiveSlot(
        _ slot: TwitchStreamSlot,
        channel ch: String,
        view: TwitchNativeVideoView?,
        engine: TwitchNativeEngine,
        state: TwitchSlotState
    ) {
        switch slot {
        case .a:
            channel = ch
            madeNative = view
            nativeEngine = engine
            delay = state.delay
            bestDelay = state.delay
            isPlaying = state.isPlaying
            isLoading = state.isLoading
            isBuffering = state.isBuffering
            isOffline = state.isOffline
            hasPlaybackError = state.hasPlaybackError
            variants = state.variants
            selectedVariantID = state.selectedVariantID
            rebindPrimaryEventStream(for: engine)
        case .b:
            secondaryChannel = ch
            madeSecondaryNative = view
            secondaryNativeEngine = engine
            secondaryDelay = state.delay
            secondaryIsPlaying = state.isPlaying
            secondaryIsLoading = state.isLoading
            secondaryIsBuffering = state.isBuffering
            secondaryIsOffline = state.isOffline
            secondaryHasPlaybackError = state.hasPlaybackError
            secondaryVariants = state.variants
            secondarySelectedVariantID = state.selectedVariantID
            rebindSecondaryEventStream(for: engine)
        case .c, .d:
            let runtime = extraSlotRuntime(for: slot)
            runtime.channel = ch
            runtime.madeView = view
            runtime.engine = engine
            extraSlotDelays[slot] = state.delay
            var nextState = state
            nextState.channel = ch
            nextState.delay = nil
            extraSlotStates[slot] = nextState
            rebindExtraEventStream(for: engine, slot: slot)
        }
    }

    private func assignFreshSlotChannel(_ slot: TwitchStreamSlot, channel ch: String) {
        switch slot {
        case .a:
            channel = ch
            resolvedMasterURL = nil
            reset()
        case .b:
            secondaryChannel = ch
            resetSecondary()
        case .c, .d:
            let runtime = extraSlotRuntime(for: slot)
            runtime.channel = ch
            extraSlotStates[slot] = TwitchSlotState(channel: ch)
        }
    }

    private func startNative(channel ch: String, in slot: TwitchStreamSlot) {
        switch slot {
        case .a:
            startNative(ch)
        case .b:
            startSecondaryNative(ch)
        case .c, .d:
            startExtraNative(ch, slot: slot)
        }
    }

    /// Restarts native playback for a single slot after a playback error without disturbing other slots.
    func retrySlot(_ slot: TwitchStreamSlot) {
        guard activeMode == .lowLatency, let ch = channel(for: slot) else { return }
        Breadcrumbs.add("twitch.slot.retry", [
            "slot": .string(slot.letter),
            "streams": .int(activeChannels.count),
        ])
        switch slot {
        case .a:
            hasPlaybackError = false
            isOffline = false
            startNative(ch)
        case .b:
            secondaryHasPlaybackError = false
            secondaryIsOffline = false
            startSecondaryNative(ch)
        case .c, .d:
            var st = extraSlotStates[slot] ?? TwitchSlotState(channel: ch)
            st.hasPlaybackError = false
            st.isOffline = false
            extraSlotStates[slot] = st
            startExtraNative(ch, slot: slot)
        }
    }

    /// Starts or promotes into dual-stream mode (`primary` in Slot A + `secondary` in Slot B).
    /// Keeps any already-running stream's `TwitchNativeEngine` and `AVSampleBufferDisplayLayer` alive with zero black flash.
    func playDual(primary rawPrimary: String, secondary rawSecondary: String) {
        let p = TwitchEmbed.safe(rawPrimary)
        let s = TwitchEmbed.safe(rawSecondary)
        guard !p.isEmpty, !s.isEmpty else { return }
        if p == s {
            demoteToSingle(keeping: p)
            return
        }
        if suspended {
            resumeChannel = p
            resumeSecondaryChannel = s
            resumeChannels = [p, s]
            return
        }

        TwitchVODPlayerHost.shared.stop()

        // Stop any extra slots (C/D) if transitioning down to 2 streams.
        stopExtraNative(slot: .c)
        stopExtraNative(slot: .d)

        // Disable the 3rd parallel AirPlay HLS probe whenever dual-stream is active.
        allowAirPlayProbe = false

        // Dual-stream always runs on the native low-latency engine pair.
        if activeMode != .lowLatency {
            destroyWebView()
            fellBackToEmbed = false
            activeMode = .lowLatency
        }

        // Already running this exact pair: just sync mixer/PiP/Now Playing.
        if self.channel == p, self.secondaryChannel == s, nativeEngine != nil, secondaryNativeEngine != nil {
            activeChannels = [p, s]
            syncSystemResourceBudgets(streamCount: 2)
            syncPiPAndNowPlaying()
            attachedModel?.twitch.updateCombinedChatFocus(focusedChannel)
            return
        }

        // Zero-flash slot swap if the requested pair is simply reversed.
        if self.channel == s, self.secondaryChannel == p, nativeEngine != nil, secondaryNativeEngine != nil {
            swapPrimaryAndSecondarySlots()
            activeChannels = [p, s]
            syncSystemResourceBudgets(streamCount: 2)
            dualMixer.reset(focused: .primary, animated: true)
            attachedModel?.twitch.updateCombinedChatFocus(focusedChannel)
            syncPiPAndNowPlaying()
            return
        }

        // Zero-flash promotion: if the requested primary is currently in Slot B, promote Slot B -> Slot A first.
        if self.secondaryChannel == p, self.channel != p, secondaryNativeEngine != nil {
            swapPrimaryAndSecondarySlots()
        }

        let primaryAlreadyLive = (self.channel == p && nativeEngine != nil && !isOffline && !hasPlaybackError)
        let secondaryAlreadyLive = (self.secondaryChannel == s && secondaryNativeEngine != nil && !secondaryIsOffline && !secondaryHasPlaybackError)

        self.channel = p
        self.secondaryChannel = s
        self.activeChannels = [p, s]
        syncSystemResourceBudgets(streamCount: 2)

        // Reset mixer to follow-focus on primary (A = 1.0, B = 0.0) without clicking primary audio.
        withAudioMixerSyncSuppressed {
            multiMixer.reset(slotCount: 2, spotlight: .a, animated: false)
        }
        dualMixer.reset(focused: .primary, animated: false)

        if !primaryAlreadyLive {
            resolvedMasterURL = nil
            reset()
            startNative(p)
        } else {
            // Keep Slot A alive with zero black flash; simply ensure its gain matches the mixer.
            let engine = nativeEngine
            let gain = isEffectivelyMuted ? Float(0) : dualMixer.gains.primary
            Task {
                await engine?.rampVolume(to: gain, duration: .seconds(0.08), curve: .equalPower, updateMuteOnEndpoints: true)
            }
        }

        if !secondaryAlreadyLive {
            resetSecondary()
            startSecondaryNative(s)
        } else {
            dualMixer.syncToTarget(animated: false)
        }

        #if os(iOS)
        if !isPiPOwningViews, let source = dualPiPSourceView {
            pipController.setAutoStartFromInline(false)
            dualPiPController.attach(
                sourceView: source,
                primaryView: nativeView,
                secondaryView: secondaryNativeView,
                focusedSlot: dualMixer.focusedSlot,
                layoutMode: dualStageMode
            )
        }
        #endif

        applyQualityBudget()
        syncClipRecorderTap()
        if isMinimizedBarMode {
            applyMinimizedBarSlotGating()
        }
        attachedModel?.twitch.updateCombinedChatFocus(focusedChannel)
        syncPiPAndNowPlaying()
        Breadcrumbs.add("twitch.dual.start", ["primary_kept": .bool(primaryAlreadyLive)])
    }

    /// Demotes dual/multi-stream mode down to a single stream, preserving the surviving stream's live engine and
    /// `AVSampleBufferDisplayLayer` with zero black flash (even when keeping Slot B, C, or D!).
    func demoteToSingle(keeping rawChannel: String) {
        let keep = TwitchEmbed.safe(rawChannel)
        guard !keep.isEmpty else { return }

        // If keeping Slot B, C, or D, promote that surviving slot -> Slot A in place without dropping a frame.
        if self.channel != keep {
            if self.secondaryChannel == keep, secondaryNativeEngine != nil {
                swapPrimaryAndSecondarySlots()
            } else if let survivingExtra = [TwitchStreamSlot.c, .d].first(where: { extraSlots[$0]?.channel == keep && extraSlots[$0]?.engine != nil }) {
                promoteExtraSlotToPrimary(survivingExtra)
            }
        }

        clearThermalThrottling(restoreVariant: false)
        extremeDecoderSuspendedSlots.removeAll()
        extremeAudioOnlyPreVariants.removeAll()
        manualQualityOverrides.removeAll()
        hasManualQualityOverrides = false
        dualMixer.handleForegrounded()
        multiMixer.handleForegrounded()
        stopSecondaryNative()
        stopExtraNative(slot: .c)
        stopExtraNative(slot: .d)
        secondaryChannel = nil
        resetSecondary()
        allowAirPlayProbe = true
        activeChannels = [keep]
        syncSystemResourceBudgets(streamCount: 1)

        #if os(iOS)
        // Guard: switch dual -> single PiP controller strictly while PiP is inactive.
        if !isPiPOwningViews {
            dualPiPController.detach()
            pipController.attach(to: nativeView.displayLayer)
        }
        #endif

        if self.channel == keep, nativeEngine != nil {
            // Surviving stream stays live with zero flash; ramp audio back to full unmuted gain (unless user muted or suppressed).
            let engine = nativeEngine
            let targetGain: Float = isEffectivelyMuted ? 0.0 : 1.0
            let videoOn = !isInBackground || isPiPOwningViews
            Task {
                await engine?.setPaused(userPaused)
                await engine?.setVideoOutputEnabled(videoOn)
                await engine?.rampVolume(to: targetGain, duration: .seconds(0.16), curve: .equalPower, updateMuteOnEndpoints: true)
            }
            applyQualityBudget()
            syncClipRecorderTap()
            if isMinimizedBarMode {
                applyMinimizedBarSlotGating()
            }
            syncPiPAndNowPlaying()
            Breadcrumbs.add("twitch.dual.demote", ["kept_live": .bool(true)])
        } else {
            self.channel = keep
            resolvedMasterURL = nil
            reset()
            startActive(keep)
            Breadcrumbs.add("twitch.dual.demote", ["kept_live": .bool(false)])
        }
    }

    private func promoteExtraSlotToPrimary(_ slot: TwitchStreamSlot) {
        guard let runtime = extraSlots[slot], let ch = runtime.channel, let eng = runtime.engine else { return }
        let oldPrimaryEngine = nativeEngine
        nativeSessionID &+= 1
        nativeEventContinuation?.finish()
        nativeEventContinuation = nil
        nativeEventTask?.cancel()
        nativeEventTask = nil
        if let oldPrimaryEngine {
            Task { await oldPrimaryEngine.stop() }
        }

        let state = slotState(for: slot, includeDelay: true)
        let view = runtime.madeView
        runtime.channel = nil
        runtime.madeView = nil
        runtime.engine = nil
        runtime.sessionID &+= 1
        runtime.eventContinuation?.finish()
        runtime.eventContinuation = nil
        runtime.eventTask?.cancel()
        runtime.eventTask = nil
        extraSlotStates[slot] = nil
        extraSlotDelays[slot] = nil

        seatLiveSlot(.a, channel: ch, view: view, engine: eng, state: state)
    }

    // MARK: dual & multi-stream focus, audio mixer target & quality budgeting

    func holds(_ id: UUID) -> Bool {
        holder == id
    }

    func toggleDualStageMode() {
        dualStageMode = dualStageMode.toggled
    }

    func toggleMultiStageMode() {
        multiStageMode = multiStageMode.toggled
    }

    func setDualStageMode(_ mode: TwitchDualStageMode) {
        dualStageMode = mode
    }

    func setMultiStageMode(_ mode: TwitchMultiStageMode) {
        multiStageMode = mode
    }

    /// Sets the active visual layout preset across 2, 3, or 4 simultaneous streams.
    func setStageLayoutMode(_ mode: TwitchMultiStageMode) {
        if activeChannels.count >= 3 {
            multiStageMode = mode
        } else {
            dualStageMode = mode.dualStageMode
        }
    }

    private func withAudioMixerSyncSuppressed(_ body: () -> Void) {
        let wasSyncing = isSyncingAudioMixers
        isSyncingAudioMixers = true
        defer { isSyncingAudioMixers = wasSyncing }
        body()
    }

    /// Mirrors `dualMixer` state into `multiMixer` when 2 streams are active so opening the
    /// per-stream granular audio mixer always reflects the live `A · Mix · B` balance and focus.
    private func syncMultiMixerFromDual(scrubbing: Bool = false) {
        guard activeChannels.count == 2 else { return }
        withAudioMixerSyncSuppressed {
            let focusSlot = dualMixer.focusedSlot.streamSlot
            if multiMixer.activeSlots != [.a, .b] {
                multiMixer.configure(slotCount: 2, spotlight: focusSlot, animated: false)
            } else if multiMixer.spotlightSlot != focusSlot {
                multiMixer.setSpotlight(focusSlot, animated: false)
            }
            if !dualMixer.isPinned {
                multiMixer.unpin(animated: false)
            } else if abs(dualMixer.balance - 0.5) < 0.01 {
                multiMixer.mixAllEqually(animated: false)
            } else {
                multiMixer.setDualBalance(dualMixer.balance, scrubbing: scrubbing)
            }
        }
    }

    /// Mirrors `multiMixer` granular slider/preset state into `dualMixer` when 2 streams are active
    /// so the `A · Mix · B` crossfader thumb, pin badge, and speaker badges stay continuously in sync.
    private func syncDualMixerFromMulti(gains: [TwitchStreamSlot: Float]) {
        guard activeChannels.count == 2 else { return }
        withAudioMixerSyncSuppressed {
            let focusDual = multiMixer.spotlightSlot.dualSlot ?? .primary
            switch multiMixer.mode {
            case .followSpotlight:
                dualMixer.setFocus(focusDual, animated: false)
                dualMixer.unpin(animated: false)
            case .pinned(.a):
                dualMixer.selectPreset(.primary, animated: false)
            case .pinned(.b):
                dualMixer.selectPreset(.secondary, animated: false)
            case .pinned, .multi:
                let gA = max(0, gains[.a] ?? 0)
                let gB = max(0, gains[.b] ?? 0)
                if gA <= 0.001 && gB <= 0.001 {
                    dualMixer.scrubBalance(to: 0.5)
                } else {
                    let balance = Double(atan2(gB, gA)) / (.pi / 2.0)
                    dualMixer.scrubBalance(to: balance)
                }
            }
        }
    }

    func setSpotlight(_ slot: TwitchStreamSlot) {
        if activeChannels.count == 2, let dual = slot.dualSlot {
            setDualFocus(dual)
            return
        }
        guard activeChannels.count >= 3, slot.rawValue < activeChannels.count else { return }
        multiMixer.setSpotlight(slot, animated: true)
        attachedModel?.twitch.updateCombinedChatFocus(focusedChannel)
        applyQualityBudget()
        if isMinimizedBarMode {
            applyMinimizedBarSlotGating()
        }
        syncPiPAndNowPlaying()
        Breadcrumbs.add("twitch.stage.spotlight", [
            "slot": .string(slot.letter),
            "streams": .int(activeChannels.count),
        ])
        scheduleSurfaceHealthCheck(reason: "spotlight")
    }

    func cycleSpotlight(forward: Bool = true) {
        if activeChannels.count == 2 {
            swapDualFocus()
            return
        }
        guard activeChannels.count >= 3 else { return }
        let next = forward
            ? multiMixer.spotlightSlot.next(inCount: activeChannels.count)
            : multiMixer.spotlightSlot.previous(inCount: activeChannels.count)
        setSpotlight(next)
    }

    func setDualFocus(_ slot: TwitchDualSlot) {
        guard activeChannels.count == 2 else { return }
        dualMixer.setFocus(slot, animated: true)
        withAudioMixerSyncSuppressed {
            if multiMixer.activeSlots != [.a, .b] {
                multiMixer.configure(slotCount: 2, spotlight: slot.streamSlot, animated: false)
            } else {
                multiMixer.setSpotlight(slot.streamSlot, animated: false)
            }
        }
        attachedModel?.twitch.updateCombinedChatFocus(focusedChannel)
        syncDualPiPLayout()
        syncNowPlaying()
        applyQualityBudget()
        if isMinimizedBarMode {
            applyMinimizedBarSlotGating()
        }
        Breadcrumbs.add("twitch.stage.focus", ["slot": .string(slot.rawValue)])
        scheduleSurfaceHealthCheck(reason: "dual_focus")
    }

    func swapDualFocus() {
        if activeChannels.count >= 3 {
            cycleSpotlight(forward: true)
            return
        }
        setDualFocus(dualMixer.focusedSlot.other)
    }

    /// Invoked by Lock Screen / Control Center next/previous track buttons to swap audio focus A <-> B.
    func swapDualAudioFocusFromRemote() {
        guard isDualStream else { return }
        if activeChannels.count >= 3 {
            cycleAudioFocusFromRemote(forward: true)
            return
        }
        dualMixer.swapAudioFocusForRemoteCommand(animated: true)
        attachedModel?.twitch.updateCombinedChatFocus(focusedChannel)
        syncDualPiPLayout()
        syncNowPlaying()
        Breadcrumbs.add("twitch.dual.remote_swap", ["focused": .string(dualMixer.focusedSlot.rawValue)])
    }

    /// Invoked by Lock Screen / Control Center next/previous track buttons in 3–4 stream mode.
    func cycleAudioFocusFromRemote(forward: Bool) {
        guard activeChannels.count >= 3 else {
            swapDualAudioFocusFromRemote()
            return
        }
        multiMixer.cycleAudioFocusForRemoteCommand(forward: forward, animated: true)
        attachedModel?.twitch.updateCombinedChatFocus(focusedChannel)
        syncNowPlaying()
        Breadcrumbs.add("twitch.multi.remote_cycle", ["spotlight": .string(multiMixer.spotlightSlot.letter)])
    }

    func applyDualAudioRamp(
        primaryGain: Float,
        secondaryGain: Float,
        duration: TimeInterval,
        curve: TwitchVolumeRampCurve,
        updateMuteOnEndpoints: Bool
    ) {
        guard !isSyncingAudioMixers else { return }
        guard activeChannels.count <= 2 else { return }
        let pGain: Float = isEffectivelyMuted ? 0.0 : primaryGain
        let sGain: Float = isEffectivelyMuted ? 0.0 : secondaryGain
        let rampDuration: Duration = .seconds(max(0, duration))
        let primaryEngine = nativeEngine
        let secondaryEngine = secondaryNativeEngine
        Task {
            async let p: Void = {
                if let primaryEngine {
                    await primaryEngine.rampVolume(
                        to: pGain,
                        duration: rampDuration,
                        curve: curve,
                        updateMuteOnEndpoints: updateMuteOnEndpoints
                    )
                }
            }()
            async let s: Void = {
                if let secondaryEngine {
                    await secondaryEngine.rampVolume(
                        to: sGain,
                        duration: rampDuration,
                        curve: curve,
                        updateMuteOnEndpoints: updateMuteOnEndpoints
                    )
                }
            }()
            _ = await (p, s)
        }
        syncMultiMixerFromDual(scrubbing: duration <= TwitchDualAudioMixer.scrubRampDuration + 0.01)
        if powerPolicy.singleVideoDecoderOnly && activeChannels.count > 1 {
            applyExtremeSingleDecoderGate()
        }
        syncNowPlaying()
    }

    func setDualSlotSuspended(_ slot: TwitchDualSlot, suspended: Bool) {
        guard activeChannels.count <= 2 else { return }
        setMultiSlotSuspended(slot == .primary ? .a : .b, suspended: suspended)
    }

    func applyMultiAudioRamp(
        gains: [TwitchStreamSlot: Float],
        duration: TimeInterval,
        curve: TwitchVolumeRampCurve,
        updateMuteOnEndpoints: Bool
    ) {
        guard !isSyncingAudioMixers else { return }
        guard activeChannels.count >= 2 else { return }
        let rampDuration: Duration = .seconds(max(0, duration))
        let pairs: [(TwitchNativeEngine, Float)] = TwitchStreamSlot.slots(forCount: activeChannels.count).compactMap { slot in
            guard let eng = engine(for: slot) else { return nil }
            let target: Float = isEffectivelyMuted ? 0.0 : (gains[slot] ?? 0.0)
            return (eng, target)
        }
        Task {
            await withTaskGroup(of: Void.self) { group in
                for (eng, gain) in pairs {
                    group.addTask {
                        await eng.rampVolume(
                            to: gain,
                            duration: rampDuration,
                            curve: curve,
                            updateMuteOnEndpoints: updateMuteOnEndpoints
                        )
                    }
                }
            }
        }
        if activeChannels.count == 2 {
            syncDualMixerFromMulti(gains: gains)
        }
        if powerPolicy.singleVideoDecoderOnly && activeChannels.count > 1 {
            applyExtremeSingleDecoderGate()
        }
        syncNowPlaying()
    }

    func setMultiSlotSuspended(_ slot: TwitchStreamSlot, suspended: Bool) {
        guard let engine = engine(for: slot) else { return }
        let allowVideo = !suspended && (!isInBackground || isPiPActive || hasPiPClaim)
        let shouldPause = suspended || userPaused
        Task {
            await engine.setVideoOutputEnabled(allowVideo)
            await engine.setPaused(shouldPause)
        }
        Breadcrumbs.add("twitch.dual.lock_suspend", [
            "slot": .string(slot.letter),
            "suspended": .bool(suspended),
        ])
    }

    /// Selects quality variant for a specific slot in dual-stream mode.
    func selectVariant(_ id: String, for slot: TwitchDualSlot) {
        selectVariant(id, for: slot == .primary ? TwitchStreamSlot.a : .b)
    }

    /// Selects quality variant for any stream slot (`.a`...`.d`), recording a manual override until reset or channel change.
    func selectVariant(_ id: String, for slot: TwitchStreamSlot) {
        guard activeMode == .lowLatency else { return }
        manualQualityOverrides.insert(slot)
        hasManualQualityOverrides = true
        preBudgetVariantIDs.removeValue(forKey: slot)
        preBackgroundVariantIDs.removeValue(forKey: slot)
        preBarVariantIDs.removeValue(forKey: slot)
        prePiPVariantIDs.removeValue(forKey: slot)
        extremeAudioOnlyPreVariants.removeValue(forKey: slot)
        switch slot {
        case .a:
            if activeChannels.count <= 1 {
                selectVariant(id)
                return
            }
            selectedVariantID = id
            let eng = nativeEngine
            Task { await eng?.selectVariant(id: id) }
        case .b:
            secondarySelectedVariantID = id
            let eng = secondaryNativeEngine
            Task { await eng?.selectVariant(id: id) }
        case .c, .d:
            var st = extraSlotStates[slot] ?? TwitchSlotState(channel: extraSlots[slot]?.channel)
            st.selectedVariantID = id
            extraSlotStates[slot] = st
            let eng = extraSlots[slot]?.engine
            Task { await eng?.selectVariant(id: id) }
        }
    }

    /// Clears all manual per-slot quality overrides and re-applies automatic stream-count, thermal, and Low Power Mode budgeting.
    func resetAutoQuality() {
        manualQualityOverrides.removeAll()
        hasManualQualityOverrides = false
        applyQualityBudget()
    }

    /// Swaps Slot A and Slot B engines, views, and metadata in place with zero frame drop.
    private func swapPrimaryAndSecondarySlots() {
        swap(&channel, &secondaryChannel)
        swap(&madeNative, &madeSecondaryNative)
        swap(&nativeEngine, &secondaryNativeEngine)
        swap(&nativeLifecycleTask, &secondaryNativeLifecycleTask)
        swap(&delay, &secondaryDelay)
        swap(&isPlaying, &secondaryIsPlaying)
        swap(&isLoading, &secondaryIsLoading)
        swap(&isBuffering, &secondaryIsBuffering)
        swap(&isOffline, &secondaryIsOffline)
        swap(&hasPlaybackError, &secondaryHasPlaybackError)
        swap(&variants, &secondaryVariants)
        swap(&selectedVariantID, &secondarySelectedVariantID)
        bestDelay = delay

        // Rebind FIFO event streams to the swapped slots without stopping or flushing either engine.
        if let primary = nativeEngine {
            rebindPrimaryEventStream(for: primary)
        }
        if let secondary = secondaryNativeEngine {
            rebindSecondaryEventStream(for: secondary)
        }
    }

    private func rebindPrimaryEventStream(for engine: TwitchNativeEngine) {
        nativeSessionID &+= 1
        let sessionID = nativeSessionID
        nativeEventContinuation?.finish()
        nativeEventTask?.cancel()
        let (stream, continuation) = AsyncStream.makeStream(of: TwitchNativeEvent.self)
        nativeEventContinuation = continuation
        nativeEventTask = Task { [weak self] in
            for await event in stream {
                guard let self, !Task.isCancelled else { break }
                self.receiveNative(event, sessionID: sessionID)
            }
        }
        Task {
            await engine.setEventHandler { event in
                continuation.yield(event)
            }
        }
    }

    private func rebindSecondaryEventStream(for engine: TwitchNativeEngine) {
        secondaryNativeSessionID &+= 1
        let sessionID = secondaryNativeSessionID
        secondaryNativeEventContinuation?.finish()
        secondaryNativeEventTask?.cancel()
        let (stream, continuation) = AsyncStream.makeStream(of: TwitchNativeEvent.self)
        secondaryNativeEventContinuation = continuation
        secondaryNativeEventTask = Task { [weak self] in
            for await event in stream {
                guard let self, !Task.isCancelled else { break }
                self.receiveSecondaryNative(event, sessionID: sessionID)
            }
        }
        Task {
            await engine.setEventHandler { event in
                continuation.yield(event)
            }
        }
    }

    private func rebindExtraEventStream(for engine: TwitchNativeEngine, slot: TwitchStreamSlot) {
        let runtime = extraSlotRuntime(for: slot)
        runtime.sessionID &+= 1
        let sessionID = runtime.sessionID
        runtime.eventContinuation?.finish()
        runtime.eventTask?.cancel()
        let (stream, continuation) = AsyncStream.makeStream(of: TwitchNativeEvent.self)
        runtime.eventContinuation = continuation
        runtime.eventTask = Task { [weak self] in
            for await event in stream {
                guard let self, !Task.isCancelled else { break }
                self.receiveExtraNative(event, slot: slot, sessionID: sessionID)
            }
        }
        Task {
            await engine.setEventHandler { event in
                continuation.yield(event)
            }
        }
    }

    /// Minimized `.bar` presentation mode: disables display-sleep prevention, caps the visible thumbnail slot to
    /// `audio_only` (in `.extreme`) or `≤ 360p30`, and turns off video decoding on hidden companion slots.
    func setMinimizedBarMode(_ minimized: Bool) {
        guard isMinimizedBarMode != minimized else { return }
        isMinimizedBarMode = minimized
        applyDisplaySleepPolicy()
        if minimized {
            applyMinimizedBarSlotGating()
        } else {
            restoreMinimizedBarVariantsAndVideo()
        }
    }

    /// While the Mac panel is showing all active video, the inline mini-player is just a placeholder.
    private var limitsVideoToBar: Bool {
        #if os(macOS)
        isMinimizedBarMode && !isPiPOwningViews
        #else
        isMinimizedBarMode
        #endif
    }

    private func applyDisplaySleepPolicy() {
        let preventSleep = !limitsVideoToBar
        madeNative?.displayLayer.preventsDisplaySleepDuringVideoPlayback = preventSleep
        madeSecondaryNative?.displayLayer.preventsDisplaySleepDuringVideoPlayback = preventSleep
        for slot in [TwitchStreamSlot.c, .d] {
            extraSlots[slot]?.madeView?.displayLayer.preventsDisplaySleepDuringVideoPlayback = preventSleep
        }
    }

    private var visibleBarSlot: TwitchStreamSlot {
        if activeChannels.count >= 3 { return multiMixer.spotlightSlot }
        if isDualStream { return dualMixer.focusedSlot.streamSlot }
        return .a
    }

    private func applyMinimizedBarSlotGating() {
        guard isMinimizedBarMode, activeMode == .lowLatency, !activeChannels.isEmpty,
              !isPiPOwningViews, !isInBackground else { return }
        let visible = visibleBarSlot
        let activeSlots = TwitchStreamSlot.slots(forCount: activeChannels.count)

        for slot in activeSlots {
            guard let eng = engine(for: slot) else { continue }
            if slot != visible {
                // Hidden companion slot in mini-bar: disable video output so only the visible thumb decodes.
                Task { await eng.setVideoOutputEnabled(false) }
                continue
            }
            let allowVideo = !extremeDecoderSuspendedSlots.contains(slot)
            Task { await eng.setVideoOutputEnabled(allowVideo) }

            guard !manualQualityOverrides.contains(slot),
                  preBackgroundVariantIDs[slot] == nil,
                  pipQualityCapHeight == nil else { continue }
            let st = slotState(for: slot)
            guard !st.isOffline, !st.hasPlaybackError, !st.variants.isEmpty,
                  st.selectedVariant?.isAudioOnly != true else { continue }

            let target: TwitchVariant?
            if powerPolicy.isExtreme, let audio = st.variants.first(where: \.isAudioOnly) {
                target = audio
            } else {
                target = TwitchQualityBudgetPolicy.preferredVariant(
                    from: st.variants,
                    maxHeight: 360,
                    preferLowerFrameRate: true
                )
            }
            if let target, target.id != st.selectedVariantID {
                if preBarVariantIDs[slot] == nil, let prev = st.selectedVariantID {
                    preBarVariantIDs[slot] = prev
                }
                applyBudgetVariant(target.id, to: slot)
            }
        }
    }

    private func restoreMinimizedBarVariantsAndVideo() {
        let saved = preBarVariantIDs
        preBarVariantIDs.removeAll()
        let count = activeChannels.count
        if count >= 1 && activeMode == .lowLatency {
            for (slot, previousID) in saved {
                guard slot.rawValue < count,
                      !manualQualityOverrides.contains(slot),
                      preBackgroundVariantIDs[slot] == nil,
                      pipQualityCapHeight == nil else { continue }
                let st = slotState(for: slot)
                guard !st.isOffline, !st.hasPlaybackError,
                      st.variants.contains(where: { $0.id == previousID }),
                      st.selectedVariantID != previousID else { continue }
                applyBudgetVariant(previousID, to: slot)
            }
            restoreForegroundVideoOutputs()
            applyQualityBudget(allowImmediateRestore: true)
        }
    }

    /// Caps active PiP stream(s) to `maxHeight` (e.g. `480p30`) while Picture-in-Picture is active and restores on exit.
    private func setPiPQualityCap(maxHeight: Int?) {
        guard pipQualityCapHeight != maxHeight else { return }
        pipQualityCapHeight = maxHeight
        let count = activeChannels.count
        guard count >= 1, activeMode == .lowLatency else {
            prePiPVariantIDs.removeAll()
            return
        }

        if let cap = maxHeight {
            let pipSlots: [TwitchStreamSlot] = count >= 3
                ? [multiMixer.spotlightSlot]
                : TwitchStreamSlot.slots(forCount: count)
            for slot in pipSlots {
                guard !manualQualityOverrides.contains(slot),
                      preBackgroundVariantIDs[slot] == nil else { continue }
                let st = slotState(for: slot)
                guard !st.isOffline, !st.hasPlaybackError, !st.variants.isEmpty,
                      st.selectedVariant?.isAudioOnly != true else { continue }
                guard let target = TwitchQualityBudgetPolicy.preferredVariant(
                    from: st.variants,
                    maxHeight: cap,
                    preferLowerFrameRate: true
                ), target.id != st.selectedVariantID else { continue }
                // Only step down (or keep lower height) if current variant exceeds cap or 30fps.
                let curH = st.selectedVariant?.height ?? Int.max
                let curFPS = st.selectedVariant?.frameRate ?? 60
                if curH > cap || curFPS > 35 {
                    if prePiPVariantIDs[slot] == nil, let prev = st.selectedVariantID {
                        prePiPVariantIDs[slot] = prev
                    }
                    applyBudgetVariant(target.id, to: slot)
                }
            }
        } else {
            let saved = prePiPVariantIDs
            prePiPVariantIDs.removeAll()
            for (slot, previousID) in saved {
                guard slot.rawValue < count,
                      !manualQualityOverrides.contains(slot),
                      preBackgroundVariantIDs[slot] == nil else { continue }
                let st = slotState(for: slot)
                guard !st.isOffline, !st.hasPlaybackError,
                      st.variants.contains(where: { $0.id == previousID }),
                      st.selectedVariantID != previousID else { continue }
                applyBudgetVariant(previousID, to: slot)
            }
            applyQualityBudget(allowImmediateRestore: true)
        }
    }

    private func restoreForegroundVideoOutputs() {
        guard activeMode == .lowLatency, !isInBackground, !isAirPlayingVideo else { return }
        let count = activeChannels.count
        guard count >= 1 else { return }
        if limitsVideoToBar {
            applyMinimizedBarSlotGating()
            return
        }
        let mixerSuspended: Set<TwitchStreamSlot> = count >= 3
            ? multiMixer.suspendedSlots
            : (dualMixer.suspendedSlot.map { [$0.streamSlot] } ?? [])
        for slot in TwitchStreamSlot.slots(forCount: count) {
            guard let eng = engine(for: slot) else { continue }
            let isExtremeCompanionAudioOnly = powerPolicy.singleVideoDecoderOnly
                && count > 1
                && extremeAudioOnlyPreVariants[slot] != nil
            let enabled = !mixerSuspended.contains(slot)
                && !extremeDecoderSuspendedSlots.contains(slot)
                && !isExtremeCompanionAudioOnly
            Task { await eng.setVideoOutputEnabled(enabled) }
        }
    }

    /// Enforces `PowerPolicy.singleVideoDecoderOnly` in Extreme Low Power when >1 stream is active:
    /// keeps the spotlight slot decoding video (`480p30`) and switches companions to `audio_only` (when audible)
    /// or paused + video-off (when muted), cleanly restoring when leaving `.extreme`.
    private func applyExtremeSingleDecoderGate() {
        let count = activeChannels.count
        let shouldGate = powerPolicy.singleVideoDecoderOnly && count > 1 && activeMode == .lowLatency && !isInBackground

        if !shouldGate {
            if !extremeDecoderSuspendedSlots.isEmpty {
                let toRestore = extremeDecoderSuspendedSlots
                extremeDecoderSuspendedSlots.removeAll()
                let mixerSuspended: Set<TwitchStreamSlot> = count >= 3
                    ? multiMixer.suspendedSlots
                    : (dualMixer.suspendedSlot.map { [$0.streamSlot] } ?? [])
                for slot in toRestore where slot.rawValue < count && !mixerSuspended.contains(slot) {
                    guard let eng = engine(for: slot) else { continue }
                    let allowVideo = !isInBackground && (!limitsVideoToBar || slot == visibleBarSlot)
                    let paused = userPaused
                    Task {
                        await eng.setVideoOutputEnabled(allowVideo)
                        await eng.setPaused(paused)
                    }
                }
            }
            if !extremeAudioOnlyPreVariants.isEmpty {
                let saved = extremeAudioOnlyPreVariants
                extremeAudioOnlyPreVariants.removeAll()
                for (slot, prevID) in saved where slot.rawValue < count {
                    guard let eng = engine(for: slot) else { continue }
                    let allowVideo = !isInBackground && (!limitsVideoToBar || slot == visibleBarSlot)
                    Task { await eng.setVideoOutputEnabled(allowVideo) }
                    if !manualQualityOverrides.contains(slot), preBackgroundVariantIDs[slot] == nil {
                        let st = slotState(for: slot)
                        if !st.isOffline, !st.hasPlaybackError,
                           st.variants.contains(where: { $0.id == prevID }),
                           st.selectedVariantID != prevID {
                            applyBudgetVariant(prevID, to: slot)
                        }
                    }
                }
            }
            return
        }

        let spotlight: TwitchStreamSlot = count >= 3
            ? multiMixer.spotlightSlot
            : (dualMixer.focusedSlot == .primary ? .a : .b)

        for slot in TwitchStreamSlot.slots(forCount: count) {
            guard let eng = engine(for: slot) else { continue }
            if slot == spotlight {
                // Ensure spotlight decodes video and is active (unless user paused).
                if extremeDecoderSuspendedSlots.remove(slot) != nil {
                    let paused = userPaused
                    Task {
                        await eng.setVideoOutputEnabled(true)
                        await eng.setPaused(paused)
                    }
                } else if extremeAudioOnlyPreVariants[slot] != nil {
                    Task { await eng.setVideoOutputEnabled(true) }
                }
                if let prevID = extremeAudioOnlyPreVariants.removeValue(forKey: slot),
                   !manualQualityOverrides.contains(slot) {
                    let st = slotState(for: slot)
                    if let budgeted = TwitchQualityBudgetPolicy.preferredVariant(
                        from: st.variants,
                        streamCount: count,
                        isSpotlight: true,
                        powerTier: powerPolicy.tier,
                        dualStageMode: dualStageMode
                    ) {
                        if st.selectedVariantID != budgeted.id {
                            applyBudgetVariant(budgeted.id, to: slot)
                        }
                    } else if st.variants.contains(where: { $0.id == prevID }), st.selectedVariantID != prevID {
                        applyBudgetVariant(prevID, to: slot)
                    }
                }
                continue
            }

            // Companion slot in Extreme mode: audio_only if audible, paused + video-off if muted.
            let isAudible: Bool
            if isEffectivelyMuted {
                isAudible = false
            } else if count == 2 {
                isAudible = !multiMixer.audibleSlots.isEmpty
                    && ((slot == .a) ? !dualMixer.gains.primaryMuted : !dualMixer.gains.secondaryMuted)
            } else {
                isAudible = multiMixer.gains.gain(for: slot) > 0.05
            }

            if isAudible {
                if extremeDecoderSuspendedSlots.remove(slot) != nil {
                    let paused = userPaused
                    Task {
                        await eng.setVideoOutputEnabled(false)
                        await eng.setPaused(paused)
                    }
                } else {
                    Task { await eng.setVideoOutputEnabled(false) }
                }
                let st = slotState(for: slot)
                if !st.isOffline, !st.hasPlaybackError,
                   let audioVariant = st.variants.first(where: \.isAudioOnly),
                   st.selectedVariantID != audioVariant.id {
                    if extremeAudioOnlyPreVariants[slot] == nil, let prev = st.selectedVariantID {
                        extremeAudioOnlyPreVariants[slot] = prev
                    }
                    applyBudgetVariant(audioVariant.id, to: slot)
                }
            } else {
                if extremeDecoderSuspendedSlots.insert(slot).inserted {
                    Task {
                        await eng.setVideoOutputEnabled(false)
                        await eng.setPaused(true)
                    }
                }
            }
        }
    }

    /// Applies automatic `PowerTier`-aware quality budgeting across 1–4 streams (including 2-stream Focus+Inset
    /// companion capping, thermal `.fair`/`.serious`/`.critical`, Low Power, and Extreme single-decoder gating)
    /// while respecting per-slot manual overrides and using a 2 s hysteresis before stepping back up.
    private func applyQualityBudget(allowImmediateRestore: Bool = false) {
        let count = activeChannels.count
        guard count >= 1, activeMode == .lowLatency else {
            budgetRestoreTask?.cancel()
            budgetRestoreTask = nil
            preBudgetVariantIDs.removeAll()
            applyExtremeSingleDecoderGate()
            if isThermalThrottled { isThermalThrottled = false }
            thermalThrottledSlot = nil
            return
        }

        applyExtremeSingleDecoderGate()

        let tier = powerPolicy.tier
        let isOverride = powerPolicy.preference == .fullPower
        let thermalActive = !isOverride && (lastThermalShouldThrottle || (tier >= .balanced && AppLifecycle.shared.snapshot.thermal != .nominal))
        let conserve = !isOverride && (tier != .standard || thermalActive)
        let hasFocusInsetCompanionCap = (count == 2 && dualStageMode == .focusInset)
        let needsBudget = conserve || count >= 3 || hasFocusInsetCompanionCap
        let spotlight: TwitchStreamSlot = count >= 3
            ? multiMixer.spotlightSlot
            : (count == 2 ? (dualMixer.focusedSlot == .primary ? .a : .b) : .a)

        if needsBudget {
            budgetRestoreTask?.cancel()
            budgetRestoreTask = nil
            isThermalThrottled = thermalActive
            thermalThrottledSlot = (thermalActive && count == 2) ? dualMixer.focusedSlot.other : nil

            for slot in TwitchStreamSlot.slots(forCount: count) {
                guard !manualQualityOverrides.contains(slot) else { continue }
                guard preBackgroundVariantIDs[slot] == nil else { continue }
                guard preBarVariantIDs[slot] == nil else { continue }
                guard prePiPVariantIDs[slot] == nil else { continue }
                guard !extremeDecoderSuspendedSlots.contains(slot) else { continue }
                guard extremeAudioOnlyPreVariants[slot] == nil else { continue }
                let state = slotState(for: slot)
                guard !state.isOffline, !state.hasPlaybackError, !state.variants.isEmpty else { continue }
                guard state.selectedVariant?.isAudioOnly != true else { continue }
                let isSpot = (slot == spotlight)

                let slotCap = TwitchQualityBudgetPolicy.maxHeight(
                    streamCount: count,
                    isSpotlight: isSpot,
                    powerTier: tier,
                    dualStageMode: dualStageMode
                )
                if slotCap == nil {
                    // Uncapped slot (e.g. hero in 2-stream .focusInset .standard): restore if previously stepped down.
                    if let previousID = preBudgetVariantIDs.removeValue(forKey: slot),
                       state.variants.contains(where: { $0.id == previousID }),
                       state.selectedVariantID != previousID {
                        applyBudgetVariant(previousID, to: slot)
                    }
                    continue
                }

                guard let target = TwitchQualityBudgetPolicy.preferredVariant(
                    from: state.variants,
                    streamCount: count,
                    isSpotlight: isSpot,
                    powerTier: tier,
                    dualStageMode: dualStageMode
                ), target.id != state.selectedVariantID else { continue }

                if preBudgetVariantIDs[slot] == nil, let currentID = state.selectedVariantID {
                    preBudgetVariantIDs[slot] = currentID
                }
                applyBudgetVariant(target.id, to: slot)
            }
            return
        }

        // Standard tier with uncapped layout (1 stream or 2-stream split 50/50):
        // restore any stepped-down variants after a short 2 s hysteresis to avoid thrashing on transient flips.
        isThermalThrottled = false
        thermalThrottledSlot = nil
        preThrottleVariantID = nil
        guard !preBudgetVariantIDs.isEmpty else { return }

        let performRestore: @MainActor () -> Void = { [weak self] in
            guard let self else { return }
            let isOverride = self.powerPolicy.preference == .fullPower
            let stillUncapped = self.powerPolicy.tier == .standard
                && (isOverride || !self.lastThermalShouldThrottle)
                && (self.activeChannels.count <= 1 || (self.activeChannels.count == 2 && self.dualStageMode != .focusInset))
            guard stillUncapped else { return }
            let saved = self.preBudgetVariantIDs
            self.preBudgetVariantIDs.removeAll()
            for (slot, previousID) in saved {
                guard slot.rawValue < self.activeChannels.count,
                      !self.manualQualityOverrides.contains(slot),
                      self.preBackgroundVariantIDs[slot] == nil,
                      self.preBarVariantIDs[slot] == nil,
                      self.prePiPVariantIDs[slot] == nil else { continue }
                let state = self.slotState(for: slot)
                guard !state.isOffline, !state.hasPlaybackError,
                      state.variants.contains(where: { $0.id == previousID }),
                      state.selectedVariantID != previousID else { continue }
                self.applyBudgetVariant(previousID, to: slot)
            }
        }

        budgetRestoreTask?.cancel()
        if allowImmediateRestore {
            budgetRestoreTask = nil
            performRestore()
        } else {
            budgetRestoreTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(2))
                guard let self, !Task.isCancelled else { return }
                self.budgetRestoreTask = nil
                performRestore()
            }
        }
    }

    private func applyBudgetVariant(_ variantID: String, to slot: TwitchStreamSlot) {
        Breadcrumbs.add("twitch.budget.apply", [
            "slot": .string(slot.letter),
            "variant": .string(variantID),
            "streams": .int(activeChannels.count),
            "tier": .string(powerPolicy.tier.telemetryName),
            "thermal": .bool(lastThermalShouldThrottle),
        ])
        switch slot {
        case .a:
            selectedVariantID = variantID
            let eng = nativeEngine
            Task { await eng?.selectVariant(id: variantID) }
        case .b:
            secondarySelectedVariantID = variantID
            let eng = secondaryNativeEngine
            Task { await eng?.selectVariant(id: variantID) }
        case .c, .d:
            var st = extraSlotStates[slot] ?? TwitchSlotState(channel: extraSlots[slot]?.channel)
            st.selectedVariantID = variantID
            extraSlotStates[slot] = st
            let eng = extraSlots[slot]?.engine
            Task { await eng?.selectVariant(id: variantID) }
        }
    }

    private func startupBudgetHint(for slot: TwitchStreamSlot) -> TwitchQualityBudgetHint? {
        let count = max(1, activeChannels.count)
        guard !manualQualityOverrides.contains(slot) else { return nil }
        let isSpot: Bool
        if count >= 3 {
            isSpot = (slot == multiMixer.spotlightSlot)
        } else if count == 2 {
            let focused: TwitchStreamSlot = dualMixer.focusedSlot == .primary ? .a : .b
            isSpot = (slot == focused)
        } else {
            isSpot = true
        }
        guard TwitchQualityBudgetPolicy.maxHeight(
            streamCount: count,
            isSpotlight: isSpot,
            powerTier: powerPolicy.tier,
            dualStageMode: dualStageMode
        ) != nil else {
            return nil
        }
        return TwitchQualityBudgetHint(
            streamCount: count,
            isSpotlight: isSpot,
            isThermalThrottled: lastThermalShouldThrottle,
            isLowPowerMode: isLowPowerModeActive,
            powerTier: powerPolicy.tier,
            dualStageMode: dualStageMode
        )
    }

    /// Pushes the resolved `PowerPolicy` to every active native stream engine and the rolling clip recorder.
    private func syncPowerPolicyToEngines(_ policy: PowerPolicy) {
        let engines = TwitchStreamSlot.slots(forCount: max(1, activeChannels.count)).compactMap { engine(for: $0) }
        let recorder = clipRecorder
        Task {
            await recorder.setPowerPolicy(policy)
            for eng in engines {
                await eng.setPowerPolicy(policy)
            }
        }
    }

    private func clearThermalThrottling(restoreVariant: Bool) {
        budgetRestoreTask?.cancel()
        budgetRestoreTask = nil
        isThermalThrottled = false
        thermalThrottledSlot = nil
        preThrottleVariantID = nil
        if restoreVariant {
            applyQualityBudget(allowImmediateRestore: true)
        } else {
            preBudgetVariantIDs.removeAll()
        }
    }

    private func startActive(_ channel: String) {
        if !StreamAddress.platform(for: channel).supportsEmbedFallback {
            if activeMode == .embed {
                stopEmbed()
                activeMode = .lowLatency
            }
            #if os(iOS)
            if isAirPlayingVideo {
                switchAirPlayChannel(channel)
                return
            }
            #endif
            startNative(channel)
            return
        }
        switch activeMode {
        case .lowLatency:
            #if os(iOS)
            if isAirPlayingVideo {
                switchAirPlayChannel(channel)
                return
            }
            #endif
            startNative(channel)
        case .embed:
            startEmbed(channel)
        }
    }

    private func startNative(_ channel: String) {
        stopEmbed()
        nativeSessionID &+= 1
        let sessionID = nativeSessionID
        let displayLayer = nativeView.displayLayer
        if !isDualStream && !isPiPOwningViews {
            pipController.attach(to: displayLayer)
        }
        let rendererBox = TwitchVideoRendererBox(displayLayer.sampleBufferRenderer)
        let engine = ensureNativeEngine()
        let preferredQuality = activeChannels.count >= 3 ? nil : preferredQualityID
        let budgetHint = startupBudgetHint(for: .a)

        nativeEventContinuation?.finish()
        nativeEventContinuation = nil
        nativeEventTask?.cancel()
        let (stream, continuation) = AsyncStream.makeStream(of: TwitchNativeEvent.self)
        nativeEventContinuation = continuation
        nativeEventTask = Task { [weak self] in
            for await event in stream {
                guard let self, !Task.isCancelled else { break }
                self.receiveNative(event, sessionID: sessionID)
            }
        }

        userPaused = false
        isLoading = true
        hasPlaybackError = false
        nativeStartInstant = .now
        lastLoggedBuffering = false
        hasLoggedVariants = false
        syncPiPAndNowPlaying()
        Breadcrumbs.add("twitch.native.start", [
            "slot": .string("A"),
            "streams": .int(max(1, activeChannels.count)),
            "quality": .string(preferredQuality ?? "auto"),
        ])

        let previous = nativeLifecycleTask
        previous?.cancel()
        nativeLifecycleTask = Task { [weak self] in
            // Wait for any in-flight stop/start to finish on the engine actor before starting this session.
            await previous?.value
            guard let self, !Task.isCancelled, self.nativeSessionID == sessionID,
                  self.activeMode == .lowLatency, self.channel == channel else { return }
            let authToken = await self.twitchAuthToken()
            guard !Task.isCancelled, self.nativeSessionID == sessionID,
                  self.activeMode == .lowLatency, self.channel == channel else { return }
            let videoEnabled = (!self.isInBackground || self.isPiPActive || self.hasPiPClaim)
                && (!self.limitsVideoToBar || self.visibleBarSlot == .a)
            let policy = self.powerPolicy
            let initialGain: Float = if self.isEffectivelyMuted {
                0.0
            } else if self.activeChannels.count >= 3 {
                self.multiMixer.gains.gain(for: .a)
            } else if self.isDualStream {
                self.multiMixer.audibleSlots.isEmpty ? 0.0 : self.dualMixer.gains.primary
            } else {
                1.0
            }
            let initialMuted = initialGain <= 0.0001
            let recorder = self.clipRecorder
            let feedClip = self.shouldFeedClipRecorder
            let manualOverride = self.manualQualityOverrides.contains(.a)
            await recorder.reset(for: channel)
            await recorder.setPowerPolicy(policy)
            self.isSampleTapAttached = feedClip
            if feedClip {
                await engine.setSampleTap { samples in
                    recorder.enqueueSamples(samples)
                }
                if self.attachedModel != nil && !self.observingChat {
                    self.observingChat = true
                    self.observeChatForClipRecorder()
                }
            } else {
                await engine.setSampleTap(nil)
            }
            await engine.setEventHandler { event in
                continuation.yield(event)
            }
            await engine.attach(videoRenderer: rendererBox)
            await engine.setPowerPolicy(policy)
            await engine.setVideoOutputEnabled(videoEnabled)
            await engine.setVolume(initialGain)
            await engine.setMuted(initialMuted)
            await engine.start(
                channel: channel,
                authToken: authToken,
                preferredVariantID: preferredQuality,
                slotTag: "A",
                budgetHint: budgetHint,
                manualQualityOverride: manualOverride
            )
        }
    }

    private func startSecondaryNative(_ channel: String) {
        secondaryNativeSessionID &+= 1
        let sessionID = secondaryNativeSessionID
        let displayLayer = secondaryNativeView.displayLayer
        let rendererBox = TwitchVideoRendererBox(displayLayer.sampleBufferRenderer)
        let engine = ensureSecondaryNativeEngine()
        let preferredQuality = activeChannels.count >= 3 ? nil : preferredQualityID
        let budgetHint = startupBudgetHint(for: .b)

        secondaryNativeEventContinuation?.finish()
        secondaryNativeEventContinuation = nil
        secondaryNativeEventTask?.cancel()
        let (stream, continuation) = AsyncStream.makeStream(of: TwitchNativeEvent.self)
        secondaryNativeEventContinuation = continuation
        secondaryNativeEventTask = Task { [weak self] in
            for await event in stream {
                guard let self, !Task.isCancelled else { break }
                self.receiveSecondaryNative(event, sessionID: sessionID)
            }
        }

        secondaryIsLoading = true
        secondaryHasPlaybackError = false
        secondaryStartInstant = .now
        syncPiPAndNowPlaying()
        Breadcrumbs.add("twitch.native.secondary.start", [
            "slot": .string("B"),
            "streams": .int(max(2, activeChannels.count)),
        ])

        let previous = secondaryNativeLifecycleTask
        previous?.cancel()
        secondaryNativeLifecycleTask = Task { [weak self] in
            await previous?.value
            guard let self, !Task.isCancelled, self.secondaryNativeSessionID == sessionID,
                  self.activeMode == .lowLatency, self.secondaryChannel == channel else { return }
            let authToken = await self.twitchAuthToken()
            guard !Task.isCancelled, self.secondaryNativeSessionID == sessionID,
                  self.activeMode == .lowLatency, self.secondaryChannel == channel else { return }
            let videoEnabled = (!self.isInBackground || self.isPiPActive || self.hasPiPClaim)
                && (!self.limitsVideoToBar || self.visibleBarSlot == .b)
            let policy = self.powerPolicy
            let manualOverride = self.manualQualityOverrides.contains(.b)
            let initialGain: Float = if self.isEffectivelyMuted {
                0.0
            } else if self.activeChannels.count >= 3 {
                self.multiMixer.gains.gain(for: .b)
            } else {
                self.multiMixer.audibleSlots.isEmpty ? 0.0 : self.dualMixer.gains.secondary
            }
            let initialMuted = initialGain <= 0.0001
            await engine.setEventHandler { event in
                continuation.yield(event)
            }
            await engine.attach(videoRenderer: rendererBox)
            await engine.setPowerPolicy(policy)
            await engine.setVideoOutputEnabled(videoEnabled)
            await engine.setVolume(initialGain)
            await engine.setMuted(initialMuted)
            await engine.start(
                channel: channel,
                authToken: authToken,
                preferredVariantID: preferredQuality,
                slotTag: "B",
                budgetHint: budgetHint,
                manualQualityOverride: manualOverride
            )
        }
    }

    private func startExtraNative(_ channel: String, slot: TwitchStreamSlot) {
        let runtime = extraSlotRuntime(for: slot)
        runtime.channel = channel
        runtime.sessionID &+= 1
        let sessionID = runtime.sessionID
        let displayLayer = nativeView(for: slot).displayLayer
        let rendererBox = TwitchVideoRendererBox(displayLayer.sampleBufferRenderer)
        let engine = ensureExtraNativeEngine(slot: slot)
        let budgetHint = startupBudgetHint(for: slot)

        runtime.eventContinuation?.finish()
        runtime.eventContinuation = nil
        runtime.eventTask?.cancel()
        let (stream, continuation) = AsyncStream.makeStream(of: TwitchNativeEvent.self)
        runtime.eventContinuation = continuation
        runtime.eventTask = Task { [weak self] in
            for await event in stream {
                guard let self, !Task.isCancelled else { break }
                self.receiveExtraNative(event, slot: slot, sessionID: sessionID)
            }
        }

        var st = extraSlotStates[slot] ?? TwitchSlotState(channel: channel)
        st.channel = channel
        st.isLoading = true
        st.isOffline = false
        st.hasPlaybackError = false
        extraSlotStates[slot] = st
        runtime.startInstant = .now
        syncPiPAndNowPlaying()
        Breadcrumbs.add("twitch.native.extra.start", [
            "slot": .string(slot.letter),
            "streams": .int(max(3, activeChannels.count)),
        ])

        let previous = runtime.lifecycleTask
        previous?.cancel()
        runtime.lifecycleTask = Task { [weak self] in
            await previous?.value
            guard let self, !Task.isCancelled, runtime.sessionID == sessionID,
                  self.activeMode == .lowLatency, runtime.channel == channel else { return }
            let authToken = await self.twitchAuthToken()
            guard !Task.isCancelled, runtime.sessionID == sessionID,
                  self.activeMode == .lowLatency, runtime.channel == channel else { return }
            #if os(macOS)
            let pipVisible = self.isPiPOwningViews
            #else
            let pipVisible = self.isPiPActive && self.multiMixer.spotlightSlot == slot
            #endif
            let videoEnabled = (!self.isInBackground || pipVisible)
                && (!self.limitsVideoToBar || self.visibleBarSlot == slot)
            let policy = self.powerPolicy
            let manualOverride = self.manualQualityOverrides.contains(slot)
            let initialGain: Float = self.isEffectivelyMuted ? 0.0 : self.multiMixer.gains.gain(for: slot)
            let initialMuted = initialGain <= 0.0001
            await engine.setEventHandler { event in
                continuation.yield(event)
            }
            await engine.attach(videoRenderer: rendererBox)
            await engine.setPowerPolicy(policy)
            await engine.setVideoOutputEnabled(videoEnabled)
            await engine.setVolume(initialGain)
            await engine.setMuted(initialMuted)
            await engine.start(
                channel: channel,
                authToken: authToken,
                preferredVariantID: nil,
                slotTag: slot.letter,
                budgetHint: budgetHint,
                manualQualityOverride: manualOverride
            )
        }
    }

    private func stopNative(keepAirPlay: Bool = false) {
        #if os(iOS)
        if !keepAirPlay {
            stopAirPlay(reason: "stop", resumeNative: false)
        }
        #endif
        backgroundVideoOffTask?.cancel()
        backgroundVideoOffTask = nil
        let wasActive = nativeEventContinuation != nil || nativeStartInstant != nil
        nativeSessionID &+= 1
        nativeEventContinuation?.finish()
        nativeEventContinuation = nil
        nativeEventTask?.cancel()
        nativeEventTask = nil
        nativeStartInstant = nil
        lastLoggedBuffering = false
        hasLoggedVariants = false
        if wasActive && !keepAirPlay {
            Breadcrumbs.add("twitch.native.stop")
        }

        let engine = nativeEngine
        let previous = nativeLifecycleTask
        previous?.cancel()
        nativeLifecycleTask = Task {
            await previous?.value
            await engine?.stop()
        }
    }

    private func stopSecondaryNative() {
        let wasActive = secondaryNativeEventContinuation != nil || secondaryStartInstant != nil
        secondaryNativeSessionID &+= 1
        secondaryNativeEventContinuation?.finish()
        secondaryNativeEventContinuation = nil
        secondaryNativeEventTask?.cancel()
        secondaryNativeEventTask = nil
        secondaryStartInstant = nil
        if wasActive {
            Breadcrumbs.add("twitch.native.secondary.stop")
        }

        let engine = secondaryNativeEngine
        let previous = secondaryNativeLifecycleTask
        previous?.cancel()
        secondaryNativeLifecycleTask = Task {
            await previous?.value
            await engine?.stop()
        }
    }

    private func stopExtraNative(slot: TwitchStreamSlot) {
        guard let runtime = extraSlots[slot] else { return }
        let wasActive = runtime.eventContinuation != nil || runtime.startInstant != nil
        runtime.sessionID &+= 1
        runtime.eventContinuation?.finish()
        runtime.eventContinuation = nil
        runtime.eventTask?.cancel()
        runtime.eventTask = nil
        runtime.startInstant = nil
        runtime.channel = nil
        extraSlotStates[slot] = nil
        if wasActive {
            Breadcrumbs.add("twitch.native.extra.stop", ["slot": .string(slot.letter)])
        }

        let engine = runtime.engine
        let previous = runtime.lifecycleTask
        previous?.cancel()
        runtime.lifecycleTask = Task {
            await previous?.value
            await engine?.stop()
        }
    }

    private func ensureNativeEngine() -> TwitchNativeEngine {
        if let nativeEngine { return nativeEngine }
        let engine = TwitchNativeEngine()
        nativeEngine = engine
        return engine
    }

    private func ensureSecondaryNativeEngine() -> TwitchNativeEngine {
        if let secondaryNativeEngine { return secondaryNativeEngine }
        let engine = TwitchNativeEngine()
        secondaryNativeEngine = engine
        return engine
    }

    private func ensureExtraNativeEngine(slot: TwitchStreamSlot) -> TwitchNativeEngine {
        let runtime = extraSlotRuntime(for: slot)
        if let existing = runtime.engine { return existing }
        let engine = TwitchNativeEngine()
        runtime.engine = engine
        return engine
    }

    private func resetSecondary() {
        secondaryDelay = nil
        secondaryIsPlaying = false
        secondaryIsLoading = false
        secondaryIsBuffering = false
        secondaryIsOffline = false
        secondaryHasPlaybackError = false
        secondaryVariants = []
        secondarySelectedVariantID = nil
    }

    /// Exposes the cached Twitch `auth-token` cookie for VOD resolution without duplicating WebKit XPC lookups.
    func currentTwitchAuthToken() async -> String? {
        await twitchAuthToken()
    }

    /// Reads Twitch's `auth-token` cookie from WebKit's persistent store without instantiating a `WKWebView`.
    /// Cached for the session (invalidated on sign-in popup close) so channel switches never wake WebKit XPC.
    private func twitchAuthToken(timeout: Duration = .milliseconds(1200)) async -> String? {
        if hasCachedAuthToken {
            return cachedAuthToken
        }
        return await withCheckedContinuation { continuation in
            final class ResumeGate: @unchecked Sendable {
                var resumed = false
            }
            let gate = ResumeGate()
            let timer = Task { @MainActor [weak self] in
                try? await Task.sleep(for: timeout)
                guard !Task.isCancelled, !gate.resumed else { return }
                gate.resumed = true
                Breadcrumbs.add("twitch.auth_cookie.timeout")
                continuation.resume(returning: self?.cachedAuthToken)
            }
            WKWebsiteDataStore.default().httpCookieStore.getAllCookies { [weak self] cookies in
                let token = cookies.first(where: { $0.name == "auth-token" && $0.domain.contains("twitch.tv") })?.value
                Task { @MainActor in
                    self?.cachedAuthToken = token
                    self?.hasCachedAuthToken = true
                    timer.cancel()
                    guard !gate.resumed else { return }
                    gate.resumed = true
                    continuation.resume(returning: token)
                }
            }
        }
    }

    private func startEmbed(_ channel: String) {
        if pageLoaded {
            webView.evaluateJavaScript("window.cobaltSetChannel && window.cobaltSetChannel(\"\(channel)\")")
            applyEmbedMute(isEffectivelyMuted)
        } else {
            pageLoaded = true
            loadEmbed(channel)
        }
    }

    /// Loads the player page for `channel`: as www.twitch.tv while that works, else on the web app's domain.
    private func loadEmbed(_ channel: String) {
        let base = firstParty ? TwitchEmbed.firstParty : TwitchEmbed.fallback
        embedReady = false
        readyCheck?.cancel()
        readyCheck = nil
        webView.loadHTMLString(TwitchEmbed.html(channel: channel, base: base, muted: isEffectivelyMuted), baseURL: base)
        guard firstParty else { return }
        readyCheck = Task { [weak self] in
            try? await Task.sleep(for: TwitchEmbed.firstPartyWait)
            guard let self, !Task.isCancelled, !self.embedReady, self.firstParty,
                  self.activeMode == .embed, self.channel == channel, !self.suspended else { return }
            self.firstParty = false
            self.loadEmbed(channel)
        }
    }

    private func stopEmbed() {
        pageLoaded = false
        readyCheck?.cancel()
        readyCheck = nil
        made?.loadHTMLString("<html><body style=\"background:#000\"></body></html>", baseURL: nil)
    }

    /// Immediately destroys the sticky `WKWebView` (and its WebContent process) when switching to native playback or purging.
    private func destroyWebView() {
        pageLoaded = false
        readyCheck?.cancel()
        readyCheck = nil
        guard let view = made else { return }
        made = nil
        view.stopLoading()
        view.configuration.userContentController.removeScriptMessageHandler(forName: TwitchEmbed.handler)
        view.uiDelegate = nil
        view.removeFromSuperview()
    }

    /// Stops whichever engine(s) are active. Views nobody wants go after `releaseAfter`.
    func stop() {
        if isPiPActive {
            #if os(iOS)
            if dualPiPController.isActive { dualPiPController.stop() }
            if pipController.isActive { pipController.stop() }
            #else
            // A host-initiated teardown must not recursively request another stop.
            floatingPanel.close(restoredUI: true)
            if pipController.isActive { pipController.stop() }
            #endif
        }
        isPiPStarting = false
        hasPiPClaim = false
        AudioSessionCoordinator.shared.release(Self.pipAudioClaimID)
        backgroundVideoOffTask?.cancel()
        backgroundVideoOffTask = nil
        surfaceHealthTask?.cancel()
        surfaceHealthTask = nil
        for task in reparentRecoveryTaskBySlot.values {
            task.cancel()
        }
        reparentRecoveryTaskBySlot.removeAll()
        lastReparentInstantBySlot.removeAll()
        activeSurfaceIDBySlot.removeAll()
        clearThermalThrottling(restoreVariant: false)
        extremeDecoderSuspendedSlots.removeAll()
        extremeAudioOnlyPreVariants.removeAll()
        preBarVariantIDs.removeAll()
        prePiPVariantIDs.removeAll()
        preBackgroundVariantIDs.removeAll()
        preAudioOnlyVariantID = nil
        pipQualityCapHeight = nil
        isSampleTapAttached = false
        dualMixer.handleForegrounded()
        multiMixer.handleForegrounded()
        channel = nil
        secondaryChannel = nil
        activeChannels = []
        manualQualityOverrides.removeAll()
        hasManualQualityOverrides = false
        allowAirPlayProbe = true
        resolvedMasterURL = nil
        stopEmbed()
        stopNative()
        stopSecondaryNative()
        stopExtraNative(slot: .c)
        stopExtraNative(slot: .d)
        setClipCaptureError(nil)
        let recorder = clipRecorder
        Task { await recorder.reset(for: nil) }
        reset()
        resetSecondary()
        syncSystemResourceBudgets(streamCount: 0)
        syncPiPAndNowPlaying()
        scheduleRelease()
    }

    /// The pane's play / pause button (and native HUD, PiP, and Lock Screen play / pause).
    func setPaused(_ paused: Bool) {
        guard channel != nil else { return }
        userPaused = paused
        #if os(iOS)
        if isAirPlayingVideo {
            isPlaying = !paused
            if paused {
                airPlayPlayer?.pause()
            } else {
                airPlayPlayer?.play()
            }
            syncPiPAndNowPlaying()
            return
        }
        #endif
        switch activeMode {
        case .lowLatency:
            isPlaying = !paused
            if isDualStream { secondaryIsPlaying = !paused }
            if activeChannels.count >= 3 {
                for slot in [TwitchStreamSlot.c, .d] where extraSlotStates[slot]?.channel != nil {
                    var st = extraSlotStates[slot] ?? TwitchSlotState()
                    st.isPlaying = !paused
                    extraSlotStates[slot] = st
                }
            }
            syncPiPAndNowPlaying()
            if activeChannels.count >= 3 {
                let suspended = multiMixer.suspendedSlots.union(extremeDecoderSuspendedSlots)
                let activeEngines = TwitchStreamSlot.slots(forCount: activeChannels.count)
                    .filter { !suspended.contains($0) }
                    .compactMap { engine(for: $0) }
                Task {
                    for eng in activeEngines {
                        await eng.setPaused(paused)
                    }
                }
            } else {
                let primaryEngine = nativeEngine
                let secondaryEngine = isDualStream ? secondaryNativeEngine : nil
                let suspendedSlot = dualMixer.suspendedSlot
                let extremeSuspended = extremeDecoderSuspendedSlots
                Task {
                    if suspendedSlot != .primary && !extremeSuspended.contains(.a) {
                        await primaryEngine?.setPaused(paused)
                    }
                    if let secondaryEngine, suspendedSlot != .secondary && !extremeSuspended.contains(.b) {
                        await secondaryEngine.setPaused(paused)
                    }
                }
            }
        case .embed:
            made?.evaluateJavaScript(paused ? "window.cobaltPause && window.cobaltPause()" : "window.cobaltPlay && window.cobaltPlay()")
        }
    }

    /// Back to the live edge (jumps all active streams when in dual/multi-stream mode).
    func jumpToLive() {
        guard channel != nil else { return }
        #if os(iOS)
        if isAirPlayingVideo, let player = airPlayPlayer {
            if let range = player.currentItem?.seekableTimeRanges.last?.timeRangeValue, range.isValid {
                let end = CMTimeRangeGetEnd(range)
                if end.isValid && end.isNumeric {
                    player.seek(to: end)
                }
            }
            player.play()
            return
        }
        #endif
        lastJump = .now
        behindSince = nil
        isCatchingUp = true
        jumpCheck?.cancel()

        switch activeMode {
        case .lowLatency:
            let engines = TwitchStreamSlot.slots(forCount: max(1, activeChannels.count)).compactMap { engine(for: $0) }
            Task {
                for eng in engines {
                    await eng.jumpToLive()
                }
            }
            jumpCheck = Task { [weak self] in
                try? await Task.sleep(for: .seconds(4))
                guard let self, !Task.isCancelled else { return }
                if self.isBehind, let delay = self.delay { self.bestDelay = delay }
                self.isCatchingUp = false
            }
        case .embed:
            made?.evaluateJavaScript("window.cobaltJumpToLive && window.cobaltJumpToLive()")
            jumpCheck = Task { [weak self] in
                try? await Task.sleep(for: .seconds(6))
                guard let self, !Task.isCancelled else { return }
                if self.isBehind {
                    _ = try? await self.made?.evaluateJavaScript("window.cobaltRebuild && window.cobaltRebuild()")
                    try? await Task.sleep(for: .seconds(6))
                    guard !Task.isCancelled else { return }
                    // still behind after a reload: this is as close as the stream gets now, so it becomes the new best
                    if self.isBehind, let delay = self.delay { self.bestDelay = delay }
                }
                self.isCatchingUp = false
            }
        }
    }

    /// Reloads the active engine(s) for the current channel(s) (e.g. after a sign-in).
    func reload() {
        guard let channel else { return }
        resolvedMasterURL = nil
        reset()
        switch activeMode {
        case .lowLatency:
            #if os(iOS)
            if isAirPlayingVideo {
                switchAirPlayChannel(channel)
                return
            }
            #endif
            startNative(channel)
            if let sec = secondaryChannel {
                resetSecondary()
                startSecondaryNative(sec)
            }
            for slot in [TwitchStreamSlot.c, .d] {
                if let ch = extraSlots[slot]?.channel {
                    startExtraNative(ch, slot: slot)
                }
            }
        case .embed:
            loadEmbed(channel)
        }
    }

    // MARK: Video-Only AirPlay handoff (iOS)

    #if os(iOS)
    /// Called when the user opens an `AVRoutePickerView`: primes a muted `AVPlayer` with `allowsExternalPlayback = true`
    /// so iOS immediately negotiates Video-Only AirPlay if the user picks an Apple TV / AirPlay 2 TV.
    func prepareAirPlayRoutePicker() {
        airPlayPickerOpen = true
        ignoredAudioOnlyAirPlayUID = nil
        guard allowAirPlayProbe, activeMode == .lowLatency, channel != nil, !isAirPlayingVideo,
              !TwitchTV.shared.onTV, !TwitchTV.shared.screenConnected else { return }
        startAirPlayProbe(fromPicker: true)
    }

    /// Called when `AVRoutePickerView` finishes presenting routes.
    func finishAirPlayRoutePicker() {
        airPlayPickerOpen = false
        guard !isAirPlayingVideo else { return }
        if !TwitchTV.shared.airPlayRoute {
            scheduleAirPlayProbeTimeout(after: .seconds(1.5), reason: "picker_dismissed", markAudioOnly: false)
        } else {
            scheduleAirPlayProbeTimeout(after: .seconds(6), reason: "audio_only_route", markAudioOnly: true)
        }
    }

    /// Called when `AVAudioSession.routeChangeNotification` reports an AirPlay output joining or leaving.
    func airPlayRouteChanged(active: Bool, outputUID: String?) {
        if !active {
            ignoredAudioOnlyAirPlayUID = nil
            if isAirPlayingVideo || isAirPlayProbing {
                stopAirPlay(reason: "route_ended", resumeNative: true)
            }
            return
        }
        guard allowAirPlayProbe, activeMode == .lowLatency, channel != nil, !isAirPlayingVideo,
              !TwitchTV.shared.onTV, !TwitchTV.shared.screenConnected else { return }
        if let outputUID, outputUID == ignoredAudioOnlyAirPlayUID { return }
        startAirPlayProbe(fromPicker: false)
    }

    /// Called when Screen Mirroring TV Mode takes over: stop any Video-Only AirPlay `AVPlayer` so TV Mode renders natively.
    func handleTVModeActivated() {
        if isPiPActive { endSinglePiP() }
        if isAirPlayingVideo || isAirPlayProbing {
            stopAirPlay(reason: "tv_mode", resumeNative: true)
        }
        syncPiPAndNowPlaying()
    }

    private func maybeStartAirPlayFromRoute() {
        guard allowAirPlayProbe, TwitchTV.shared.airPlayRoute, !TwitchTV.shared.onTV, !TwitchTV.shared.screenConnected,
              activeMode == .lowLatency, channel != nil, !isAirPlayingVideo, !isAirPlayProbing else { return }
        if let uid = TwitchTV.shared.airPlayOutputUID, uid == ignoredAudioOnlyAirPlayUID { return }
        startAirPlayProbe(fromPicker: false)
    }

    private func startAirPlayProbe(fromPicker: Bool) {
        guard allowAirPlayProbe, let currentChannel = channel, activeMode == .lowLatency,
              !TwitchTV.shared.onTV, !TwitchTV.shared.screenConnected else { return }
        if airPlayPlayer != nil {
            if !fromPicker {
                scheduleAirPlayProbeTimeout(after: .seconds(6), reason: "audio_only_route", markAudioOnly: true)
            }
            return
        }

        isAirPlayProbing = true
        airPlayRefreshAttempted = false
        Breadcrumbs.add("twitch.airplay.start", ["picker": .bool(fromPicker)])

        if let url = resolvedMasterURL {
            attachAirPlayPlayer(url: url, fromPicker: fromPicker)
            return
        }

        airPlayResolveTask?.cancel()
        airPlayResolveTask = Task { [weak self] in
            guard let self else { return }
            let auth = await self.twitchAuthToken()
            guard !Task.isCancelled, self.channel == currentChannel, self.activeMode == .lowLatency else { return }
            do {
                let resolved = try await TwitchStreamResolver().resolveStream(channel: currentChannel, authToken: auth)
                guard !Task.isCancelled, self.channel == currentChannel, self.activeMode == .lowLatency,
                      self.isAirPlayProbing || self.isAirPlayingVideo else { return }
                self.resolvedMasterURL = resolved.masterURL
                self.attachAirPlayPlayer(url: resolved.masterURL, fromPicker: fromPicker)
            } catch {
                guard !Task.isCancelled else { return }
                self.stopAirPlay(reason: "resolve_failed", resumeNative: false)
            }
        }
    }

    private func attachAirPlayPlayer(url: URL, fromPicker: Bool) {
        let item = AVPlayerItem(url: url)
        let player = AVPlayer(playerItem: item)
        player.allowsExternalPlayback = true
        player.usesExternalPlaybackWhileExternalScreenIsActive = false
        player.preventsDisplaySleepDuringVideoPlayback = false
        // Keep muted while probing so native audio isn't doubled; unmuted as soon as external playback activates.
        player.isMuted = !isAirPlayingVideo || isEffectivelyMuted

        airPlayPlayer = player
        airPlayView.playerLayer.player = player
        observeAirPlayPlayer(player, item: item)
        player.play()

        if !fromPicker && !isAirPlayingVideo {
            scheduleAirPlayProbeTimeout(after: .seconds(6), reason: "audio_only_route", markAudioOnly: true)
        }
    }

    private func observeAirPlayPlayer(_ player: AVPlayer, item: AVPlayerItem) {
        airPlayExternalObs?.invalidate()
        airPlayTimeControlObs?.invalidate()
        airPlayItemStatusObs?.invalidate()

        airPlayExternalObs = player.observe(\.isExternalPlaybackActive, options: [.initial, .new]) { [weak self] p, _ in
            let active = p.isExternalPlaybackActive
            Task { @MainActor [weak self] in
                self?.handleAirPlayExternalActive(active)
            }
        }

        airPlayTimeControlObs = player.observe(\.timeControlStatus, options: [.new]) { [weak self] p, _ in
            let status = p.timeControlStatus
            Task { @MainActor [weak self] in
                guard let self, self.isAirPlayingVideo, self.airPlayPlayer === p else { return }
                switch status {
                case .playing:
                    self.isPlaying = true
                    self.userPaused = false
                    self.isLoading = false
                    self.isBuffering = false
                case .waitingToPlayAtSpecifiedRate:
                    self.isBuffering = true
                case .paused:
                    self.isPlaying = false
                    self.isBuffering = false
                @unknown default:
                    break
                }
                self.syncNowPlaying()
            }
        }

        airPlayItemStatusObs = item.observe(\.status, options: [.new]) { [weak self] it, _ in
            let status = it.status
            Task { @MainActor [weak self] in
                guard let self, status == .failed else { return }
                if self.isAirPlayingVideo, !self.airPlayRefreshAttempted, let ch = self.channel {
                    // Refresh expired Usher token once on long TV sessions before giving up.
                    self.airPlayRefreshAttempted = true
                    self.resolvedMasterURL = nil
                    self.switchAirPlayChannel(ch)
                } else {
                    self.stopAirPlay(reason: "item_failed", resumeNative: true)
                }
            }
        }
    }

    private func handleAirPlayExternalActive(_ active: Bool) {
        if active {
            guard !isAirPlayingVideo, let player = airPlayPlayer else { return }
            if isPiPActive { endSinglePiP() }
            airPlayProbeTask?.cancel()
            airPlayProbeTask = nil
            isAirPlayProbing = false
            isAirPlayingVideo = true
            isLoading = false
            isBuffering = false
            isOffline = false
            isPlaying = true
            userPaused = false
            delay = nil
            bestDelay = nil
            player.isMuted = isEffectivelyMuted
            AudioSessionCoordinator.shared.claim(Self.airPlayAudioClaimID, kind: .playback(allowsPiP: false))
            stopNative(keepAirPlay: true)
            syncPiPAndNowPlaying()
            Breadcrumbs.add("twitch.airplay.active")
        } else if isAirPlayingVideo {
            stopAirPlay(reason: "external_ended", resumeNative: true)
        }
    }

    private func switchAirPlayChannel(_ newChannel: String) {
        guard let player = airPlayPlayer else {
            startNative(newChannel)
            return
        }
        isLoading = true
        airPlayResolveTask?.cancel()
        airPlayResolveTask = Task { [weak self] in
            guard let self else { return }
            let auth = await self.twitchAuthToken()
            guard !Task.isCancelled, self.channel == newChannel, self.isAirPlayingVideo else { return }
            do {
                let resolved = try await TwitchStreamResolver().resolveStream(channel: newChannel, authToken: auth)
                guard !Task.isCancelled, self.channel == newChannel, self.isAirPlayingVideo else { return }
                self.resolvedMasterURL = resolved.masterURL
                let item = AVPlayerItem(url: resolved.masterURL)
                self.observeAirPlayPlayer(player, item: item)
                player.replaceCurrentItem(with: item)
                player.isMuted = self.isEffectivelyMuted
                player.play()
                self.isLoading = false
            } catch TwitchHLSError.offline {
                guard !Task.isCancelled else { return }
                self.isOffline = true
                self.isLoading = false
                self.isPlaying = false
                self.syncNowPlaying()
            } catch {
                guard !Task.isCancelled else { return }
                self.stopAirPlay(reason: "switch_failed", resumeNative: true)
            }
        }
    }

    private func scheduleAirPlayProbeTimeout(after delay: Duration, reason: String, markAudioOnly: Bool) {
        airPlayProbeTask?.cancel()
        airPlayProbeTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard let self, !Task.isCancelled, !self.isAirPlayingVideo, !self.airPlayPickerOpen else { return }
            if markAudioOnly {
                self.ignoredAudioOnlyAirPlayUID = TwitchTV.shared.airPlayOutputUID
            }
            self.stopAirPlay(reason: reason, resumeNative: false)
        }
    }

    private func stopAirPlay(reason: String, resumeNative: Bool) {
        let wasActive = isAirPlayingVideo
        airPlayProbeTask?.cancel()
        airPlayProbeTask = nil
        airPlayResolveTask?.cancel()
        airPlayResolveTask = nil
        airPlayExternalObs?.invalidate()
        airPlayExternalObs = nil
        airPlayTimeControlObs?.invalidate()
        airPlayTimeControlObs = nil
        airPlayItemStatusObs?.invalidate()
        airPlayItemStatusObs = nil

        if let player = airPlayPlayer {
            player.pause()
            player.replaceCurrentItem(with: nil)
            airPlayPlayer = nil
        }
        madeAirPlay?.playerLayer.player = nil
        isAirPlayingVideo = false
        isAirPlayProbing = false
        AudioSessionCoordinator.shared.release(Self.airPlayAudioClaimID)

        if wasActive {
            Breadcrumbs.add("twitch.airplay.stop", ["reason": .string(reason)])
            if resumeNative, !suspended, activeMode == .lowLatency, (!claims.isEmpty || hasPiPClaim), let current = channel {
                startNative(current)
            } else {
                syncPiPAndNowPlaying()
            }
        }
    }
    #endif

    // MARK: the app's state

    func lifecycle(_ event: LifecycleEvent, snapshot: LifecycleSnapshot) {
        let powerChanged = (powerPolicy != snapshot.power)
        let lpmChanged = (isLowPowerModeActive != snapshot.isLowPowerMode)
        let thermalChanged = (lastThermalShouldThrottle != snapshot.shouldThrottle)
        lastThermalShouldThrottle = snapshot.shouldThrottle
        if lpmChanged {
            isLowPowerModeActive = snapshot.isLowPowerMode
            Breadcrumbs.add("twitch.power.lpm", ["on": .bool(snapshot.isLowPowerMode)])
        }
        if powerChanged {
            powerPolicy = snapshot.power
            syncPowerPolicyToEngines(snapshot.power)
            syncClipRecorderTap()
            Breadcrumbs.add("twitch.power.tier", [
                "tier": .string(snapshot.power.tier.telemetryName),
                "pref": .string(snapshot.power.preference.rawValue),
            ])
        }
        if powerChanged || lpmChanged || thermalChanged {
            let allowImmediateRestore: Bool
            if case .powerPreferenceChanged(.fullPower) = event {
                allowImmediateRestore = true
            } else {
                allowImmediateRestore = false
            }
            applyQualityBudget(allowImmediateRestore: allowImmediateRestore)
            if isMinimizedBarMode {
                applyMinimizedBarSlotGating()
            }
        }
        switch event {
        case .didEnterBackground, .hidden: suspend()
        case .becameActive, .unhidden: resume()
        default: break
        }
    }

    /// Whether active low-latency playback (background audio or Picture-in-Picture) should keep running when the app
    /// moves to the background or is hidden.
    private var keepsAliveInBackground: Bool {
        #if os(iOS)
        if TwitchTV.shared.onTV || isAirPlayingVideo { return true }
        #endif
        if hasPiPClaim || isPiPActive { return true }
        let anyOnline = TwitchStreamSlot.slots(forCount: max(1, activeChannels.count)).contains { slot in
            let st = slotState(for: slot)
            return channel(for: slot) != nil && !st.isOffline && !st.hasPlaybackError
        }
        return activeMode == .lowLatency && channel != nil && !userPaused && anyOnline
    }

    /// Stops the stream for the background only when background audio, PiP, TV Mode, and AirPlay are all inactive.
    /// When background audio continues without PiP on iOS, active slots drop to their `audio_only` variant (when
    /// available) and pause video decoding after a brief grace window (so auto-PiP can still engage on swipe-home),
    /// seamlessly restoring on return. In dual/multi-stream mode when locked without PiP, muted non-spotlight streams
    /// are immediately suspended (`dualMixer`/`multiMixer.handleBackgrounded`).
    private func suspend() {
        isInBackground = true
        syncClipRecorderTap()
        guard !suspended else { return }
        if keepsAliveInBackground {
            if activeChannels.count >= 3 {
                #if os(macOS)
                let pipSlots = isPiPOwningViews ? Set(TwitchStreamSlot.slots(forCount: activeChannels.count)) : []
                #else
                let pipSlots: Set<TwitchStreamSlot> = isPiPOwningViews ? [multiMixer.spotlightSlot] : []
                #endif
                multiMixer.handleBackgrounded(isPiPActive: isPiPOwningViews, pipSlots: pipSlots)
            } else if isDualStream {
                dualMixer.handleBackgrounded(isPiPActive: isPiPOwningViews)
            }
            #if os(iOS)
            if isPiPOwningViews {
                if activeChannels.count >= 3 {
                    notifyNativeViewReparented(for: multiMixer.spotlightSlot)
                } else {
                    notifyNativeViewReparented(for: .a)
                    if isDualStream {
                        notifyNativeViewReparented(for: .b)
                    }
                }
            } else if activeMode == .lowLatency && !isAirPlayingVideo && !TwitchTV.shared.onTV {
                backgroundVideoOffTask?.cancel()
                backgroundVideoOffTask = Task { [weak self] in
                    try? await Task.sleep(for: .milliseconds(450))
                    guard let self, !Task.isCancelled, self.isInBackground,
                          !self.isPiPOwningViews, !TwitchTV.shared.onTV else { return }
                    let activeSlots = TwitchStreamSlot.slots(forCount: max(1, self.activeChannels.count))
                    let mixerSuspended: Set<TwitchStreamSlot> = self.activeChannels.count >= 3
                        ? self.multiMixer.suspendedSlots
                        : (self.dualMixer.suspendedSlot.map { [$0.streamSlot] } ?? [])
                    let skippedSlots = mixerSuspended.union(self.extremeDecoderSuspendedSlots)

                    var backgroundSwitches: [(TwitchStreamSlot, String, TwitchNativeEngine)] = []
                    var activeEngines: [TwitchNativeEngine] = []
                    for slot in activeSlots {
                        // Never touch companion slots suspended by dualMixer/multiMixer or Extreme single-decoder gate.
                        guard !skippedSlots.contains(slot), let eng = self.engine(for: slot) else { continue }
                        activeEngines.append(eng)
                        let st = self.slotState(for: slot)
                        let targetVariant: TwitchVariant?
                        if let audioVariant = st.variants.first(where: \.isAudioOnly) {
                            targetVariant = audioVariant
                        } else {
                            // Kick / YouTube / untranscoded Twitch without audio_only: step down to the lowest-bandwidth
                            // variant while video output is disabled, and restore cleanly on foreground.
                            targetVariant = st.variants
                                .filter { !$0.isAudioOnly && $0.isNativeCompatible }
                                .min { a, b in
                                    let ah = a.height ?? Int.max
                                    let bh = b.height ?? Int.max
                                    if ah != bh { return ah < bh }
                                    return a.bandwidth < b.bandwidth
                                }
                        }
                        if let target = targetVariant, st.selectedVariantID != target.id {
                            if self.preBackgroundVariantIDs[slot] == nil, let prev = st.selectedVariantID {
                                self.preBackgroundVariantIDs[slot] = prev
                            }
                            backgroundSwitches.append((slot, target.id, eng))
                        }
                    }
                    for (slot, targetID, _) in backgroundSwitches {
                        self.setSlotSelectedVariantID(targetID, for: slot)
                    }
                    for (_, targetID, eng) in backgroundSwitches {
                        await eng.selectVariant(id: targetID)
                    }
                    for eng in activeEngines {
                        await eng.setVideoOutputEnabled(false)
                    }
                    if !backgroundSwitches.isEmpty {
                        Breadcrumbs.add("twitch.background.audio_only", ["slots": .int(backgroundSwitches.count)])
                    }
                }
            }
            #endif
            publishEnergyPlayback()
            return
        }
        suspended = true
        resumeChannel = channel
        resumeSecondaryChannel = secondaryChannel
        resumeChannels = activeChannels
        if channel != nil { stop() }
        publishEnergyPlayback()
    }

    private func setSlotSelectedVariantID(_ variantID: String, for slot: TwitchStreamSlot) {
        switch slot {
        case .a:
            selectedVariantID = variantID
        case .b:
            secondarySelectedVariantID = variantID
        case .c, .d:
            var st = extraSlotStates[slot] ?? TwitchSlotState(channel: extraSlots[slot]?.channel)
            st.selectedVariantID = variantID
            extraSlotStates[slot] = st
        }
    }

    /// Restores any slots switched to `audio_only` or lowest-bandwidth during background audio back to their
    /// video variant (respecting current `PowerPolicy` budget unless manually overridden).
    private func restoreBackgroundAudioVariantsIfNeeded() {
        guard !preBackgroundVariantIDs.isEmpty else { return }
        let saved = preBackgroundVariantIDs
        preBackgroundVariantIDs.removeAll()
        let count = max(1, activeChannels.count)
        let spotlight: TwitchStreamSlot = count >= 3
            ? multiMixer.spotlightSlot
            : (count == 2 ? (dualMixer.focusedSlot == .primary ? .a : .b) : .a)

        for (slot, previousID) in saved {
            guard slot.rawValue < count, let eng = engine(for: slot) else { continue }
            let st = slotState(for: slot)
            guard !st.isOffline, !st.hasPlaybackError else { continue }

            var targetID = previousID
            if !manualQualityOverrides.contains(slot),
               TwitchQualityBudgetPolicy.maxHeight(
                streamCount: count,
                isSpotlight: slot == spotlight,
                powerTier: powerPolicy.tier,
                dualStageMode: dualStageMode
               ) != nil,
               let budgeted = TwitchQualityBudgetPolicy.preferredVariant(
                from: st.variants,
                streamCount: count,
                isSpotlight: slot == spotlight,
                powerTier: powerPolicy.tier,
                dualStageMode: dualStageMode
               ) {
                if preBudgetVariantIDs[slot] == nil {
                    preBudgetVariantIDs[slot] = previousID
                }
                targetID = budgeted.id
            }

            guard st.selectedVariantID != targetID else { continue }
            setSlotSelectedVariantID(targetID, for: slot)
            Task { await eng.selectVariant(id: targetID) }
        }
    }

    /// Back on screen: re-enables video output for background-audio sessions, restores any `audio_only` switches,
    /// resumes any lock-suspended slots, or restarts suspended stream(s).
    private func resume() {
        isInBackground = false
        backgroundVideoOffTask?.cancel()
        backgroundVideoOffTask = nil

        if activeChannels.count >= 3 {
            multiMixer.handleForegrounded()
        } else if isDualStream {
            dualMixer.handleForegrounded()
        }

        if activeMode == .lowLatency && channel != nil && !isAirPlayingVideo {
            restoreBackgroundAudioVariantsIfNeeded()
            applyExtremeSingleDecoderGate()
            restoreForegroundVideoOutputs()
        }

        syncClipRecorderTap()
        publishEnergyPlayback()
        guard suspended else { return }
        suspended = false
        let channelsToRestore = resumeChannels
        let primary = resumeChannel
        let secondary = resumeSecondaryChannel
        resumeChannel = nil
        resumeSecondaryChannel = nil
        resumeChannels = []
        if !claims.isEmpty {
            if channelsToRestore.count >= 2 {
                playMulti(channels: channelsToRestore)
            } else if let primary {
                if let secondary {
                    playDual(primary: primary, secondary: secondary)
                } else {
                    play(primary)
                }
            }
        }
    }

    /// A memory warning, or the app leaving the screen, lets unwanted views go at once (never touching active PiP or
    /// background audio).
    func purge(_ level: PurgeLevel) {
        if level == .memoryWarning {
            lastThermalShouldThrottle = true
            applyQualityBudget()
            if !clipCapture.isRecording {
                let recorder = clipRecorder
                Task { await recorder.clearRollingBuffer() }
            }
        }
        releaseResources()
    }

    private func scheduleRelease() {
        releaseTask?.cancel()
        releaseTask = nil
        let hasExtraResources = extraSlots.values.contains { $0.madeView != nil || $0.engine != nil }
        guard claims.isEmpty, !hasPiPClaim, !isPiPActive,
              (made != nil || madeNative != nil || madeSecondaryNative != nil || nativeEngine != nil || secondaryNativeEngine != nil || hasExtraResources) else { return }
        releaseTask = Task { [weak self] in
            try? await Task.sleep(for: TwitchPlayerHost.releaseAfter)
            guard !Task.isCancelled else { return }
            self?.releaseResources()
        }
    }

    /// Lets unused views and engines go when nothing wants them: no view, no PiP, no channel, no sign-in open.
    private func releaseResources() {
        let anyExtraChannel = extraSlots.values.contains { $0.channel != nil }
        guard claims.isEmpty, !hasPiPClaim, !isPiPActive, channel == nil, secondaryChannel == nil, !anyExtraChannel, popup == nil else { return }
        releaseTask?.cancel()
        releaseTask = nil

        pipController.detach()
        #if os(iOS)
        dualPiPController.detach()
        #else
        floatingPanel.close(restoredUI: false)
        #endif
        destroyWebView()
        if let native = madeNative {
            madeNative = nil
            native.removeFromSuperview()
        }
        if let secondary = madeSecondaryNative {
            madeSecondaryNative = nil
            secondary.removeFromSuperview()
        }
        for slot in [TwitchStreamSlot.c, .d] {
            if let runtime = extraSlots[slot] {
                if let extraView = runtime.madeView {
                    runtime.madeView = nil
                    extraView.removeFromSuperview()
                }
                if let engine = runtime.engine {
                    runtime.engine = nil
                    let prev = runtime.lifecycleTask
                    prev?.cancel()
                    runtime.lifecycleTask = Task {
                        await prev?.value
                        await engine.stop()
                    }
                }
            }
        }
        #if os(iOS)
        stopAirPlay(reason: "purge", resumeNative: false)
        if let ap = madeAirPlay {
            madeAirPlay = nil
            ap.removeFromSuperview()
        }
        #endif
        if let engine = nativeEngine {
            nativeEngine = nil
            let prev = nativeLifecycleTask
            prev?.cancel()
            nativeLifecycleTask = Task {
                await prev?.value
                await engine.stop()
            }
        }
        if let engine = secondaryNativeEngine {
            secondaryNativeEngine = nil
            let prev = secondaryNativeLifecycleTask
            prev?.cancel()
            secondaryNativeLifecycleTask = Task {
                await prev?.value
                await engine.stop()
            }
        }
    }

    // MARK: popups

    fileprivate func showPopup(_ view: WKWebView) {
        popup = TwitchPopup(view: view)
    }

    /// The popup closed (sign-in done, or the owner closed it): reload the player.
    func dismissPopup() {
        guard popup != nil else { return }
        popup = nil
        hasCachedAuthToken = false
        reload()
    }

    fileprivate func popupClosed(_ view: WKWebView) {
        if popup?.view === view { dismissPopup() }
    }

    private func reset() {
        delay = nil
        bestDelay = nil
        isPlaying = false
        userPaused = false
        isLoading = false
        isBuffering = false
        isOffline = false
        hasPlaybackError = false
        isLowLatencyStream = false
        isCatchingUp = false
        variants = []
        selectedVariantID = nil
        behindSince = nil
        jumpCheck?.cancel()
        jumpCheck = nil
    }

    private func recordDelay(_ d: Double) {
        let quantized = (d * 10).rounded() / 10
        if delay != quantized {
            delay = quantized
        }
        let nextBest = min(bestDelay ?? quantized, quantized)
        if bestDelay != nextBest {
            bestDelay = nextBest
        }
        if isCatchingUp, !isBehind {
            isCatchingUp = false
            jumpCheck?.cancel()
        }
        if isBehind {
            let now = Date.now
            let since = behindSince ?? now
            behindSince = since
            if autoCatchUp,
               powerPolicy.allowLiveEdgeCatchUp,
               !isInBackground,
               !isCatchingUp,
               now.timeIntervalSince(since) >= Self.autoAfterSeconds,
               now.timeIntervalSince(lastJump) >= Self.autoCooldown {
                jumpToLive()
            }
        } else {
            behindSince = nil
        }
    }

    // MARK: native engine events

    private static func shortFallbackReason(_ raw: String) -> String {
        let lower = raw.lowercased()
        if lower.contains("timeout") { return "startup_timeout" }
        if lower.contains("segment") { return "segment_failed" }
        if lower.contains("playlist") { return "playlist_unavailable" }
        if lower.contains("codec") { return "unsupported_codec" }
        if lower.contains("integrity") { return "integrity" }
        if lower.contains("stall") { return "stalled" }
        return "error"
    }

    private func receiveNative(_ event: TwitchNativeEvent, sessionID: UInt64) {
        guard sessionID == nativeSessionID, activeMode == .lowLatency else { return }
        switch event {
        case .loading:
            isLoading = true
            isOffline = false
            hasPlaybackError = false
        case .streamURL(let url):
            resolvedMasterURL = url
            #if os(iOS)
            maybeStartAirPlayFromRoute()
            #endif
        case .variants(let list, let selectedID):
            variants = list
            selectedVariantID = selectedID
            if !hasLoggedVariants {
                hasLoggedVariants = true
                Breadcrumbs.add("twitch.native.variants", ["count": .int(list.count)])
            }
            applyQualityBudget()
            if isMinimizedBarMode {
                applyMinimizedBarSlotGating()
            }
            syncPiPAndNowPlaying()
        case .playing:
            isPlaying = true
            isLoading = false
            isBuffering = false
            isOffline = false
            hasPlaybackError = false
            if let started = nativeStartInstant {
                let elapsed = ContinuousClock.now - started
                let ms = Int(max(0, elapsed.components.seconds * 1_000 + elapsed.components.attoseconds / 1_000_000_000_000_000))
                nativeStartInstant = nil
                Breadcrumbs.add("twitch.native.playing", ["slot": .string("A"), "ms": .int(ms)])
                emitStreamReadyAnalytics(slot: .a, ms: ms, engine: nativeEngine)
            }
            syncPiPAndNowPlaying()
        case .paused:
            isPlaying = false
            syncNowPlaying()
        case .userPausedChanged(let paused):
            userPaused = paused
            if paused {
                isPlaying = false
            }
            syncPiPAndNowPlaying()
        case .offline:
            isOffline = true
            hasPlaybackError = false
            isPlaying = false
            isLoading = false
            isBuffering = false
            delay = nil
            nativeStartInstant = nil
            if isPiPActive && !isDualStream { endSinglePiP() }
            syncPiPAndNowPlaying()
            Breadcrumbs.add("twitch.native.offline")
        case .stats(let stats):
            if isLowLatencyStream != stats.isLowLatency {
                isLowLatencyStream = stats.isLowLatency
            }
            // Self-heal if `.loading` ever raced past `.playing`: active synchronizer clock means playback is live.
            if stats.isClockStarted && isLoading {
                isLoading = false
                if !isPlaying && stats.rate > 0 {
                    isPlaying = true
                }
            }
            if stats.isBuffering != lastLoggedBuffering {
                lastLoggedBuffering = stats.isBuffering
                Breadcrumbs.add("twitch.native.buffering", ["on": .bool(stats.isBuffering)])
            }
            if isBuffering != stats.isBuffering {
                isBuffering = stats.isBuffering
            }
            if let d = stats.delay, d > 0, isPlaying {
                recordDelay(d)
            }
        case .failed(let reason):
            Breadcrumbs.add("twitch.native.fallback", ["slot": .string("A"), "reason": .string(Self.shortFallbackReason(reason))])
            // Dual/multi-stream runs native display layers, and Kick/YouTube have no Twitch embed fallback:
            // record a retryable playback error rather than falsely marking a live stream offline.
            if isDualStream || !StreamAddress.platform(for: channel ?? "").supportsEmbedFallback {
                hasPlaybackError = true
                isOffline = false
                isPlaying = false
                isLoading = false
                isBuffering = false
                nativeStartInstant = nil
                syncPiPAndNowPlaying()
                return
            }
            // Native playback could not run for this stream: fall back to the Twitch embed for this session without
            // overwriting `preferredMode`, so the next channel tries low latency again.
            guard let current = channel else { return }
            #if os(iOS)
            if isPiPActive { pipController.stop() }
            #endif
            stopNative()
            fellBackToEmbed = true
            activeMode = .embed
            reset()
            syncPiPAndNowPlaying()
            startEmbed(current)
        }
    }

    private func receiveSecondaryNative(_ event: TwitchNativeEvent, sessionID: UInt64) {
        guard sessionID == secondaryNativeSessionID, activeMode == .lowLatency else { return }
        switch event {
        case .loading:
            secondaryIsLoading = true
            secondaryIsOffline = false
            secondaryHasPlaybackError = false
        case .streamURL:
            break
        case .variants(let list, let selectedID):
            secondaryVariants = list
            secondarySelectedVariantID = selectedID
            applyQualityBudget()
            if isMinimizedBarMode {
                applyMinimizedBarSlotGating()
            }
            syncPiPAndNowPlaying()
        case .playing:
            secondaryIsPlaying = true
            secondaryIsLoading = false
            secondaryIsBuffering = false
            secondaryIsOffline = false
            secondaryHasPlaybackError = false
            if let started = secondaryStartInstant {
                let elapsed = ContinuousClock.now - started
                let ms = Int(max(0, elapsed.components.seconds * 1_000 + elapsed.components.attoseconds / 1_000_000_000_000_000))
                secondaryStartInstant = nil
                Breadcrumbs.add("twitch.native.secondary.playing", ["slot": .string("B"), "ms": .int(ms)])
                emitStreamReadyAnalytics(slot: .b, ms: ms, engine: secondaryNativeEngine)
            }
            syncPiPAndNowPlaying()
        case .paused:
            secondaryIsPlaying = false
            syncNowPlaying()
        case .userPausedChanged(let paused):
            if paused {
                secondaryIsPlaying = false
            }
            syncPiPAndNowPlaying()
        case .offline:
            secondaryIsOffline = true
            secondaryHasPlaybackError = false
            secondaryIsPlaying = false
            secondaryIsLoading = false
            secondaryIsBuffering = false
            secondaryDelay = nil
            secondaryStartInstant = nil
            syncPiPAndNowPlaying()
            Breadcrumbs.add("twitch.native.secondary.offline")
        case .stats(let stats):
            if stats.isClockStarted && secondaryIsLoading {
                secondaryIsLoading = false
                if !secondaryIsPlaying && stats.rate > 0 {
                    secondaryIsPlaying = true
                }
            }
            if secondaryIsBuffering != stats.isBuffering {
                secondaryIsBuffering = stats.isBuffering
            }
            if let d = stats.delay, d > 0, secondaryIsPlaying {
                let quantized = (d * 10).rounded() / 10
                if secondaryDelay != quantized {
                    secondaryDelay = quantized
                }
            }
        case .failed(let reason):
            secondaryHasPlaybackError = true
            secondaryIsOffline = false
            secondaryIsPlaying = false
            secondaryIsLoading = false
            secondaryIsBuffering = false
            secondaryStartInstant = nil
            syncPiPAndNowPlaying()
            Breadcrumbs.add("twitch.native.secondary.failed", ["slot": .string("B"), "reason": .string(Self.shortFallbackReason(reason))])
        }
    }

    private func receiveExtraNative(_ event: TwitchNativeEvent, slot: TwitchStreamSlot, sessionID: UInt64) {
        guard let runtime = extraSlots[slot], sessionID == runtime.sessionID, activeMode == .lowLatency else { return }
        let existing = extraSlotStates[slot]
        var state = existing ?? TwitchSlotState(channel: runtime.channel)
        state.channel = runtime.channel
        switch event {
        case .loading:
            state.isLoading = true
            state.isOffline = false
            state.hasPlaybackError = false
            if state != existing { extraSlotStates[slot] = state }
        case .streamURL:
            break
        case .variants(let list, let selectedID):
            state.variants = list
            state.selectedVariantID = selectedID
            if state != existing { extraSlotStates[slot] = state }
            applyQualityBudget()
            if isMinimizedBarMode {
                applyMinimizedBarSlotGating()
            }
            syncPiPAndNowPlaying()
        case .playing:
            state.isPlaying = true
            state.isLoading = false
            state.isBuffering = false
            state.isOffline = false
            state.hasPlaybackError = false
            if state != existing { extraSlotStates[slot] = state }
            if let started = runtime.startInstant {
                let elapsed = ContinuousClock.now - started
                let ms = Int(max(0, elapsed.components.seconds * 1_000 + elapsed.components.attoseconds / 1_000_000_000_000_000))
                runtime.startInstant = nil
                Breadcrumbs.add("twitch.native.extra.playing", ["slot": .string(slot.label), "ms": .int(ms)])
                emitStreamReadyAnalytics(slot: slot, ms: ms, engine: runtime.engine)
            }
            syncPiPAndNowPlaying()
        case .paused:
            state.isPlaying = false
            if state != existing { extraSlotStates[slot] = state }
            syncNowPlaying()
        case .userPausedChanged(let paused):
            if paused {
                state.isPlaying = false
                if state != existing { extraSlotStates[slot] = state }
            }
            syncPiPAndNowPlaying()
        case .offline:
            state.isOffline = true
            state.hasPlaybackError = false
            state.isPlaying = false
            state.isLoading = false
            state.isBuffering = false
            state.delay = nil
            extraSlotDelays[slot] = nil
            if state != existing { extraSlotStates[slot] = state }
            runtime.startInstant = nil
            syncPiPAndNowPlaying()
            Breadcrumbs.add("twitch.native.extra.offline", ["slot": .string(slot.label)])
        case .stats(let stats):
            if stats.isClockStarted && state.isLoading {
                state.isLoading = false
                if !state.isPlaying && stats.rate > 0 {
                    state.isPlaying = true
                }
            }
            state.isBuffering = stats.isBuffering
            if let d = stats.delay, d > 0, state.isPlaying {
                extraSlotDelays[slot] = d
            }
            if state != existing {
                extraSlotStates[slot] = state
            }
        case .failed(let reason):
            state.hasPlaybackError = true
            state.isOffline = false
            state.isPlaying = false
            state.isLoading = false
            state.isBuffering = false
            if state != existing { extraSlotStates[slot] = state }
            runtime.startInstant = nil
            syncPiPAndNowPlaying()
            Breadcrumbs.add("twitch.native.extra.failed", ["slot": .string(slot.label), "reason": .string(Self.shortFallbackReason(reason))])
        }
    }

    private func emitStreamReadyAnalytics(slot: TwitchStreamSlot, ms: Int, engine: TwitchNativeEngine?) {
        let streams = max(1, activeChannels.count)
        let layout = activeLayoutTag
        let slotLetter = slot.letter
        Task {
            var values: [String: TelemetryValue] = await engine?.diagnosticSnapshot() ?? [:]
            values["slot"] = .string(slotLetter)
            values["streams"] = .int(streams)
            values["ms"] = .int(ms)
            values["layout"] = .string(layout)
            Analytics.event("twitch_stream_ready", values: values)
        }
    }

    // MARK: the embed page

    fileprivate func receive(_ body: Any) {
        guard activeMode == .embed, let m = body as? [String: Any], let e = m["e"] as? String else { return }
        switch e {
        case "ready":
            embedReady = true
            applyEmbedMute(isEffectivelyMuted)
        case "playing":
            isPlaying = true
            isOffline = false
            embedReady = true
            applyEmbedMute(isEffectivelyMuted)
        case "paused": isPlaying = false
        case "offline": isOffline = true; isPlaying = false; delay = nil
        case "online": isOffline = false
        case "stats":
            let paused = (m["paused"] as? Bool) ?? false
            guard let d = (m["delay"] as? NSNumber)?.doubleValue, d > 0, !paused else { return }
            recordDelay(d)
        default: break
        }
    }
}

/// The web view's message handler and UI delegate. Holds the host weakly, so the web view doesn't keep it alive in a cycle.
@MainActor
private final class TwitchMessageProxy: NSObject, WKScriptMessageHandler, WKUIDelegate {
    weak var host: TwitchPlayerHost?

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        host?.receive(message.body)
    }

    // window.open from the embed (its "Log in"): a web view from WebKit's configuration, so cookies are shared and
    // the popup keeps its opener.
    func webView(
        _ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        let popup = WKWebView(frame: .zero, configuration: configuration)
        popup.uiDelegate = self
        host?.showPopup(popup)
        return popup
    }

    // window.close from the sign-in page once it is done.
    func webViewDidClose(_ webView: WKWebView) {
        host?.popupClosed(webView)
    }
}

/// The popup the embed opened (Twitch's sign-in), shown in a sheet.
struct TwitchPopup: Identifiable {
    let id = UUID()
    let view: WKWebView
}

private struct TwitchPopupSheet: View {
    let popup: TwitchPopup
    let onClose: () -> Void

    var body: some View {
        NavigationStack {
            TwitchPopupWeb(view: popup.view)
                .ignoresSafeArea(edges: .bottom)
                .navigationTitle(Copy.Twitch.playerSignIn)
                #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
                #endif
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        CloseButton(cancels: true, action: onClose)
                    }
                }
        }
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 640)
        #endif
    }
}

#if os(iOS)
private struct TwitchPopupWeb: UIViewRepresentable {
    let view: WKWebView
    func makeUIView(context: Context) -> WKWebView { view }
    func updateUIView(_ view: WKWebView, context: Context) {}
}
#else
private struct TwitchPopupWeb: NSViewRepresentable {
    let view: WKWebView
    func makeNSView(context: Context) -> WKWebView { view }
    func updateNSView(_ view: WKWebView, context: Context) {}
}
#endif

/// The player for one channel. It adopts the app's one player, so the same channel keeps playing through layout changes and
/// a new channel switches in place. `showsDelay` adds the auto-hiding HUD (mode toggle, delay badge, and native controls).
struct TwitchPlayer: View {
    let channel: String
    var showsDelay = true
    /// Optional override for tapping the live native video surface (used by fullscreen mode so a single
    /// tap toggles the fullscreen buttons HUD cleanly without activating the embedded mini control bar).
    var onSurfaceTap: (() -> Void)? = nil
    /// Optional fullscreen trigger shown on the trailing edge of the native video overlay control bar.
    var onFullscreen: (() -> Void)? = nil

    @Environment(Pane.self) private var pane: Pane?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var id = UUID()
    @State private var showsNativeControls = false
    @State private var isHovering = false
    @State private var showsTransientEmbedPill = false
    @State private var hideControlsTask: Task<Void, Never>?
    @State private var hideEmbedPillTask: Task<Void, Never>?
    private var host: TwitchPlayerHost { .shared }

    private var isHolder: Bool { host.holder == id }
    private var isNative: Bool { host.activeMode == .lowLatency }
    private var showsNativeHUD: Bool {
        isNative && (showsNativeControls || isHovering || (!host.isPlaying && !host.isLoading && !host.isOffline))
    }
    private var showsTopPills: Bool {
        showsNativeHUD || (!isNative && (showsTransientEmbedPill || isHovering))
    }

    // Session replay (APP-API-CONTRACT 58): media is always masked.
    var body: some View {
        ZStack {
            TwitchPlayerSlot(
                holds: isHolder,
                mode: host.activeMode,
                airPlayActive: host.isAirPlayingVideo,
                airPlayProbing: host.isAirPlayProbing,
                pipActive: host.isPiPOwningViews
            )
                .background(Color.black)
                .mediaMask()
                .overlay {
                    if host.holder != nil, !isHolder {
                        Text(Copy.Twitch.playingElsewhere)
                            .font(Font.cobalt(13, .medium))
                            .foregroundStyle(.white.opacity(0.7))
                    }
                }

            // Native-only interactive tap layer & state overlays. Never present in embed mode so Twitch's iframe receives all input.
            #if os(macOS)
            if isHolder, host.isPiPActive {
                ViewThatFits {
                    Button(Copy.Twitch.closeFloatingWindow, systemImage: Symbol.Twitch.pipExit) {
                        host.togglePiP()
                    }
                    .buttonStyle(.glass)
                    .fixedSize()
                    .accessibilityIdentifier("twitch.pip.return")
                    Image(systemName: Symbol.Twitch.pipEnter).foregroundStyle(.secondary)
                }
            }
            #endif
            if isHolder, isNative, !(Platform.isMac && host.isPiPActive) {
                if let onSurfaceTap {
                    Color.clear
                        .contentShape(Rectangle())
                        .onTapGesture { onSurfaceTap() }
                } else if showsDelay {
                    Color.clear
                        .contentShape(Rectangle())
                        .onTapGesture { toggleNativeControls() }
                }
                nativeCenterStatus
            }

            if showsDelay, isHolder {
                ZStack {
                    VStack(spacing: 0) {
                        if showsTopPills {
                            MediaEdgeVignette(edge: .top, height: 64, intensity: 0.34)
                                .transition(.opacity)
                        }
                        Spacer(minLength: 0)
                        if showsNativeHUD {
                            MediaEdgeVignette(edge: .bottom, height: 80, intensity: 0.42)
                                .transition(.opacity)
                        }
                    }
                    .allowsHitTesting(false)

                    VStack(spacing: 0) {
                        if showsTopPills {
                            MediaGlassGroup(spacing: 6) {
                                HStack(spacing: 6) {
                                    Spacer(minLength: 0)
                                    TwitchModeMenu(host: host) {
                                        if isNative {
                                            scheduleHideControls()
                                        } else {
                                            flashEmbedPill()
                                        }
                                    }
                                    TwitchDelayBadge(host: host) {
                                        if isNative {
                                            scheduleHideControls()
                                        }
                                    }
                                }
                            }
                            .padding(.top, 4)
                            .padding(.horizontal, 10)
                            .transition(.opacity)
                        }

                        Spacer(minLength: 0)

                        if showsNativeHUD {
                            TwitchNativeControlBar(host: host, onFullscreen: onFullscreen) {
                                scheduleHideControls()
                            }
                            .padding(8)
                            .transition(.opacity)
                        }
                    }
                }
            }
        }
        .onHover { hovering in
            guard showsDelay else { return }
            isHovering = hovering
            if !hovering && showsNativeControls && host.isPlaying {
                scheduleHideControls()
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: showsTopPills)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: showsNativeHUD)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(StreamAddress.displayLabel(for: channel))'s stream")
        // only the view holding the player shows its sign-in sheet
        .sheet(item: Binding(get: { isHolder ? host.popup : nil },
                             set: { if $0 == nil, isHolder { host.dismissPopup() } })) { popup in
            TwitchPopupSheet(popup: popup) { host.dismissPopup() }
        }
        .onAppear {
            host.claim(id, channel: channel)
            if let pane {
                host.registerRestoreHandler { [weak pane] ch in
                    pane?.open(.stream(ch))
                }
            }
        }
        .onDisappear {
            hideControlsTask?.cancel()
            hideControlsTask = nil
            hideEmbedPillTask?.cancel()
            hideEmbedPillTask = nil
            isHovering = false
            host.release(id)
        }
        .onChange(of: channel) { _, new in
            if isHolder { host.play(new) }
        }
        .onChange(of: host.isPlaying) { _, playing in
            if playing && showsNativeControls {
                scheduleHideControls()
            }
        }
        .onChange(of: host.activeMode) { _, mode in
            if mode == .embed {
                showsNativeControls = false
                hideControlsTask?.cancel()
                hideControlsTask = nil
                flashEmbedPill()
            } else {
                showsTransientEmbedPill = false
                hideEmbedPillTask?.cancel()
                hideEmbedPillTask = nil
            }
        }
        .onChange(of: host.fellBackToEmbed) { _, fellBack in
            if fellBack {
                flashEmbedPill()
            }
        }
    }

    @ViewBuilder
    private var nativeCenterStatus: some View {
        if host.isOffline {
            Text(Copy.Twitch.offline)
                .font(Font.cobalt(12, .semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .mediaGlassCapsule(interactive: false)
        } else if host.hasPlaybackError {
            VStack(spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: Symbol.Twitch.warn)
                        .font(.system(size: 12, weight: .semibold))
                    Text(Copy.Twitch.streamError)
                        .font(Font.cobalt(12, .semibold))
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .mediaGlassCapsule(interactive: false)

                Button {
                    host.retrySlot(.a)
                } label: {
                    Label(Copy.Twitch.retry, systemImage: Symbol.Twitch.retry)
                        .font(Font.cobalt(11.5, .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .mediaGlassCapsule(interactive: true)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Copy.Twitch.retry)
                .accessibilityIdentifier("twitch.single.retry")
            }
        } else if host.isLoading || host.isBuffering {
            ProgressView()
                .tint(.white)
                .padding(12)
                .mediaGlassCircle(interactive: false)
        } else if host.isAirPlayingVideo {
            HStack(spacing: 6) {
                Image(systemName: Symbol.Twitch.airPlay)
                    .font(.system(size: 12, weight: .semibold))
                Text(Copy.Twitch.airPlaying)
                    .font(Font.cobalt(12, .semibold))
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .mediaGlassCapsule(interactive: false)
        } else if host.isPiPActive {
            HStack(spacing: 6) {
                Image(systemName: Symbol.Twitch.pipExit)
                    .font(.system(size: 12, weight: .semibold))
                Text(Copy.Twitch.inPiP)
                    .font(Font.cobalt(12, .semibold))
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .mediaGlassCapsule(interactive: false)
        } else if host.isAudioOnly {
            HStack(spacing: 6) {
                Image(systemName: Symbol.Twitch.audioOnly)
                    .font(.system(size: 12, weight: .semibold))
                Text(Copy.Twitch.audioOnly)
                    .font(Font.cobalt(12, .semibold))
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .mediaGlassCapsule(interactive: false)
        }
    }

    private func toggleNativeControls() {
        showsNativeControls.toggle()
        if showsNativeControls {
            scheduleHideControls()
        } else {
            hideControlsTask?.cancel()
            hideControlsTask = nil
        }
    }

    private func scheduleHideControls() {
        hideControlsTask?.cancel()
        hideControlsTask = Task {
            try? await Task.sleep(for: .seconds(3.5))
            guard !Task.isCancelled else { return }
            if host.isPlaying && !isHovering {
                showsNativeControls = false
            }
        }
    }

    private func flashEmbedPill() {
        guard showsDelay else { return }
        showsTransientEmbedPill = true
        hideEmbedPillTask?.cancel()
        hideEmbedPillTask = Task {
            try? await Task.sleep(for: .seconds(3.5))
            guard !Task.isCancelled else { return }
            if !isHovering {
                showsTransientEmbedPill = false
            }
        }
    }
}

/// Compact Clear Liquid Glass capsule in the auto-hiding player HUD: switches between low-latency native playback and
/// Twitch's embed, and exposes native quality + mute controls.
struct TwitchModeMenu: View {
    let host: TwitchPlayerHost
    var onInteract: (() -> Void)? = nil

    private var pillIcon: String {
        host.activeMode == .lowLatency ? Symbol.Twitch.lowLatency : Symbol.Twitch.embed
    }

    private var pillLabel: String {
        if host.activeMode == .lowLatency {
            return Copy.Twitch.playerLowLatency
        }
        return host.fellBackToEmbed ? Copy.Twitch.usingEmbed : Copy.Twitch.playerEmbedShort
    }

    var body: some View {
        Menu {
            Section(Copy.Twitch.playerMode) {
                Button {
                    host.setMode(.lowLatency)
                    onInteract?()
                } label: {
                    if host.activeMode == .lowLatency {
                        Label(Copy.Twitch.playerLowLatency, systemImage: "checkmark")
                    } else {
                        Label(Copy.Twitch.playerLowLatency, systemImage: Symbol.Twitch.lowLatency)
                    }
                }
                if StreamAddress.platform(for: host.channel ?? "").supportsEmbedFallback {
                    Button {
                        host.setMode(.embed)
                        onInteract?()
                    } label: {
                        if host.activeMode == .embed {
                            Label(Copy.Twitch.playerEmbed, systemImage: "checkmark")
                        } else {
                            Label(Copy.Twitch.playerEmbed, systemImage: Symbol.Twitch.embed)
                        }
                    }
                }
            }

            if host.activeMode == .lowLatency, !host.isAirPlayingVideo, !host.variants.isEmpty {
                Menu {
                    ForEach(host.variants) { variant in
                        Button {
                            host.selectVariant(variant.id)
                            onInteract?()
                        } label: {
                            if variant.id == host.selectedVariantID {
                                Label(variant.shortLabel, systemImage: "checkmark")
                            } else {
                                Text(variant.shortLabel)
                            }
                        }
                    }
                } label: {
                    Label(host.selectedVariant?.shortLabel ?? Copy.Twitch.quality, systemImage: Symbol.Twitch.quality)
                }
            }

            if host.activeMode == .lowLatency {
                Divider()
                Button {
                    host.toggleMute()
                    onInteract?()
                } label: {
                    Label(
                        host.isMuted ? Copy.Twitch.unmute : Copy.Twitch.mute,
                        systemImage: host.isMuted ? Symbol.Twitch.unmuted : Symbol.Twitch.muted
                    )
                }
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: pillIcon)
                    .font(.system(size: 10, weight: .bold))
                Text(pillLabel)
                    .font(Font.cobalt(11, .semibold))
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .mediaGlassCapsule()
            .frame(minHeight: Metrics.hit)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Copy.Twitch.playerMode)
        .accessibilityValue(pillLabel)
        .help(Copy.Twitch.playerMode)
    }
}

/// Clear Liquid Glass bottom HUD strip shown on tap in low-latency native mode.
private struct TwitchNativeControlBar: View {
    let host: TwitchPlayerHost
    var onFullscreen: (() -> Void)? = nil
    let onInteract: () -> Void

    private var showsPauseGlyph: Bool {
        !host.userPaused && (host.isPlaying || host.isLoading || host.isBuffering)
    }

    private var powerStatusHeader: (label: String, icon: String, tint: Color)? {
        switch host.powerPolicy.tier {
        case .extreme:
            let label = host.isAudioOnly ? Copy.Twitch.powerExtremeAudioOnly : Copy.Twitch.powerExtremeCap
            return (label, "battery.25", .orange)
        case .lowPower:
            return (Copy.Twitch.powerLowPowerCap, "battery.25", .yellow)
        case .balanced:
            return (Copy.Twitch.powerThermalBalancedCap, "thermometer.medium", .yellow)
        case .standard:
            if host.isThermalThrottled {
                return (Copy.Twitch.thermalSteppedDown, "thermometer.medium", .yellow)
            }
            return nil
        }
    }

    var body: some View {
        MediaGlassGroup(spacing: 8) {
            HStack(spacing: 4) {
                Button {
                    host.setPaused(showsPauseGlyph)
                    onInteract()
                } label: {
                    Label(showsPauseGlyph ? Copy.Twitch.pause : Copy.Twitch.play,
                          systemImage: showsPauseGlyph ? "pause.fill" : "play.fill")
                        .labelStyle(.iconOnly)
                        .font(.system(size: 14, weight: .semibold))
                        .frame(width: Metrics.hit, height: Metrics.hit)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(showsPauseGlyph ? Copy.Twitch.pause : Copy.Twitch.play)

                Button {
                    host.toggleMute()
                    onInteract()
                } label: {
                    Label(host.isMuted ? Copy.Twitch.unmute : Copy.Twitch.mute,
                          systemImage: host.isMuted ? Symbol.Twitch.muted : Symbol.Twitch.unmuted)
                        .labelStyle(.iconOnly)
                        .font(.system(size: 14, weight: .semibold))
                        .frame(width: Metrics.hit, height: Metrics.hit)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(host.isMuted ? Copy.Twitch.unmute : Copy.Twitch.mute)

                Spacer(minLength: 0)

                if host.canTogglePiP {
                    Button {
                        host.togglePiP()
                        onInteract()
                    } label: {
                        Label(
                            host.isPiPActive ? Copy.Twitch.pipExit : Copy.Twitch.pipEnter,
                            systemImage: host.isPiPActive ? Symbol.Twitch.pipExit : Symbol.Twitch.pipEnter
                        )
                        .labelStyle(.iconOnly)
                        .font(.system(size: 14, weight: .semibold))
                        .frame(width: Metrics.hit, height: Metrics.hit)
                        .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(host.isPiPActive ? Copy.Twitch.pipExit : Copy.Twitch.pipEnter)
                }

                #if os(iOS)
                TwitchAirPlayButton(tint: .white)
                    .frame(width: Metrics.hit, height: Metrics.hit)
                    .accessibilityLabel(Copy.Twitch.airPlay)
                #endif

                if !host.isAirPlayingVideo, !host.variants.isEmpty {
                    Capsule()
                        .fill(.white.opacity(0.22))
                        .frame(width: 1, height: 18)
                        .padding(.horizontal, 2)
                        .accessibilityHidden(true)

                    Menu {
                        if host.hasAudioOnlyVariant {
                            Button {
                                host.toggleAudioOnly()
                                onInteract()
                            } label: {
                                if host.isAudioOnly {
                                    Label(Copy.Twitch.restoreVideo, systemImage: Symbol.Twitch.quality)
                                } else {
                                    Label(
                                        host.powerPolicy.isExtreme ? Copy.Twitch.audioOnlyRecommended : Copy.Twitch.audioOnly,
                                        systemImage: Symbol.Twitch.audioOnly
                                    )
                                }
                            }
                            Divider()
                        }

                        if let header = powerStatusHeader {
                            Section {
                                ForEach(host.variants) { variant in
                                    Button {
                                        host.selectVariant(variant.id)
                                        onInteract()
                                    } label: {
                                        if variant.id == host.selectedVariantID {
                                            Label(variant.shortLabel, systemImage: "checkmark")
                                        } else {
                                            Text(variant.shortLabel)
                                        }
                                    }
                                }
                            } header: {
                                Label(header.label, systemImage: header.icon)
                            }
                            if host.hasManualQualityOverrides {
                                Divider()
                                Button {
                                    host.resetAutoQuality()
                                    onInteract()
                                } label: {
                                    Label(Copy.Twitch.qualityResetAuto, systemImage: "arrow.counterclockwise")
                                }
                            }
                        } else {
                            ForEach(host.variants) { variant in
                                Button {
                                    host.selectVariant(variant.id)
                                    onInteract()
                                } label: {
                                    if variant.id == host.selectedVariantID {
                                        Label(variant.shortLabel, systemImage: "checkmark")
                                    } else {
                                        Text(variant.shortLabel)
                                    }
                                }
                            }
                        }
                    } label: {
                        HStack(spacing: 3) {
                            if let header = powerStatusHeader {
                                Image(systemName: header.icon)
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(header.tint)
                            }
                            Text(host.selectedVariant?.shortLabel ?? Copy.Twitch.quality)
                                .font(Font.cobalt(11.5, .semibold).monospacedDigit())
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.system(size: 8.5, weight: .semibold))
                                .opacity(0.75)
                        }
                        .padding(.horizontal, 10)
                        .frame(minHeight: Metrics.hit)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Copy.Twitch.quality)
                }

                if let onFullscreen {
                    Button {
                        onFullscreen()
                        onInteract()
                    } label: {
                        Label(Copy.Twitch.fullscreenEnter, systemImage: Symbol.Twitch.fullscreenEnter)
                            .labelStyle(.iconOnly)
                            .font(.system(size: 14, weight: .semibold))
                            .frame(width: Metrics.hit, height: Metrics.hit)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .help(Copy.Twitch.fullscreenEnter)
                    .accessibilityLabel(Copy.Twitch.fullscreenEnter)
                    .accessibilityIdentifier("twitch.native.fullscreen")
                }
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 8)
            .padding(.vertical, 2)
            .mediaGlassCapsule(interactive: false)
        }
    }
}

/// "2.1 s" while near live; "4.8 s behind · jump to live" when the stream drifted. Tap to jump.
struct TwitchDelayBadge: View {
    let host: TwitchPlayerHost
    var onInteract: (() -> Void)? = nil

    var body: some View {
        if let delay = host.delay {
            Button {
                host.jumpToLive()
                onInteract?()
            } label: {
                HStack(spacing: 5) {
                    Circle()
                        .fill(host.isBehind ? Color.yellow : Color.green)
                        .frame(width: 6, height: 6)
                    Text(host.isCatchingUp ? Copy.Twitch.catchingUp
                         : host.isBehind ? Copy.Twitch.behind(delay) : Copy.Twitch.delay(delay))
                        .font(Font.cobalt(11, .semibold).monospacedDigit())
                    if host.isBehind, !host.isCatchingUp {
                        Image(systemName: Symbol.Twitch.jumpToLive)
                            .font(.system(size: 10, weight: .bold))
                    }
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .mediaGlassCapsule()
                .frame(minHeight: Metrics.hit)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(host.isBehind ? Copy.Twitch.behind(delay) : Copy.Twitch.delay(delay))
            .accessibilityHint(Copy.Twitch.jumpToLive)
            .help(Copy.Twitch.jumpToLive)
            .animation(.easeOut(duration: 0.2), value: host.isBehind)
        }
    }
}

/// Where the shared player view (native display layer, AirPlay layer, or web view) sits while this view holds it.
/// Holding is decided by `TwitchPlayer` (appear and disappear); the slot only moves the active view in and removes the inactive one.
#if os(iOS)
private final class TwitchPlayerSlotView: UIView {
    var holds = false
    var mode: TwitchPlayerMode = .lowLatency
    var airPlayActive = false
    var airPlayProbing = false
    var pipActive = false

    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard window != nil, holds else { return }
        attachTargetIfEligible()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        for sub in subviews where sub.frame != bounds {
            sub.frame = bounds
        }
        if window != nil, holds, subviews.isEmpty {
            attachTargetIfEligible()
        }
    }

    func attachTargetIfEligible() {
        // only a holder asks for the active view, so a slot left on screen never rebuilds one that was let go
        guard holds else { return }
        let host = TwitchPlayerHost.shared
        let primary: UIView
        var backing: UIView?
        if mode == .lowLatency {
            if airPlayActive {
                primary = host.airPlayView
            } else {
                primary = host.nativeView
                if airPlayProbing {
                    backing = host.airPlayView
                }
            }
        } else {
            primary = host.webView
        }

        // Never yank `nativeView` out of Picture-in-Picture while PiP is starting or hosting its `AVSampleBufferDisplayLayer`.
        let holdNativeForPiP = (pipActive || host.isPiPOwningViews) && primary === host.nativeView

        for sub in subviews where sub !== primary && sub !== backing {
            sub.removeFromSuperview()
        }
        if let backing {
            if backing.superview !== self {
                if window != nil || backing.superview?.window == nil {
                    backing.removeFromSuperview()
                    backing.autoresizingMask = [.flexibleWidth, .flexibleHeight]
                    insertSubview(backing, at: 0)
                }
            }
            if backing.superview === self && backing.frame != bounds {
                backing.frame = bounds
            }
        }
        if !holdNativeForPiP {
            // Never steal a live surface out of an on-screen superview while this container is still off-window;
            // `didMoveToWindow()` will adopt it once this container enters the hierarchy.
            if primary.superview !== self {
                if window == nil && primary.superview?.window != nil {
                    return
                }
                primary.removeFromSuperview()
                primary.autoresizingMask = [.flexibleWidth, .flexibleHeight]
                addSubview(primary)
                if primary === host.nativeView {
                    host.notifyNativeViewReparented(for: .primary)
                }
            } else if backing != nil {
                bringSubviewToFront(primary)
            }
            if primary.frame != bounds {
                primary.frame = bounds
            }
        }
    }
}

private struct TwitchPlayerSlot: UIViewRepresentable {
    let holds: Bool
    let mode: TwitchPlayerMode
    let airPlayActive: Bool
    let airPlayProbing: Bool
    let pipActive: Bool

    func makeUIView(context: Context) -> TwitchPlayerSlotView {
        let slot = TwitchPlayerSlotView()
        slot.backgroundColor = .black
        slot.clipsToBounds = true
        return slot
    }

    func updateUIView(_ slot: TwitchPlayerSlotView, context: Context) {
        slot.holds = holds
        slot.mode = mode
        slot.airPlayActive = airPlayActive
        slot.airPlayProbing = airPlayProbing
        slot.pipActive = pipActive
        slot.attachTargetIfEligible()
    }
}
#else
private final class TwitchPlayerSlotView: NSView {
    var holds = false
    var mode: TwitchPlayerMode = .lowLatency
    var pipActive = false

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil, holds else { return }
        attachTargetIfEligible()
    }

    override func layout() {
        super.layout()
        for sub in subviews where sub.frame != bounds {
            sub.frame = bounds
        }
        if window != nil, holds, subviews.isEmpty {
            attachTargetIfEligible()
        }
    }

    func attachTargetIfEligible() {
        // only a holder asks for the active view, so a slot left on screen never rebuilds one that was let go
        guard holds else { return }
        let host = TwitchPlayerHost.shared
        let target: NSView = mode == .lowLatency
            ? host.nativeView
            : host.webView
        let heldByPanel = pipActive || host.isPiPOwningViews

        for sub in subviews where sub !== target {
            sub.removeFromSuperview()
        }
        if !heldByPanel {
            if target.superview !== self {
                if window == nil && target.superview?.window != nil {
                    return
                }
                target.removeFromSuperview()
                target.autoresizingMask = [.width, .height]
                addSubview(target)
                if mode == .lowLatency {
                    host.notifyNativeViewReparented(for: .primary)
                }
            }
            if target.frame != bounds {
                target.frame = bounds
            }
        }
    }
}

private struct TwitchPlayerSlot: NSViewRepresentable {
    let holds: Bool
    let mode: TwitchPlayerMode
    let airPlayActive: Bool
    let airPlayProbing: Bool
    let pipActive: Bool

    func makeNSView(context: Context) -> TwitchPlayerSlotView {
        let slot = TwitchPlayerSlotView()
        slot.wantsLayer = true
        slot.layer?.backgroundColor = NSColor.black.cgColor
        return slot
    }

    func updateNSView(_ slot: TwitchPlayerSlotView, context: Context) {
        slot.holds = holds
        slot.mode = mode
        slot.pipActive = pipActive
        slot.attachTargetIfEligible()
    }
}
#endif

// MARK: - Multi-Stream Native Video Slot Surfaces & iOS PiP Source Anchor

#if os(iOS)
/// Embeds a single `TwitchNativeVideoView` (Slot A/B/C/D) in `TwitchDualStage` while holding a live claim.
/// Uses per-surface ownership + `dismantleUIView` + window guards so a fading/exiting container can never steal
/// a live `AVSampleBufferDisplayLayer` away from the active on-screen container.
struct TwitchNativeSlotSurface: UIViewRepresentable {
    let slot: TwitchStreamSlot
    let holds: Bool
    let pipActive: Bool

    init(slot: TwitchStreamSlot, holds: Bool, pipActive: Bool) {
        self.slot = slot
        self.holds = holds
        self.pipActive = pipActive
    }

    init(slot: TwitchDualSlot, holds: Bool, pipActive: Bool) {
        self.slot = slot == .primary ? .a : .b
        self.holds = holds
        self.pipActive = pipActive
    }

    func makeUIView(context: Context) -> UIView {
        let container = TwitchDualSurfaceContainerView()
        container.backgroundColor = .black
        container.clipsToBounds = true
        container.slot = slot
        container.holds = holds
        container.pipActive = pipActive
        if holds {
            TwitchPlayerHost.shared.registerActiveSurface(container.surfaceID, for: slot)
        }
        return container
    }

    func updateUIView(_ view: UIView, context: Context) {
        guard let container = view as? TwitchDualSurfaceContainerView else { return }
        guard !container.isDismantled else { return }
        let slotChanged = container.slot != slot
        if slotChanged {
            TwitchPlayerHost.shared.unregisterSurface(container.surfaceID, for: container.slot)
            container.slot = slot
            if holds {
                TwitchPlayerHost.shared.registerActiveSurface(container.surfaceID, for: slot)
            }
        }
        container.holds = holds
        container.pipActive = pipActive
        container.attachTargetIfEligible()
    }

    static func dismantleUIView(_ view: UIView, coordinator: ()) {
        guard let container = view as? TwitchDualSurfaceContainerView else { return }
        container.isDismantled = true
        TwitchPlayerHost.shared.unregisterSurface(container.surfaceID, for: container.slot)
    }
}

private final class TwitchDualSurfaceContainerView: UIView {
    let surfaceID = UUID()
    var slot: TwitchStreamSlot = .a
    var holds = false
    var pipActive = false
    var isDismantled = false

    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard window != nil, !isDismantled, holds else { return }
        attachTargetIfEligible()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        for sub in subviews where sub.frame != bounds {
            sub.frame = bounds
        }
        if window != nil, !isDismantled, holds, subviews.isEmpty {
            attachTargetIfEligible()
        }
    }

    func attachTargetIfEligible() {
        guard holds, !isDismantled else { return }
        let host = TwitchPlayerHost.shared
        guard host.isActiveSurface(surfaceID, for: slot) else { return }
        let target = host.nativeView(for: slot)
        for sub in subviews where sub !== target {
            sub.removeFromSuperview()
        }
        guard !pipActive, !host.isPiPOwningViews else { return }
        // Never steal a live surface out of an on-screen superview while this container is still off-window;
        // `didMoveToWindow()` will claim it as soon as this container enters the hierarchy.
        if window == nil && target.superview?.window != nil {
            return
        }
        if target.superview !== self {
            target.removeFromSuperview()
            target.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            target.isHidden = false
            target.alpha = 1
            addSubview(target)
            host.notifyNativeViewReparented(for: slot)
        }
        if target.frame != bounds {
            target.frame = bounds
        }
    }
}

/// Zero-chrome `UIView` mounted behind `TwitchDualStage` so `AVPictureInPictureController.ContentSource`
/// has a live `activeVideoCallSourceView` in the window hierarchy for dual-stream PiP.
struct TwitchDualPiPSourceAnchor: UIViewRepresentable {
    func makeUIView(context: Context) -> UIView {
        let view = TwitchDualPiPAnchorView()
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ view: UIView, context: Context) {
        if view.window != nil {
            TwitchPlayerHost.shared.registerDualPiPSourceView(view)
        }
    }
}

private final class TwitchDualPiPAnchorView: UIView {
    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil {
            TwitchPlayerHost.shared.registerDualPiPSourceView(self)
        }
    }
}
#else
/// Embeds a single `TwitchNativeVideoView` (Slot A/B/C/D) in `TwitchDualStage` on macOS.
/// Uses per-surface ownership + `dismantleNSView` + window guards so exiting containers cannot steal live layers.
struct TwitchNativeSlotSurface: NSViewRepresentable {
    let slot: TwitchStreamSlot
    let holds: Bool
    let pipActive: Bool

    init(slot: TwitchStreamSlot, holds: Bool, pipActive: Bool) {
        self.slot = slot
        self.holds = holds
        self.pipActive = pipActive
    }

    init(slot: TwitchDualSlot, holds: Bool, pipActive: Bool) {
        self.slot = slot == .primary ? .a : .b
        self.holds = holds
        self.pipActive = pipActive
    }

    func makeNSView(context: Context) -> NSView {
        let container = TwitchDualSurfaceContainerView()
        container.wantsLayer = true
        container.layer?.backgroundColor = NSColor.black.cgColor
        container.slot = slot
        container.holds = holds
        container.pipActive = pipActive
        if holds {
            TwitchPlayerHost.shared.registerActiveSurface(container.surfaceID, for: slot)
        }
        return container
    }

    func updateNSView(_ view: NSView, context: Context) {
        guard let container = view as? TwitchDualSurfaceContainerView else { return }
        guard !container.isDismantled else { return }
        let slotChanged = container.slot != slot
        if slotChanged {
            TwitchPlayerHost.shared.unregisterSurface(container.surfaceID, for: container.slot)
            container.slot = slot
            if holds {
                TwitchPlayerHost.shared.registerActiveSurface(container.surfaceID, for: slot)
            }
        }
        container.holds = holds
        container.pipActive = pipActive
        container.attachTargetIfEligible()
    }

    static func dismantleNSView(_ view: NSView, coordinator: ()) {
        guard let container = view as? TwitchDualSurfaceContainerView else { return }
        container.isDismantled = true
        TwitchPlayerHost.shared.unregisterSurface(container.surfaceID, for: container.slot)
    }
}

private final class TwitchDualSurfaceContainerView: NSView {
    let surfaceID = UUID()
    var slot: TwitchStreamSlot = .a
    var holds = false
    var pipActive = false
    var isDismantled = false

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil, !isDismantled, holds else { return }
        attachTargetIfEligible()
    }

    override func layout() {
        super.layout()
        for sub in subviews where sub.frame != bounds {
            sub.frame = bounds
        }
        if window != nil, !isDismantled, holds, subviews.isEmpty {
            attachTargetIfEligible()
        }
    }

    func attachTargetIfEligible() {
        guard holds, !isDismantled else { return }
        let host = TwitchPlayerHost.shared
        guard host.isActiveSurface(surfaceID, for: slot) else { return }
        let target = host.nativeView(for: slot)
        for sub in subviews where sub !== target {
            sub.removeFromSuperview()
        }
        guard !pipActive, !host.isPiPOwningViews else { return }
        if window == nil && target.superview?.window != nil {
            return
        }
        if target.superview !== self {
            target.removeFromSuperview()
            target.autoresizingMask = [.width, .height]
            target.isHidden = false
            target.alphaValue = 1
            addSubview(target)
            host.notifyNativeViewReparented(for: slot)
        }
        if target.frame != bounds {
            target.frame = bounds
        }
    }
}
#endif

