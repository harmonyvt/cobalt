import Foundation
import Observation

/// The twitch tab (APP-API-CONTRACT 70): who chat signs in as, the followed channels that are live, and the one channel
/// being watched, with its live chat. The engines (`TwitchChatEngine`, `TwitchDirectory`) do the network and JSON off
/// main; this model only assigns what changed (apple/ARCHITECTURE.md rules 1 and 2). Nothing of chat is kept: closing a
/// channel drops it. The last few channels opened are remembered by name only.
@MainActor @Observable
public final class TwitchStore {
    public enum ClipState: Equatable, Sendable {
        case idle
        case making
        /// The clip is saving to the library (its link went to the queue).
        case saved
        case failed
    }

    public private(set) var session: TwitchSession?
    /// `GET /stage/twitch/session` has answered (or failed) once.
    public private(set) var sessionLoaded = false
    public private(set) var following: [TwitchStreamInfo] = [] {
        didSet {
            followingByKey = Dictionary(
                following.map { (StreamAddress.canonicalKey(for: $0.login), $0) },
                uniquingKeysWith: { first, _ in first }
            )
        }
    }
    @ObservationIgnored private var followingByKey: [String: TwitchStreamInfo] = [:]
    public private(set) var followingLoaded = false
    /// Ordered open channel logins (1 in single mode, 2...4 in dual/multi mode).
    public private(set) var activeChannels: [String] = []
    /// Channel profile metadata keyed by lowercased login for all active streams.
    public private(set) var channelInfos: [String: TwitchChannelInfo] = [:]
    /// Live stream metadata keyed by lowercased login for all active streams.
    public private(set) var streamInfos: [String: TwitchStreamInfo] = [:]

    /// The primary channel open now (lowercased login), nil on the list.
    public var channel: String? { activeChannels.first }
    public var channelInfo: TwitchChannelInfo? { channel.flatMap { channelInfos[$0] } }
    /// Its stream while it is live.
    public var stream: TwitchStreamInfo? { channel.flatMap { streamInfos[$0] } }
    /// The secondary channel open in dual/multi-stream mode (lowercased login), nil in single-stream mode.
    public var secondaryChannel: String? { activeChannels.count >= 2 ? activeChannels[1] : nil }
    public var secondaryChannelInfo: TwitchChannelInfo? { secondaryChannel.flatMap { channelInfos[$0] } }
    /// The secondary stream while it is live.
    public var secondaryStream: TwitchStreamInfo? { secondaryChannel.flatMap { streamInfos[$0] } }
    /// True when 2 or more distinct streams are open together.
    public var isDualStream: Bool { activeChannels.count >= 2 }
    /// Alias for `isDualStream` when 2...4 simultaneous streams are open.
    public var isMultiStream: Bool { activeChannels.count >= 2 }
    /// Number of currently open streams (`0...4`).
    public var streamCount: Int { activeChannels.count }
    /// Multi-stream combined chat coordinator (manages up to 4 chat sockets, accents, filters, and foolproof composer locking).
    public let combinedChat: TwitchCombinedChatModel
    public private(set) var chat: TwitchChatSnapshot?
    /// Separated single-stream chat capabilities/status so readers of `store.canSend` or headers do NOT observe `store.chat`.
    public private(set) var chatCanSend: Bool = false
    public private(set) var chatStatus: TwitchChatStatus = .idle
    public private(set) var chatRoom: TwitchRoomState = TwitchRoomState()
    /// True when the user explicitly paused live chat (suspends active single/combined chat sockets).
    public private(set) var isChatPaused: Bool = false
    /// True when the active stream(s) are open in Chat Only mode (zero video player/decoders, live chat only).
    public private(set) var isChatOnly: Bool = false
    public private(set) var emotes = TwitchEmoteList()
    /// Favourited streams and their offline synced 7TV emote sets (durable local cache).
    public private(set) var offlineEmotes: OfflineEmoteSetsSnapshot = .empty
    /// Emotes picked in the emote picker (70.6), newest first. Memory only, like the rest of chat.
    public private(set) var recentEmotes: [ChatEmote] = []
    static let recentEmotesMax = 24
    /// The message the composer answers (a long press › reply).
    public var replyTo: TwitchChatLine?
    public private(set) var clipState: ClipState = .idle
    /// Channels opened before, newest first (names only).
    public private(set) var recents: [String] = []
    /// Favourited streams in user order.
    public var favorites: [FavoriteStream] { offlineEmotes.favorites }

