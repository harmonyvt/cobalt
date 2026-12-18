import CoreGraphics
import Foundation

// Models, address parser, storyboard sprite mapper, and off-main Continue Watching persistence
// for Twitch VOD playback and clipping (apple/ARCHITECTURE.md rules 1 & 2).

// MARK: - VOD Address & Timestamp Parsing

/// Canonical address for a Twitch VOD (`twitch.tv/videos/<id>?t=1h14m19s`, `/<channel>/video/<id>`, `/<channel>/v/<id>`, or `vod:<id>`).
public struct TwitchVODAddress: Sendable, Hashable, Codable {
    /// Numeric Twitch video ID (e.g. `"2198765432"`).
    public let videoID: String
    /// Optional start offset parsed from `?t=...` (seconds).
    public let startSeconds: Double?
    /// Optional channel login hint when parsed from `/<channel>/video/<id>` or `/<channel>/v/<id>`.
    public let channelHint: String?

    public init(videoID: String, startSeconds: Double? = nil, channelHint: String? = nil) {
        self.videoID = videoID
        self.startSeconds = startSeconds.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
        self.channelHint = channelHint.flatMap { raw in
            let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return StreamAddress.isValidTwitchLogin(lower) ? lower : nil
        }
    }

    public var webURL: URL {
        webURL(at: startSeconds)
    }

    public func webURL(at seconds: Double?) -> URL {
        var comps = URLComponents(string: "https://www.twitch.tv/videos/\(videoID)")!
        if let seconds, seconds.isFinite, seconds >= 1 {
            comps.queryItems = [URLQueryItem(name: "t", value: Self.formatTimestamp(seconds))]
        }
        return comps.url ?? URL(string: "https://www.twitch.tv/videos/\(videoID)")!
    }

    /// Short display title used before VOD metadata loads (e.g. `"vod #2198765432"` or `"channel · vod"`).
    public var fallbackLabel: String {
        if let channelHint, !channelHint.isEmpty {
            return "\(channelHint) · vod #\(videoID)"
        }
        return "vod #\(videoID)"
    }

    private static let twitchHosts: Set<String> = [
        "twitch.tv", "www.twitch.tv", "m.twitch.tv", "go.twitch.tv",
    ]

    public static func isValidVideoID(_ raw: String) -> Bool {
        (5...16).contains(raw.count) && raw.allSatisfy { $0.isASCII && $0.isNumber }
    }

