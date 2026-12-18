import Foundation

// Immutable, Sendable, Equatable snapshots and hype/emote-spike aggregation for synchronized
// Twitch VOD chat replay (apple/ARCHITECTURE.md rules 1 & 2).

/// One bin on the VOD timeline's chat-activity / 7TV emote-spike sparkline rail.
public struct TwitchVODHypeBucket: Sendable, Equatable, Identifiable {
    public let id: Int
    public let startSeconds: Double
    public let endSeconds: Double
    /// Estimated chat velocity (messages per minute) in this bucket.
    public let messagesPerMinute: Double
    /// Normalized intensity (`0...1`) relative to the VOD's observed maximum velocity.
    public let normalizedIntensity: Double
    /// `true` for regions upgraded by actual replayed/scrubbed pages (solid purple bar);
    /// `false` for coarse background probes (dotted muted bar); `nil` if unprobed.
    public let coverage: Coverage
    public let topEmote: ChatEmote?
    public let topEmoteCount: Int

    public enum Coverage: Sendable, Equatable {
        case unknown
        case sampled
        case reviewed
    }

    public init(
        id: Int,
        startSeconds: Double,
        endSeconds: Double,
        messagesPerMinute: Double,
        normalizedIntensity: Double,
        coverage: Coverage,
        topEmote: ChatEmote? = nil,
        topEmoteCount: Int = 0
    ) {
        self.id = id
        self.startSeconds = startSeconds
        self.endSeconds = endSeconds
        self.messagesPerMinute = messagesPerMinute
        self.normalizedIntensity = normalizedIntensity
        self.coverage = coverage
        self.topEmote = topEmote
        self.topEmoteCount = topEmoteCount
    }

    public var isReviewed: Bool { coverage == .reviewed }
    public var isSampled: Bool { coverage == .sampled }
}

/// Clickable emote-spike marker surfaced on the Watch-First sparkline rail (e.g. `1:14:19 · Pog ×84`).
public struct TwitchVODHypePeak: Sendable, Equatable, Identifiable {
    public let id: String
    public let offsetSeconds: Double
    public let emote: ChatEmote
    public let count: Int
    public let messagesPerMinute: Double

    public init(
        id: String,
        offsetSeconds: Double,
        emote: ChatEmote,
        count: Int,
        messagesPerMinute: Double
    ) {
        self.id = id
        self.offsetSeconds = offsetSeconds
        self.emote = emote
        self.count = count
        self.messagesPerMinute = messagesPerMinute
    }
}

/// Complete hype-rail state published alongside VOD chat snapshots.
public struct TwitchVODHypeSnapshot: Sendable, Equatable {
    public let durationSeconds: Double
    public let buckets: [TwitchVODHypeBucket]
    public let peaks: [TwitchVODHypePeak]
    public let sampledCount: Int
    public let reviewedCount: Int

    public static let empty = TwitchVODHypeSnapshot(
        durationSeconds: 0,
        buckets: [],
        peaks: [],
        sampledCount: 0,
        reviewedCount: 0
    )

    public init(
        durationSeconds: Double,
        buckets: [TwitchVODHypeBucket],
        peaks: [TwitchVODHypePeak],
        sampledCount: Int,
        reviewedCount: Int
    ) {
        self.durationSeconds = durationSeconds
        self.buckets = buckets
        self.peaks = peaks
        self.sampledCount = sampledCount
        self.reviewedCount = reviewedCount
    }

    /// Slices the hype buckets overlapping `[start, end]` for the zoomed Range Drawer waveform.
    public func buckets(inStart start: Double, end: Double) -> [TwitchVODHypeBucket] {
        guard end > start else { return [] }
        return buckets.filter { $0.endSeconds >= start && $0.startSeconds <= end }
    }
}

public enum TwitchVODChatStatus: Sendable, Equatable {
    case idle
    case loading
    case ready
    case unavailable
    case failed(String)
}

/// Equality-gated snapshot emitted by `TwitchVODChatEngine` for `TwitchVODStore` and `TwitchVODChatView`.
public struct TwitchVODChatSnapshot: Sendable, Equatable {
    public var vodID: String
    public var channel: String
    public var status: TwitchVODChatStatus
    /// Visible replay messages at or before the current playhead (oldest first, bounded for smooth scrolling).
    public var lines: [TwitchChatLine]
    /// 7TV paints keyed by lowercased login (current 7TV cosmetics).
    public var paints: [String: SevenTvPaint]
    /// 7TV badges keyed by lowercased login (current 7TV cosmetics).
    public var sevenTvBadges: [String: ChatBadge]
    /// Two-tier progressive chat velocity & 7TV emote-spike sparkline + clickable peaks.
    public var hype: TwitchVODHypeSnapshot
    /// Current playhead timestamp represented by `lines`.
    public var playheadSeconds: Double
    /// Monotonic revision bumped whenever `lines`, cosmetics, status, or hype changes.
    public var version: UInt64

