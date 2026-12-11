import Foundation

// Account-free live chat engines for Kick (Pusher WebSocket) and YouTube Live (InnerTube `get_live_chat`),
// sharing `LiveChatEngine` and `TwitchChatSnapshot` so single-stream and mixed multi-stream combined chat
// render Twitch, Kick, and YouTube messages identically without any external accounts.

/// Unified live chat engine interface implemented by `TwitchChatEngine`, `KickChatEngine`, and `YouTubeLiveChatEngine`.
public protocol LiveChatEngine: Actor {
    nonisolated var snapshots: AsyncStream<TwitchChatSnapshot> { get }
    nonisolated var channelName: String { get }
    func start()
    func stop()
    func emotes() -> TwitchEmoteList
    func send(_ text: String, replyTo: String?) async -> Bool
    func setLowPowerMode(_ enabled: Bool)
    func setPowerPolicy(_ policy: PowerPolicy)
    func setSuspended(_ suspended: Bool)
}

extension TwitchChatEngine: LiveChatEngine {}

/// Creates the right `LiveChatEngine` for a Twitch, Kick, or YouTube Live canonical channel key.
public enum LiveChatEngineFactory {
    public static func make(
        channel: String,
        credentials: TwitchCredentials?,
        session: URLSession = .shared,
        assetCache: TwitchChatAssetCache? = nil,
        sendLimiter: TwitchChatSendLimiter? = nil,
        offlineEmotes: OfflineEmoteSetEngine? = nil
    ) -> any LiveChatEngine {
        let address = StreamAddress.parse(channel)
        switch address?.platform ?? .twitch {
        case .twitch:
            return TwitchChatEngine(
                channel: address?.canonicalKey ?? channel,
                credentials: credentials,
                session: session,
                assetCache: assetCache,
                sendLimiter: sendLimiter,
                offlineEmotes: offlineEmotes
            )
        case .kick:
            return KickChatEngine(
                address: address!,
                session: session,
                assetCache: assetCache,
                offlineEmotes: offlineEmotes
            )
        case .youtube:
            return YouTubeLiveChatEngine(address: address!, session: session)
        }
    }
}

// MARK: - Kick Chat Parser (pure, unit-testable)

public enum KickChatParser {
    public enum Event: Sendable, Equatable {
        case subscribed
        case ping
        case message(TwitchChatLine)
        case deleted(messageID: String)
        case ignored
    }

    public struct PusherCredentials: Sendable, Equatable {
        public let appKey: String
        public let cluster: String

        public init(appKey: String, cluster: String) {
            self.appKey = appKey
            self.cluster = cluster
        }
    }

    /// Fallback public Pusher key/cluster used by Kick's web client if the realtime bootstrap endpoint omits one.
    public static let fallbackCredentials = PusherCredentials(appKey: "34bf7a0ff419a2a775b9", cluster: "us2")