    /// Chat can send: signed in with the chat scopes and joined on a platform that supports sending.
    /// Reads `chatCanSend` / `combinedChat.canSendAny` so callers do NOT observe `store.chat` line updates.
    public var canSend: Bool { isDualStream ? combinedChat.canSendAny : chatCanSend }
    /// Signed in, but the studio's connection predates the chat scopes: connect twitch again in studio.
    public var needsChatScopes: Bool { session?.connected == true && session?.reconnect != true && session?.canChat != true }
    public var needsReconnect: Bool { session?.reconnect == true }
    public var canClip: Bool {
        session?.canClip == true && activeChannels.contains(where: {
            StreamAddress.platform(for: $0).supportsServerClip && streamInfos[$0] != nil
        })
    }

    @ObservationIgnored private let ctx: PipelineContext
    @ObservationIgnored private let offlineEmotesEngine: OfflineEmoteSetEngine
    @ObservationIgnored private var offlineEmotesListen: Task<Void, Never>?
    @ObservationIgnored private var engine: (any LiveChatEngine)?
    @ObservationIgnored private var listen: Task<Void, Never>?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var emotesVersion = -1
    @ObservationIgnored private var chatVersion: UInt64 = 0
    @ObservationIgnored private var lowPowerMode = false
    @ObservationIgnored private var powerPolicy: PowerPolicy
    @ObservationIgnored private var chatVisible = true
    @ObservationIgnored private var isForeground = true
    @ObservationIgnored private var isClipRecordingChat = false
    @ObservationIgnored private var followingFetchedAt: Date?
    @ObservationIgnored private var followingTask: Task<Void, Never>?
    @ObservationIgnored private var lastFavoriteSyncAt: Date?
    @ObservationIgnored private var favoritesCloudSyncedAt: Date?
    @ObservationIgnored private var favoritesCloudTask: Task<Void, Never>?
    /// When `GET /stage/twitch/session` was last asked, so a session that cannot chat yet is asked again (after a
    /// reconnect in studio) without asking on every appearance.
    @ObservationIgnored var sessionFetchedAt: Date?  // internal: tests age it past `recheckAfter`
    /// The open channel's chat signed in with chat scopes (false: read-only or anonymous).
    @ObservationIgnored private var engineCanChat = false
    static let recheckAfter: TimeInterval = 15
    static let followingCooldown: TimeInterval = 20
    static let favoritesCloudCooldown: TimeInterval = 15

    static let recentsKey = "twitchRecentChannels"
    static let recentsMax = 8

    init(context: PipelineContext, offlineEmotesEngine: OfflineEmoteSetEngine? = nil) {
        self.ctx = context
        let emotesEngine = offlineEmotesEngine ?? ((context.isPreview || RunningTests.now) ? .ephemeral() : .shared)
        self.offlineEmotesEngine = emotesEngine
        self.combinedChat = TwitchCombinedChatModel(offlineEmotes: emotesEngine)
        self.recents = context.settings.defaults.stringArray(forKey: Self.recentsKey) ?? []
        let initialSnap = AppLifecycle.shared.snapshot
        let initialPolicy = initialSnap.power
        self.powerPolicy = initialPolicy
        self.lowPowerMode = initialPolicy.isConserving
        self.isForeground = initialSnap.phase != .background
        self.combinedChat.setPowerPolicy(initialPolicy)
        self.combinedChat.setForeground(self.isForeground)
        AppLifecycle.shared.register(self, order: .media)
        let isLiveEnv = !context.isPreview && !RunningTests.now
        self.offlineEmotesListen = Task { [weak self] in
            await emotesEngine.setPowerPolicy(initialPolicy)
            let initial = await emotesEngine.boot()
            if let self, initial != self.offlineEmotes {
                self.offlineEmotes = initial
            }
            if isLiveEnv, initial.globalSyncedAt == nil, initialPolicy.allowBackgroundEmoteSync {
                Task(priority: .utility) {
                    _ = await emotesEngine.syncGlobalEmotes(force: false)
                }
            }
            for await snap in emotesEngine.snapshots {
                guard let self else { return }
                if snap != self.offlineEmotes {
                    self.offlineEmotes = snap
                }
            }
        }
    }

    private var shouldSuspendChat: Bool {
        !isClipRecordingChat && (!isForeground || !chatVisible || isChatPaused)
    }

    /// Propagates the resolved `PowerPolicy` to single/combined chat engines and `OfflineEmoteSetEngine`.
    public func setPowerPolicy(_ policy: PowerPolicy) {
        guard powerPolicy != policy else { return }
        powerPolicy = policy
        lowPowerMode = policy.isConserving
        combinedChat.setPowerPolicy(policy)
        let emotesEngine = offlineEmotesEngine
        Task { await emotesEngine.setPowerPolicy(policy) }
        if let active = engine {
            Task { await active.setPowerPolicy(policy) }
        }
    }

    /// Propagates power-conservation / Low Power Mode to active single or combined chat engines.
    public func setLowPowerMode(_ enabled: Bool) {
        setPowerPolicy(PowerPolicy.forTier(enabled ? .lowPower : .standard))
    }