    /// Parses a Twitch VOD URL, scheme-less link (`twitch.tv/videos/<id>?t=...`), or shorthand (`vod:<id>`).
    public static func parse(_ rawInput: String) -> TwitchVODAddress? {
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains(where: \.isWhitespace) else { return nil }
        let lower = trimmed.lowercased()

        if lower.hasPrefix("vod:") || lower.hasPrefix("twitch:vod:") {
            let prefixLen = lower.hasPrefix("twitch:vod:") ? "twitch:vod:".count : "vod:".count
            let body = String(trimmed.dropFirst(prefixLen))
            if let qIdx = body.firstIndex(of: "?") {
                let id = String(body[..<qIdx])
                guard isValidVideoID(id) else { return nil }
                let query = String(body[body.index(after: qIdx)...])
                let comps = URLComponents(string: "https://twitch.tv/videos/\(id)?\(query)")
                let t = comps?.queryItems?.first(where: { $0.name.lowercased() == "t" })?.value.flatMap(parseTimestamp)
                return TwitchVODAddress(videoID: id, startSeconds: t)
            }
            guard isValidVideoID(body) else { return nil }
            return TwitchVODAddress(videoID: body)
        }

        let candidate: String
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") {
            candidate = trimmed
        } else if lower.contains("twitch.tv/") {
            candidate = "https://\(trimmed)"
        } else {
            return nil
        }
        guard let url = URL(string: candidate) else { return nil }
        return parse(url: url)
    }

    /// Parses an HTTP/HTTPS Twitch VOD URL. Rejects clips, channel `/videos` tabs, and non-VOD paths.
    public static func parse(url: URL) -> TwitchVODAddress? {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let host = comps.host?.lowercased(),
              twitchHosts.contains(host)
        else { return nil }

        let parts = comps.path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard parts.count >= 2 else { return nil }

        let tParam = comps.queryItems?.first(where: { $0.name.lowercased() == "t" })?.value
        let start = tParam.flatMap(parseTimestamp)

        // /videos/<id>
        if parts.count == 2, parts[0].lowercased() == "videos", isValidVideoID(parts[1]) {
            return TwitchVODAddress(videoID: parts[1], startSeconds: start)
        }

        // /<channel>/video/<id> or /<channel>/v/<id>
        if parts.count == 3 {
            let channel = parts[0].lowercased()
            let seg = parts[1].lowercased()
            if (seg == "video" || seg == "v"), StreamAddress.isValidTwitchLogin(channel), isValidVideoID(parts[2]) {
                return TwitchVODAddress(videoID: parts[2], startSeconds: start, channelHint: channel)
            }
        }

        return nil
    }

    /// Parses Twitch timestamp strings: `1h14m19s`, `14m19s`, `859s`, `859`, `01h02m03s`.
    public static func parseTimestamp(_ raw: String) -> Double? {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !s.isEmpty else { return nil }
        if let plain = Double(s), plain.isFinite, plain >= 0 {
            return plain
        }
        var total = 0.0
        var number = ""
        var sawUnit = false
        for ch in s {
            if ch.isASCII && ch.isNumber {
                number.append(ch)
            } else if ch == "h" || ch == "m" || ch == "s" {
                guard let val = Double(number) else { return nil }
                number.removeAll(keepingCapacity: true)
                sawUnit = true
                switch ch {
                case "h": total += val * 3600
                case "m": total += val * 60
                case "s": total += val
                default: break
                }
            } else {
                return nil
            }
        }
        if !number.isEmpty {
            // Reject trailing bare digits after a unit (e.g. "1h30")
            guard !sawUnit, let val = Double(number) else { return nil }
            total += val
        }
        return sawUnit ? total : nil
    }

    /// Formats seconds as a Twitch `?t=` query parameter (e.g. `1h14m19s`, `14m19s`, `42s`).
    public static func formatTimestamp(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded(.down)))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 { return "\(h)h\(m)m\(s)s" }
        if m > 0 { return "\(m)m\(s)s" }
        return "\(s)s"
    }

    /// Formats seconds as a compact VOD clock (`1:14:19` or `14:19`).
    public static func formatClock(_ seconds: Double, alwaysShowHours: Bool = false) -> String {
        let total = max(0, Int(seconds.rounded(.down)))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 || alwaysShowHours {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%d:%02d", m, s)
    }
}

// MARK: - Broadcast Type, Muted Segments & Storyboards

public enum TwitchVODBroadcastType: String, Sendable, Equatable, Hashable, Codable, CaseIterable {
    case archive
    case highlight
    case upload

    public var gqlValue: String { rawValue.uppercased() }
    public var helixValue: String { rawValue }

    public init(wireValue: String?) {
        switch (wireValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "highlight": self = .highlight
        case "upload": self = .upload
        default: self = .archive
        }
    }
}

/// An interval within a Twitch VOD whose audio was muted for copyright reasons.
public struct TwitchVODMutedSegment: Sendable, Equatable, Hashable, Codable {
    public let offset: Double
    public let duration: Double

    public init(offset: Double, duration: Double) {
        self.offset = max(0, offset)
        self.duration = max(0, duration)
    }

    public var end: Double { offset + duration }

    public func contains(_ seconds: Double) -> Bool {
        duration > 0 && seconds >= offset && seconds < end
    }

    public func overlaps(start: Double, end rangeEnd: Double) -> Bool {
        guard duration > 0, rangeEnd > start else { return false }
        return offset < rangeEnd && self.end > start
    }