    private static let emoteTokenRegex = try! NSRegularExpression(pattern: #"\[emote:(\d+):([^\]]+)\]"#)
    private static let stripEmoteRegex = try! NSRegularExpression(pattern: #"\[emote:\d+:([^\]]+)\]"#)

    /// Parses `POST https://web.kick.com/api/v1/realtime/channels/<id>/chat/connection` JSON.
    public static func parseConnectionCredentials(_ data: Data) -> PusherCredentials? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let dataObj = root["data"] as? [String: Any],
              let connections = dataObj["connections"] as? [[String: Any]]
        else { return nil }
        for conn in connections {
            if let creds = conn["credentials"] as? [String: Any],
               let key = creds["app_key"] as? String, !key.isEmpty {
                let cluster = (creds["cluster"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "us2"
                return PusherCredentials(appKey: key, cluster: cluster)
            }
        }
        return nil
    }

    /// Parses one Pusher WebSocket JSON frame into a normalized `Event`.
    public static func parseFrame(
        _ text: String,
        channelKey: String,
        namedEmotes: [String: ChatEmote] = [:]
    ) -> Event {
        parseFrameWithRawContent(text, channelKey: channelKey, namedEmotes: namedEmotes).event
    }

    static func parseFrameWithRawContent(
        _ text: String,
        channelKey: String,
        namedEmotes: [String: ChatEmote] = [:]
    ) -> (event: Event, rawContent: String?) {
        guard let data = text.data(using: .utf8),
              let frame = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let eventName = frame["event"] as? String
        else { return (.ignored, nil) }

        if eventName == "pusher:ping" { return (.ping, nil) }
        if eventName == "pusher_internal:subscription_succeeded" { return (.subscribed, nil) }

        let payloadDict: [String: Any]?
        if let rawStr = frame["data"] as? String, let rawData = rawStr.data(using: .utf8) {
            payloadDict = try? JSONSerialization.jsonObject(with: rawData) as? [String: Any]
        } else {
            payloadDict = frame["data"] as? [String: Any]
        }
        guard let payload = payloadDict else { return (.ignored, nil) }

        if eventName.hasSuffix("MessageDeletedEvent") {
            if let msg = payload["message"] as? [String: Any], let id = msg["id"] as? String, !id.isEmpty {
                return (.deleted(messageID: id), nil)
            }
            if let id = payload["id"] as? String, !id.isEmpty {
                return (.deleted(messageID: id), nil)
            }
            return (.ignored, nil)
        }

        if eventName.hasSuffix("ChatMessageEvent") {
            guard let id = payload["id"] as? String, !id.isEmpty,
                  let content = payload["content"] as? String
            else { return (.ignored, nil) }

            let sender = payload["sender"] as? [String: Any]
            let displayName = (sender?["username"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "chatter"
            let slug = (sender?["slug"] as? String)?.lowercased() ?? displayName.lowercased()
            let identity = sender?["identity"] as? [String: Any]
            let color = parseHexColor(identity?["color"] as? String)

            var reply: TwitchChatLine.Reply?
            if let meta = payload["metadata"] as? [String: Any],
               let origMsg = meta["original_message"] as? [String: Any],
               let origSender = meta["original_sender"] as? [String: Any],
               let origContent = origMsg["content"] as? String,
               let origUser = origSender["username"] as? String {
                reply = TwitchChatLine.Reply(
                    login: origUser.lowercased(),
                    displayName: origUser,
                    text: stripEmoteMarkup(origContent)
                )
            }

            let timestamp: Date
            if let createdStr = payload["created_at"] as? String,
               let parsed = TwitchHLSParser.parseISO8601(createdStr) {
                timestamp = parsed
            } else {
                timestamp = Date()
            }

            let fragments = parseContentFragments(content, namedEmotes: namedEmotes)
            let line = TwitchChatLine(
                id: id,
                channel: channelKey,
                kind: .message,
                login: slug,
                displayName: displayName,
                color: color,
                badges: [],
                fragments: fragments,
                timestamp: timestamp,
                mentionsMe: false,
                mine: false,
                replyTo: reply
            )
            return (.message(line), content)
        }

        return (.ignored, nil)
    }

    /// Parses Kick message text containing `[emote:<id>:<name>]` tokens alongside 7TV named emotes, `@mentions`, and links.
    public static func parseContentFragments(_ content: String, namedEmotes: [String: ChatEmote] = [:]) -> [ChatFragment] {
        guard content.contains("[emote:") else {
            return ChatFragmenter.fragments(text: content, ranges: [], named: namedEmotes)
        }
        let ns = content as NSString
        let matches = Self.emoteTokenRegex.matches(in: content, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else {
            return ChatFragmenter.fragments(text: content, ranges: [], named: namedEmotes)
        }

        var out: [ChatFragment] = []
        var cursor = 0
        for match in matches {
            let full = match.range
            if full.location > cursor {
                let slice = ns.substring(with: NSRange(location: cursor, length: full.location - cursor))
                out.append(contentsOf: ChatFragmenter.fragments(text: slice, ranges: [], named: namedEmotes))
            }
            let emoteID = ns.substring(with: match.range(at: 1))
            let emoteName = ns.substring(with: match.range(at: 2))
            if let url = URL(string: "https://files.kick.com/emotes/\(emoteID)/fullsize") {
                out.append(.emote(ChatEmote(
                    id: "kick-\(emoteID)",
                    name: emoteName,
                    url: url,
                    animated: true,
                    zeroWidth: false,
                    aspect: 1,
                    source: .kick
                )))
            } else {
                out.append(.text(emoteName))
            }
            cursor = full.location + full.length
        }
        if cursor < ns.length {
            let tail = ns.substring(from: cursor)
            out.append(contentsOf: ChatFragmenter.fragments(text: tail, ranges: [], named: namedEmotes))
        }
        return out
    }

    /// Parses 7TV v3 emote set JSON (either `/v3/users/kick/<userID>` or `/v3/emote-sets/global`).
    public static func parseSevenTvEmotes(_ data: Data, source: ChatEmote.Source) -> [String: ChatEmote] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        let rawEmotes: [[String: Any]]
        if let emoteSet = root["emote_set"] as? [String: Any],
           let list = emoteSet["emotes"] as? [[String: Any]] {
            rawEmotes = list
        } else if let list = root["emotes"] as? [[String: Any]] {
            rawEmotes = list
        } else {
            return [:]
        }
        var out: [String: ChatEmote] = [:]
        out.reserveCapacity(rawEmotes.count)
        for item in rawEmotes {
            let d = item["data"] as? [String: Any]
            guard let id = (item["id"] as? String).flatMap({ $0.isEmpty ? nil : $0 }) ?? (d?["id"] as? String), !id.isEmpty,
                  let name = (item["name"] as? String).flatMap({ $0.isEmpty ? nil : $0 }) ?? (d?["name"] as? String), !name.isEmpty
            else { continue }
            let animated = (d?["animated"] as? Bool) ?? false
            // Set-entry bit 1 or emote-data bit 256 (1 << 8) marks zero-width emotes; check both independently.
            let entryFlags = (item["flags"] as? Int) ?? 0
            let dataFlags = (d?["flags"] as? Int) ?? 0
            let zeroWidth = (entryFlags & 1) != 0 || (dataFlags & 256) != 0
            let host = d?["host"] as? [String: Any]
            let rawHostURL = (host?["url"] as? String) ?? "//cdn.7tv.app/emote/\(id)"
            let base = rawHostURL.hasPrefix("//") ? "https:\(rawHostURL)" : rawHostURL
            var aspect: Double = 1
            var pickedFile = animated ? "2x.webp" : "2x.webp"
            if let files = host?["files"] as? [[String: Any]] {
                if let f2 = files.first(where: { ($0["name"] as? String) == "2x.webp" })
                    ?? files.first(where: { ($0["name"] as? String) == "2x.avif" })
                    ?? files.first(where: { ($0["name"] as? String)?.hasPrefix("2x.") == true })
                    ?? files.first {
                    if let fn = f2["name"] as? String { pickedFile = fn }
                    if let w = f2["width"] as? Double, let h = f2["height"] as? Double, h > 0 {
                        aspect = max(0.5, min(4.0, w / h))
                    } else if let w = f2["width"] as? Int, let h = f2["height"] as? Int, h > 0 {
                        aspect = max(0.5, min(4.0, Double(w) / Double(h)))
                    }
                }
            }
            guard let url = URL(string: "\(base)/\(pickedFile)") else { continue }
            out[name] = ChatEmote(
                id: id,
                name: name,
                url: url,
                animated: animated,
                zeroWidth: zeroWidth,
                aspect: aspect,
                source: source
            )
        }
        return out
    }

    private static func stripEmoteMarkup(_ text: String) -> String {
        guard text.contains("[emote:") else { return text }
        let ns = text as NSString
        return Self.stripEmoteRegex.stringByReplacingMatches(in: text, range: NSRange(location: 0, length: ns.length), withTemplate: "$1")
    }

    static func parseHexColor(_ raw: String?) -> UInt32? {
        guard var s = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
        if s.hasPrefix("#") { s.removeFirst() }
        guard s.count == 6, let val = UInt32(s, radix: 16) else { return nil }
        return val
    }
}

// MARK: - Kick Chat Engine

public actor KickChatEngine: LiveChatEngine {
    static let publishGap: Duration = .milliseconds(150)
    static let lowPowerPublishGap: Duration = .milliseconds(400)
    static let idlePingInterval: Duration = .seconds(60)

    public nonisolated let snapshots: AsyncStream<TwitchChatSnapshot>
    public nonisolated let channelName: String
    private let continuation: AsyncStream<TwitchChatSnapshot>.Continuation

    private let address: StreamAddress
    private let session: URLSession
    private let assetCache: TwitchChatAssetCache
    private let offlineEmotes: OfflineEmoteSetEngine?
    private let emoteCache: EmoteCache
    private var snapshot: TwitchChatSnapshot
    private var globalEmotes: [String: ChatEmote] = [:]
    private var channelEmotes: [String: ChatEmote] = [:]
    private var namedEmotes: [String: ChatEmote] = [:]
    private var emoteList = TwitchEmoteList()
    private var rawContent: [String: String] = [:]
    private var fetchedLiveEmotes = false

    private var stopped = false
    private var started = false
    private var suspended = false
    private var lowPowerMode = false
    private var powerPolicy: PowerPolicy
    private var dirty = false
    private var publishing = false
    private var socket: URLSessionWebSocketTask?
    private var runTask: Task<Void, Never>?
    private var pingTask: Task<Void, Never>?
    private var publishTask: Task<Void, Never>?
    private var lastActivityAt: ContinuousClock.Instant = .now

    public init(
        address: StreamAddress,
        session: URLSession = .shared,
        assetCache: TwitchChatAssetCache? = nil,
        offlineEmotes: OfflineEmoteSetEngine? = nil,
        emoteCache: EmoteCache = .shared
    ) {
        self.address = address
        self.session = session
        self.assetCache = assetCache ?? (session === URLSession.shared ? .shared : TwitchChatAssetCache())
        self.offlineEmotes = offlineEmotes ?? ((session === URLSession.shared && !RunningTests.now) ? .shared : nil)
        self.emoteCache = emoteCache
        let initialPolicy = RunningTests.now ? PowerPolicy.forTier(.standard) : AppLifecycle.currentPowerPolicy()
        self.powerPolicy = initialPolicy
        self.lowPowerMode = initialPolicy.isConserving
        self.channelName = address.canonicalKey
        self.snapshot = TwitchChatSnapshot(channel: address.canonicalKey)
        (snapshots, continuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
    }

    public func start() {
        guard !stopped else { return }
        started = true
        guard !suspended, runTask == nil else { return }
        set(status: .connecting)
        Task { [weak self] in
            await self?.loadCachedOfflineEmotes()
        }
        runTask = Task { [weak self] in
            await self?.runLoop()
        }
    }

    public func stop() {
        stopped = true
        suspended = false
        runTask?.cancel()
        runTask = nil
        pingTask?.cancel()
        pingTask = nil
        publishTask?.cancel()
        publishTask = nil
        publishing = false
        socket?.cancel(with: .normalClosure, reason: nil)
        socket = nil
        continuation.finish()
    }

    public func setSuspended(_ suspended: Bool) {
        guard !stopped, self.suspended != suspended else { return }
        self.suspended = suspended
        if suspended {
            runTask?.cancel()
            runTask = nil
            pingTask?.cancel()
            pingTask = nil
            publishTask?.cancel()
            publishTask = nil
            publishing = false
            socket?.cancel(with: .goingAway, reason: nil)
            socket = nil
            return
        }
        guard started, runTask == nil else { return }
        set(status: .connecting)
        runTask = Task { [weak self] in
            await self?.runLoop()
        }
    }

    public func emotes() -> TwitchEmoteList { emoteList }

    public func send(_ text: String, replyTo: String? = nil) async -> Bool { false }

    public func setPowerPolicy(_ policy: PowerPolicy) {
        guard powerPolicy != policy else { return }
        powerPolicy = policy
        lowPowerMode = policy.isConserving
        let limit = max(1, policy.chatLineLimit)
        if snapshot.lines.count > limit {
            let drop = snapshot.lines.count - limit
            for old in snapshot.lines.prefix(drop) {
                rawContent.removeValue(forKey: old.id)
            }
            snapshot.lines.removeFirst(drop)
            markDirty(linesChanged: true)
        }
    }

    public func setLowPowerMode(_ enabled: Bool) {
        setPowerPolicy(PowerPolicy.forTier(enabled ? .lowPower : .standard))
    }

    private func runLoop() async {
        let resolver = KickStreamResolver(session: session)
        var attempts = 0

        while !stopped, !suspended, !Task.isCancelled {
            do {
                let payload = try await resolver.fetchChannel(slug: address.identifier)
                guard !stopped, !suspended, !Task.isCancelled else { return }
                guard let chatroomID = payload.metadata.kickChatroomID else {
                    set(status: .failed("no chatroom"))
                    return
                }

                // Best-effort 7TV Kick + global emotes (non-blocking for chat startup; never skipped when offline cache loaded)
                if !fetchedLiveEmotes {
                    let uid = payload.metadata.kickUserID
                    Task { [weak self] in
                        await self?.loadSevenTvEmotes(kickUserID: uid)
                    }
                }

                let creds: KickChatParser.PusherCredentials
                if let cid = payload.metadata.kickChannelID,
                   let fetched = await fetchPusherCredentials(channelID: cid) {
                    creds = fetched
                } else {
                    creds = KickChatParser.fallbackCredentials
                }

                guard let wsURL = URL(string: "wss://ws-\(creds.cluster).pusher.com/app/\(creds.appKey)?protocol=7&client=js&version=8.4.0-rc2&flash=false") else {
                    set(status: .failed("invalid chat socket"))
                    return
                }

                let task = session.webSocketTask(with: wsURL)
                socket = task
                task.resume()

                let subObj: [String: Any] = [
                    "event": "pusher:subscribe",
                    "data": [
                        "auth": "",
                        "channel": "chatrooms.\(chatroomID).v2",
                    ],
                ]
                if let subData = try? JSONSerialization.data(withJSONObject: subObj),
                   let subText = String(data: subData, encoding: .utf8) {
                    try await task.send(.string(subText))
                }

                startPingLoop(for: task)
                attempts = 0

                while !stopped, !suspended, !Task.isCancelled {
                    let message = try await task.receive()
                    lastActivityAt = .now
                    let text: String
                    switch message {
                    case .string(let s): text = s
                    case .data(let d): text = String(data: d, encoding: .utf8) ?? ""
                    @unknown default: continue
                    }
                    await handleFrame(text, socket: task)
                }
            } catch {
                pingTask?.cancel()
                pingTask = nil
                socket?.cancel(with: .goingAway, reason: nil)
                socket = nil
                guard !stopped, !suspended, !Task.isCancelled else { return }
                attempts += 1
                let delay = min(15, 1 << min(4, attempts))
                set(status: .reconnecting(retryIn: delay))
                try? await Task.sleep(for: .seconds(delay))
            }
        }
    }

    private func handleFrame(_ text: String, socket: URLSessionWebSocketTask) async {
        let parsed = KickChatParser.parseFrameWithRawContent(text, channelKey: channelName, namedEmotes: namedEmotes)
        switch parsed.event {
        case .subscribed:
            set(status: .joined(canSend: false))
        case .ping:
            let pong = #"{"event":"pusher:pong","data":{}}"#
            try? await socket.send(.string(pong))
        case .message(let line):
            if snapshot.status == .connecting {
                snapshot.status = .joined(canSend: false)
            }
            if let content = parsed.rawContent {
                rawContent[line.id] = content
            }
            snapshot.lines.append(line)
            let limit = max(1, powerPolicy.chatLineLimit)
            if snapshot.lines.count > limit {
                let drop = snapshot.lines.count - limit
                for old in snapshot.lines.prefix(drop) {
                    rawContent.removeValue(forKey: old.id)
                }
                snapshot.lines.removeFirst(drop)
            }
            markDirty(linesChanged: true)
        case .deleted(let messageID):
            if let idx = snapshot.lines.firstIndex(where: { $0.id == messageID }), !snapshot.lines[idx].deleted {
                snapshot.lines[idx].deleted = true
                markDirty(linesChanged: true)
            }
        case .ignored:
            break
        }
    }

    private func remainingUntilIdlePing() -> Duration {
        let elapsed = lastActivityAt.duration(to: .now)
        let remaining = Self.idlePingInterval - elapsed
        return remaining > .zero ? remaining : .zero
    }

    private func markPingSent() {
        lastActivityAt = .now
    }

    private func startPingLoop(for task: URLSessionWebSocketTask) {
        pingTask?.cancel()
        lastActivityAt = .now
        pingTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let remaining = await self.remainingUntilIdlePing()
                if remaining > .zero {
                    try? await Task.sleep(for: remaining)
                    continue
                }
                guard !Task.isCancelled else { return }
                await self.markPingSent()
                let ping = #"{"event":"pusher:ping","data":{}}"#
                try? await task.send(.string(ping))
            }
        }
    }

    private func fetchPusherCredentials(channelID: Int) async -> KickChatParser.PusherCredentials? {
        guard let url = URL(string: "https://web.kick.com/api/v1/realtime/channels/\(channelID)/chat/connection") else {
            return nil
        }
        var req = URLRequest(url: url, timeoutInterval: 8)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue(KickStreamResolver.browserUserAgent, forHTTPHeaderField: "User-Agent")
        let body: [String: Any] = [
            "client": ["id": UUID().uuidString.lowercased(), "type": "web"],
            "capabilities": ["accepted_providers": [["provider": "pusher"]]],
        ]
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        guard let (data, response) = try? await session.data(for: req),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode)
        else { return nil }
        return KickChatParser.parseConnectionCredentials(data)
    }

    private func rebuildEmotes() {
        var merged = globalEmotes
        for (k, v) in channelEmotes { merged[k] = v }
        namedEmotes = merged
        let sorted: ([ChatEmote]) -> [ChatEmote] = { $0.sorted { $0.lowercasedName < $1.lowercasedName } }
        emoteList = TwitchEmoteList(
            emotes: sorted(Array(channelEmotes.values)) + sorted(Array(globalEmotes.values)),
            sections: TwitchEmoteList.pickerSections(
                sevenTvChannel: Array(channelEmotes.values),
                channelTwitch: [],
                user: [],
                roomID: nil,
                sevenTvGlobal: Array(globalEmotes.values)
            )
        )
        snapshot.emotesVersion += 1
        var linesChanged = false
        for i in snapshot.lines.indices {
            let id = snapshot.lines[i].id
            guard let content = rawContent[id] else { continue }
            let next = KickChatParser.parseContentFragments(content, namedEmotes: namedEmotes)
            if next != snapshot.lines[i].fragments {
                snapshot.lines[i].fragments = next
                linesChanged = true
            }
        }
        markDirty(linesChanged: linesChanged)
    }

    private func loadCachedOfflineEmotes() async {
        guard let offlineEmotes, !stopped else { return }
        async let cachedGlobal = offlineEmotes.cachedGlobalEmotes()
        async let cachedChannel = offlineEmotes.cachedChannelEmotes(for: channelName)
        let (g, c) = await (cachedGlobal, cachedChannel)
        guard !stopped else { return }
        var changed = false
        if globalEmotes.isEmpty, let g, !g.isEmpty {
            globalEmotes = g
            changed = true
        }
        if channelEmotes.isEmpty, let c, !c.emotes.isEmpty {
            channelEmotes = c.emotes
            changed = true
        }
        if changed {
            rebuildEmotes()
        }
        await offlineEmotes.warmChannelEmotesInMemory(for: channelName)
    }

    private func fetchSevenTvGlobalEmotes() async -> [String: ChatEmote] {
        guard let globalURL = URL(string: "https://7tv.io/v3/emote-sets/global"),
              let (data, resp) = try? await session.data(from: globalURL),
              let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode)
        else { return [:] }
        return KickChatParser.parseSevenTvEmotes(data, source: .sevenTvGlobal)
    }

    private func loadSevenTvEmotes(kickUserID: Int?) async {
        MainThreadGuard.assertOffMain()
        var channelMap: [String: ChatEmote] = [:]
        var setID: String?
        var setName: String?
        let globalMap = await assetCache.sevenTvGlobalEmotes { [weak self] in
            guard let self else { return [:] }
            return await self.fetchSevenTvGlobalEmotes()
        }
        if let kickUserID,
           let userURL = URL(string: "https://7tv.io/v3/users/kick/\(kickUserID)"),
           let (data, resp) = try? await session.data(from: userURL),
           let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) {
            if let wireUser = try? SevenTvChatWire.decoder().decode(SevenTvChatWire.User.self, from: data) {
                setID = wireUser.emoteSet?.id
                setName = wireUser.emoteSet?.name
            }
            channelMap = KickChatParser.parseSevenTvEmotes(data, source: .sevenTv)
        }
        guard !stopped else { return }
        var changed = false
        if !globalMap.isEmpty {
            globalEmotes = globalMap
            changed = true
        }
        if !channelMap.isEmpty {
            channelEmotes = channelMap
            changed = true
        }
        if changed {
            fetchedLiveEmotes = true
            rebuildEmotes()
            let ch = channelName
            let offline = offlineEmotes
            let cache = emoteCache
            let uid = kickUserID.map(String.init)
            let resolvedSetID = setID
            let resolvedSetName = setName
            let globals = globalMap
            let channels = channelMap
            let allowBackgroundSync = powerPolicy.allowBackgroundEmoteSync
            Task(priority: .utility) {
                if let offline {
                    if !globals.isEmpty {
                        await offline.applyLiveGlobalEmotes(globals)
                    }
                    if !channels.isEmpty, await offline.isFavorite(ch) {
                        await offline.applyLiveChannelEmotes(
                            channel: ch,
                            platformUserID: uid,
                            emoteSetID: resolvedSetID,
                            emoteSetName: resolvedSetName,
                            emotes: channels
                        )
                        await offline.warmChannelEmotesInMemory(for: ch)
                        return
                    }
                    if allowBackgroundSync, !globals.isEmpty {
                        await offline.warmGlobalEmotesInMemory()
                    }
                }
                if allowBackgroundSync {
                    let animatedURLs = Array((channels.values.filter(\.animated) + globals.values.filter(\.animated)).prefix(250).map(\.url))
                    if !animatedURLs.isEmpty {
                        await cache.prefetch(animatedURLs)
                    }
                }
            }
        }
    }

    // MARK: - Testing helpers

    func ingestFrameForTesting(_ text: String) {
        let parsed = KickChatParser.parseFrameWithRawContent(text, channelKey: channelName, namedEmotes: namedEmotes)
        if case .message(let line) = parsed.event {
            if let content = parsed.rawContent {
                rawContent[line.id] = content
            }
            snapshot.lines.append(line)
            markDirty(linesChanged: true)
        }
    }

    func loadSevenTvEmotesForTesting(kickUserID: Int? = nil) async {
        await loadSevenTvEmotes(kickUserID: kickUserID)
    }

    func currentSnapshotForTesting() -> TwitchChatSnapshot { snapshot }

    private func set(status: TwitchChatStatus) {
        guard snapshot.status != status else { return }
        snapshot.status = status
        snapshot.version &+= 1
        continuation.yield(snapshot)
    }

    private func markDirty(linesChanged: Bool = false) {
        snapshot.version &+= 1
        if linesChanged {
            snapshot.linesVersion &+= 1
        }
        dirty = true
        guard !publishing, !stopped, !suspended else { return }
        publishing = true
        let gap: Duration = .milliseconds(max(50, powerPolicy.chatPublishGapMs))
        publishTask?.cancel()
        publishTask = Task { [weak self] in
            try? await Task.sleep(for: gap)
            await self?.flushPublish()
        }
    }

    private func flushPublish() {
        publishTask = nil
        publishing = false
        guard dirty, !stopped, !suspended else { return }
        dirty = false
        continuation.yield(snapshot)
    }
}

// MARK: - YouTube Live Chat Parser (pure, unit-testable)

public enum YouTubeLiveChatParser {
    public struct PollResult: Sendable, Equatable {
        public let lines: [TwitchChatLine]
        public let nextContinuation: String?
        public let timeoutMs: Int