    /// Pauses or resumes live chat sockets at the user's request.
    public func setChatPaused(_ paused: Bool) {
        guard isChatPaused != paused else { return }
        isChatPaused = paused
        combinedChat.setChatPaused(paused)
        syncChatSuspension()
    }

    /// Updates whether the chat pane is visible on screen (hidden in `.bar` mode suspends sockets).
    public func setChatVisible(_ visible: Bool) {
        guard chatVisible != visible else { return }
        chatVisible = visible
        combinedChat.setChatVisible(visible)
        syncChatSuspension()
    }

    /// Toggles Chat Only mode (zero video decoders/playback; chat remains active and full-height).
    /// Entering Chat Only unpauses chat and ensures chat is visible so the user immediately sees live chat.
    public func setChatOnly(_ enabled: Bool) {
        guard isChatOnly != enabled else {
            if enabled {
                if isChatPaused { setChatPaused(false) }
                if !chatVisible { setChatVisible(true) }
            }
            syncChatOnlyLifecycle()
            return
        }
        isChatOnly = enabled
        if enabled {
            if isChatPaused { setChatPaused(false) }
            if !chatVisible { setChatVisible(true) }
        }
        syncChatOnlyLifecycle()
    }

    private func syncChatOnlyLifecycle() {
        let active = isChatOnly && !activeChannels.isEmpty
        if AppLifecycle.shared.snapshot.isChatOnly != active {
            AppLifecycle.shared.feed(.chatOnlyChanged(active))
        }
    }

    /// Opens `name` directly in Chat Only mode (zero video playback, live chat only).
    public func openChatOnly(_ name: String) {
        setChatOnly(true)
        open(name)
    }

    /// Opens 1...4 channels directly in Chat Only mode (zero video playback, merged live chat only).
    public func openMultiChatOnly(channels rawChannels: [String], focusedChannel rawFocused: String? = nil) {
        setChatOnly(true)
        openMulti(channels: rawChannels, focusedChannel: rawFocused)
    }

    /// Optional guard keeping chat unsuspended when a clip recording explicitly captures live chat.
    public func setClipRecordingChat(_ recording: Bool) {
        guard isClipRecordingChat != recording else { return }
        isClipRecordingChat = recording
        syncChatSuspension()
    }

    private func syncChatSuspension() {
        let suspended = shouldSuspendChat
        if let active = engine {
            Task { await active.setSuspended(suspended) }
        }
    }

    /// True when `channel` is favourited (its 7TV emote set is synced and cached offline on this device).
    public func isFavorite(_ channel: String) -> Bool {
        offlineEmotes.isFavorite(channel)
    }

    /// Favourites or unfavourites `channel`. Favouriting immediately caches and syncs its 7TV emote set locally
    /// and pushes the change to `/twitch/favorites` so iPhone, Mac, and Apple TV stay in sync.
    public func toggleFavorite(_ rawChannel: String, displayName: String? = nil, platformUserID: String? = nil) {
        let key = Self.login(from: rawChannel) ?? StreamAddress.canonicalKey(for: rawChannel)
        guard !key.isEmpty else { return }
        let emotesEngine = offlineEmotesEngine
        if offlineEmotes.isFavorite(key) {
            Task { [weak self] in
                _ = await emotesEngine.removeFavorite(key)
                await self?.syncFavoritesWithServer(push: true, force: true)
            }
        } else {
            let bestName = displayName ?? self.displayName(for: key)
            let bestID = platformUserID ?? streamInfo(for: key)?.userID ?? channelInfo(for: key)?.id
            let creds = session?.credentials
            Task { [weak self] in
                _ = await emotesEngine.addFavorite(
                    channel: key,
                    displayName: bestName,
                    platformUserID: bestID,
                    credentials: creds
                )
                await self?.syncFavoritesWithServer(push: true, force: true)
            }
        }
    }

    /// Synchronizes favourite channels across devices via `GET/PUT /twitch/favorites`.
    /// Uses read-only `GET` when `push == false` and only follows up with `PUT` if local state has newer edits or
    /// unpushed legacy favourites. Gracefully no-ops when signed out or talking to an older server (404).
    public func syncFavoritesWithServer(push: Bool = false, force: Bool = false) async {
        guard ctx.settings.hasAPIKey, let client = ctx.client as? any TwitchFavoritesClient else { return }
        if !push, !force, let at = favoritesCloudSyncedAt,
           ctx.clock.now().timeIntervalSince(at) < Self.favoritesCloudCooldown
        {
            return
        }
        if let existing = favoritesCloudTask {
            await existing.value
            if !push && !force { return }
        }
        let gen = generation
        let emotesEngine = offlineEmotesEngine
        let creds = session?.credentials
        let task = Task { [weak self] in
            let remote: [SyncedTwitchFavorite]?
            if push {
                let local = await emotesEngine.exportSyncRecords()
                remote = try? await client.syncTwitchFavorites(local)
            } else {
                remote = try? await client.fetchTwitchFavorites()
            }
            guard let remote else { return }
            let merge = await emotesEngine.mergeRemoteFavorites(remote, credentials: creds, syncNew: true)
            var finalSnapshot = merge.snapshot
            if !push, merge.localHadNewer {
                let updatedLocal = await emotesEngine.exportSyncRecords()
                if let pushed = try? await client.syncTwitchFavorites(updatedLocal) {
                    finalSnapshot = await emotesEngine.mergeRemoteFavorites(pushed, credentials: creds, syncNew: true).snapshot
                }
            }
            guard let self, gen == self.generation else { return }
            if finalSnapshot != self.offlineEmotes {
                self.offlineEmotes = finalSnapshot
            }
            self.favoritesCloudSyncedAt = self.ctx.clock.now()
        }
        favoritesCloudTask = task
        await task.value
        if favoritesCloudTask == task {
            favoritesCloudTask = nil
        }
    }