    /// Sorts and merges overlapping or adjacent muted intervals (within 1.5 s).
    public static func merged(_ segments: [TwitchVODMutedSegment]) -> [TwitchVODMutedSegment] {
        let valid = segments.filter { $0.duration > 0.1 }.sorted { $0.offset < $1.offset }
        guard !valid.isEmpty else { return [] }
        var out: [TwitchVODMutedSegment] = [valid[0]]
        for seg in valid.dropFirst() {
            let last = out[out.count - 1]
            if seg.offset <= last.end + 1.5 {
                let mergedEnd = max(last.end, seg.end)
                out[out.count - 1] = TwitchVODMutedSegment(offset: last.offset, duration: mergedEnd - last.offset)
            } else {
                out.append(seg)
            }
        }
        return out
    }
}

/// CloudFront storyboard sprite sheet metadata parsed from Twitch's `seekPreviewsURL` (`*-info.json`).
public struct TwitchVODStoryboard: Sendable, Equatable, Codable {
    public struct FrameSpec: Sendable, Equatable {
        public let sheetURL: URL
        public let col: Int
        public let row: Int
        public let cols: Int
        public let rows: Int
        public let tileWidth: Int
        public let tileHeight: Int

        /// Normalized `(x, y, width, height)` in `0...1` inside the sprite sheet image.
        public var normalizedRect: CGRect {
            let w = 1.0 / Double(max(1, cols))
            let h = 1.0 / Double(max(1, rows))
            return CGRect(x: Double(col) * w, y: Double(row) * h, width: w, height: h)
        }
    }

    public let baseURL: URL
    public let width: Int
    public let height: Int
    public let cols: Int
    public let rows: Int
    public let intervalSeconds: Double
    public let count: Int
    public let images: [String]

    public init(
        baseURL: URL,
        width: Int,
        height: Int,
        cols: Int,
        rows: Int,
        intervalSeconds: Double,
        count: Int,
        images: [String]
    ) {
        self.baseURL = baseURL
        self.width = max(1, width)
        self.height = max(1, height)
        self.cols = max(1, cols)
        self.rows = max(1, rows)
        self.intervalSeconds = max(0.5, intervalSeconds)
        self.count = max(0, count)
        self.images = images
    }

    /// Maps a VOD timestamp to its sprite sheet URL and cell coordinates.
    public func frame(at seconds: Double) -> FrameSpec? {
        guard count > 0, !images.isEmpty else { return nil }
        let rawIndex = Int(floor(max(0, seconds) / intervalSeconds))
        let clampedIndex = min(count - 1, max(0, rawIndex))
        let perSheet = max(1, cols * rows)
        let sheetIndex = clampedIndex / perSheet
        guard images.indices.contains(sheetIndex) else { return nil }
        let cell = clampedIndex % perSheet
        let row = cell / cols
        let col = cell % cols
        let imageName = images[sheetIndex]
        let sheetURL: URL
        if let abs = URL(string: imageName), abs.scheme != nil {
            sheetURL = abs
        } else {
            sheetURL = baseURL.appendingPathComponent(imageName)
        }
        return FrameSpec(
            sheetURL: sheetURL,
            col: col,
            row: row,
            cols: cols,
            rows: rows,
            tileWidth: width,
            tileHeight: height
        )
    }

    private struct WireTier: Decodable {
        var quality: String?
        var width: Int?
        var height: Int?
        var count: Int?
        var rows: Int?
        var cols: Int?
        var interval: Double?
        var images: [String]?
    }

    /// Decodes Twitch's `-info.json` storyboard array, preferring a crisp `high` (~220px wide) tier.
    public static func parse(data: Data, infoURL: URL) -> TwitchVODStoryboard? {
        guard let tiers = try? JSONDecoder().decode([WireTier].self, from: data), !tiers.isEmpty else {
            return nil
        }
        let valid = tiers.filter {
            ($0.count ?? 0) > 0 && ($0.cols ?? 0) > 0 && ($0.rows ?? 0) > 0
                && ($0.interval ?? 0) > 0 && !($0.images ?? []).isEmpty
        }
        guard !valid.isEmpty else { return nil }
        let chosen = valid.first(where: { ($0.quality ?? "").lowercased() == "high" })
            ?? valid.max(by: { ($0.width ?? 0) < ($1.width ?? 0) })
            ?? valid[0]

        let baseURL = infoURL.deletingLastPathComponent()
        return TwitchVODStoryboard(
            baseURL: baseURL,
            width: chosen.width ?? 220,
            height: chosen.height ?? 124,
            cols: chosen.cols ?? 5,
            rows: chosen.rows ?? 10,
            intervalSeconds: chosen.interval ?? 10,
            count: chosen.count ?? 0,
            images: chosen.images ?? []
        )
    }
}

