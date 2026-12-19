import Foundation

/// A recording marks one continuous interval in the source VOD. Pausing, buffering
/// and changing playback speed require no timer or separate media encoder.
public struct TwitchVODRecording: Equatable, Sendable {
    public let start: Double
    public let limit: Double

    public init?(playhead: Double, duration: Double) {
        guard playhead.isFinite, duration.isFinite, playhead >= 0, duration - playhead >= 1 else { return nil }
        start = playhead
        limit = min(duration, playhead + EditValidation.maxSeconds)
    }

    public func elapsed(at playhead: Double) -> Double {
        max(0, min(playhead, limit) - start)
    }

    /// The extractor needs one second of actual source media.
    public func clip(endingAt playhead: Double) -> ClosedRange<Double>? {
        guard playhead.isFinite, elapsed(at: playhead) >= 1 else { return nil }
        return start...min(playhead, limit)
    }
}
