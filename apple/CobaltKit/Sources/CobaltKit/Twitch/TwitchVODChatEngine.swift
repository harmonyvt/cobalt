import Foundation

// Synchronized VOD chat replay engine (off-main actor, Swift 6 strict concurrency).
//
// Features:
//   - Fetches VOD comments via Twitch GQL `VideoCommentsByOffsetOrCursor` (persisted query + anonymous Client-ID).
//   - Sliding in-memory buffer (~2,000 comments / ±5 min around playhead) so minor scrubs hit RAM with zero network calls.
//   - Generation-guarded debounced seek resync (150ms during scrub drags) + 15s lookback so chat is never blank after seeking.
//   - Full 7TV channel + global emote resolution (`OfflineEmoteSetEngine` + `TwitchChatAssetCache` + `7tv.io/v3`),
//     zero-width modifier stacks, Twitch global + channel badges, and batched `SevenTvCosmeticResolver` paints/badges
//     resolved lazily ONLY for visible commenters.
//   - Two-tier progressive hype / 7TV emote-spike sampler (bounded background probes + automatic high-res upgrades).
//   - Dedicated `fetchCommentsForClip` building clip-relative `RecordedChatLog` with resolved 7TV cosmetics.

public actor TwitchVODChatEngine {
    public typealias Fetch = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

    public static let commentsPersistedHash = "b70a3591ff0f4e0313d126c6a1502d79a1c02baebb288227c582044aa76adf6a"
    private static let gqlURL = URL(string: "https://gql.twitch.tv/gql")!

    private static let maxBufferedComments = 2_000
    private static let maxVisibleLines = 220
    private static let seekLookbackSeconds: Double = 15
    private static let scrubDebounceMs: UInt64 = 150

    public struct RawComment: Sendable {
        public let id: String
        public let offsetSeconds: Double
        public let createdAt: Date
        public let userID: String?
        public let login: String
        public let displayName: String
        public let color: UInt32?
        public let badgeKeys: [String]
        public let plainText: String
        public let twitchEmoteRanges: [TwitchEmoteRange]
        public let isAction: Bool
    }

    public struct CommentPage: Sendable {
        public let comments: [RawComment]
        public let nextCursor: String?
        public let hasNextPage: Bool
    }

    private let vodID: String
    private let channelLogin: String
    private let channelID: String?
    private let durationSeconds: Double
    private let fetch: Fetch
    private let assetCache: TwitchChatAssetCache
    private let offlineEmotes: OfflineEmoteSetEngine?
    private let emoteCache: EmoteCache

    // Emotes, badges & cosmetics
    private var globalEmotes: [String: ChatEmote] = [:]
    private var channelEmotes: [String: ChatEmote] = [:]
    private var namedEmotes: [String: ChatEmote] = [:]
    private var globalBadges: [String: ChatBadge] = [:]
    private var channelBadges: [String: ChatBadge] = [:]
    private var paintsByLogin: [String: SevenTvPaint] = [:]
    private var sevenTvBadgesByLogin: [String: ChatBadge] = [:]

    // Sliding comment buffer (always sorted ascending by `offsetSeconds`)
    private var buffer: [RawComment] = []
    private var bufferIDs: Set<String> = []
    private var renderedLinesByID: [String: TwitchChatLine] = [:]
    private var bufferMinOffset: Double?
    private var bufferMaxOffset: Double?
    private var nextCursor: String?
    private var hasNextPage = false

    // Playback & seek coordination
    private var playheadSeconds: Double = 0
    private var playbackRate: Double = 1.0
    private var seekGeneration: UInt64 = 0
    private var isFetchingPage = false
    private var stopped = false
    private var powerPolicy: PowerPolicy = AppLifecycle.currentPowerPolicy()
    private var seekDebounceTask: Task<Void, Never>?
    private var pageTask: Task<Void, Never>?
    private var probeTask: Task<Void, Never>?
    private var cosmeticTask: Task<Void, Never>?
    private var assetsTask: Task<Void, Never>?
    private var pendingCosmeticUsers: [(userID: String, login: String)] = []
    private var queuedCosmeticUserIDs: Set<String> = []

    // Progressive hype rail
    private var hypeAggregator: TwitchVODHypeAggregator

    // Snapshot stream
    private var snapshot: TwitchVODChatSnapshot
    private var continuation: AsyncStream<TwitchVODChatSnapshot>.Continuation?
    public nonisolated let snapshots: AsyncStream<TwitchVODChatSnapshot>

    public init(
        vodID: String,
        channelLogin: String,
        channelID: String?,
        durationSeconds: Double,
        session: URLSession = TwitchStreamResolver.defaultSession,
        assetCache: TwitchChatAssetCache = .shared,
        offlineEmotes: OfflineEmoteSetEngine? = .shared,
        emoteCache: EmoteCache = .shared
    ) {
        self.init(
            vodID: vodID,
            channelLogin: channelLogin,
            channelID: channelID,
            durationSeconds: durationSeconds,
            fetch: { request in
                MainThreadGuard.assertOffMain("TwitchVODChatEngine.fetch")
                let (data, response) = try await session.data(for: request)
                guard let http = response as? HTTPURLResponse else {
                    throw URLError(.badServerResponse)
                }
                return (data, http)
            },
            assetCache: assetCache,
            offlineEmotes: offlineEmotes,
            emoteCache: emoteCache
        )
    }

    public init(
        vodID: String,
        channelLogin: String,
        channelID: String?,
        durationSeconds: Double,
        fetch: @escaping Fetch,
        assetCache: TwitchChatAssetCache = .shared,
        offlineEmotes: OfflineEmoteSetEngine? = nil,
        emoteCache: EmoteCache = .shared
    ) {
        self.vodID = vodID
        self.channelLogin = channelLogin.lowercased()
        self.channelID = channelID
        self.durationSeconds = max(1, durationSeconds)
        self.fetch = fetch
        self.assetCache = assetCache
        self.offlineEmotes = offlineEmotes
        self.emoteCache = emoteCache
        self.hypeAggregator = TwitchVODHypeAggregator(durationSeconds: max(1, durationSeconds))
        self.snapshot = TwitchVODChatSnapshot(
            vodID: vodID,
            channel: channelLogin.lowercased(),
            status: .idle,
            hype: self.hypeAggregator.snapshot()
        )
        var captured: AsyncStream<TwitchVODChatSnapshot>.Continuation?
        self.snapshots = AsyncStream(bufferingPolicy: .bufferingNewest(4)) { cont in
            captured = cont
        }
        self.continuation = captured
    }

    // MARK: - Lifecycle

    public func start(initialPlayheadSeconds: Double = 0, enableBackgroundProbes: Bool = true) {
        stopped = false
        playheadSeconds = max(0, initialPlayheadSeconds)
        snapshot.status = .loading
        emitSnapshot()

        assetsTask?.cancel()
        assetsTask = Task { [weak self] in
            await self?.loadEmotesAndBadges()
        }

        seek(to: playheadSeconds, immediate: true)

        if enableBackgroundProbes && durationSeconds >= 60 {
            startBackgroundHypeProbes()
        }
    }

    public func stop() {
        stopped = true
        seekGeneration &+= 1
        seekDebounceTask?.cancel()
        seekDebounceTask = nil
        pageTask?.cancel()
        pageTask = nil
        probeTask?.cancel()
        probeTask = nil
        cosmeticTask?.cancel()
        cosmeticTask = nil
        assetsTask?.cancel()
        assetsTask = nil
        continuation?.finish()
        continuation = nil
    }

    public func setPowerPolicy(_ policy: PowerPolicy) {
        powerPolicy = policy
        if !policy.allowChatCosmeticGQL {
            cosmeticTask?.cancel()
            cosmeticTask = nil
            pendingCosmeticUsers.removeAll()
        }
    }

    // MARK: - Playhead & Seek Synchronization

    /// Updates the current VOD playhead during playback, advancing visible lines and prefetching lookahead pages.
    public func updatePlayhead(_ seconds: Double, playbackRate: Double = 1.0) {
        guard !stopped else { return }
        let clamped = max(0, min(durationSeconds, seconds))
        self.playbackRate = max(0.5, min(2.5, playbackRate))

        // Detect an out-of-band jump outside our current sliding window.
        if let minOff = bufferMinOffset, let maxOff = bufferMaxOffset {
            let outsideBack = clamped < minOff - 5
            let outsideForward = clamped > maxOff + 20 && !isFetchingPage
            if outsideBack || outsideForward {
                seek(to: clamped, immediate: true)
                return
            }
        }

        playheadSeconds = clamped
        publishVisibleLines(queueCosmetics: true)

        // Prefetch next cursor page when lookahead drops below max(45s, 30s * playbackRate).
        let lookaheadTarget = max(45.0, 30.0 * self.playbackRate)
        if hasNextPage, let cursor = nextCursor, !isFetchingPage,
           let maxOff = bufferMaxOffset, (maxOff - clamped) < lookaheadTarget {
            let gen = seekGeneration
            isFetchingPage = true
            pageTask = Task { [weak self] in
                await self?.fetchAndAppend(cursor: cursor, generation: gen)
            }
        }
    }

    /// Seeks chat replay to `seconds`. Uses in-memory buffer with zero network calls when already covered;
    /// otherwise debounces `150ms` during scrubs (`immediate == false`) and fetches from `max(0, floor(seconds) - 15)`.
    public func seek(to seconds: Double, immediate: Bool = false) {
        guard !stopped else { return }
        let target = max(0, min(durationSeconds, seconds))
        playheadSeconds = target
        seekDebounceTask?.cancel()
        seekDebounceTask = nil

        // Fast RAM path: target already inside buffered range.
        if let minOff = bufferMinOffset, let maxOff = bufferMaxOffset,
           target >= minOff, target <= maxOff {
            publishVisibleLines(queueCosmetics: true)
            return
        }

        seekGeneration &+= 1
        let gen = seekGeneration
        pageTask?.cancel()
        pageTask = nil
        isFetchingPage = false
        // Prune pending cosmetic lookups from abandoned seek regions.
        pendingCosmeticUsers.removeAll(keepingCapacity: true)
        cosmeticTask?.cancel()
        cosmeticTask = nil

        let performFetch: @Sendable () async -> Void = { [weak self] in
            guard let self else { return }
            await self.fetchOffsetAnchor(targetSeconds: target, generation: gen)
        }

        if immediate {
            pageTask = Task { await performFetch() }
        } else {
            seekDebounceTask = Task {
                try? await Task.sleep(for: .milliseconds(Self.scrubDebounceMs))
                guard !Task.isCancelled else { return }
                await performFetch()
            }
        }
    }

    /// Directly fetches all comments overlapping `[startSeconds - 10, endSeconds]`, resolves 7TV cosmetics
    /// for commenters in the slice, and rebases timestamps relative to `keyframeAnchorSeconds` for clip export.
    public func fetchCommentsForClip(
        startSeconds: Double,
        endSeconds: Double,
        keyframeAnchorSeconds: Double
    ) async -> RecordedChatLog {
        MainThreadGuard.assertOffMain("TwitchVODChatEngine.fetchCommentsForClip")
        let fetchStart = max(0, floor(startSeconds) - 10)
        let clipEnd = max(startSeconds + 0.5, endSeconds)
        let clipDuration = max(0.5, clipEnd - keyframeAnchorSeconds)

        var collected: [RawComment] = []
        var seen = Set<String>()

        // Reuse buffered comments already covering part/all of the slice.
        for c in buffer where c.offsetSeconds >= fetchStart && c.offsetSeconds <= clipEnd {
            if seen.insert(c.id).inserted {
                collected.append(c)
            }
        }

        // Check whether buffer already covers `[fetchStart, clipEnd]`.
        let bufferCoversRange: Bool = {
            guard let lo = bufferMinOffset, let hi = bufferMaxOffset else { return false }
            return lo <= fetchStart + 1 && (hi >= clipEnd || !hasNextPage)
        }()

        if !bufferCoversRange {
            var cursor: String? = nil
            var offset: Int? = Int(fetchStart)
            for _ in 0..<24 {
                if Task.isCancelled { break }
                guard let page = try? await fetchCommentsPage(contentOffsetSeconds: offset, cursor: cursor) else {
                    break
                }
                offset = nil
                var reachedEnd = false
                for c in page.comments {
                    if c.offsetSeconds > clipEnd {
                        reachedEnd = true
                        break
                    }
                    if c.offsetSeconds >= fetchStart, seen.insert(c.id).inserted {
                        collected.append(c)
                    }
                }
                if reachedEnd || !page.hasNextPage || page.nextCursor == nil {
                    break
                }
                cursor = page.nextCursor
            }
        }

        collected.sort { $0.offsetSeconds < $1.offsetSeconds }

        // Resolve 7TV cosmetics for commenters in this clip range (bounded to 48 unique users).
        let userPairs: [(userID: String, login: String)] = {
            var out: [(String, String)] = []
            var seenIDs = Set<String>()
            for c in collected {
                guard let uid = c.userID, !uid.isEmpty, seenIDs.insert(uid).inserted else { continue }
                out.append((uid, c.login))
                if out.count >= 48 { break }
            }
            return out
        }()

        var localPaints = paintsByLogin
        var localBadges = sevenTvBadgesByLogin
        if !userPairs.isEmpty {
            let resolved = await SevenTvCosmeticResolver.resolve(
                userIDs: userPairs.map(\.userID),
                assetCache: assetCache,
                post: { [weak self] url, body in
                    guard let self else { return nil }
                    return await self.postData(url, body: body)
                }
            )
            for pair in userPairs {
                if let cos = resolved[pair.userID] {
                    if let paint = cos.paint { localPaints[pair.login] = paint }
                    if let badge = cos.badge { localBadges[pair.login] = badge }
                }
            }
        }

        // Convert to clip-relative RecordedChatEntry values anchored at `keyframeAnchorSeconds`.
        var entries: [RecordedChatEntry] = []
        entries.reserveCapacity(collected.count)
        for raw in collected {
            let rel = raw.offsetSeconds - keyframeAnchorSeconds
            guard rel >= -0.25, rel <= clipDuration + 0.25 else { continue }
            let line = buildLine(from: raw)
            if let entry = RecordedChatEntry(
                line: line,
                clipRelativeSeconds: max(0, rel),
                paint: localPaints[line.login],
                sevenTvBadge: localBadges[line.login]
            ) {
                entries.append(entry)
            }
        }

        return RecordedChatLog(
            channel: channelLogin,
            duration: clipDuration,
            entries: entries,
            gaps: []
        )
    }

    /// Returns the current snapshot (useful for deterministic unit testing).
    public func currentSnapshot() -> TwitchVODChatSnapshot {
        snapshot
    }

    // MARK: - GQL VideoCommentsByOffsetOrCursor

    /// Public static parser exposed for unit tests.
    public static func parseCommentsResponse(_ data: Data) throws -> CommentPage {
        let decoded = try JSONDecoder().decode(CommentsResponse.self, from: data)
        guard let commentsConn = decoded.data?.video?.comments else {
            return CommentPage(comments: [], nextCursor: nil, hasNextPage: false)
        }
        var out: [RawComment] = []
        var lastCursor: String?
        for edge in commentsConn.edges ?? [] {
            if let c = edge.cursor, !c.isEmpty { lastCursor = c }
            guard let node = edge.node, let id = node.id, !id.isEmpty else { continue }
            let offset = Double(node.contentOffsetSeconds ?? 0)
            let createdAt = node.createdAt.flatMap(TwitchHLSParser.parseISO8601) ?? Date()
            let login = (node.commenter?.login ?? "deleted").lowercased()
            let displayName = node.commenter?.displayName ?? node.commenter?.login ?? "deleted user"
            let userID = node.commenter?.id
            let color = parseHexColor(node.message?.userColor)
            let badges = (node.message?.userBadges ?? []).compactMap { b -> String? in
                guard let setID = b.setID, !setID.isEmpty, let version = b.version, !version.isEmpty else { return nil }
                return "\(setID)/\(version)"
            }

            // Normalize GQL message fragments into `(plainText, [TwitchEmoteRange])` for `ChatFragmenter`.
            var plainText = ""
            var scalarIndex = 0
            var ranges: [TwitchEmoteRange] = []
            for frag in node.message?.fragments ?? [] {
                let text = frag.text ?? ""
                guard !text.isEmpty else { continue }
                let count = text.unicodeScalars.count
                if let emoteID = frag.resolvedEmoteID, !emoteID.isEmpty, count > 0 {
                    ranges.append(TwitchEmoteRange(id: emoteID, start: scalarIndex, end: scalarIndex + count - 1))
                }
                plainText.append(text)
                scalarIndex += count
            }

            // Detect `/me` action messages (Twitch stores leading/trailing \u{0001}ACTION ... \u{0001}).
            var isAction = false
            if plainText.hasPrefix("\u{0001}ACTION ") {
                isAction = true
                plainText = String(plainText.dropFirst("\u{0001}ACTION ".count))
                if plainText.hasSuffix("\u{0001}") { plainText.removeLast() }
                // Shift emote ranges left by 8 scalars.
                ranges = ranges.compactMap { r in
                    let ns = r.start - 8
                    let ne = r.end - 8
                    return ns >= 0 ? TwitchEmoteRange(id: r.id, start: ns, end: ne) : nil
                }
            }

            out.append(RawComment(
                id: id,
                offsetSeconds: offset,
                createdAt: createdAt,
                userID: userID,
                login: login,
                displayName: displayName,
                color: color,
                badgeKeys: badges,
                plainText: plainText,
                twitchEmoteRanges: ranges,
                isAction: isAction
            ))
        }
        return CommentPage(
            comments: out,
            nextCursor: lastCursor,
            hasNextPage: commentsConn.pageInfo?.hasNextPage == true && lastCursor != nil
        )
    }

    private func fetchCommentsPage(contentOffsetSeconds: Int?, cursor: String?) async throws -> CommentPage {
        MainThreadGuard.assertOffMain("TwitchVODChatEngine.fetchCommentsPage")
        var variables: [String: Any] = ["videoID": vodID]
        if let cursor, !cursor.isEmpty {
            variables["cursor"] = cursor
        } else {
            variables["contentOffsetSeconds"] = max(0, contentOffsetSeconds ?? 0)
        }
        let bodyObj: [String: Any] = [
            "operationName": "VideoCommentsByOffsetOrCursor",
            "variables": variables,
            "extensions": [
                "persistedQuery": [
                    "version": 1,
                    "sha256Hash": Self.commentsPersistedHash,
                ],
            ],
        ]
        let bodyData = try JSONSerialization.data(withJSONObject: bodyObj)
        var req = URLRequest(url: Self.gqlURL, timeoutInterval: 12)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(TwitchStreamResolver.webClientID, forHTTPHeaderField: "Client-ID")
        req.httpBody = bodyData
        let (data, http) = try await fetch(req)
        guard (200..<300).contains(http.statusCode) else {
            throw URLError(.badServerResponse)
        }
        return try Self.parseCommentsResponse(data)
    }

    // MARK: - Buffer Management

    private func fetchOffsetAnchor(targetSeconds: Double, generation: UInt64) async {
        guard !stopped, generation == seekGeneration else { return }
        isFetchingPage = true
        snapshot.status = .loading
        emitSnapshot()

        let anchorOffset = Int(max(0, floor(targetSeconds) - Self.seekLookbackSeconds))
        do {
            let page = try await EngineClock.measure("twitch.vod.chat.seek") {
                try await fetchCommentsPage(contentOffsetSeconds: anchorOffset, cursor: nil)
            }
            guard !stopped, generation == seekGeneration else { return }
            isFetchingPage = false

            buffer.removeAll(keepingCapacity: true)
            bufferIDs.removeAll(keepingCapacity: true)
            renderedLinesByID.removeAll(keepingCapacity: true)

            let addedLines = appendComments(page.comments)
            nextCursor = page.nextCursor
            hasNextPage = page.hasNextPage
            bufferMinOffset = Double(anchorOffset)
            let pageMax = page.comments.last?.offsetSeconds ?? targetSeconds
            bufferMaxOffset = max(targetSeconds, pageMax)

            hypeAggregator.ingestReviewed(
                lines: addedLines,
                coveredRange: Double(anchorOffset)...max(Double(anchorOffset) + 1, pageMax)
            )
            snapshot.hype = hypeAggregator.snapshot()
            snapshot.status = (page.comments.isEmpty && !page.hasNextPage) ? .unavailable : .ready
            publishVisibleLines(queueCosmetics: true)

            // If the initial page didn't reach `targetSeconds` (very busy chat), pull one more cursor page.
            if let lastOffset = page.comments.last?.offsetSeconds,
               lastOffset < targetSeconds,
               hasNextPage, let cursor = nextCursor {
                isFetchingPage = true
                await fetchAndAppend(cursor: cursor, generation: generation)
            }
        } catch {
            guard !stopped, generation == seekGeneration else { return }
            isFetchingPage = false
            snapshot.status = .failed("couldn't load vod chat")
            emitSnapshot()
        }
    }

    private func fetchAndAppend(cursor: String, generation: UInt64) async {
        guard !stopped, generation == seekGeneration else {
            isFetchingPage = false
            return
        }
        do {
            let page = try await EngineClock.measure("twitch.vod.chat.page") {
                try await fetchCommentsPage(contentOffsetSeconds: nil, cursor: cursor)
            }
            guard !stopped, generation == seekGeneration else { return }
            isFetchingPage = false

            let prevMax = bufferMaxOffset ?? playheadSeconds
            let addedLines = appendComments(page.comments)
            nextCursor = page.nextCursor
            hasNextPage = page.hasNextPage
            if let lastOff = page.comments.last?.offsetSeconds {
                bufferMaxOffset = max(prevMax, lastOff)
                hypeAggregator.ingestReviewed(lines: addedLines, coveredRange: prevMax...max(prevMax + 1, lastOff))
                snapshot.hype = hypeAggregator.snapshot()
            }
            trimBufferAroundPlayhead()
            snapshot.status = .ready
            publishVisibleLines(queueCosmetics: true)
        } catch {
            guard !stopped, generation == seekGeneration else { return }
            isFetchingPage = false
        }
    }

    @discardableResult
    private func appendComments(_ comments: [RawComment]) -> [TwitchChatLine] {
        var added: [TwitchChatLine] = []
        added.reserveCapacity(comments.count)
        for c in comments {
            guard bufferIDs.insert(c.id).inserted else { continue }
            buffer.append(c)
            let line = buildLine(from: c)
            renderedLinesByID[c.id] = line
            added.append(line)
        }
        if buffer.count >= 2, let prev = buffer.dropLast().last, let last = buffer.last, last.offsetSeconds < prev.offsetSeconds {
            buffer.sort { $0.offsetSeconds < $1.offsetSeconds }
        }
        return added
    }

    private func trimBufferAroundPlayhead() {
        guard buffer.count > Self.maxBufferedComments else { return }
        let dropThreshold = playheadSeconds - 300.0
        var removeCount = 0
        while removeCount < buffer.count - Self.maxBufferedComments / 2,
              buffer[removeCount].offsetSeconds < dropThreshold {
            removeCount += 1
        }
        if removeCount == 0 {
            removeCount = buffer.count - Self.maxBufferedComments
        }
        guard removeCount > 0 else { return }
        for item in buffer.prefix(removeCount) {
            bufferIDs.remove(item.id)
            renderedLinesByID.removeValue(forKey: item.id)
        }
        buffer.removeFirst(removeCount)
        bufferMinOffset = buffer.first?.offsetSeconds
    }

    private func publishVisibleLines(queueCosmetics: Bool) {
        // Binary search for the last comment with `offsetSeconds <= playheadSeconds`.
        var lo = 0
        var hi = buffer.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if buffer[mid].offsetSeconds <= playheadSeconds + 0.15 {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        let endIdx = lo
        let startIdx = max(0, endIdx - Self.maxVisibleLines)
        var visible: [TwitchChatLine] = []
        visible.reserveCapacity(endIdx - startIdx)
        for i in startIdx..<endIdx {
            let raw = buffer[i]
            let line = renderedLinesByID[raw.id] ?? buildLine(from: raw)
            visible.append(line)
            if queueCosmetics, let uid = raw.userID {
                queueCosmeticLookup(userID: uid, login: raw.login)
            }
        }

        let linesChanged = visible.map(\.id) != snapshot.lines.map(\.id)
            || visible.count != snapshot.lines.count
            || visible != snapshot.lines
        snapshot.playheadSeconds = playheadSeconds
        if linesChanged {
            snapshot.lines = visible
            emitSnapshot()
        }
    }

    private func buildLine(from raw: RawComment) -> TwitchChatLine {
        let badges: [ChatBadge] = raw.badgeKeys.compactMap { channelBadges[$0] ?? globalBadges[$0] }
        let frags = ChatFragmenter.fragments(
            text: raw.plainText,
            ranges: raw.twitchEmoteRanges,
            named: namedEmotes
        )
        return TwitchChatLine(
            id: raw.id,
            channel: channelLogin,
            kind: raw.isAction ? .action : .message,
            login: raw.login,
            displayName: raw.displayName,
            color: raw.color,
            badges: badges,
            fragments: frags,
            timestamp: raw.createdAt,
            mentionsMe: false,
            mine: false,
            replyTo: nil,
            deleted: false,
            vodOffsetSeconds: raw.offsetSeconds
        )
    }

    private func emitSnapshot() {
        snapshot.version &+= 1
        continuation?.yield(snapshot)
    }

    // MARK: - Emotes, Badges & Lazy 7TV Cosmetics

    private func loadEmotesAndBadges() async {
        // 1. Fast cached offline 7TV emotes (instant if channel is favourited or global synced).
        if let offlineEmotes {
            async let gCached = offlineEmotes.cachedGlobalEmotes()
            async let cCached = offlineEmotes.cachedChannelEmotes(for: channelLogin)
            let (g, c) = await (gCached, cCached)
            if !stopped {
                var changed = false
                if let g, !g.isEmpty { globalEmotes = g; changed = true }
                if let c, !c.emotes.isEmpty { channelEmotes = c.emotes; changed = true }
                if changed { rebuildNamedEmotes() }
            }
        }

        // 2. Live 7TV global + channel sets + Twitch global/channel badges in parallel.
        async let global7TVTask = loadSevenTvGlobal()
        async let channel7TVTask = loadSevenTvChannel()
        async let globalBadgeTask = loadGlobalBadges()
        async let channelBadgeTask = loadChannelBadges()
        _ = await (global7TVTask, channel7TVTask, globalBadgeTask, channelBadgeTask)
    }

    private func loadSevenTvGlobal() async {
        let map = await assetCache.sevenTvGlobalEmotes { [weak self] in
            guard let self,
                  let data = await self.getData(SevenTvChatWire.globalURL),
                  let set = try? SevenTvChatWire.decoder().decode(SevenTvChatWire.EmoteSet.self, from: data)
            else { return [:] }
            var out: [String: ChatEmote] = [:]
            for e in set.emotes ?? [] {
                if let emote = e.emote(global: true) { out[emote.name] = emote }
            }
            return out
        }
        guard !map.isEmpty, !stopped else { return }
        globalEmotes = map
        rebuildNamedEmotes()
    }

    private func loadSevenTvChannel() async {
        guard let channelID, !channelID.isEmpty,
              let data = await getData(SevenTvChatWire.userURL(twitchID: channelID)),
              let user = try? SevenTvChatWire.decoder().decode(SevenTvChatWire.User.self, from: data),
              !stopped
        else { return }
        var map: [String: ChatEmote] = [:]
        for e in user.emoteSet?.emotes ?? [] {
            if let emote = e.emote(global: false) { map[emote.name] = emote }
        }
        guard !map.isEmpty else { return }
        channelEmotes = map
        rebuildNamedEmotes()
        if powerPolicy.allowBackgroundEmoteSync {
            let cache = emoteCache
            let urls = Array(map.values.filter(\.animated).prefix(180).map(\.url))
            if !urls.isEmpty {
                Task(priority: .utility) { await cache.prefetch(urls) }
            }
        }
    }

    private func loadGlobalBadges() async {
        let map = await assetCache.globalTwitchBadges { [weak self] in
            guard let self,
                  let body = TwitchBadgeGQL.globalRequestBody(),
                  let data = await self.postData(TwitchBadgeGQL.url, body: body, extraHeaders: ["Client-ID": TwitchStreamResolver.webClientID]),
                  let response = try? JSONDecoder().decode(TwitchBadgeGQL.GlobalResponse.self, from: data)
            else { return [:] }
            return TwitchBadgeGQL.map(response.data?.badges ?? [])
        }
        guard !map.isEmpty, !stopped else { return }
        globalBadges = map
        rerenderBufferedLines()
    }

    private func loadChannelBadges() async {
        guard !channelLogin.isEmpty,
              let body = TwitchBadgeGQL.channelRequestBody(login: channelLogin),
              let data = await postData(TwitchBadgeGQL.url, body: body, extraHeaders: ["Client-ID": TwitchStreamResolver.webClientID]),
              let response = try? JSONDecoder().decode(TwitchBadgeGQL.ChannelResponse.self, from: data),
              !stopped
        else { return }
        let map = TwitchBadgeGQL.map(response.data?.user?.broadcastBadges ?? [])
        guard !map.isEmpty else { return }
        channelBadges = map
        rerenderBufferedLines()
    }

    private func rebuildNamedEmotes() {
        var all = globalEmotes
        for (k, v) in channelEmotes { all[k] = v }
        namedEmotes = all
        rerenderBufferedLines()
    }

    private func rerenderBufferedLines() {
        guard !buffer.isEmpty else { return }
        for raw in buffer {
            renderedLinesByID[raw.id] = buildLine(from: raw)
        }
        publishVisibleLines(queueCosmetics: false)
    }

    private func queueCosmeticLookup(userID: String, login: String) {
        guard !stopped, powerPolicy.allowChatCosmeticGQL,
              !userID.isEmpty, userID.allSatisfy({ $0.isASCII && $0.isNumber }),
              queuedCosmeticUserIDs.insert(userID).inserted
        else { return }
        pendingCosmeticUsers.append((userID: userID, login: login.lowercased()))
        if pendingCosmeticUsers.count > 64 {
            let drop = pendingCosmeticUsers.count - 64
            for old in pendingCosmeticUsers.prefix(drop) {
                queuedCosmeticUserIDs.remove(old.userID)
            }
            pendingCosmeticUsers.removeFirst(drop)
        }
        guard cosmeticTask == nil else { return }
        cosmeticTask = Task { [weak self] in
            await self?.drainCosmeticLookups()
        }
    }

    private func drainCosmeticLookups() async {
        try? await Task.sleep(for: .milliseconds(80))
        while !stopped, powerPolicy.allowChatCosmeticGQL, !pendingCosmeticUsers.isEmpty, !Task.isCancelled {
            let count = min(SevenTvCosmeticResolver.defaultBatchSize, pendingCosmeticUsers.count)
            // LIFO tail-pop so the most recently visible chatters resolve first.
            let batch = Array(pendingCosmeticUsers.suffix(count).reversed())
            pendingCosmeticUsers.removeLast(count)

            let resolved = await SevenTvCosmeticResolver.resolve(
                userIDs: batch.map(\.userID),
                assetCache: assetCache,
                post: { [weak self] url, body in
                    guard let self else { return nil }
                    return await self.postData(url, body: body)
                }
            )
            guard !stopped, !Task.isCancelled else { break }

            var changed = false
            for item in batch {
                guard let hit = resolved[item.userID] else { continue }
                if let paint = hit.paint, paintsByLogin[item.login] != paint {
                    paintsByLogin[item.login] = paint
                    changed = true
                }
                if let badge = hit.badge, sevenTvBadgesByLogin[item.login] != badge {
                    sevenTvBadgesByLogin[item.login] = badge
                    changed = true
                }
            }
            if changed {
                snapshot.paints = paintsByLogin
                snapshot.sevenTvBadges = sevenTvBadgesByLogin
                emitSnapshot()
            }
        }
        cosmeticTask = nil
    }

    // MARK: - Tier 1 Progressive Background Hype Probes

    private func startBackgroundHypeProbes() {
        probeTask?.cancel()
        let timestamps = TwitchVODHypeAggregator.probeTimestamps(durationSeconds: durationSeconds, maxProbes: 28)
        probeTask = Task(priority: .utility) { [weak self] in
            // Let initial playback & visible chat finish first.
            try? await Task.sleep(for: .milliseconds(450))
            guard let self else { return }
            await self.runHypeProbes(timestamps)
        }
    }

    private func runHypeProbes(_ timestamps: [Double]) async {
        let maxConcurrent = 2
        var nextIdx = 0
        await withTaskGroup(of: (Double, [RawComment])?.self) { group in
            func enqueue() {
                guard !stopped, !Task.isCancelled, nextIdx < timestamps.count else { return }
                let t = timestamps[nextIdx]
                nextIdx += 1
                group.addTask { [weak self] in
                    guard let self else { return nil }
                    try? await Task.sleep(for: .milliseconds(150))
                    guard !Task.isCancelled else { return nil }
                    guard let page = try? await self.fetchCommentsPage(contentOffsetSeconds: Int(t), cursor: nil) else {
                        return nil
                    }
                    return (t, page.comments)
                }
            }

            for _ in 0..<min(maxConcurrent, timestamps.count) {
                enqueue()
            }

            var updatesSinceEmit = 0
            for await result in group {
                enqueue()
                guard !stopped, !Task.isCancelled, let (probeTime, rawComments) = result else { continue }
                let lines = rawComments.map { buildLine(from: $0) }
                hypeAggregator.ingestSample(probeOffsetSeconds: probeTime, lines: lines)
                updatesSinceEmit += 1
                if updatesSinceEmit >= 2 || nextIdx >= timestamps.count {
                    updatesSinceEmit = 0
                    let nextHype = hypeAggregator.snapshot()
                    if nextHype != snapshot.hype {
                        snapshot.hype = nextHype
                        emitSnapshot()
                    }
                }
            }
        }
        if !stopped {
            let finalHype = hypeAggregator.snapshot()
            if finalHype != snapshot.hype {
                snapshot.hype = finalHype
                emitSnapshot()
            }
        }
    }

    // MARK: - HTTP Helpers

    private func getData(_ url: URL) async -> Data? {
        var req = URLRequest(url: url, timeoutInterval: 10)
        req.httpMethod = "GET"
        guard let (data, http) = try? await fetch(req), (200..<300).contains(http.statusCode) else { return nil }
        return data
    }

    private func postData(_ url: URL, body: Data, extraHeaders: [String: String] = [:]) async -> Data? {
        var req = URLRequest(url: url, timeoutInterval: 10)
        req.httpMethod = "POST"
        req.httpBody = body
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        for (k, v) in extraHeaders {
            req.setValue(v, forHTTPHeaderField: k)
        }
        guard let (data, http) = try? await fetch(req), (200..<300).contains(http.statusCode) else { return nil }
        return data
    }

    private static func parseHexColor(_ raw: String?) -> UInt32? {
        guard let raw else { return nil }
        let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "#", with: "")
        guard clean.count == 6, let val = UInt32(clean, radix: 16) else { return nil }
        return val
    }

    // MARK: - Wire Structs

    private struct CommentsResponse: Decodable {
        let data: Payload?
        struct Payload: Decodable {
            let video: Video?
        }
        struct Video: Decodable {
            let comments: Connection?
        }
        struct Connection: Decodable {
            let edges: [Edge]?
            let pageInfo: PageInfo?
        }
        struct PageInfo: Decodable {
            let hasNextPage: Bool?
        }
        struct Edge: Decodable {
            let cursor: String?
            let node: Node?
        }
        struct Node: Decodable {
            let id: String?
            let contentOffsetSeconds: Int?
            let createdAt: String?
            let commenter: Commenter?
            let message: Message?
        }
        struct Commenter: Decodable {
            let id: String?
            let login: String?
            let displayName: String?
        }
        struct Message: Decodable {
            let fragments: [Fragment]?
            let userBadges: [Badge]?
            let userColor: String?
        }
        struct Fragment: Decodable {
            let text: String?
            let emote: Emote?
            let emoticon: Emoticon?

            var resolvedEmoteID: String? {
                if let id = emote?.emoteID, !id.isEmpty { return id }
                if let id = emoticon?.emoticonID, !id.isEmpty { return id }
                return nil
            }
        }
        struct Emote: Decodable {
            let emoteID: String?
        }
        struct Emoticon: Decodable {
            let emoticonID: String?
        }
        struct Badge: Decodable {
            let setID: String?
            let version: String?
        }
    }
}