// MARK: - VOD Metadata & Resolved Playback Bundle

public struct TwitchVODInfo: Sendable, Equatable, Codable, Identifiable {
    public let id: String
    public var title: String
    public var description: String?
    public var channelID: String?
    public var channelLogin: String
    public var channelDisplayName: String
    public var channelAvatarURL: URL?
    public var gameName: String?
    public var broadcastType: TwitchVODBroadcastType
    public var durationSeconds: Double
    public var viewCount: Int
    public var createdAt: Date?
    public var thumbnailURL: URL?
    public var mutedSegments: [TwitchVODMutedSegment]
    public var seekPreviewsURL: URL?

    public init(
        id: String,
        title: String,
        description: String? = nil,
        channelID: String? = nil,
        channelLogin: String,
        channelDisplayName: String,
        channelAvatarURL: URL? = nil,
        gameName: String? = nil,
        broadcastType: TwitchVODBroadcastType = .archive,
        durationSeconds: Double,
        viewCount: Int = 0,
        createdAt: Date? = nil,
        thumbnailURL: URL? = nil,
        mutedSegments: [TwitchVODMutedSegment] = [],
        seekPreviewsURL: URL? = nil
    ) {
        self.id = id
        self.title = title
        self.description = description
        self.channelID = channelID
        self.channelLogin = channelLogin.lowercased()
        self.channelDisplayName = channelDisplayName.isEmpty ? channelLogin : channelDisplayName
        self.channelAvatarURL = channelAvatarURL
        self.gameName = gameName
        self.broadcastType = broadcastType
        self.durationSeconds = max(0, durationSeconds)
        self.viewCount = max(0, viewCount)
        self.createdAt = createdAt
        self.thumbnailURL = thumbnailURL
        self.mutedSegments = TwitchVODMutedSegment.merged(mutedSegments)
        self.seekPreviewsURL = seekPreviewsURL
    }

    public var webURL: URL {
        TwitchVODAddress(videoID: id).webURL
    }

    public func isMuted(at seconds: Double) -> Bool {
        mutedSegments.contains { $0.contains(seconds) }
    }

    public func hasMutedAudio(inStart start: Double, end: Double) -> Bool {
        mutedSegments.contains { $0.overlaps(start: start, end: end) }
    }
}

public struct TwitchResolvedVOD: Sendable, Equatable {
    public var info: TwitchVODInfo
    public let masterURL: URL
    public let variants: [TwitchVariant]
    public let storyboard: TwitchVODStoryboard?

    public init(
        info: TwitchVODInfo,
        masterURL: URL,
        variants: [TwitchVariant],
        storyboard: TwitchVODStoryboard? = nil
    ) {
        self.info = info
        self.masterURL = masterURL
        self.variants = variants
        self.storyboard = storyboard
    }

    /// Best default quality variant: source (`chunked`) or highest-bandwidth non-audio variant.
    public var defaultVariant: TwitchVariant? {
        variants.first(where: \.isSource)
            ?? variants.filter({ !$0.isAudioOnly }).max(by: { $0.bandwidth < $1.bandwidth })
            ?? variants.first
    }
}

// MARK: - Continue Watching Persistence (Off-Main)

public struct TwitchVODProgressRecord: Sendable, Equatable, Codable, Identifiable {
    /// Twitch VOD ID.
    public let id: String
    public var channelLogin: String
    public var channelDisplayName: String
    public var title: String
    public var thumbnailURL: URL?
    public var positionSeconds: Double
    public var durationSeconds: Double
    public var updatedAt: Date

    public init(
        id: String,
        channelLogin: String,
        channelDisplayName: String,
        title: String,
        thumbnailURL: URL? = nil,
        positionSeconds: Double,
        durationSeconds: Double,
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.channelLogin = channelLogin.lowercased()
        self.channelDisplayName = channelDisplayName.isEmpty ? channelLogin : channelDisplayName
        self.title = title
        self.thumbnailURL = thumbnailURL
        self.positionSeconds = max(0, positionSeconds)
        self.durationSeconds = max(0, durationSeconds)
        self.updatedAt = updatedAt
    }