    public init(
        vodID: String = "",
        channel: String = "",
        status: TwitchVODChatStatus = .idle,
        lines: [TwitchChatLine] = [],
        paints: [String: SevenTvPaint] = [:],
        sevenTvBadges: [String: ChatBadge] = [:],
        hype: TwitchVODHypeSnapshot = .empty,
        playheadSeconds: Double = 0,
        version: UInt64 = 0
    ) {
        self.vodID = vodID
        self.channel = channel
        self.status = status
        self.lines = lines
        self.paints = paints
        self.sevenTvBadges = sevenTvBadges
        self.hype = hype
        self.playheadSeconds = playheadSeconds
        self.version = version
    }
}

// MARK: - Two-Tier Progressive Hype & Emote-Spike Aggregator

/// Pure off-main state machine combining Tier 1 coarse background probes (`sampled`) and
/// Tier 2 playback/scrub pages (`reviewed`) into normalized sparkline bars and top emote peaks.
public struct TwitchVODHypeAggregator: Sendable {
    private struct BinAccumulator {
        var coverage: TwitchVODHypeBucket.Coverage = .unknown
        var messagesPerMinute: Double = 0
        var reviewedMessageIDs: Set<String> = []
        var emoteCounts: [String: (emote: ChatEmote, count: Int)] = [:]
        var bestPeakOffset: Double = 0
    }

    public let durationSeconds: Double
    public let bucketCount: Int
    private let bucketWidth: Double
    private var bins: [BinAccumulator]

    public init(durationSeconds: Double, bucketCount: Int = 96) {
        self.durationSeconds = max(1, durationSeconds)
        self.bucketCount = max(12, min(160, bucketCount))
        self.bucketWidth = self.durationSeconds / Double(self.bucketCount)
        self.bins = Array(repeating: BinAccumulator(), count: self.bucketCount)
    }

    /// Generates evenly spaced timestamps for Tier 1 coarse background probes (bounded budget).
    public static func probeTimestamps(durationSeconds: Double, maxProbes: Int = 28) -> [Double] {
        guard durationSeconds >= 30 else { return [0] }
        let count = max(4, min(maxProbes, Int(ceil(durationSeconds / 180.0))))
        let step = durationSeconds / Double(count)
        return (0..<count).map { idx in
            max(0, min(durationSeconds - 5, (Double(idx) + 0.5) * step))
        }
    }

    /// Ingests a Tier 1 single-page background probe anchored near `probeOffsetSeconds`.
    /// Never overwrites an already `.reviewed` bucket.
    public mutating func ingestSample(
        probeOffsetSeconds: Double,
        lines: [TwitchChatLine]
    ) {
        let idx = bucketIndex(for: probeOffsetSeconds)
        guard bins[idx].coverage != .reviewed else { return }

        let offsets = lines.compactMap(\.vodOffsetSeconds).sorted()
        let spanSeconds: Double
        if let first = offsets.first, let last = offsets.last {
            spanSeconds = max(6.0, last - first)
        } else {
            spanSeconds = 60.0
        }
        let mpm = lines.isEmpty ? 0 : (Double(lines.count) / spanSeconds) * 60.0

        var counts: [String: (emote: ChatEmote, count: Int)] = [:]
        for line in lines {
            recordEmotes(from: line, into: &counts)
        }

        bins[idx].coverage = .sampled
        bins[idx].messagesPerMinute = mpm
        bins[idx].emoteCounts = counts
        bins[idx].bestPeakOffset = offsets.isEmpty ? probeOffsetSeconds : offsets[offsets.count / 2]

        // Lightly propagate coverage to immediate neighbors if still unknown when a single probe spans multiple bins.
        if let first = offsets.first, let last = offsets.last {
            let startIdx = bucketIndex(for: first)
            let endIdx = bucketIndex(for: last)
            if startIdx != endIdx {
                for b in startIdx...endIdx where b != idx && bins[b].coverage == .unknown {
                    bins[b].coverage = .sampled
                    bins[b].messagesPerMinute = mpm * 0.75
                    bins[b].bestPeakOffset = (Double(b) + 0.5) * bucketWidth
                }
            }
        }
    }

    /// Ingests actual replayed/scrubbed chat lines (Tier 2), upgrading their buckets to `.reviewed`.
    public mutating func ingestReviewed(
        lines: [TwitchChatLine],
        coveredRange: ClosedRange<Double>? = nil
    ) {
        var touchedBins = Set<Int>()
        if let range = coveredRange, range.upperBound > range.lowerBound {
            let lo = bucketIndex(for: range.lowerBound)
            let hi = bucketIndex(for: range.upperBound)
            for idx in lo...hi {
                if bins[idx].coverage != .reviewed {
                    bins[idx].coverage = .reviewed
                    bins[idx].messagesPerMinute = 0
                    bins[idx].emoteCounts.removeAll(keepingCapacity: true)
                    bins[idx].bestPeakOffset = (Double(idx) + 0.5) * bucketWidth
                }
                touchedBins.insert(idx)
            }
        }

        for line in lines {
            guard let offset = line.vodOffsetSeconds else { continue }
            let idx = bucketIndex(for: offset)
            if bins[idx].coverage != .reviewed {
                bins[idx].coverage = .reviewed
                bins[idx].messagesPerMinute = 0
                bins[idx].emoteCounts.removeAll(keepingCapacity: true)
                bins[idx].bestPeakOffset = offset
            }
            if bins[idx].reviewedMessageIDs.insert(line.id).inserted {
                recordEmotes(from: line, into: &bins[idx].emoteCounts)
                touchedBins.insert(idx)
            }
        }

        let minutesPerBucket = max(1.0 / 60.0, bucketWidth / 60.0)
        for idx in touchedBins {
            let count = bins[idx].reviewedMessageIDs.count
            bins[idx].messagesPerMinute = Double(count) / minutesPerBucket
            if bins[idx].bestPeakOffset <= 0 {
                bins[idx].bestPeakOffset = (Double(idx) + 0.5) * bucketWidth
            }
        }
    }