    /// Refreshes 7TV's global emote set and caches every global emote file offline (no favourite streams required).
    public func syncGlobalEmotes(force: Bool = true) {
        let emotesEngine = offlineEmotesEngine
        Task {
            _ = await emotesEngine.syncGlobalEmotes(force: force)
        }
    }

    /// Reads the cached offline 7TV global emote set (name, timestamp, ordered records) off the main thread.
    public func cachedGlobalEmoteSet() async -> OfflineEmoteSet? {
        await offlineEmotesEngine.cachedGlobalEmoteSet()
    }

    /// Refreshes one favourite stream's offline 7TV emote set (or every favourite + 7TV global when `channel` is `nil`).
    public func syncFavoriteEmotes(channel rawChannel: String? = nil, force: Bool = true) {
        let emotesEngine = offlineEmotesEngine
        let creds = session?.credentials
        if let rawChannel {
            let key = Self.login(from: rawChannel) ?? StreamAddress.canonicalKey(for: rawChannel)
            guard !key.isEmpty else { return }
            Task {
                _ = await emotesEngine.syncChannel(key, credentials: creds, force: force)
            }
        } else {
            Task {
                _ = await emotesEngine.syncAllFavorites(credentials: creds, force: force)
            }
        }
    }

    /// Cancels an active 7TV emote sync for `rawChannel`.
    public func cancelEmoteSync(channel rawChannel: String) {
        let key = Self.login(from: rawChannel) ?? StreamAddress.canonicalKey(for: rawChannel)
        guard !key.isEmpty else { return }
        let emotesEngine = offlineEmotesEngine
        Task {
            _ = await emotesEngine.cancelSync(key)
        }
    }

    /// Dismisses a finished or failed 7TV emote sync row from Activity and Queue.
    public func dismissEmoteSync(channel rawChannel: String) {
        let key = Self.login(from: rawChannel) ?? StreamAddress.canonicalKey(for: rawChannel)
        guard !key.isEmpty else { return }
        let emotesEngine = offlineEmotesEngine
        Task {
            _ = await emotesEngine.dismissSyncJob(key)
        }
    }

    /// Reads the session (when it is missing, near its end, or cannot chat yet) and the followed live channels. A
    /// session that gained chat (Twitch reconnected in studio) rejoins the open channel's chat signed in. `force`
    /// asks the server even when the last answer is recent (pull to refresh).
    public func load(force: Bool = false) async {
        await refreshSessionIfNeeded(force: force)
        await loadFollowing(force: force)
        await syncFavoritesWithServer(push: false, force: force)
        rejoinIfChatGained()
        let now = ctx.clock.now()
        let shouldSyncFavorites = force
            || lastFavoriteSyncAt == nil
            || now.timeIntervalSince(lastFavoriteSyncAt!) >= Self.followingCooldown
        guard shouldSyncFavorites else { return }
        lastFavoriteSyncAt = now
        let emotesEngine = offlineEmotesEngine
        let creds = session?.credentials
        let liveFavorites = following.filter { offlineEmotes.isFavorite($0.login) }
        Task(priority: .utility) {
            for live in liveFavorites {
                await emotesEngine.updateMetadata(
                    channel: live.login,
                    displayName: live.displayName,
                    platformUserID: live.userID
                )
            }
            _ = await emotesEngine.syncAllFavorites(credentials: creds, force: force)
        }
    }

    public func loadFollowing(force: Bool = false) async {
        guard let creds = session?.credentials else {
            followingLoaded = true
            return
        }
        if let existing = followingTask {
            await existing.value
            return
        }
        let now = ctx.clock.now()
        if !force, let at = followingFetchedAt, now.timeIntervalSince(at) < Self.followingCooldown {
            return
        }
        let gen = generation
        let task = Task { [weak self] in
            let live = await TwitchDirectory(credentials: creds).followedLive()
            guard let self, gen == self.generation else { return }
            if live != self.following { self.following = live }
            self.followingLoaded = true
            self.followingFetchedAt = self.ctx.clock.now()
        }
        followingTask = task
        await task.value
        if followingTask == task {
            followingTask = nil
        }
    }