        public init(lines: [TwitchChatLine], nextContinuation: String?, timeoutMs: Int) {
            self.lines = lines
            self.nextContinuation = nextContinuation
            self.timeoutMs = timeoutMs
        }
    }

    /// Parses `POST https://www.youtube.com/youtubei/v1/live_chat/get_live_chat` JSON response.
    public static func parsePollResponse(_ data: Data, channelKey: String) -> PollResult {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let cc = root["continuationContents"] as? [String: Any],
              let liveChat = cc["liveChatContinuation"] as? [String: Any]
        else {
            return PollResult(lines: [], nextContinuation: nil, timeoutMs: 3000)
        }

        var nextContinuation: String?
        var timeoutMs = 2500
        if let continuations = liveChat["continuations"] as? [[String: Any]] {
            for c in continuations {
                if let inv = c["invalidationContinuationData"] as? [String: Any],
                   let token = inv["continuation"] as? String, !token.isEmpty {
                    nextContinuation = token
                    if let t = inv["timeoutMs"] as? Int { timeoutMs = t }
                    break
                }
                if let timed = c["timedContinuationData"] as? [String: Any],
                   let token = timed["continuation"] as? String, !token.isEmpty {
                    nextContinuation = token
                    if let t = timed["timeoutMs"] as? Int { timeoutMs = t }
                    break
                }
                if let reload = c["reloadContinuationData"] as? [String: Any],
                   let token = reload["continuation"] as? String, !token.isEmpty {
                    nextContinuation = token
                    break
                }
            }
        }

        var lines: [TwitchChatLine] = []
        if let actions = liveChat["actions"] as? [[String: Any]] {
            for action in actions {
                guard let addItem = action["addChatItemAction"] as? [String: Any],
                      let item = addItem["item"] as? [String: Any]
                else { continue }

                if let textMsg = item["liveChatTextMessageRenderer"] as? [String: Any],
                   let line = parseMessageRenderer(textMsg, channelKey: channelKey, noticePrefix: nil) {
                    lines.append(line)
                } else if let paidMsg = item["liveChatPaidMessageRenderer"] as? [String: Any] {
                    let amount = simpleText(paidMsg["purchaseAmountText"]) ?? "Super Chat"
                    if let line = parseMessageRenderer(paidMsg, channelKey: channelKey, noticePrefix: "Super Chat · \(amount)") {
                        lines.append(line)
                    }
                } else if let memberMsg = item["liveChatMembershipItemRenderer"] as? [String: Any] {
                    let header = runsPlainText(memberMsg["headerSubtext"]) ?? simpleText(memberMsg["headerSubtext"]) ?? "New member"
                    if let line = parseMessageRenderer(memberMsg, channelKey: channelKey, noticePrefix: header) {
                        lines.append(line)
                    }
                }
            }
        }

        return PollResult(lines: lines, nextContinuation: nextContinuation, timeoutMs: timeoutMs)
    }