    public var fraction: Double {
        guard durationSeconds > 0 else { return 0 }
        return min(1, max(0, positionSeconds / durationSeconds))
    }

    public var remainingSeconds: Double {
        max(0, durationSeconds - positionSeconds)
    }
}

public enum TwitchVODResumePolicy {
    /// Save resume position once at least 15 seconds have been watched.
    public static let minSaveSeconds: Double = 15
    /// Clear resume entry once 95% or more of the VOD has been watched.
    public static let completionFraction: Double = 0.95
    /// Maximum number of Continue Watching entries kept locally.
    public static let maxEntries = 24

    public static func shouldKeep(position: Double, duration: Double) -> Bool {
        guard position.isFinite, duration.isFinite, position >= minSaveSeconds else { return false }
        guard duration > 0 else { return true }
        return (position / duration) < completionFraction
    }
}

/// Off-main actor managing local Continue Watching persistence (`TwitchVODs/continue-watching.json`).
public actor TwitchVODProgressStore {
    private let fileURL: URL
    private var cached: [TwitchVODProgressRecord]?

    public init(directory: URL) {
        self.fileURL = directory.appendingPathComponent("continue-watching.json")
    }

    public static func shared() -> TwitchVODProgressStore {
        TwitchVODProgressStore(directory: AppGroup.directory("TwitchVODs"))
    }

    public static func ephemeral() -> TwitchVODProgressStore {
        TwitchVODProgressStore(
            directory: FileManager.default.temporaryDirectory
                .appendingPathComponent("cobalt-vod-\(UUID().uuidString)", isDirectory: true)
        )
    }

    public func load() -> [TwitchVODProgressRecord] {
        MainThreadGuard.assertOffMain("TwitchVODProgressStore.load")
        if let cached { return cached }
        let loaded = EngineClock.measure("twitch.vod.progress.load") { () -> [TwitchVODProgressRecord] in
            guard FileManager.default.fileExists(atPath: fileURL.path),
                  let data = try? Data(contentsOf: fileURL)
            else { return [] }
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let decoded = (try? decoder.decode([TwitchVODProgressRecord].self, from: data)) ?? []
            return decoded.sorted { $0.updatedAt > $1.updatedAt }
        }
        cached = loaded
        return loaded
    }

    public func position(for vodID: String) -> Double? {
        load().first(where: { $0.id == vodID })?.positionSeconds
    }

    @discardableResult
    public func record(
        info: TwitchVODInfo,
        position: Double,
        now: Date = Date()
    ) -> [TwitchVODProgressRecord] {
        MainThreadGuard.assertOffMain("TwitchVODProgressStore.record")
        var list = load()
        list.removeAll { $0.id == info.id }
        if TwitchVODResumePolicy.shouldKeep(position: position, duration: info.durationSeconds) {
            let entry = TwitchVODProgressRecord(
                id: info.id,
                channelLogin: info.channelLogin,
                channelDisplayName: info.channelDisplayName,
                title: info.title,
                thumbnailURL: info.thumbnailURL,
                positionSeconds: position,
                durationSeconds: info.durationSeconds,
                updatedAt: now
            )
            list.insert(entry, at: 0)
            if list.count > TwitchVODResumePolicy.maxEntries {
                list.removeLast(list.count - TwitchVODResumePolicy.maxEntries)
            }
        }
        persist(list)
        return list
    }

    @discardableResult
    public func remove(vodID: String) -> [TwitchVODProgressRecord] {
        MainThreadGuard.assertOffMain("TwitchVODProgressStore.remove")
        var list = load()
        list.removeAll { $0.id == vodID }
        persist(list)
        return list
    }

    private func persist(_ list: [TwitchVODProgressRecord]) {
        cached = list
        EngineClock.measure("twitch.vod.progress.save") {
            let dir = fileURL.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            guard let data = try? encoder.encode(list) else { return }
            try? data.write(to: fileURL, options: .atomic)
        }
    }
}