    private func refreshSessionIfNeeded(force: Bool = false) async {
        if !force {
            // a session that can chat is kept until near its end; anything else (read-only, not connected, needs a
            // reconnect) is asked again once the last answer is a few seconds old, so a reconnect shows up
            if let s = session, s.connected, s.canChat == true, s.reconnect != true, let end = s.expiresAt,
               end.timeIntervalSinceNow > 10 * 60 { return }
            if let at = sessionFetchedAt, Date().timeIntervalSince(at) < Self.recheckAfter { return }
        }
        sessionFetchedAt = Date()
        let gen = generation
        let fresh: TwitchSession?
        if let client = ctx.client as? any TwitchSessionClient {
            fresh = try? await client.twitchSession()
        } else {
            fresh = nil
        }
        guard gen == generation else { return }
        if fresh != session { session = fresh }
        sessionLoaded = true
    }

    /// The open channel's chat was joined without chat scopes and the session has them now: join again, signed in.
    private func rejoinIfChatGained() {
        guard !engineCanChat, session?.credentials?.canChat == true else { return }
        guard activeChannels.contains(where: { StreamAddress.platform(for: $0) == .twitch }) else { return }
        if activeChannels.count >= 2 {
            let channelsToReopen = activeChannels
            let focused = combinedChat.focusedChannel
            combinedChat.stop()
            openMulti(channels: channelsToReopen, focusedChannel: focused)
            return
        }
        guard let login = channel, engine != nil else { return }
        close()
        open(login)
    }

    /// Opens `name` (a Twitch login/URL, Kick slug/URL, or YouTube Live URL/handle): its stream and live chat.
    public func open(_ name: String) {
        guard let login = Self.login(from: name) else { return }
        let platform = StreamAddress.platform(for: login)
        let needsSessionUpgrade = platform == .twitch && !engineCanChat && session?.credentials?.canChat == true
        if activeChannels == [login], engine != nil, !needsSessionUpgrade { return }
        // Preserve already-fetched metadata if demoting from dual/multi-stream to one of the active channels.
        let preservedInfo = channelInfos[login]
        let preservedStream = streamInfos[login]
        teardownActiveSession(resetChatOnly: false)
        activeChannels = [login]
        syncActiveStreamPresence()
        syncChatOnlyLifecycle()
        if let preservedInfo { channelInfos[login] = preservedInfo }
        if let preservedStream { streamInfos[login] = preservedStream }
        remember(login)
        let gen = generation
        Task { [weak self] in
            guard let self else { return }
            if platform == .twitch {
                await self.refreshSessionIfNeeded()
                guard gen == self.generation, self.activeChannels == [login] else { return }
            }
            let creds = platform == .twitch ? self.session?.credentials : nil
            let engine = LiveChatEngineFactory.make(
                channel: login,
                credentials: creds,
                offlineEmotes: self.offlineEmotesEngine)
            self.engine = engine
            self.engineCanChat = creds?.canChat == true
            self.chatVersion = 0
            self.listen = Task { [weak self] in
                for await snap in engine.snapshots {
                    guard let self, gen == self.generation else { return }
                    if snap.version != 0 {
                        if snap.version != self.chatVersion {
                            self.chatVersion = snap.version
                            self.chat = snap
                        }
                    } else if snap != self.chat {
                        self.chat = snap
                    }
                    if self.chatCanSend != snap.canSend { self.chatCanSend = snap.canSend }
                    if self.chatStatus != snap.status { self.chatStatus = snap.status }
                    if self.chatRoom != snap.room { self.chatRoom = snap.room }
                    if snap.emotesVersion != self.emotesVersion {
                        self.emotesVersion = snap.emotesVersion
                        let list = await engine.emotes()
                        if list != self.emotes { self.emotes = list }
                    }
                }
            }
            await engine.setPowerPolicy(self.powerPolicy)
            let initialSuspended = self.shouldSuspendChat
            if initialSuspended {
                await engine.setSuspended(true)
            }
            await engine.start()
            // Reconcile if chat visibility, pause, or foreground state changed while starting.
            if gen == self.generation, (self.engine as AnyObject?) === (engine as AnyObject) {
                let currentSuspended = self.shouldSuspendChat
                if currentSuspended != initialSuspended {
                    await engine.setSuspended(currentSuspended)
                }
            }
            if platform == .twitch {
                if let creds {
                    let dir = TwitchDirectory(credentials: creds)
                    async let info = dir.channel(login: login)
                    async let live = dir.stream(login: login)
                    let (i, l) = await (info, live)
                    guard gen == self.generation, self.activeChannels == [login] else { return }
                    if let i {
                        self.channelInfos[login] = i
                        if self.offlineEmotes.isFavorite(login) {
                            await self.offlineEmotesEngine.updateMetadata(channel: login, displayName: i.displayName, platformUserID: i.id)
                        }
                    } else {
                        self.channelInfos.removeValue(forKey: login)
                    }
                    if let l { self.streamInfos[login] = l } else { self.streamInfos.removeValue(forKey: login) }
                }
            } else {
                if let meta = await ExternalLiveDirectory.fetchMetadata(for: login) {
                    guard gen == self.generation, self.activeChannels == [login] else { return }
                    self.channelInfos[login] = meta.asChannelInfo
                    if self.offlineEmotes.isFavorite(login) {
                        await self.offlineEmotesEngine.updateMetadata(
                            channel: login,
                            displayName: meta.displayName,
                            platformUserID: meta.kickUserID.map(String.init)
                        )
                    }
                    if let live = meta.asStreamInfo {
                        self.streamInfos[login] = live
                    } else {
                        self.streamInfos.removeValue(forKey: login)
                    }
                }
            }
        }
    }