    private static func parseMessageRenderer(
        _ renderer: [String: Any],
        channelKey: String,
        noticePrefix: String?
    ) -> TwitchChatLine? {
        guard let id = renderer["id"] as? String, !id.isEmpty else { return nil }
        let authorName = simpleText(renderer["authorName"]) ?? "viewer"
        let authorID = (renderer["authorExternalChannelId"] as? String) ?? authorName
        let login = authorName.lowercased()

        let timestamp: Date
        if let usecStr = renderer["timestampUsec"] as? String, let usec = Double(usecStr) {
            timestamp = Date(timeIntervalSince1970: usec / 1_000_000)
        } else {
            timestamp = Date()
        }

        var badges: [ChatBadge] = []
        var authorColor: UInt32?
        if let rawBadges = renderer["authorBadges"] as? [[String: Any]] {
            for entry in rawBadges {
                guard let b = entry["liveChatAuthorBadgeRenderer"] as? [String: Any] else { continue }
                let tooltip = (b["tooltip"] as? String) ?? ""
                if let custom = b["customThumbnail"] as? [String: Any],
                   let thumbs = custom["thumbnails"] as? [[String: Any]],
                   let urlStr = thumbs.last?["url"] as? String,
                   let url = URL(string: urlStr.hasPrefix("//") ? "https:\(urlStr)" : urlStr) {
                    badges.append(ChatBadge(id: "yt-badge-\(badges.count)", title: tooltip, url: url))
                } else if let icon = b["icon"] as? [String: Any], let iconType = icon["iconType"] as? String {
                    switch iconType {
                    case "OWNER": authorColor = 0xFFD600
                    case "MODERATOR": authorColor = 0x5E84F1
                    default: break
                    }
                }
            }
        }

        let fragments = parseRuns((renderer["message"] as? [String: Any])?["runs"] as? [[String: Any]])
        if fragments.isEmpty && noticePrefix == nil { return nil }

        let kind: TwitchChatLine.Kind = noticePrefix.map { .notice($0) } ?? .message
        return TwitchChatLine(
            id: id,
            channel: channelKey,
            kind: kind,
            login: login.isEmpty ? authorID : login,
            displayName: authorName,
            color: authorColor,
            badges: badges,
            fragments: fragments,
            timestamp: timestamp,
            mentionsMe: false,
            mine: false,
            replyTo: nil
        )
    }