    /// Rebuilds the normalized immutable `TwitchVODHypeSnapshot` (bars + top emote peaks).
    public func snapshot(maxPeaks: Int = 6) -> TwitchVODHypeSnapshot {
        let maxMPM = max(10.0, bins.map(\.messagesPerMinute).max() ?? 10.0)
        var outBuckets: [TwitchVODHypeBucket] = []
        outBuckets.reserveCapacity(bucketCount)
        var sampledCount = 0
        var reviewedCount = 0

        struct PeakCandidate {
            let offset: Double
            let emote: ChatEmote
            let count: Int
            let mpm: Double
            let score: Double
        }
        var candidates: [PeakCandidate] = []

        for i in 0..<bucketCount {
            let bin = bins[i]
            switch bin.coverage {
            case .sampled: sampledCount += 1
            case .reviewed: reviewedCount += 1
            case .unknown: break
            }
            let top = bin.emoteCounts.values.max { a, b in
                if a.count != b.count { return a.count < b.count }
                // Prefer 7TV emotes on tie for rich reaction labeling.
                let aSeven = a.emote.source == .sevenTv || a.emote.source == .sevenTvGlobal
                let bSeven = b.emote.source == .sevenTv || b.emote.source == .sevenTvGlobal
                return !aSeven && bSeven
            }
            let norm = bin.coverage == .unknown ? 0 : min(1.0, max(0.06, bin.messagesPerMinute / maxMPM))
            let start = Double(i) * bucketWidth
            let end = min(durationSeconds, start + bucketWidth)
            outBuckets.append(TwitchVODHypeBucket(
                id: i,
                startSeconds: start,
                endSeconds: end,
                messagesPerMinute: bin.messagesPerMinute,
                normalizedIntensity: norm,
                coverage: bin.coverage,
                topEmote: top?.emote,
                topEmoteCount: top?.count ?? 0
            ))

            if let top, top.count >= 2, bin.messagesPerMinute >= maxMPM * 0.28 {
                let offset = max(start, min(end, bin.bestPeakOffset > 0 ? bin.bestPeakOffset : (start + end) * 0.5))
                let score = bin.messagesPerMinute * (1.0 + Double(top.count) * 0.12)
                candidates.append(PeakCandidate(
                    offset: offset,
                    emote: top.emote,
                    count: top.count,
                    mpm: bin.messagesPerMinute,
                    score: score
                ))
            }
        }

        // Greedy non-maximum suppression so clickable peak pins stay cleanly spaced on the rail.
        let minSeparation = max(30.0, durationSeconds / Double(max(8, maxPeaks * 2)))
        var picked: [TwitchVODHypePeak] = []
        for cand in candidates.sorted(by: { $0.score > $1.score }) {
            if picked.contains(where: { abs($0.offsetSeconds - cand.offset) < minSeparation }) {
                continue
            }
            picked.append(TwitchVODHypePeak(
                id: "peak-\(Int(cand.offset.rounded()))-\(cand.emote.id)",
                offsetSeconds: cand.offset,
                emote: cand.emote,
                count: cand.count,
                messagesPerMinute: cand.mpm
            ))
            if picked.count >= maxPeaks { break }
        }
        picked.sort { $0.offsetSeconds < $1.offsetSeconds }

        return TwitchVODHypeSnapshot(
            durationSeconds: durationSeconds,
            buckets: outBuckets,
            peaks: picked,
            sampledCount: sampledCount,
            reviewedCount: reviewedCount
        )
    }

    private func bucketIndex(for seconds: Double) -> Int {
        let clamped = max(0, min(durationSeconds - 0.001, seconds))
        return max(0, min(bucketCount - 1, Int(floor(clamped / bucketWidth))))
    }

    private func recordEmotes(
        from line: TwitchChatLine,
        into counts: inout [String: (emote: ChatEmote, count: Int)]
    ) {
        for frag in line.fragments {
            switch frag {
            case .emote(let e):
                let prev = counts[e.name]?.count ?? 0
                counts[e.name] = (e, prev + 1)
            case .stack(let base, let overlays):
                let prev = counts[base.name]?.count ?? 0
                counts[base.name] = (base, prev + 1)
                for over in overlays {
                    let p = counts[over.name]?.count ?? 0
                    counts[over.name] = (over, p + 1)
                }
            case .text, .mention, .link:
                break
            }
        }
    }
}