    /// Opens two simultaneous live streams (Twitch, Kick, or YouTube) and wires `combinedChat` for both channels.
    /// Keeps any already-fetched channel/stream metadata intact on 1 -> 2 promotion to avoid flicker.
    public func openDual(primary rawPrimary: String, secondary rawSecondary: String, focusedChannel rawFocused: String? = nil) {
        guard let primary = Self.login(from: rawPrimary), let secondary = Self.login(from: rawSecondary) else { return }
        openMulti(channels: [primary, secondary], focusedChannel: rawFocused)
    }

    /// Opens 1...4 simultaneous live streams (Twitch, Kick, or YouTube) and wires `combinedChat` for all active channels.
    /// Preserves already-fetched metadata and running chat sockets for channels that remain open across 1↔2↔3↔4 transitions.
    public func openMulti(channels rawChannels: [String], focusedChannel rawFocused: String? = nil) {
        var normalized: [String] = []
        for raw in rawChannels {
            guard let login = Self.login(from: raw), !normalized.contains(login) else { continue }
            normalized.append(login)
            if normalized.count == PaneItem.maxSimultaneousStreams { break }
        }
        guard !normalized.isEmpty else { return }
        if normalized.count == 1 {
            open(normalized[0])
            return
        }

        let hasTwitchChannel = normalized.contains { StreamAddress.platform(for: $0) == .twitch }
        let alreadyMatching = (activeChannels == normalized && combinedChat.channels == normalized)
        if alreadyMatching, (!hasTwitchChannel || engineCanChat || session?.credentials?.canChat != true) {
            if let rawFocused { combinedChat.setFocusedChannel(rawFocused) }
            return
        }

        // Preserve any known metadata and existing single-stream chat lines across 1 -> 2 -> 3 -> 4 transitions.
        let knownInfo = channelInfos
        let knownStream = streamInfos
        let previousSingleSnapshot = chat

        // Tear down standalone single-stream chat engine so we never run duplicate chat sockets.
        generation += 1
        listen?.cancel()
        listen = nil
        if let singleEngine = engine { Task { await singleEngine.stop() } }
        engine = nil
        chat = nil
        chatCanSend = false
        chatStatus = .idle
        chatRoom = TwitchRoomState()
        chatVersion = 0
        emotes = TwitchEmoteList()
        emotesVersion = -1
        replyTo = nil
        clipState = .idle

        activeChannels = normalized
        syncActiveStreamPresence()
        syncChatOnlyLifecycle()
        var nextChannelInfos: [String: TwitchChannelInfo] = [:]
        var nextStreamInfos: [String: TwitchStreamInfo] = [:]
        for login in normalized {
            if let info = knownInfo[login] { nextChannelInfos[login] = info }
            if let live = knownStream[login] ?? followingByKey[login] {
                nextStreamInfos[login] = live
            }
        }
        channelInfos = nextChannelInfos
        streamInfos = nextStreamInfos

        for login in normalized.reversed() {
            remember(login)
        }

        let gen = generation
        let focused = rawFocused.map(StreamAddress.canonicalKey(for:)) ?? normalized[0]
        let initialNames = displayNamesMap(for: normalized)
        combinedChat.setPowerPolicy(powerPolicy)
        combinedChat.setForeground(isForeground)
        combinedChat.setChatVisible(chatVisible)
        combinedChat.setChatPaused(isChatPaused)
        if session != nil || !hasTwitchChannel {
            let creds = session?.credentials
            engineCanChat = creds?.canChat == true
            combinedChat.configure(
                channels: normalized,
                displayNames: initialNames,
                credentials: creds,
                focusedChannel: focused)
        } else {
            combinedChat.configureChannelsWithoutEngines(
                normalized,
                displayNames: initialNames,
                focusedChannel: focused)
        }
        if let previousSingleSnapshot {
            combinedChat.seedInitialSnapshot(previousSingleSnapshot)
        }

        Task {
            if hasTwitchChannel {
                await refreshSessionIfNeeded()
                guard gen == generation, activeChannels == normalized else { return }
            }
            let creds = session?.credentials
            engineCanChat = creds?.canChat == true
            combinedChat.configure(
                channels: normalized,
                displayNames: self.displayNamesMap(for: normalized),
                credentials: creds,
                focusedChannel: self.combinedChat.focusedChannel ?? focused)

            let results = await withTaskGroup(
                of: (String, TwitchChannelInfo?, TwitchStreamInfo?).self,
                returning: [(String, TwitchChannelInfo?, TwitchStreamInfo?)].self
            ) { group in
                let dir = creds.map { TwitchDirectory(credentials: $0) }
                for login in normalized {
                    let platform = StreamAddress.platform(for: login)
                    group.addTask {
                        if platform == .twitch {
                            guard let dir else { return (login, nil, nil) }
                            async let info = dir.channel(login: login)
                            async let live = dir.stream(login: login)
                            return (login, await info, await live)
                        } else {
                            let meta = await ExternalLiveDirectory.fetchMetadata(for: login)
                            return (login, meta?.asChannelInfo, meta?.asStreamInfo)
                        }
                    }
                }
                var collected: [(String, TwitchChannelInfo?, TwitchStreamInfo?)] = []
                for await item in group {
                    collected.append(item)
                }
                return collected
            }
            guard gen == generation, activeChannels == normalized else { return }
            for (login, info, live) in results {
                if let info {
                    channelInfos[login] = info
                    if offlineEmotes.isFavorite(login) {
                        let uid = live?.userID ?? info.id
                        await offlineEmotesEngine.updateMetadata(channel: login, displayName: info.displayName, platformUserID: uid)
                    }
                }
                if let live { streamInfos[login] = live } else if StreamAddress.platform(for: login) == .twitch || info != nil {
                    streamInfos.removeValue(forKey: login)
                }
            }
            combinedChat.updateDisplayNames(self.displayNamesMap(for: normalized))
        }
    }