    private static func parseRuns(_ runs: [[String: Any]]?) -> [ChatFragment] {
        guard let runs else { return [] }
        var out: [ChatFragment] = []
        for run in runs {
            if let text = run["text"] as? String, !text.isEmpty {
                out.append(contentsOf: ChatFragmenter.fragments(text: text, ranges: [], named: [:]))
            } else if let emoji = run["emoji"] as? [String: Any] {
                let emojiID = (emoji["emojiId"] as? String) ?? UUID().uuidString
                let shortcuts = emoji["shortcuts"] as? [String]
                let name = shortcuts?.first ?? emojiID
                if let image = emoji["image"] as? [String: Any],
                   let thumbs = image["thumbnails"] as? [[String: Any]],
                   let rawURL = thumbs.last?["url"] as? String,
                   let url = URL(string: rawURL.hasPrefix("//") ? "https:\(rawURL)" : rawURL) {
                    out.append(.emote(ChatEmote(
                        id: "yt-\(emojiID)",
                        name: name,
                        url: url,
                        animated: false,
                        zeroWidth: false,
                        aspect: 1,
                        source: .youtube
                    )))
                } else {
                    out.append(.text(name))
                }
            }
        }
        return out
    }

    private static func simpleText(_ raw: Any?) -> String? {
        if let dict = raw as? [String: Any], let s = dict["simpleText"] as? String, !s.isEmpty {
            return s
        }
        return nil
    }

