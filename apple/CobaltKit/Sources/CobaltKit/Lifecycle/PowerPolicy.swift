import Foundation

/// User-selected power preference persisted in `Settings` and resolved by `PowerPolicy`.
public enum PowerPreference: String, Sendable, Equatable, CaseIterable, Codable {
    case auto
    case standard
    case lowPower
    case extreme

    public var label: String {
        switch self {
        case .auto: "Auto (Follow iOS)"
        case .standard: "Standard"
        case .lowPower: "Low Power"
        case .extreme: "Extreme Low Power"
        }
    }
}

/// Active power-conservation tier resolved from `PowerPreference`, thermal state, iOS Low Power Mode, and memory pressure.
public enum PowerTier: Int, Sendable, Equatable, Comparable, CaseIterable {
    case standard = 0
    case balanced = 1
    case lowPower = 2
    case extreme = 3

    public static func < (lhs: PowerTier, rhs: PowerTier) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    public var telemetryName: String {
        switch self {
        case .standard: "standard"
        case .balanced: "balanced"
        case .lowPower: "low_power"
        case .extreme: "extreme"
        }
    }

    public var label: String {
        switch self {
        case .standard: "Standard"
        case .balanced: "Balanced"
        case .lowPower: "Low Power"
        case .extreme: "Extreme Low Power"
        }
    }
}

/// Operating mode for `FrameMonitor`'s `CADisplayLink` frame probe.
public enum FrameMonitorMode: String, Sendable, Equatable {
    case full
    case capped60
    case disabled
}

/// Operating mode for `HangSampler`'s background main-thread watcher.
public enum HangSamplerMode: String, Sendable, Equatable {
    case active
    case relaxed
    case paused
}

/// Resolved, immutable power/thermal budget snapshot read by video, chat, UI, and telemetry subsystems.
/// Pure `Sendable, Equatable` value type with zero UIKit, AppKit, or MainActor dependencies.
public struct PowerPolicy: Sendable, Equatable {
    public let tier: PowerTier
    public let preference: PowerPreference

    // MARK: Video / HLS / Radio budgets

    public let allowHLSOverlapPrefetch: Bool
    public let preferStandardHLSSegments: Bool
    public let useBurstHLSFetching: Bool
    public let hlsPlaylistPollMs: Int
    public let hlsStatsIntervalMs: Int
    public let hlsDelayQuantumSeconds: Double
    public let allowLiveEdgeCatchUp: Bool
    public let singleVideoDecoderOnly: Bool
    public let clipBufferSeconds: Double

    // MARK: Chat / Emotes / Shaders / UI budgets

    public let chatPublishGapMs: Int
    public let chatLineLimit: Int
    public let combinedChatLineLimit: Int
    public let youtubeChatPollMultiplier: Double
    public let allowChatCosmeticGQL: Bool
    public let cosmeticCoalesceMs: Int
    public let allowSevenTvEventSocket: Bool
    public let allowBackgroundEmoteSync: Bool
    public let allowAnimatedEmotes: Bool
    public let emoteMotionScale: Double
    public let emoteMaxFPS: Double
    public let allowAnimatedPaints: Bool
    public let allowPaintShaders: Bool
    public let allowPaintShadows: Bool
    public let allowLiveMediaGlass: Bool

    // MARK: Telemetry / System budgets

    public let allowSessionReplay: Bool
    public let frameMonitorMode: FrameMonitorMode
    public let hangSamplerMode: HangSamplerMode
    public let allowVerboseUITelemetry: Bool
    public let deferBackgroundTelemetryUpload: Bool
    public let allowDecorativeMotion: Bool

    public var isConserving: Bool { tier >= .lowPower }
    public var isExtreme: Bool { tier == .extreme }