    /// Syncs visual/audio focus into `combinedChat` without disturbing any locked composer target.
    public func updateCombinedChatFocus(_ login: String?, followFilter: Bool = true) {
        guard isDualStream else { return }
        combinedChat.setFocusedChannel(login, followFilter: followFilter)
    }

    /// Live stream info for `login` (checks active streams and followed live directory in O(1)).
    public func streamInfo(for login: String) -> TwitchStreamInfo? {
        if let live = streamInfos[login] ?? followingByKey[login] { return live }
        let key = StreamAddress.canonicalKey(for: login)
        return streamInfos[key] ?? followingByKey[key]
    }

    /// Channel profile info for `login`.
    public func channelInfo(for login: String) -> TwitchChannelInfo? {
        channelInfos[login] ?? channelInfos[StreamAddress.canonicalKey(for: login)]
    }

    /// Best display name for `login` (falling back to the platform-free display label).
    public func displayName(for login: String) -> String {
        let key = StreamAddress.canonicalKey(for: login)
        if let name = streamInfo(for: key)?.displayName, !name.isEmpty { return name }
        if let name = channelInfo(for: key)?.displayName, !name.isEmpty { return name }
        if let name = offlineEmotes.favorite(for: key)?.displayName, !name.isEmpty { return name }
        return StreamAddress.displayLabel(for: key)
    }

    private func displayNamesMap(for logins: [String]) -> [String: String] {
        var map: [String: String] = [:]
        for login in logins {
            let key = StreamAddress.canonicalKey(for: login)
            map[key] = displayName(for: key)
        }
        return map
    }

    /// Back to the list: the chat connection closes and its lines are gone.
    public func close() {
        teardownActiveSession(resetChatOnly: true)
    }

    private func teardownActiveSession(resetChatOnly: Bool) {
        generation += 1
        listen?.cancel()
        listen = nil
        if let engine { Task { await engine.stop() } }
        engine = nil
        engineCanChat = false
        combinedChat.stop()
        activeChannels = []
        syncActiveStreamPresence()
        channelInfos = [:]
        streamInfos = [:]
        chat = nil
        chatCanSend = false
        chatStatus = .idle
        chatRoom = TwitchRoomState()
        chatVersion = 0
        emotes = TwitchEmoteList()
        emotesVersion = -1
        replyTo = nil
        clipState = .idle
        if resetChatOnly {
            isChatOnly = false
        }
        syncChatOnlyLifecycle()
    }

