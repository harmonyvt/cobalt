import Foundation

/// Who chat connects as: the studio's Twitch account (`GET /stage/twitch/session`, APP-API-CONTRACT 70), or nobody (read
/// only, as Twitch's anonymous `justinfan`).
public struct TwitchCredentials: Sendable, Equatable {
    public var login: String
    public var userID: String
    public var clientID: String
    public var token: String
    /// The token has `chat:read` and `chat:edit`.
    public var canChat: Bool

    public init(login: String, userID: String, clientID: String, token: String, canChat: Bool) {
        self.login = login
        self.userID = userID
        self.clientID = clientID
        self.token = token
        self.canChat = canChat
    }
}

/// One channel's live chat (APP-API-CONTRACT 70): the IRC socket, 7TV's emotes and EventAPI (paints, badges, set changes)
/// and Twitch's badges, folded into `TwitchChatSnapshot`s published at most every 120 ms. All parsing and JSON happen
/// here, off main (apple/ARCHITECTURE.md rule 1). Nothing is written anywhere: closing it forgets everything.
public actor TwitchChatEngine {
    public static let lineLimit = 300
    static let ircURL = URL(string: "wss://irc-ws.chat.twitch.tv:443")!
    static let publishGap: Duration = .milliseconds(150)
    static let lowPowerPublishGap: Duration = .milliseconds(400)
    /// Twitch's IRC has no history: the recent lines come from the public recent-messages service Chatterino and other
    /// chat clients use (it is told the channel name only). Best effort: no answer, no history.
    static let historyBase = "https://recent-messages.robotty.de/api/v2/recent-messages/"
    static let historyLimit = 150

    public nonisolated let snapshots: AsyncStream<TwitchChatSnapshot>
    public nonisolated let channelName: String
    private let continuation: AsyncStream<TwitchChatSnapshot>.Continuation

    private let channel: String
    private let credentials: TwitchCredentials?
    private let session: URLSession
    private let assetCache: TwitchChatAssetCache
    private let sendLimiter: TwitchChatSendLimiter
    private let offlineEmotes: OfflineEmoteSetEngine?
    private let emoteCache: EmoteCache
    private var testSendOverride: (@Sendable (String) async -> Bool)?

    private var snapshot: TwitchChatSnapshot
    private var dirty = false
    private var publishing = false
    private var stopped = false
    private var started = false
    private var suspended = false
    private var lowPowerMode = false
    private var powerPolicy: PowerPolicy
    private var publishTask: Task<Void, Never>?

    private var irc: URLSessionWebSocketTask?
    private var ircLoop: Task<Void, Never>?
    private var ircKeepaliveTask: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?
    private var lastIRCActivityAt: ContinuousClock.Instant = .now
    private let ircKeepaliveInterval: Duration
    private let ircPongTimeout: Duration
    private let historyRetryDelay: Duration
    private var attempts = 0
    /// The account's IRC login failed: read-only from here (a token without chat scopes, or an expired one).
    private var authRefused = false

    static let cosmeticBatchSize = 8
    static let cosmeticQueueMax = 64
    static let cosmeticCacheLimit = 400
    static let cosmeticCoalesce: Duration = .milliseconds(80)

    private var events: URLSessionWebSocketTask?
    private var eventsLoop: Task<Void, Never>?
    private var eventsAttempts = 0
    private var eventsReady = false
    private var subscribedSetID: String?

    private let sevenTvDecoder = SevenTvChatWire.decoder()
    private let plainDecoder = JSONDecoder()
    private let helixDecoder = HelixWire.decoder()

    private var roomID: String?
    private var sevenTvSetID: String?
    private var sevenTvSetName: String?
    private var twitchBadges: [String: ChatBadge] = [:]
    private var channelBadges: [String: ChatBadge] = [:]
    private var globalEmotes: [String: ChatEmote] = [:]
    private var channelEmotes: [String: ChatEmote] = [:]
    private var userEmotes: [String: ChatEmote] = [:]
    /// The same, with Twitch's type and owner (for the picker's sections), in Twitch's order.
    private var userEmoteRows: [TwitchUserEmote] = []
    /// Every Twitch emote the channel has (`chat/emotes`), sendable or not: the picker shows the rest locked.
    private var channelTwitchEmotes: [ChatEmote] = []
    /// `userEmoteRows` came from the pass asked for this channel (it holds the follower emotes too).
    private var userEmotesHaveChannel = false
    private var named: [String: ChatEmote] = [:]
    private var emoteList = TwitchEmoteList()
    /// The text and Twitch emote ranges of each line still shown, so lines can be split again when 7TV's emotes arrive.
    private var raw: [String: (String, [TwitchEmoteRange])] = [:]
    /// The raw Twitch badge refs of each line still shown, so lines get their badges once global/channel sets arrive.
    private var rawBadges: [String: [TwitchBadgeRef]] = [:]
    /// 7TV cosmetics by id, and which cosmetic each login wears.
    private var paintsByID: [String: SevenTvPaint] = [:]
    private var badgesByID: [String: ChatBadge] = [:]
    private var wornPaint: [String: String] = [:]
    private var wornBadge: [String: String] = [:]
    /// Logins whose paint/badge was set live by EventAPI, so an older in-flight GQL batch never overwrites it.
    private var eventPaintLogins: Set<String> = []
    private var eventBadgeLogins: Set<String> = []
    /// Twitch user IDs already queued or fetched via 7TV v3 GQL, plus pending `(userID, login)` pairs (newest at tail).
    private var seenCosmeticUsers: Set<String> = []
    private var seenCosmeticOrder: [String] = []
    private var pendingCosmeticLookups: [(userID: String, login: String)] = []
    private var cosmeticTask: Task<Void, Never>?
    /// What USERSTATE says about the signed-in user here (for the lines this device sends).
    private var myColor: UInt32?
    private var myBadges: [TwitchBadgeRef] = []
    private var myDisplayName: String?
    private var localCounter = 0
    /// Tracks recent-messages history loading so transient HTTP failures retry instead of leaving chat blank.
    private var historyInFlight = false
    private var hasLoadedHistoryOnce = false
    private var historyRetryCount = 0
    private var historyRetryTask: Task<Void, Never>?
    private var lastPreSuspendTimestamp: Date?

    public init(
        channel: String,
        credentials: TwitchCredentials?,
        session: URLSession = .shared,
        assetCache: TwitchChatAssetCache? = nil,
        sendLimiter: TwitchChatSendLimiter? = nil,
        offlineEmotes: OfflineEmoteSetEngine? = nil,
        emoteCache: EmoteCache = .shared,
        ircKeepaliveInterval: Duration = .seconds(45),
        ircPongTimeout: Duration = .seconds(15),
        historyRetryDelay: Duration = .seconds(3)
    ) {
        let lower = channel.lowercased()
        self.channel = lower
        self.channelName = lower
        self.credentials = credentials
        self.session = session
        self.assetCache = assetCache ?? (session === URLSession.shared ? .shared : TwitchChatAssetCache())
        self.sendLimiter = sendLimiter ?? (session === URLSession.shared ? .shared : TwitchChatSendLimiter())
        self.offlineEmotes = offlineEmotes ?? ((session === URLSession.shared && !RunningTests.now) ? .shared : nil)
        self.emoteCache = emoteCache
        self.ircKeepaliveInterval = ircKeepaliveInterval
        self.ircPongTimeout = ircPongTimeout
        self.historyRetryDelay = historyRetryDelay
        let initialPolicy = RunningTests.now ? PowerPolicy.forTier(.standard) : AppLifecycle.currentPowerPolicy()
        self.powerPolicy = initialPolicy
        self.lowPowerMode = initialPolicy.isConserving
        self.snapshot = TwitchChatSnapshot(channel: lower)
        (snapshots, continuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
    }

    // MARK: - lifecycle

    public func start() {
        guard !stopped else { return }
        started = true
        guard !suspended, irc == nil else { return }
        set(status: .connecting)
        connectIRC()
        Task { await self.loadCachedOfflineEmotes() }
        Task { await self.loadGlobals() }
        Task { await self.loadHistory(isResumeBackfill: false) }
        if let credentials {
            queueCosmeticLookup(userID: credentials.userID, login: credentials.login.lowercased())
        }
    }

    public func stop() {
        stopped = true
        suspended = false
        ircLoop?.cancel()
        ircKeepaliveTask?.cancel()
        reconnectTask?.cancel()
        historyRetryTask?.cancel()
        eventsLoop?.cancel()
        cosmeticTask?.cancel()
        publishTask?.cancel()
        irc?.cancel(with: .goingAway, reason: nil)
        events?.cancel(with: .goingAway, reason: nil)
        irc = nil
        ircLoop = nil
        ircKeepaliveTask = nil
        reconnectTask = nil
        historyRetryTask = nil
        events = nil
        eventsLoop = nil
        eventsReady = false
        subscribedSetID = nil
        cosmeticTask = nil
        publishTask = nil
        publishing = false
        continuation.finish()
    }

    /// Suspends or resumes all network sockets and cosmetic tasks (used when backgrounded, hidden in `.bar`, or
    /// when the user pauses chat). When suspended, zero sockets or timers stay alive.
    public func setSuspended(_ suspended: Bool) {
        guard !stopped, self.suspended != suspended else { return }
        self.suspended = suspended
        if suspended {
            lastPreSuspendTimestamp = snapshot.lines.last?.timestamp
            ircLoop?.cancel()
            ircLoop = nil
            ircKeepaliveTask?.cancel()
            ircKeepaliveTask = nil
            reconnectTask?.cancel()
            reconnectTask = nil
            historyRetryTask?.cancel()
            historyRetryTask = nil
            irc?.cancel(with: .goingAway, reason: nil)
            irc = nil
            disconnectEvents()
            cosmeticTask?.cancel()
            cosmeticTask = nil
            if !pendingCosmeticLookups.isEmpty {
                for item in pendingCosmeticLookups {
                    seenCosmeticUsers.remove(item.userID)
                }
                pendingCosmeticLookups.removeAll()
            }
            publishTask?.cancel()
            publishTask = nil
            publishing = false
            return
        }

        // Resuming
        guard started else { return }
        attempts = 0
        historyRetryCount = 0
        set(status: .connecting)
        connectIRC()
        if roomID != nil, powerPolicy.allowSevenTvEventSocket {
            connectEvents()
        }
        if !hasLoadedHistoryOnce || globalEmotes.isEmpty || channelEmotes.isEmpty {
            Task { await self.loadCachedOfflineEmotes() }
        }
        if !hasLoadedHistoryOnce || globalEmotes.isEmpty {
            Task { await self.loadGlobals() }
        }
        let backfill = hasLoadedHistoryOnce || !snapshot.lines.isEmpty
        Task { await self.loadHistory(isResumeBackfill: backfill) }
        if let credentials {
            queueCosmeticLookup(userID: credentials.userID, login: credentials.login.lowercased())
        }
    }

    /// The emotes the composer completes, best first.
    public func emotes() -> TwitchEmoteList { emoteList }

    // MARK: - sending

    /// Sends `text` (a reply when `replyTo` is a non-synthetic message id). False when chat is read-only or not joined.
    @discardableResult
    public func send(_ text: String, replyTo: String? = nil) async -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, snapshot.canSend, let credentials else { return false }
        guard testSendOverride != nil || irc != nil else { return false }

        let accountKey = credentials.userID.isEmpty ? credentials.login : credentials.userID
        let elevated = myBadges.contains { $0.set == "broadcaster" || $0.set == "moderator" || $0.set == "vip" }
        await sendLimiter.acquire(accountKey: accountKey, elevated: elevated)
        guard !stopped, snapshot.canSend else { return false }

        let wireReplyTo = replyTo.flatMap { TwitchChatLine.isSyntheticID($0) ? nil : $0 }
        let frame = TwitchIRC.privmsg(channel: channel, text: trimmed, replyTo: wireReplyTo)
        if let override = testSendOverride {
            guard await override(frame) else { return false }
        } else if let irc {
            do {
                try await irc.send(.string(frame))
            } catch {
                return false
            }
        } else {
            return false
        }

        // Twitch never echoes our own message back over IRC: it is drawn here with what USERSTATE said about us
        localCounter += 1
        let id = "\(channel):local-\(localCounter)"
        var reply: TwitchChatLine.Reply?
        if let replyTo, let parent = snapshot.lines.last(where: { $0.id == replyTo }) {
            reply = .init(login: parent.login, displayName: parent.displayName, text: parent.plainText)
        }
        let myLogin = credentials.login.lowercased()
        var line = TwitchChatLine(
            id: id, channel: channel, kind: .message, login: myLogin, displayName: myDisplayName ?? credentials.login,
            color: myColor, badges: resolve(myBadges), fragments: [], timestamp: Date(), mentionsMe: false, mine: true,
            replyTo: reply)
        if trimmed.hasPrefix("/me ") {
            line.kind = .action
            line.fragments = ChatFragmenter.fragments(text: String(trimmed.dropFirst(4)), ranges: [], named: named)
        } else {
            line.fragments = ChatFragmenter.fragments(text: trimmed, ranges: [], named: named)
        }
        raw[id] = (trimmed.hasPrefix("/me ") ? String(trimmed.dropFirst(4)) : trimmed, [])
        rawBadges[id] = myBadges
        append(line)
        return true
    }

    // MARK: - IRC

    private func connectIRC() {
        guard !stopped, !suspended else { return }
        let task = session.webSocketTask(with: Self.ircURL)
        irc = task
        task.resume()
        let login = authRefused ? nil : credentials
        ircLoop = Task { [weak self] in
            guard let self else { return }
            await self.ircSession(task, login: login)
        }
    }

    private func ircSession(_ task: URLSessionWebSocketTask, login: TwitchCredentials?) async {
        lastIRCActivityAt = .now
        ircKeepaliveTask?.cancel()
        ircKeepaliveTask = Task { [weak self] in
            await self?.runIRCKeepalive(for: task)
        }
        do {
            try await task.send(.string(TwitchIRC.capabilities()))
            if let login {
                try await task.send(.string(TwitchIRC.pass(login.token)))
                try await task.send(.string(TwitchIRC.nick(login.login)))
            } else {
                try await task.send(.string(TwitchIRC.nick(TwitchIRC.anonymousNick())))
            }
            try await task.send(.string(TwitchIRC.join(channel)))
            while !Task.isCancelled {
                let message = try await task.receive()
                lastIRCActivityAt = .now
                let text: String
                switch message {
                case .string(let s): text = s
                case .data(let d): text = String(decoding: d, as: UTF8.self)
                @unknown default: continue
                }
                for line in text.split(whereSeparator: { $0 == "\r\n" || $0 == "\n" }) {
                    guard let parsed = TwitchIRC.parse(String(line)) else { continue }
                    await handle(parsed, on: task, login: login)
                }
            }
        } catch {
            // closed, or the network went away
        }
        if irc === task {
            ircKeepaliveTask?.cancel()
            ircKeepaliveTask = nil
        }
        guard !stopped, !suspended, irc === task else { return }
        irc = nil
        scheduleReconnect()
    }

    /// Detects silently half-open IRC WebSockets (e.g. Wi-Fi/NAT drop with no TCP FIN) by sending an IRC PING
    /// after `ircKeepaliveInterval` of silence and forcing a reconnect if no reply arrives within `ircPongTimeout`.
    private func runIRCKeepalive(for task: URLSessionWebSocketTask) async {
        while !Task.isCancelled, !stopped, !suspended, irc === task {
            try? await Task.sleep(for: ircKeepaliveInterval)
            guard !Task.isCancelled, !stopped, !suspended, irc === task else { return }
            let silence = lastIRCActivityAt.duration(to: .now)
            guard silence >= ircKeepaliveInterval else { continue }
            let pingSentAt = ContinuousClock.now
            do {
                try await task.send(.string("PING :tmi.twitch.tv"))
            } catch {
                if irc === task {
                    task.cancel(with: .goingAway, reason: nil)
                }
                return
            }
            try? await Task.sleep(for: ircPongTimeout)
            guard !Task.isCancelled, !stopped, !suspended, irc === task else { return }
            if lastIRCActivityAt < pingSentAt {
                task.cancel(with: .goingAway, reason: nil)
                return
            }
        }
    }

    private func scheduleReconnect() {
        guard !stopped, !suspended else { return }
        attempts += 1
        let wait = min(30, 1 << min(attempts - 1, 5))
        set(status: .reconnecting(retryIn: wait))
        reconnectTask?.cancel()
        reconnectTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(wait))
            await self?.reconnectNow()
        }
    }

    private func reconnectNow() {
        reconnectTask = nil
        guard !stopped, !suspended, irc == nil else { return }
        set(status: .connecting)
        connectIRC()
    }

    private func handle(_ m: IRCMessage, on task: URLSessionWebSocketTask, login: TwitchCredentials?) async {
        switch m.command {
        case "PING":
            try? await task.send(.string("PONG :\(m.trailing ?? "tmi.twitch.tv")"))
        case "PONG":
            break
        case "RECONNECT":
            task.cancel(with: .goingAway, reason: nil)
        case "ROOMSTATE":
            applyRoomState(m.tags)
            setRoomID(m.tags["room-id"])
        case "JOIN":
            // only our own JOIN arrives (no membership capability): we are in
            attempts = 0
            set(status: .joined(canSend: login?.canChat == true && !authRefused))
            if !hasLoadedHistoryOnce && !historyInFlight {
                Task { await self.loadHistory(isResumeBackfill: false) }
            }
        case "USERSTATE", "GLOBALUSERSTATE":
            if let c = TwitchIRC.color(m.tags["color"]) { myColor = c }
            if m.command == "USERSTATE" { myBadges = TwitchIRC.badges(m.tags["badges"]) }
            if let name = m.tags["display-name"], !name.isEmpty { myDisplayName = name }
        case "PRIVMSG":
            privmsg(m, login: login)
        case "USERNOTICE":
            usernotice(m, login: login)
        case "CLEARMSG":
            if let target = m.tags["target-msg-id"] { markDeleted { $0.id == target } }
        case "CLEARCHAT":
            if let who = m.trailing?.lowercased(), !who.isEmpty {
                markDeleted { $0.login == who }
            } else {
                system("chat was cleared by a moderator")
            }
        case "NOTICE":
            let text = m.trailing ?? ""
            if text.lowercased().contains("login authentication failed") || text.lowercased().contains("improperly formatted auth") {
                // the token is no good for chat: carry on read-only
                authRefused = true
                task.cancel(with: .goingAway, reason: nil)
                system("can't sign in to twitch chat, reading only")
            } else if !text.isEmpty {
                system(text.lowercased())
            }
        default:
            break
        }
    }

    private func setRoomID(_ id: String?) {
        guard roomID == nil, let id, !id.isEmpty else { return }
        roomID = id
        Task { await self.loadChannel(id) }
    }

    private func applyRoomState(_ tags: [String: String]) {
        var room = snapshot.room
        if let v = tags["slow"], let n = Int(v) { room.slowSeconds = n }
        if let v = tags["emote-only"] { room.emoteOnly = v == "1" }
        if let v = tags["subs-only"] { room.subsOnly = v == "1" }
        if let v = tags["followers-only"], let n = Int(v) { room.followersOnlyMinutes = n }
        if room != snapshot.room {
            snapshot.room = room
            markDirty()
        }
    }

    private func privmsg(_ m: IRCMessage, login: TwitchCredentials?) {
        guard var text = m.trailing, let nick = m.nick?.lowercased() else { return }
        setRoomID(m.tags["room-id"])
        var kind = TwitchChatLine.Kind.message
        // `\u{1}ACTION …\u{1}` is /me
        if text.hasPrefix("\u{1}ACTION "), text.hasSuffix("\u{1}") {
            text = String(text.dropFirst(8).dropLast())
            kind = .action
        }
        let ranges = kind == .action ? [] : TwitchIRC.emoteRanges(m.tags["emotes"])
        let id = m.tags["id"] ?? "\(channel):\(UUID().uuidString)"
        var reply: TwitchChatLine.Reply?
        if let parent = m.tags["reply-parent-user-login"], !parent.isEmpty {
            reply = .init(
                login: parent, displayName: m.tags["reply-parent-display-name"] ?? parent,
                text: m.tags["reply-parent-msg-body"] ?? "")
            // Twitch puts "@parent " in front of a reply: the banner above says it already
            let lead = "@\(m.tags["reply-parent-display-name"] ?? parent) "
            if text.lowercased().hasPrefix(lead.lowercased()) {
                text = String(text.dropFirst(lead.count))
            }
        }
        let shifted = reply == nil ? ranges : shift(ranges, original: m.trailing ?? "", now: text)
        let badgeRefs = TwitchIRC.badges(m.tags["badges"])
        let line = TwitchChatLine(
            id: id, channel: channel, kind: kind, login: nick, displayName: m.tags["display-name"].flatMap { $0.isEmpty ? nil : $0 } ?? nick,
            color: TwitchIRC.color(m.tags["color"]), badges: resolve(badgeRefs),
            fragments: ChatFragmenter.fragments(text: text, ranges: shifted, named: named),
            timestamp: m.tags["tmi-sent-ts"].flatMap(Double.init).map { Date(timeIntervalSince1970: $0 / 1000) } ?? Date(),
            mentionsMe: login.map { ChatFragmenter.mentions(text, login: $0.login) } ?? false,
            mine: login.map { $0.login.lowercased() == nick } ?? false,
            replyTo: reply)
        raw[id] = (text, shifted)
        if !badgeRefs.isEmpty { rawBadges[id] = badgeRefs }
        if let userID = m.tags["user-id"] { queueCosmeticLookup(userID: userID, login: nick) }
        append(line)
    }

    /// Emote ranges count from the start of the original text; dropping the reply's "@name " moves them left.
    private func shift(_ ranges: [TwitchEmoteRange], original: String, now: String) -> [TwitchEmoteRange] {
        let cut = original.unicodeScalars.count - now.unicodeScalars.count
        guard cut > 0 else { return ranges }
        return ranges.compactMap { r in
            guard r.start >= cut else { return nil }
            return TwitchEmoteRange(id: r.id, start: r.start - cut, end: r.end - cut)
        }
    }

    private func usernotice(_ m: IRCMessage, login: TwitchCredentials?) {
        setRoomID(m.tags["room-id"])
        let said = m.tags["system-msg"] ?? ""
        let text = m.trailing ?? ""
        let nick = (m.tags["login"] ?? m.nick ?? "").lowercased()
        let id = m.tags["id"] ?? "\(channel):\(UUID().uuidString)"
        let ranges = TwitchIRC.emoteRanges(m.tags["emotes"])
        let badgeRefs = TwitchIRC.badges(m.tags["badges"])
        let line = TwitchChatLine(
            id: id, channel: channel, kind: .notice(said), login: nick, displayName: m.tags["display-name"] ?? nick,
            color: TwitchIRC.color(m.tags["color"]), badges: resolve(badgeRefs),
            fragments: text.isEmpty ? [] : ChatFragmenter.fragments(text: text, ranges: ranges, named: named),
            timestamp: m.tags["tmi-sent-ts"].flatMap(Double.init).map { Date(timeIntervalSince1970: $0 / 1000) } ?? Date(),
            mentionsMe: false, mine: false, replyTo: nil)
        if !text.isEmpty { raw[id] = (text, ranges) }
        if !badgeRefs.isEmpty { rawBadges[id] = badgeRefs }
        if let userID = m.tags["user-id"], !nick.isEmpty { queueCosmeticLookup(userID: userID, login: nick) }
        append(line)
    }

    private func system(_ text: String) {
        localCounter += 1
        append(TwitchChatLine(
            id: "\(channel):sys-\(localCounter)", channel: channel, kind: .system, login: "", displayName: "", color: nil, badges: [],
            fragments: [.text(text)], timestamp: Date(), mentionsMe: false, mine: false, replyTo: nil))
    }

    private func markDeleted(_ match: (TwitchChatLine) -> Bool) {
        var changed = false
        for i in snapshot.lines.indices where !snapshot.lines[i].deleted && match(snapshot.lines[i]) {
            snapshot.lines[i].deleted = true
            changed = true
        }
        if changed { markDirty(linesChanged: true) }
    }

    private func append(_ line: TwitchChatLine) {
        snapshot.lines.append(line)
        trimLinesToBudget()
        markDirty(linesChanged: true)
    }

    @discardableResult
    private func trimLinesToBudget() -> Bool {
        let limit = max(1, powerPolicy.chatLineLimit)
        guard snapshot.lines.count > limit else { return false }
        let drop = snapshot.lines.count - limit
        for gone in snapshot.lines.prefix(drop) {
            raw[gone.id] = nil
            rawBadges[gone.id] = nil
        }
        snapshot.lines.removeFirst(drop)
        return true
    }

    private func resolve(_ refs: [TwitchBadgeRef]) -> [ChatBadge] {
        refs.compactMap { channelBadges["\($0.set)/\($0.version)"] ?? twitchBadges["\($0.set)/\($0.version)"] }
    }

    /// Re-resolves Twitch badges for every line on screen (lines from history or early IRC that arrived before badge maps).
    private func reapplyBadges() {
        var changed = false
        for i in snapshot.lines.indices {
            let id = snapshot.lines[i].id
            guard let refs = rawBadges[id] else { continue }
            let next = resolve(refs)
            if next != snapshot.lines[i].badges {
                snapshot.lines[i].badges = next
                changed = true
            }
        }
        if changed { markDirty(linesChanged: true) }
    }

    // MARK: - publishing

    public func setPowerPolicy(_ policy: PowerPolicy) {
        guard powerPolicy != policy else { return }
        let previous = powerPolicy
        powerPolicy = policy
        lowPowerMode = policy.isConserving

        if trimLinesToBudget() {
            markDirty(linesChanged: true)
        }

        if !policy.allowSevenTvEventSocket {
            disconnectEvents()
        } else if !previous.allowSevenTvEventSocket, !stopped, !suspended, started, roomID != nil, events == nil {
            connectEvents()
        }

        if !policy.allowChatCosmeticGQL {
            cosmeticTask?.cancel()
            cosmeticTask = nil
            if !pendingCosmeticLookups.isEmpty {
                for item in pendingCosmeticLookups {
                    seenCosmeticUsers.remove(item.userID)
                }
                pendingCosmeticLookups.removeAll()
            }
        } else if !stopped, !suspended, cosmeticTask == nil, !pendingCosmeticLookups.isEmpty {
            cosmeticTask = Task { [weak self] in
                guard let self else { return }
                await self.drainCosmeticLookups()
            }
        }
    }

    public func setLowPowerMode(_ enabled: Bool) {
        setPowerPolicy(PowerPolicy.forTier(enabled ? .lowPower : .standard))
    }

    private func set(status: TwitchChatStatus) {
        guard snapshot.status != status else { return }
        snapshot.status = status
        markDirty()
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
            await self?.publish()
        }
    }

    private func publish() {
        publishTask = nil
        publishing = false
        guard dirty, !stopped, !suspended else { return }
        dirty = false
        continuation.yield(snapshot)
    }

    // MARK: - history

    private struct HistoryWire: Decodable {
        let messages: [String]
    }

    /// The channel's recent lines, put in front of whatever arrived live meanwhile, so the chat opens full.
    /// On resume from suspension, backfills only messages newer than pre-suspend lines without duplicating or reordering.
    private func loadHistory(isResumeBackfill: Bool = false) async {
        guard !historyInFlight, !stopped, !suspended else { return }
        if !isResumeBackfill && hasLoadedHistoryOnce { return }
        historyInFlight = true
        defer { historyInFlight = false }
        let limit = min(Self.historyLimit, max(20, powerPolicy.chatLineLimit))
        var comps = URLComponents(string: Self.historyBase + channel)
        comps?.queryItems = [
            URLQueryItem(name: "limit", value: String(limit)),
            URLQueryItem(name: "hide_moderation_messages", value: "true"),
        ]
        guard let url = comps?.url, let data = await get(url),
              let wire = try? plainDecoder.decode(HistoryWire.self, from: data), !stopped, !suspended
        else {
            if !isResumeBackfill && !hasLoadedHistoryOnce && !stopped && !suspended && historyRetryCount < 2 {
                historyRetryCount += 1
                let delay = historyRetryDelay
                historyRetryTask?.cancel()
                historyRetryTask = Task { [weak self] in
                    try? await Task.sleep(for: delay)
                    guard !Task.isCancelled else { return }
                    await self?.loadHistory(isResumeBackfill: false)
                }
            }
            return
        }
        hasLoadedHistoryOnce = true
        historyRetryTask?.cancel()
        historyRetryTask = nil
        let login = authRefused ? nil : credentials
        let live = snapshot.lines
        if isResumeBackfill, !live.isEmpty {
            let existingIDs = Set(live.map(\.id))
            let cutoff = lastPreSuspendTimestamp
            for rawLine in wire.messages {
                guard let m = TwitchIRC.parse(rawLine) else { continue }
                let msgID = m.tags["id"]
                if let msgID, existingIDs.contains(msgID) { continue }
                if let cutoff,
                   let tsMs = m.tags["tmi-sent-ts"].flatMap(Double.init),
                   Date(timeIntervalSince1970: tsMs / 1000) < cutoff {
                    continue
                }
                switch m.command {
                case "PRIVMSG": privmsg(m, login: login)
                case "USERNOTICE": usernotice(m, login: login)
                default: continue
                }
            }
            markDirty(linesChanged: true)
            return
        }

        snapshot.lines = []
        for rawLine in wire.messages {
            guard let m = TwitchIRC.parse(rawLine) else { continue }
            switch m.command {
            case "PRIVMSG": privmsg(m, login: login)
            case "USERNOTICE": usernotice(m, login: login)
            default: continue
            }
        }
        let old = Set(snapshot.lines.map(\.id))
        for line in live where !old.contains(line.id) { append(line) }
        markDirty(linesChanged: true)
    }

    // MARK: - emotes and badges

    private func loadGlobals() async {
        async let seven: Void = loadSevenTvGlobal()
        async let badges: Void = loadGlobalTwitchBadges()
        // If `roomID` is already known, `loadChannel(_:)` runs the broadcaster-scoped `userEmotes` pass
        // so skip the duplicate un-scoped pass.
        if roomID == nil {
            async let mine: Void = loadUserEmotes(broadcasterID: nil)
            if credentials == nil {
                async let channelGQL: Void = loadChannelBadgesGQL()
                _ = await (seven, badges, mine, channelGQL)
            } else {
                _ = await (seven, badges, mine)
            }
        } else if credentials == nil {
            async let channelGQL: Void = loadChannelBadgesGQL()
            _ = await (seven, badges, channelGQL)
        } else {
            _ = await (seven, badges)
        }
    }

    private func loadChannel(_ id: String) async {
        // start 7TV EventAPI immediately instead of waiting on Helix pagination
        connectEvents()
        queueCosmeticLookup(userID: id, login: channel)
        async let seven: Void = loadSevenTvChannel(id)
        async let badges: Void = loadChannelTwitchBadges(id)
        // again with the channel, so its follower emotes come too (Helix lists those only when asked for a broadcaster)
        async let mine: Void = loadUserEmotes(broadcasterID: id)
        async let theirs: Void = loadChannelTwitchEmotes(id)
        _ = await (seven, badges, mine, theirs)
    }

    /// Loads cached offline 7TV emotes (global + this channel) from disk before IRC finishes connecting, and warms
    /// animated emotes into `EmoteCache`'s synchronous RAM layer so they animate immediately.
    private func loadCachedOfflineEmotes() async {
        guard let offlineEmotes, !stopped else { return }
        async let cachedGlobal = offlineEmotes.cachedGlobalEmotes()
        async let cachedChannel = offlineEmotes.cachedChannelEmotes(for: channel)
        let (g, c) = await (cachedGlobal, cachedChannel)
        guard !stopped else { return }
        var changed = false
        if globalEmotes.isEmpty, let g, !g.isEmpty {
            globalEmotes = g
            changed = true
        }
        if channelEmotes.isEmpty, let c, !c.emotes.isEmpty {
            channelEmotes = c.emotes
            if sevenTvSetID == nil { sevenTvSetID = c.setID }
            changed = true
        }
        if changed {
            rebuildEmotes()
        }
        await offlineEmotes.warmChannelEmotesInMemory(for: channel)
    }

    private func loadSevenTvGlobal() async {
        let map = await assetCache.sevenTvGlobalEmotes { [weak self] in
            guard let self else { return [:] }
            return await self.fetchSevenTvGlobalEmotes()
        }
        guard !map.isEmpty, !stopped else { return }
        globalEmotes = map
        rebuildEmotes()
        let allowBackgroundSync = powerPolicy.allowBackgroundEmoteSync
        if let offlineEmotes {
            Task(priority: .utility) {
                await offlineEmotes.applyLiveGlobalEmotes(map)
                if allowBackgroundSync {
                    await offlineEmotes.warmGlobalEmotesInMemory()
                }
            }
        } else if allowBackgroundSync {
            let cache = emoteCache
            let animatedURLs = Array(map.values.filter(\.animated).map(\.url))
            if !animatedURLs.isEmpty {
                Task(priority: .utility) {
                    await cache.prefetch(animatedURLs)
                }
            }
        }
    }

    private func fetchSevenTvGlobalEmotes() async -> [String: ChatEmote] {
        guard let data = await get(SevenTvChatWire.globalURL),
              let set = try? sevenTvDecoder.decode(SevenTvChatWire.EmoteSet.self, from: data)
        else { return [:] }
        var map: [String: ChatEmote] = [:]
        for e in set.emotes ?? [] { if let emote = e.emote(global: true) { map[emote.name] = emote } }
        return map
    }

    private func loadSevenTvChannel(_ twitchID: String) async {
        guard let data = await get(SevenTvChatWire.userURL(twitchID: twitchID)),
              let user = try? sevenTvDecoder.decode(SevenTvChatWire.User.self, from: data)
        else { return }
        var map: [String: ChatEmote] = [:]
        for e in user.emoteSet?.emotes ?? [] { if let emote = e.emote(global: false) { map[emote.name] = emote } }
        channelEmotes = map
        sevenTvSetID = user.emoteSet?.id
        sevenTvSetName = user.emoteSet?.name
        rebuildEmotes()
        await subscribeEmoteSetIfReady()

        let ch = channel
        let setID = sevenTvSetID
        let setName = sevenTvSetName
        let offline = offlineEmotes
        let cache = emoteCache
        let allowBackgroundSync = powerPolicy.allowBackgroundEmoteSync
        Task(priority: .utility) {
            if let offline, await offline.isFavorite(ch) {
                await offline.applyLiveChannelEmotes(
                    channel: ch,
                    platformUserID: twitchID,
                    emoteSetID: setID,
                    emoteSetName: setName,
                    emotes: map
                )
                await offline.warmChannelEmotesInMemory(for: ch)
            } else if allowBackgroundSync {
                // Even for non-favourited streams, prefetch animated 7TV emotes into the LRU cache right away.
                let animatedURLs = Array(map.values.filter(\.animated).prefix(250).map(\.url))
                if !animatedURLs.isEmpty {
                    await cache.prefetch(animatedURLs)
                }
            }
        }
    }

    private func loadGlobalTwitchBadges() async {
        let map = await assetCache.globalTwitchBadges { [weak self] in
            guard let self else { return [:] }
            var loaded = await self.loadHelixBadges(path: "chat/badges/global")
            if loaded.isEmpty {
                loaded = await self.loadGlobalBadgesGQL()
            }
            return loaded
        }
        guard !map.isEmpty, !stopped else { return }
        twitchBadges = map
        reapplyBadges()
    }

    private func loadChannelTwitchBadges(_ id: String) async {
        var map = await loadHelixBadges(path: "chat/badges", query: [("broadcaster_id", id)])
        if map.isEmpty, channelBadges.isEmpty {
            map = await fetchChannelBadgesGQL().badges
        }
        guard !map.isEmpty else { return }
        channelBadges = map
        reapplyBadges()
    }

    private func loadChannelBadgesGQL() async {
        let result = await fetchChannelBadgesGQL()
        if !result.badges.isEmpty {
            channelBadges = result.badges
            reapplyBadges()
        }
        if let id = result.roomID { setRoomID(id) }
    }

    private func loadHelixBadges(path: String, query: [(String, String)] = []) async -> [String: ChatBadge] {
        guard let page: HelixWire.Page<HelixWire.BadgeSet> = await helix(path, query: query) else { return [:] }
        var map: [String: ChatBadge] = [:]
        for set in page.data ?? [] {
            for v in set.versions {
                guard let url = v.bestURL else { continue }
                let key = "\(set.setId)/\(v.id)"
                map[key] = ChatBadge(id: key, title: v.title ?? set.setId, url: url)
            }
        }
        return map
    }

    private func loadGlobalBadgesGQL() async -> [String: ChatBadge] {
        guard let body = TwitchBadgeGQL.globalRequestBody(),
              let data = await post(TwitchBadgeGQL.url, body: body, headers: ["Client-ID": TwitchStreamResolver.webClientID]),
              let response = try? plainDecoder.decode(TwitchBadgeGQL.GlobalResponse.self, from: data)
        else { return [:] }
        return TwitchBadgeGQL.map(response.data?.badges ?? [])
    }

    private func fetchChannelBadgesGQL() async -> (roomID: String?, badges: [String: ChatBadge]) {
        guard let body = TwitchBadgeGQL.channelRequestBody(login: channel),
              let data = await post(TwitchBadgeGQL.url, body: body, headers: ["Client-ID": TwitchStreamResolver.webClientID]),
              let response = try? plainDecoder.decode(TwitchBadgeGQL.ChannelResponse.self, from: data)
        else { return (nil, [:]) }
        return (response.data?.user?.id, TwitchBadgeGQL.map(response.data?.user?.broadcastBadges ?? []))
    }

    private func loadUserEmotes(broadcasterID: String?) async {
        guard let credentials else { return }
        let bundle = await assetCache.userEmotes(userID: credentials.userID, broadcasterID: broadcasterID) { [weak self] in
            guard let self else { return nil }
            return await self.fetchUserEmotes(userID: credentials.userID, broadcasterID: broadcasterID)
        }
        guard let bundle, !stopped else { return }
        // the first pass (no channel) may finish after the channel's: it never replaces that fuller list
        if broadcasterID == nil, userEmotesHaveChannel { return }
        if broadcasterID != nil { userEmotesHaveChannel = true }
        userEmotes = bundle.map
        userEmoteRows = bundle.rows
        rebuildEmotes()
    }

    private func fetchUserEmotes(userID: String, broadcasterID: String?) async -> TwitchUserEmoteBundle? {
        var map: [String: ChatEmote] = [:]
        var rows: [TwitchUserEmote] = []
        var cursor: String?
        var complete = false
        for _ in 0..<8 {
            var query = [("user_id", userID)]
            if let broadcasterID { query.append(("broadcaster_id", broadcasterID)) }
            if let cursor { query.append(("after", cursor)) }
            guard let page: HelixWire.CursorPage<HelixWire.UserEmote> = await helix("chat/emotes/user", query: query) else { break }
            for e in page.data ?? [] {
                let emote = ChatEmote.twitch(id: e.id, name: e.name, animated: e.format.map { $0.contains("animated") })
                map[e.name] = emote
                rows.append(TwitchUserEmote(emote: emote, type: e.emoteType, ownerID: e.ownerId))
            }
            cursor = page.pagination?.cursor
            if cursor == nil || cursor == "" { complete = true; break }
        }
        // a failed channel pass never wipes what the first pass found
        guard !map.isEmpty || complete else { return nil }
        return TwitchUserEmoteBundle(map: map, rows: rows)
    }

    private func loadChannelTwitchEmotes(_ id: String) async {
        guard let page: HelixWire.Page<HelixWire.ChannelEmote> = await helix("chat/emotes", query: [("broadcaster_id", id)])
        else { return }
        channelTwitchEmotes = (page.data ?? []).map {
            ChatEmote.twitch(id: $0.id, name: $0.name, animated: $0.format.map { $0.contains("animated") })
        }
        rebuildEmotes()
    }

    private func rebuildEmotes() {
        // the channel's 7TV names win over the user's Twitch emotes, which win over 7TV global
        var all = globalEmotes
        for (k, v) in userEmotes { all[k] = v }
        for (k, v) in channelEmotes { all[k] = v }
        named = all
        let sorted: ([ChatEmote]) -> [ChatEmote] = { $0.sorted { $0.name.lowercased() < $1.name.lowercased() } }
        emoteList = TwitchEmoteList(
            emotes: sorted(Array(channelEmotes.values)) + sorted(Array(userEmotes.values)) + sorted(Array(globalEmotes.values)),
            sections: TwitchEmoteList.pickerSections(
                sevenTvChannel: Array(channelEmotes.values), channelTwitch: channelTwitchEmotes, user: userEmoteRows,
                roomID: roomID, sevenTvGlobal: Array(globalEmotes.values)))
        snapshot.emotesVersion += 1
        // split the lines on screen again, so 7TV words become emotes
        var linesChanged = false
        for i in snapshot.lines.indices {
            let id = snapshot.lines[i].id
            guard let (text, ranges) = raw[id] else { continue }
            let next = ChatFragmenter.fragments(text: text, ranges: ranges, named: named)
            if next != snapshot.lines[i].fragments {
                snapshot.lines[i].fragments = next
                linesChanged = true
            }
        }
        markDirty(linesChanged: linesChanged)
    }

    // MARK: - 7TV GraphQL batch cosmetic lookups (history + chatters without active presence)

    private func queueCosmeticLookup(userID: String, login: String) {
        // Early-return immediately when cosmetic GQL is disallowed by PowerPolicy (fixes LPM spin-loop).
        guard !stopped, !suspended, powerPolicy.allowChatCosmeticGQL else { return }
        let lower = login.lowercased()
        guard !userID.isEmpty, !lower.isEmpty,
              userID.allSatisfy({ $0.isASCII && $0.isNumber }),
              seenCosmeticUsers.insert(userID).inserted
        else { return }
        seenCosmeticOrder.append(userID)
        if seenCosmeticOrder.count > Self.cosmeticCacheLimit {
            let drop = seenCosmeticOrder.count - Self.cosmeticCacheLimit
            for oldID in seenCosmeticOrder.prefix(drop) {
                seenCosmeticUsers.remove(oldID)
            }
            seenCosmeticOrder.removeFirst(drop)
        }
        pendingCosmeticLookups.append((userID: userID, login: lower))
        if pendingCosmeticLookups.count > Self.cosmeticQueueMax {
            let drop = pendingCosmeticLookups.count - Self.cosmeticQueueMax
            for old in pendingCosmeticLookups.prefix(drop) {
                seenCosmeticUsers.remove(old.userID)
            }
            pendingCosmeticLookups.removeFirst(drop)
        }
        guard cosmeticTask == nil else { return }
        cosmeticTask = Task { [weak self] in
            guard let self else { return }
            await self.drainCosmeticLookups()
        }
    }

    private func drainCosmeticLookups() async {
        // brief coalesce so history lines or a burst of messages share one batch request
        let coalesce: Duration = .milliseconds(max(40, powerPolicy.cosmeticCoalesceMs))
        try? await Task.sleep(for: coalesce)
        while !stopped, !suspended, powerPolicy.allowChatCosmeticGQL, !pendingCosmeticLookups.isEmpty, !Task.isCancelled {
            let count = min(Self.cosmeticBatchSize, pendingCosmeticLookups.count)
            // pop from the tail so the newest (visible) chatters resolve first
            let batch = Array(pendingCosmeticLookups.suffix(count).reversed())
            pendingCosmeticLookups.removeLast(count)
            await fetchCosmeticBatch(batch)
        }
        cosmeticTask = nil
        if !stopped, !suspended, powerPolicy.allowChatCosmeticGQL, !pendingCosmeticLookups.isEmpty {
            cosmeticTask = Task { [weak self] in
                guard let self else { return }
                await self.drainCosmeticLookups()
            }
        }
    }

    private func fetchCosmeticBatch(_ batch: [(userID: String, login: String)]) async {
        guard !stopped, !suspended, powerPolicy.allowChatCosmeticGQL else { return }
        let (cachedHits, missingIDs) = await assetCache.cachedCosmetics(for: batch.map(\.userID))
        guard !stopped, !suspended else { return }

        var changed = false
        for item in batch {
            guard let hit = cachedHits[item.userID] else { continue }
            if applyCachedCosmetics(hit, login: item.login) { changed = true }
        }

        let missingSet = Set(missingIDs)
        let uncached = batch.filter { missingSet.contains($0.userID) }
        if !uncached.isEmpty, powerPolicy.allowChatCosmeticGQL {
            if let body = SevenTvChatWire.cosmeticsQueryBody(userIDs: uncached.map(\.userID)),
               let data = await post(SevenTvChatWire.gqlURL, body: body),
               let response = try? sevenTvDecoder.decode(SevenTvChatWire.GQLCosmeticsResponse.self, from: data),
               let users = response.data, !stopped, !suspended {
                var toCache: [String: TwitchCachedCosmetics] = [:]
                for (idx, item) in uncached.enumerated() {
                    let style = users["u\(idx)"]??.style
                    let paint: SevenTvPaint? = style?.paint.flatMap { pData in
                        guard let pid = pData.id, !pid.isEmpty else { return nil }
                        return SevenTvChatWire.paint(pData, id: pid)
                    }
                    let badge: ChatBadge? = style?.badge.flatMap { bData in
                        guard let bid = bData.id, !bid.isEmpty else { return nil }
                        return SevenTvChatWire.badge(bData, id: bid)
                    }
                    let resolved = TwitchCachedCosmetics(paint: paint, badge: badge)
                    toCache[item.userID] = resolved
                    if applyCachedCosmetics(resolved, login: item.login) { changed = true }
                }
                if !toCache.isEmpty {
                    await assetCache.storeCosmetics(toCache)
                }
            }
        }
        if changed { applyCosmetics() }
    }

    private func applyCachedCosmetics(_ cosmetics: TwitchCachedCosmetics, login: String) -> Bool {
        var changed = false
        if !eventPaintLogins.contains(login), let paint = cosmetics.paint {
            paintsByID[paint.id] = paint
            wornPaint[login] = paint.id
            changed = true
        }
        if !eventBadgeLogins.contains(login), let badge = cosmetics.badge {
            let rawID = badge.id.hasPrefix("7tv:") ? String(badge.id.dropFirst(4)) : badge.id
            badgesByID[rawID] = badge
            wornBadge[login] = rawID
            changed = true
        }
        return changed
    }

    // MARK: - 7TV EventAPI (paints, badges, live set changes)

    private func connectEvents() {
        guard !stopped, !suspended, powerPolicy.allowSevenTvEventSocket, events == nil, roomID != nil else { return }
        eventsReady = false
        subscribedSetID = nil
        let task = session.webSocketTask(with: SevenTvChatWire.events)
        events = task
        task.resume()
        eventsLoop = Task { [weak self] in
            guard let self else { return }
            await self.eventsSession(task)
        }
    }

    private func disconnectEvents() {
        eventsLoop?.cancel()
        eventsLoop = nil
        events?.cancel(with: .goingAway, reason: nil)
        events = nil
        eventsReady = false
        subscribedSetID = nil
    }

    private func eventsSession(_ task: URLSessionWebSocketTask) async {
        do {
            while !Task.isCancelled {
                let message = try await task.receive()
                let data: Data
                switch message {
                case .string(let s): data = Data(s.utf8)
                case .data(let d): data = d
                @unknown default: continue
                }
                guard let env = try? sevenTvDecoder.decode(SevenTvChatWire.Envelope.self, from: data) else { continue }
                await handleEvent(env, on: task)
            }
        } catch {}
        guard !stopped, !suspended, powerPolicy.allowSevenTvEventSocket, events === task else { return }
        events = nil
        eventsReady = false
        subscribedSetID = nil
        eventsAttempts += 1
        let wait = min(60, 2 << min(eventsAttempts, 5))
        try? await Task.sleep(for: .seconds(wait))
        connectEvents()
    }

    private func handleEvent(_ env: SevenTvChatWire.Envelope, on task: URLSessionWebSocketTask) async {
        switch env.op {
        case 1:
            // hello: ask for this channel's cosmetics and its set's changes
            eventsAttempts = 0
            eventsReady = true
            guard let room = roomID else { return }
            let channelCondition = ["ctx": "channel", "platform": "TWITCH", "id": room]
            var subs = [
                SevenTvChatWire.subscribe(type: "cosmetic.*", condition: channelCondition),
                SevenTvChatWire.subscribe(type: "entitlement.*", condition: channelCondition),
            ]
            if let set = sevenTvSetID {
                subscribedSetID = set
                subs.append(SevenTvChatWire.subscribe(type: "emote_set.update", condition: ["object_id": set]))
            }
            for s in subs { try? await task.send(.string(s)) }
        case 0:
            guard let type = env.d?.type, let body = env.d?.body else { return }
            dispatch(type: type, body: body)
        case 4, 7:
            // reconnect / end of stream: start over
            task.cancel(with: .goingAway, reason: nil)
        default:
            break
        }
    }

    private func subscribeEmoteSetIfReady() async {
        guard eventsReady, let task = events, let set = sevenTvSetID, subscribedSetID != set else { return }
        subscribedSetID = set
        try? await task.send(.string(SevenTvChatWire.subscribe(type: "emote_set.update", condition: ["object_id": set])))
    }

    private func dispatch(type: String, body: SevenTvChatWire.Body) {
        switch type {
        case "cosmetic.create", "cosmetic.update":
            guard let obj = body.object, let id = obj.id ?? obj.data?.id, let data = obj.data else { return }
            switch (obj.kind ?? "").uppercased() {
            case "PAINT": if let p = SevenTvChatWire.paint(data, id: id) { paintsByID[id] = p }
            case "BADGE": if let b = SevenTvChatWire.badge(data, id: id) { badgesByID[id] = b }
            default: return
            }
            applyCosmetics()
        case "entitlement.create", "entitlement.delete":
            guard let obj = body.object, let ref = obj.refId, let login = obj.user?.twitchLogin else { return }
            let removing = type == "entitlement.delete"
            switch (obj.kind ?? "").uppercased() {
            case "PAINT":
                eventPaintLogins.insert(login)
                if removing { if wornPaint[login] == ref { wornPaint[login] = nil } } else { wornPaint[login] = ref }
            case "BADGE":
                eventBadgeLogins.insert(login)
                if removing { if wornBadge[login] == ref { wornBadge[login] = nil } } else { wornBadge[login] = ref }
            default: return
            }
            applyCosmetics()
        case "entitlement.reset":
            guard let login = body.object?.user?.twitchLogin else { return }
            eventPaintLogins.insert(login)
            eventBadgeLogins.insert(login)
            wornPaint[login] = nil
            wornBadge[login] = nil
            applyCosmetics()
        case "emote_set.update":
            var changed = false
            var addedURLs: [URL] = []
            for c in body.pushed ?? [] where c.key == "emotes" {
                if let e = c.value?.emote(global: false) {
                    channelEmotes[e.name] = e
                    addedURLs.append(e.url)
                    changed = true
                }
            }
            for c in body.pulled ?? [] where c.key == "emotes" {
                if let name = c.oldValue?.name { channelEmotes[name] = nil; changed = true }
            }
            for c in body.updated ?? [] where c.key == "emotes" {
                if let old = c.oldValue?.name { channelEmotes[old] = nil }
                if let e = c.value?.emote(global: false) {
                    channelEmotes[e.name] = e
                    addedURLs.append(e.url)
                }
                changed = true
            }
            if changed {
                rebuildEmotes()
                let currentMap = channelEmotes
                let ch = channel
                let uid = roomID
                let setID = sevenTvSetID
                let setName = sevenTvSetName
                let offline = offlineEmotes
                let cache = emoteCache
                let prefetchURLs = addedURLs
                let allowBackgroundSync = powerPolicy.allowBackgroundEmoteSync
                Task(priority: .utility) {
                    if allowBackgroundSync, !prefetchURLs.isEmpty {
                        await cache.prefetch(prefetchURLs)
                    }
                    if let offline {
                        await offline.applyLiveChannelEmotes(
                            channel: ch,
                            platformUserID: uid,
                            emoteSetID: setID,
                            emoteSetName: setName,
                            emotes: currentMap
                        )
                    }
                }
            }
        default:
            break
        }
    }

    private func pruneCosmeticsIfNeeded() {
        let cap = Self.cosmeticCacheLimit
        guard wornPaint.count > cap
            || wornBadge.count > cap
            || paintsByID.count > cap
            || badgesByID.count > cap
            || eventPaintLogins.count > cap
            || eventBadgeLogins.count > cap
        else { return }

        var activeLogins = Set(snapshot.lines.map(\.login))
        activeLogins.insert(channel)
        if let myLogin = credentials?.login.lowercased() {
            activeLogins.insert(myLogin)
        }

        if wornPaint.count > cap {
            wornPaint = wornPaint.filter { activeLogins.contains($0.key) }
        }
        if wornBadge.count > cap {
            wornBadge = wornBadge.filter { activeLogins.contains($0.key) }
        }
        if eventPaintLogins.count > cap {
            eventPaintLogins = eventPaintLogins.intersection(activeLogins)
        }
        if eventBadgeLogins.count > cap {
            eventBadgeLogins = eventBadgeLogins.intersection(activeLogins)
        }
        if paintsByID.count > cap {
            let referencedPaints = Set(wornPaint.values)
            paintsByID = paintsByID.filter { referencedPaints.contains($0.key) }
        }
        if badgesByID.count > cap {
            let referencedBadges = Set(wornBadge.values)
            badgesByID = badgesByID.filter { referencedBadges.contains($0.key) }
        }
    }

    private func applyCosmetics() {
        pruneCosmeticsIfNeeded()
        var paints: [String: SevenTvPaint] = [:]
        for (login, id) in wornPaint { if let p = paintsByID[id] { paints[login] = p } }
        var badges: [String: ChatBadge] = [:]
        for (login, id) in wornBadge { if let b = badgesByID[id] { badges[login] = b } }
        if paints != snapshot.paints { snapshot.paints = paints; markDirty() }
        if badges != snapshot.sevenTvBadges { snapshot.sevenTvBadges = badges; markDirty() }
    }

    // MARK: - HTTP

    private func get(_ url: URL, headers: [String: String] = [:]) async -> Data? {
        MainThreadGuard.assertOffMain()
        var req = URLRequest(url: url, timeoutInterval: 20)
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        guard let (data, response) = try? await session.data(for: req),
              let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode)
        else { return nil }
        return data
    }

    private func post(_ url: URL, body: Data, headers: [String: String] = [:]) async -> Data? {
        MainThreadGuard.assertOffMain()
        var req = URLRequest(url: url, timeoutInterval: 20)
        req.httpMethod = "POST"
        req.httpBody = body
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        guard let (data, response) = try? await session.data(for: req),
              let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode)
        else { return nil }
        return data
    }

    private func helix<T: Decodable>(_ path: String, query: [(String, String)] = []) async -> T? {
        guard let credentials else { return nil }
        guard var comps = URLComponents(url: HelixWire.base.appendingPathComponent(path), resolvingAgainstBaseURL: false) else { return nil }
        if !query.isEmpty { comps.queryItems = query.map { URLQueryItem(name: $0.0, value: $0.1) } }
        guard let url = comps.url,
              let data = await get(url, headers: ["Client-Id": credentials.clientID, "Authorization": "Bearer \(credentials.token)"])
        else { return nil }
        return try? helixDecoder.decode(T.self, from: data)
    }

    // MARK: - testing hooks

    func currentSnapshot() -> TwitchChatSnapshot { snapshot }

    func ingestIRCForTesting(_ rawLine: String) {
        guard let m = TwitchIRC.parse(rawLine) else { return }
        switch m.command {
        case "PRIVMSG": privmsg(m, login: credentials)
        case "USERNOTICE": usernotice(m, login: credentials)
        default: break
        }
    }

    func loadBadgesForTesting(roomID: String? = nil) async {
        await loadGlobalTwitchBadges()
        if let roomID {
            await loadChannelTwitchBadges(roomID)
        }
    }

    func flushCosmeticsForTesting() async {
        if let task = cosmeticTask { await task.value }
    }

    func dispatchEventForTesting(type: String, body: SevenTvChatWire.Body) {
        dispatch(type: type, body: body)
    }

    func setStatusForTesting(_ status: TwitchChatStatus) {
        set(status: status)
    }

    func setSendOverrideForTesting(_ hook: (@Sendable (String) async -> Bool)?) {
        testSendOverride = hook
    }

    func emitSystemForTesting(_ text: String) {
        system(text)
    }

    func loadGlobalsForTesting() async {
        await loadGlobals()
    }

    func loadHistoryForTesting(isResumeBackfill: Bool = false) async {
        await loadHistory(isResumeBackfill: isResumeBackfill)
    }

    func loadCachedOfflineEmotesForTesting() async {
        await loadCachedOfflineEmotes()
    }

    func publishNowForTesting() {
        dirty = false
        publishing = false
        guard !stopped else { return }
        continuation.yield(snapshot)
    }
}