    /// Constructs the canonical budget table for a resolved `PowerTier`.
    public static func forTier(_ tier: PowerTier, preference: PowerPreference = .auto) -> PowerPolicy {
        switch tier {
        case .standard:
            return PowerPolicy(
                tier: .standard,
                preference: preference,
                allowHLSOverlapPrefetch: true,
                preferStandardHLSSegments: false,
                useBurstHLSFetching: false,
                hlsPlaylistPollMs: 650,
                hlsStatsIntervalMs: 1000,
                hlsDelayQuantumSeconds: 0.5,
                allowLiveEdgeCatchUp: true,
                singleVideoDecoderOnly: false,
                clipBufferSeconds: 60,
                chatPublishGapMs: 150,
                chatLineLimit: 300,
                combinedChatLineLimit: 400,
                youtubeChatPollMultiplier: 1.0,
                allowChatCosmeticGQL: true,
                cosmeticCoalesceMs: 80,
                allowSevenTvEventSocket: true,
                allowBackgroundEmoteSync: true,
                allowAnimatedEmotes: true,
                emoteMotionScale: 1.0,
                emoteMaxFPS: 20,
                allowAnimatedPaints: true,
                allowPaintShaders: true,
                allowPaintShadows: true,
                allowLiveMediaGlass: true,
                allowSessionReplay: true,
                frameMonitorMode: .full,
                hangSamplerMode: .active,
                allowVerboseUITelemetry: true,
                deferBackgroundTelemetryUpload: false,
                allowDecorativeMotion: true
            )
        case .balanced:
            return PowerPolicy(
                tier: .balanced,
                preference: preference,
                allowHLSOverlapPrefetch: false,
                preferStandardHLSSegments: false,
                useBurstHLSFetching: false,
                hlsPlaylistPollMs: 950,
                hlsStatsIntervalMs: 1500,
                hlsDelayQuantumSeconds: 0.5,
                allowLiveEdgeCatchUp: true,
                singleVideoDecoderOnly: false,
                clipBufferSeconds: 30,
                chatPublishGapMs: 250,
                chatLineLimit: 180,
                combinedChatLineLimit: 240,
                youtubeChatPollMultiplier: 1.5,
                allowChatCosmeticGQL: true,
                cosmeticCoalesceMs: 500,
                allowSevenTvEventSocket: true,
                allowBackgroundEmoteSync: true,
                allowAnimatedEmotes: true,
                emoteMotionScale: 0.5,
                emoteMaxFPS: 12,
                allowAnimatedPaints: false,
                allowPaintShaders: true,
                allowPaintShadows: true,
                allowLiveMediaGlass: true,
                allowSessionReplay: false,
                frameMonitorMode: .capped60,
                hangSamplerMode: .relaxed,
                allowVerboseUITelemetry: false,
                deferBackgroundTelemetryUpload: false,
                allowDecorativeMotion: false
            )
        case .lowPower:
            return PowerPolicy(
                tier: .lowPower,
                preference: preference,
                allowHLSOverlapPrefetch: false,
                preferStandardHLSSegments: true,
                useBurstHLSFetching: false,
                hlsPlaylistPollMs: 1500,
                hlsStatsIntervalMs: 2000,
                hlsDelayQuantumSeconds: 1.0,
                allowLiveEdgeCatchUp: false,
                singleVideoDecoderOnly: false,
                clipBufferSeconds: 20,
                chatPublishGapMs: 400,
                chatLineLimit: 120,
                combinedChatLineLimit: 160,
                youtubeChatPollMultiplier: 2.0,
                allowChatCosmeticGQL: false,
                cosmeticCoalesceMs: 1000,
                allowSevenTvEventSocket: false,
                allowBackgroundEmoteSync: false,
                allowAnimatedEmotes: false,
                emoteMotionScale: 0.0,
                emoteMaxFPS: 0,
                allowAnimatedPaints: false,
                allowPaintShaders: true,
                allowPaintShadows: false,
                allowLiveMediaGlass: false,
                allowSessionReplay: false,
                frameMonitorMode: .disabled,
                hangSamplerMode: .paused,
                allowVerboseUITelemetry: false,
                deferBackgroundTelemetryUpload: true,
                allowDecorativeMotion: false
            )
        case .extreme:
            return PowerPolicy(
                tier: .extreme,
                preference: preference,
                allowHLSOverlapPrefetch: false,
                preferStandardHLSSegments: true,
                useBurstHLSFetching: true,
                hlsPlaylistPollMs: 2500,
                hlsStatsIntervalMs: 3000,
                hlsDelayQuantumSeconds: 1.0,
                allowLiveEdgeCatchUp: false,
                singleVideoDecoderOnly: true,
                clipBufferSeconds: 0,
                chatPublishGapMs: 800,
                chatLineLimit: 80,
                combinedChatLineLimit: 100,
                youtubeChatPollMultiplier: 4.0,
                allowChatCosmeticGQL: false,
                cosmeticCoalesceMs: 1000,
                allowSevenTvEventSocket: false,
                allowBackgroundEmoteSync: false,
                allowAnimatedEmotes: false,
                emoteMotionScale: 0.0,
                emoteMaxFPS: 0,
                allowAnimatedPaints: false,
                allowPaintShaders: false,
                allowPaintShadows: false,
                allowLiveMediaGlass: false,
                allowSessionReplay: false,
                frameMonitorMode: .disabled,
                hangSamplerMode: .paused,
                allowVerboseUITelemetry: false,
                deferBackgroundTelemetryUpload: true,
                allowDecorativeMotion: false
            )
        }
    }

    /// Resolves the active `PowerPolicy` from user preference and live OS thermal/power/memory signals.
    public static func resolve(
        preference: PowerPreference,
        thermal: ProcessInfo.ThermalState,
        isLowPowerMode: Bool,
        memoryPressure: Bool
    ) -> PowerPolicy {
        let tier: PowerTier
        switch preference {
        case .auto:
            if isLowPowerMode || thermal == .critical {
                tier = .extreme
            } else if thermal == .serious || memoryPressure {
                tier = .lowPower
            } else if thermal == .fair {
                tier = .balanced
            } else {
                tier = .standard
            }
        case .standard:
            if thermal == .critical {
                tier = .extreme
            } else if memoryPressure {
                tier = .lowPower
            } else if thermal == .serious {
                tier = .balanced
            } else {
                tier = .standard
            }
        case .lowPower:
            if isLowPowerMode || thermal == .critical {
                tier = .extreme
            } else {
                tier = .lowPower
            }
        case .extreme:
            tier = .extreme
        }
        return forTier(tier, preference: preference)
    }
}