    /// The picker put `emote` in the composer: it moves to the front of `recentEmotes`.
    public func noteEmotePicked(_ emote: ChatEmote) {
        var list = recentEmotes.filter { $0.id != emote.id }
        list.insert(emote, at: 0)
        if list.count > Self.recentEmotesMax { list.removeLast(list.count - Self.recentEmotesMax) }
        recentEmotes = list
    }

    /// `recentEmotes` that this channel still offers and the user can send here.
    public var recentEmotesHere: [ChatEmote] {
        guard !recentEmotes.isEmpty else { return [] }
        var usable = Set<String>()
        for section in emotes.sections {
            for e in section.emotes where !section.locked.contains(e.id) { usable.insert(e.id) }
        }
        return recentEmotes.filter { usable.contains($0.id) }
    }

    /// Sends a message (answering `replyTo` when set). False when chat is read-only or the send failed.
    @discardableResult
    public func send(_ text: String) async -> Bool {
        guard let engine else { return false }
        let ok = await engine.send(text, replyTo: replyTo?.id.hasPrefix("local-") == true ? nil : replyTo?.id)
        if ok { replyTo = nil }
        return ok
    }

    /// Clips the last seconds of a live Twitch stream (or a specific channel in dual-stream mode) and hands the clip's link to `save`.
    public func clip(channel targetLogin: String? = nil, save: @MainActor (URL) -> Void) async {
        let login = targetLogin.map(StreamAddress.canonicalKey(for:)) ?? channel
        if let login, !StreamAddress.platform(for: login).supportsServerClip { return }
        let broadcasterID: String?
        if let login {
            broadcasterID = streamInfo(for: login)?.userID ?? channelInfo(for: login)?.id
        } else {
            broadcasterID = stream?.userID ?? channelInfo?.id
        }
        guard let creds = session?.credentials, let id = broadcasterID, clipState != .making else { return }
        clipState = .making
        let gen = generation
        let url = await TwitchDirectory(credentials: creds).makeClip(broadcasterID: id)
        guard gen == generation else { return }
        if let url {
            save(url)
            clipState = .saved
        } else {
            clipState = .failed
        }
    }

    public func acknowledgeClip() { clipState = .idle }

    func reset() {
        close()
        followingTask?.cancel()
        followingTask = nil
        followingFetchedAt = nil
        lastFavoriteSyncAt = nil
        favoritesCloudTask?.cancel()
        favoritesCloudTask = nil
        favoritesCloudSyncedAt = nil
        session = nil
        sessionLoaded = false
        following = []
        followingLoaded = false
    }

    private func syncActiveStreamPresence() {
        ActiveStreamPresence.update(
            channels: activeChannels,
            defaults: ctx.settings.defaults,
            now: ctx.clock.now())
    }

    private func remember(_ login: String) {
        var list = recents.filter { $0 != login }
        list.insert(login, at: 0)
        if list.count > Self.recentsMax { list.removeLast(list.count - Self.recentsMax) }
        recents = list
        ctx.settings.defaults.set(list, forKey: Self.recentsKey)
    }

    /// Parses a Twitch login/URL (`name`, `@name`, `twitch.tv/name`), Kick slug/URL (`kick:name`, `kick.com/name`),
    /// or YouTube Live URL/handle (`youtube.com/watch?v=...`, `youtube.com/@handle`, `youtu.be/...`, `yt:@handle`, `yt:<id>`)
    /// into its canonical key; returns `nil` if invalid.
    public nonisolated static func login(from input: String) -> String? {
        StreamAddress.parse(input)?.canonicalKey
    }
}

extension TwitchStore: LifecycleAware {
    public func lifecycle(_ event: LifecycleEvent, snapshot: LifecycleSnapshot) {
        switch event {
        case .didEnterBackground, .hidden:
            isForeground = false
            setPowerPolicy(snapshot.power)
            combinedChat.setForeground(false)
            syncChatSuspension()
        case .willEnterForeground, .unhidden:
            isForeground = true
            setPowerPolicy(snapshot.power)
            combinedChat.setForeground(true)
            syncChatSuspension()
            if !ctx.isPreview && !RunningTests.now && ctx.settings.hasAPIKey {
                Task { [weak self] in
                    await self?.syncFavoritesWithServer(push: false, force: false)
                }
            }
        case .becameActive:
            isForeground = true
            setPowerPolicy(snapshot.power)
            combinedChat.setForeground(true)
            syncChatSuspension()
            if !activeChannels.isEmpty {
                syncActiveStreamPresence()
            }
        case .memoryWarning, .memoryPressureCleared, .lowPowerModeChanged, .thermalChanged, .powerPreferenceChanged, .chatOnlyChanged:
            setPowerPolicy(snapshot.power)
        case .willTerminate:
            ActiveStreamPresence.clear(defaults: ctx.settings.defaults)
        case .willResignActive:
            break
        }
    }
}