    private static func runsPlainText(_ raw: Any?) -> String? {
        guard let dict = raw as? [String: Any], let runs = dict["runs"] as? [[String: Any]] else { return nil }
        let joined = runs.compactMap { $0["text"] as? String }.joined()
        return joined.isEmpty ? nil : joined
    }
}

// MARK: - YouTube Live Chat Engine

public actor YouTubeLiveChatEngine: LiveChatEngine {
    static let publishGap: Duration = .milliseconds(150)
    static let lowPowerPublishGap: Duration = .milliseconds(400)

    public nonisolated let snapshots: AsyncStream<TwitchChatSnapshot>
    public nonisolated let channelName: String
    private let continuation: AsyncStream<TwitchChatSnapshot>.Continuation

    private let address: StreamAddress
    private let session: URLSession
    private var snapshot: TwitchChatSnapshot
    private var seenIDs: Set<String> = []
    private var seenOrder: [String] = []

    private var stopped = false
    private var started = false
    private var suspended = false
    private var lowPowerMode = false
    private var powerPolicy: PowerPolicy
    private var dirty = false
    private var publishing = false
    private var runTask: Task<Void, Never>?
    private var publishTask: Task<Void, Never>?

    public init(address: StreamAddress, session: URLSession = .shared) {
        self.address = address
        self.session = session
        let initialPolicy = RunningTests.now ? PowerPolicy.forTier(.standard) : AppLifecycle.currentPowerPolicy()
        self.powerPolicy = initialPolicy
        self.lowPowerMode = initialPolicy.isConserving
        self.channelName = address.canonicalKey
        self.snapshot = TwitchChatSnapshot(channel: address.canonicalKey)
        (snapshots, continuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
    }

    public func start() {
        guard !stopped else { return }
        started = true
        guard !suspended, runTask == nil else { return }
        set(status: .connecting)
        runTask = Task { [weak self] in
            await self?.runLoop()
        }
    }

    public func stop() {
        stopped = true
        suspended = false
        runTask?.cancel()
        runTask = nil
        publishTask?.cancel()
        publishTask = nil
        publishing = false
        continuation.finish()
    }

    public func setSuspended(_ suspended: Bool) {
        guard !stopped, self.suspended != suspended else { return }
        self.suspended = suspended
        if suspended {
            runTask?.cancel()
            runTask = nil
            publishTask?.cancel()
            publishTask = nil
            publishing = false
            return
        }
        guard started, runTask == nil else { return }
        set(status: .connecting)
        runTask = Task { [weak self] in
            await self?.runLoop()
        }
    }

    public func emotes() -> TwitchEmoteList { TwitchEmoteList() }

    public func send(_ text: String, replyTo: String? = nil) async -> Bool { false }

    public func setPowerPolicy(_ policy: PowerPolicy) {
        guard powerPolicy != policy else { return }
        powerPolicy = policy
        lowPowerMode = policy.isConserving
        let limit = max(1, policy.chatLineLimit)
        if snapshot.lines.count > limit {
            snapshot.lines.removeFirst(snapshot.lines.count - limit)
            markDirty(linesChanged: true)
        }
    }

    public func setLowPowerMode(_ enabled: Bool) {
        setPowerPolicy(PowerPolicy.forTier(enabled ? .lowPower : .standard))
    }

    private func runLoop() async {
        let resolver = YouTubeLiveResolver(session: session)
        let endpoint = URL(string: "https://www.youtube.com/youtubei/v1/live_chat/get_live_chat?prettyPrint=false")!
        var nextToken: String?
        var attempts = 0

        while !stopped, !suspended, !Task.isCancelled {
            if nextToken == nil {
                do {
                    let watch = try await resolver.fetchWatchPage(address: address)
                    guard !stopped, !suspended, !Task.isCancelled else { return }
                    if let token = watch.chatContinuation, !token.isEmpty {
                        nextToken = token
                        set(status: .joined(canSend: false))
                        attempts = 0
                    } else {
                        // Stream might have live chat disabled or not yet initialized.
                        attempts += 1
                        let delay = min(15, 2 * attempts)
                        set(status: attempts > 2 ? .failed("live chat unavailable") : .reconnecting(retryIn: delay))
                        try? await Task.sleep(for: .seconds(delay))
                        continue
                    }
                } catch {
                    guard !stopped, !suspended, !Task.isCancelled else { return }
                    attempts += 1
                    let delay = min(15, 1 << min(4, attempts))
                    set(status: .reconnecting(retryIn: delay))
                    try? await Task.sleep(for: .seconds(delay))
                    continue
                }
            }

            guard let token = nextToken else { continue }
            do {
                var req = URLRequest(url: endpoint, timeoutInterval: 10)
                req.httpMethod = "POST"
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                req.setValue(YouTubeLiveResolver.webUserAgent, forHTTPHeaderField: "User-Agent")
                let body: [String: Any] = [
                    "continuation": token,
                    "context": [
                        "client": [
                            "clientName": "WEB",
                            "clientVersion": YouTubeLiveResolver.webClientVersion,
                            "hl": "en",
                            "gl": "US",
                        ]
                    ],
                ]
                req.httpBody = try JSONSerialization.data(withJSONObject: body)
                MainThreadGuard.assertOffMain()
                let (data, response) = try await session.data(for: req)
                guard !stopped, !suspended, !Task.isCancelled else { return }
                guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                    throw TwitchHLSError.playlistFailed((response as? HTTPURLResponse)?.statusCode ?? 0)
                }

                let parsed = YouTubeLiveChatParser.parsePollResponse(data, channelKey: channelName)
                if snapshot.status != .joined(canSend: false) {
                    set(status: .joined(canSend: false))
                }
                attempts = 0

                if !parsed.lines.isEmpty {
                    let limit = max(1, powerPolicy.chatLineLimit)
                    var appended = false
                    for line in parsed.lines {
                        guard seenIDs.insert(line.id).inserted else { continue }
                        seenOrder.append(line.id)
                        snapshot.lines.append(line)
                        appended = true
                    }
                    if snapshot.lines.count > limit {
                        snapshot.lines.removeFirst(snapshot.lines.count - limit)
                    }
                    let seenCap = max(limit * 2, 160)
                    if seenOrder.count > seenCap {
                        let drop = seenOrder.count - seenCap
                        for old in seenOrder.prefix(drop) { seenIDs.remove(old) }
                        seenOrder.removeFirst(drop)
                    }
                    if appended { markDirty(linesChanged: true) }
                }

                nextToken = parsed.nextContinuation
                let baseMs = max(1200, min(10_000, parsed.timeoutMs))
                let scaledMs = Int((Double(baseMs) * max(1.0, powerPolicy.youtubeChatPollMultiplier)).rounded())
                let waitMs = max(1200, min(15_000, scaledMs))
                try? await Task.sleep(for: .milliseconds(waitMs))
            } catch {
                guard !stopped, !suspended, !Task.isCancelled else { return }
                attempts += 1
                if attempts >= 3 { nextToken = nil }
                let delay = min(15, 1 << min(4, attempts))
                set(status: .reconnecting(retryIn: delay))
                try? await Task.sleep(for: .seconds(delay))
            }
        }
    }

    private func set(status: TwitchChatStatus) {
        guard snapshot.status != status else { return }
        snapshot.status = status
        snapshot.version &+= 1
        continuation.yield(snapshot)
    }

    private func markDirty(linesChanged: Bool = false) {
        snapshot.version &+= 1
        if linesChanged {
            snapshot.linesVersion &+= 1
        }
        dirty = true
        guard !publishing, !stopped, !suspended else { return }
        publishing = true
        let gap: Duration = .milliseconds(max(50, powerPolicy.chatPublishGapMs))
        publishTask?.cancel()
        publishTask = Task { [weak self] in
            try? await Task.sleep(for: gap)
            await self?.flushPublish()
        }
    }

    private func flushPublish() {
        publishTask = nil
        publishing = false
        guard dirty, !stopped, !suspended else { return }
        dirty = false
        continuation.yield(snapshot)
    }
}
