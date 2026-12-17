import CryptoKit
import Foundation

// Durable offline 7TV emote set cache & favourite streams engine (apple/ARCHITECTURE.md rules 1 & 2).
//
// Favouriting a stream saves its metadata and downloads its full 7TV emote set (animated emotes first) plus 7TV's
// global set into `AppGroup/EmoteSets` (durable storage excluded from iCloud backup, immune to `Caches/` eviction).
// When opening a stream, `TwitchChatEngine` / `KickChatEngine` load the saved set from disk immediately—before IRC
// connects—and warm animated emotes into `EmoteCache`'s synchronous memory layer so they animate at once.
// Live 7TV EventAPI `emote_set.update` events and periodic foreground sync keep every saved set up to date.

/// One favourited live stream whose 7TV emote set is synced and cached offline on this device.
public struct FavoriteStream: Codable, Sendable, Equatable, Identifiable {
    public var id: String { channel }
    /// Canonical stream key (`"caedrel"`, `"kick:xqc"`, `"yt:@handle"`).
    public var channel: String
    public var displayName: String
    public var platform: StreamPlatform
    /// Platform numeric user ID (Twitch broadcaster ID or Kick user ID), cached so 7TV sync works without re-querying.
    public var platformUserID: String?
    /// Active 7TV emote set ID at the last sync.
    public var emoteSetID: String?
    /// Active 7TV emote set name at the last sync.
    public var emoteSetName: String?
    public var addedAt: Date
    /// Last explicit favourite mutation timestamp (used for cross-device LWW sync).
    public var updatedAt: Date
    public var lastSyncedAt: Date?
    /// Total 7TV emotes in the saved channel set.
    public var emoteCount: Int
    /// How many emote image files from this set are currently pinned on disk.
    public var cachedEmoteCount: Int
    /// How many emotes in the saved channel set are animated.
    public var animatedEmoteCount: Int
    /// Bytes stored on disk for this channel's pinned emote files.
    public var diskBytes: Int64

    public init(
        channel: String,
        displayName: String,
        platform: StreamPlatform,
        platformUserID: String? = nil,
        emoteSetID: String? = nil,
        emoteSetName: String? = nil,
        addedAt: Date = Date(),
        updatedAt: Date? = nil,
        lastSyncedAt: Date? = nil,
        emoteCount: Int = 0,
        cachedEmoteCount: Int = 0,
        animatedEmoteCount: Int = 0,
        diskBytes: Int64 = 0
    ) {
        self.channel = channel
        self.displayName = displayName
        self.platform = platform
        self.platformUserID = platformUserID
        self.emoteSetID = emoteSetID
        self.emoteSetName = emoteSetName
        self.addedAt = addedAt
        self.updatedAt = updatedAt ?? addedAt
        self.lastSyncedAt = lastSyncedAt
        self.emoteCount = emoteCount
        self.cachedEmoteCount = cachedEmoteCount
        self.animatedEmoteCount = animatedEmoteCount
        self.diskBytes = diskBytes
    }

    private enum CodingKeys: String, CodingKey {
        case channel
        case displayName
        case platform
        case platformUserID
        case emoteSetID
        case emoteSetName
        case addedAt
        case updatedAt
        case lastSyncedAt
        case emoteCount
        case cachedEmoteCount
        case animatedEmoteCount
        case diskBytes
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        channel = try c.decode(String.self, forKey: .channel)
        displayName = try c.decode(String.self, forKey: .displayName)
        platform = try c.decode(StreamPlatform.self, forKey: .platform)
        platformUserID = try c.decodeIfPresent(String.self, forKey: .platformUserID)
        emoteSetID = try c.decodeIfPresent(String.self, forKey: .emoteSetID)
        emoteSetName = try c.decodeIfPresent(String.self, forKey: .emoteSetName)
        let added = try c.decode(Date.self, forKey: .addedAt)
        addedAt = added
        updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt) ?? added
        lastSyncedAt = try c.decodeIfPresent(Date.self, forKey: .lastSyncedAt)
        emoteCount = try c.decodeIfPresent(Int.self, forKey: .emoteCount) ?? 0
        cachedEmoteCount = try c.decodeIfPresent(Int.self, forKey: .cachedEmoteCount) ?? 0
        animatedEmoteCount = try c.decodeIfPresent(Int.self, forKey: .animatedEmoteCount) ?? 0
        diskBytes = try c.decodeIfPresent(Int64.self, forKey: .diskBytes) ?? 0
    }

    /// True when the channel supports 7TV emote sets.
    public var supportsSevenTv: Bool {
        platform == .twitch || platform == .kick
    }

    /// True when all known emotes in the channel's 7TV set are saved locally on disk.
    public var isFullyCached: Bool {
        lastSyncedAt != nil && (emoteCount == 0 || cachedEmoteCount >= emoteCount)
    }
}

/// Wire record for cross-device favourite stream sync (`GET/PUT /twitch/favorites`).
public struct SyncedTwitchFavorite: Codable, Sendable, Equatable {
    public var channel: String
    public var displayName: String
    public var platform: StreamPlatform
    public var platformUserID: String?
    public var addedAtMs: Int64
    public var updatedAtMs: Int64
    public var removed: Bool

    public init(
        channel: String,
        displayName: String,
        platform: StreamPlatform,
        platformUserID: String? = nil,
        addedAtMs: Int64,
        updatedAtMs: Int64,
        removed: Bool = false
    ) {
        self.channel = channel
        self.displayName = displayName
        self.platform = platform
        self.platformUserID = platformUserID
        self.addedAtMs = addedAtMs
        self.updatedAtMs = updatedAtMs
        self.removed = removed
    }
}

/// Outcome of merging server-synced favourite channels into local `OfflineEmoteSetEngine` state.
public struct FavoritesSyncMergeResult: Sendable, Equatable {
    public var snapshot: OfflineEmoteSetsSnapshot
    public var localHadNewer: Bool
    public var addedChannels: [String]
    public var removedChannels: [String]

    public init(
        snapshot: OfflineEmoteSetsSnapshot,
        localHadNewer: Bool,
        addedChannels: [String],
        removedChannels: [String]
    ) {
        self.snapshot = snapshot
        self.localHadNewer = localHadNewer
        self.addedChannels = addedChannels
        self.removedChannels = removedChannels
    }
}

/// Live progress while downloading missing emote files for one channel.
public struct EmoteSyncProgress: Sendable, Equatable {
    public var cached: Int
    public var total: Int

    public init(cached: Int, total: Int) {
        self.cached = cached
        self.total = total
    }
}

/// One 7TV emote set sync job surfaced in Activity and Queue while active, recently finished, or failed.
public struct EmoteSyncJob: Sendable, Equatable, Identifiable {
    public enum State: Sendable, Equatable {
        case syncing(cached: Int, total: Int)
        case done(emoteCount: Int, animatedCount: Int, finishedAt: Date)
        case failed(message: String, failedAt: Date)
    }

    public var id: String { channel }
    public var channel: String
    public var displayName: String
    public var state: State
    public var startedAt: Date
    public var updatedAt: Date

    public init(
        channel: String,
        displayName: String,
        state: State,
        startedAt: Date,
        updatedAt: Date
    ) {
        self.channel = channel
        self.displayName = displayName
        self.state = state
        self.startedAt = startedAt
        self.updatedAt = updatedAt
    }

    public var isActive: Bool {
        if case .syncing = state { return true }
        return false
    }

    public var fraction: Double? {
        switch state {
        case .syncing(let cached, let total) where total > 0:
            min(1, max(0, Double(cached) / Double(total)))
        case .done:
            1
        case .syncing, .failed:
            nil
        }
    }

    /// Latest timestamp for ordering and `UnifiedQueue.finishedLinger` expiry.
    public var lastMoment: Date {
        switch state {
        case .syncing: updatedAt
        case .done(_, _, let at): at
        case .failed(_, let at): at
        }
    }
}

/// Immutable, equality-gated snapshot of favourite streams and their offline 7TV emote cache state.
public struct OfflineEmoteSetsSnapshot: Sendable, Equatable {
    public var favorites: [FavoriteStream] {
        didSet {
            favoriteChannels = Set(favorites.map(\.channel))
            favoritesByChannel = Dictionary(favorites.map { ($0.channel, $0) }, uniquingKeysWith: { first, _ in first })
        }
    }
    /// Precomputed set of canonical favourited channel keys for O(1) view-body membership checks.
    public private(set) var favoriteChannels: Set<String>
    private var favoritesByChannel: [String: FavoriteStream]
    public var syncingChannels: Set<String>
    public var progressByChannel: [String: EmoteSyncProgress]
    public var syncJobs: [EmoteSyncJob]
    public var globalSetName: String?
    public var globalEmoteCount: Int
    public var globalCachedEmoteCount: Int
    public var globalAnimatedEmoteCount: Int
    public var globalDiskBytes: Int64
    public var globalSyncedAt: Date?
    public var isSyncingGlobal: Bool
    public var totalDiskBytes: Int64

    public static let empty = OfflineEmoteSetsSnapshot(
        favorites: [],
        syncingChannels: [],
        progressByChannel: [:],
        syncJobs: [],
        globalSetName: nil,
        globalEmoteCount: 0,
        globalCachedEmoteCount: 0,
        globalAnimatedEmoteCount: 0,
        globalDiskBytes: 0,
        globalSyncedAt: nil,
        isSyncingGlobal: false,
        totalDiskBytes: 0
    )

    public init(
        favorites: [FavoriteStream],
        syncingChannels: Set<String> = [],
        progressByChannel: [String: EmoteSyncProgress] = [:],
        syncJobs: [EmoteSyncJob] = [],
        globalSetName: String? = nil,
        globalEmoteCount: Int = 0,
        globalCachedEmoteCount: Int = 0,
        globalAnimatedEmoteCount: Int = 0,
        globalDiskBytes: Int64 = 0,
        globalSyncedAt: Date? = nil,
        isSyncingGlobal: Bool = false,
        totalDiskBytes: Int64 = 0
    ) {
        self.favorites = favorites
        self.favoriteChannels = Set(favorites.map(\.channel))
        self.favoritesByChannel = Dictionary(favorites.map { ($0.channel, $0) }, uniquingKeysWith: { first, _ in first })
        self.syncingChannels = syncingChannels
        self.progressByChannel = progressByChannel
        self.syncJobs = syncJobs
        self.globalSetName = globalSetName
        self.globalEmoteCount = globalEmoteCount
        self.globalCachedEmoteCount = globalCachedEmoteCount
        self.globalAnimatedEmoteCount = globalAnimatedEmoteCount
        self.globalDiskBytes = globalDiskBytes
        self.globalSyncedAt = globalSyncedAt
        self.isSyncingGlobal = isSyncingGlobal
        self.totalDiskBytes = totalDiskBytes
    }

    public func isFavorite(_ channel: String) -> Bool {
        if favoriteChannels.contains(channel) { return true }
        return favoriteChannels.contains(StreamAddress.canonicalKey(for: channel))
    }

    public func favorite(for channel: String) -> FavoriteStream? {
        if let direct = favoritesByChannel[channel] { return direct }
        return favoritesByChannel[StreamAddress.canonicalKey(for: channel)]
    }

    public func isSyncing(_ channel: String) -> Bool {
        if syncingChannels.contains(channel) { return true }
        return syncingChannels.contains(StreamAddress.canonicalKey(for: channel))
    }

    public func progress(for channel: String) -> EmoteSyncProgress? {
        if let direct = progressByChannel[channel] { return direct }
        return progressByChannel[StreamAddress.canonicalKey(for: channel)]
    }

    public var isAnySyncing: Bool { !syncingChannels.isEmpty || isSyncingGlobal }

    /// True when 7TV's global emote set has been synced and every known global emote file is pinned on disk.
    public var isGlobalFullyCached: Bool {
        globalSyncedAt != nil && (globalEmoteCount == 0 || globalCachedEmoteCount >= globalEmoteCount)
    }
}

/// Codable representation of `ChatEmote` stored inside `OfflineEmoteSet` JSON files.
public struct CachedEmoteRecord: Codable, Sendable, Equatable {
    public var id: String
    public var name: String
    public var url: URL
    public var animated: Bool
    public var zeroWidth: Bool
    public var aspect: Double
    public var source: String

    public init(from emote: ChatEmote) {
        self.id = emote.id
        self.name = emote.name
        self.url = emote.url
        self.animated = emote.animated
        self.zeroWidth = emote.zeroWidth
        self.aspect = emote.aspect
        self.source = emote.source.rawValue
    }

    public var chatEmote: ChatEmote {
        ChatEmote(
            id: id,
            name: name,
            url: url,
            animated: animated,
            zeroWidth: zeroWidth,
            aspect: aspect,
            source: ChatEmote.Source(rawValue: source) ?? .sevenTv
        )
    }
}

/// Persisted offline snapshot of one channel's (or global) 7TV emote set.
public struct OfflineEmoteSet: Codable, Sendable, Equatable {
    public var channel: String
    public var platformUserID: String?
    public var emoteSetID: String?
    public var emoteSetName: String?
    public var syncedAt: Date
    public var emotes: [CachedEmoteRecord]

    public init(
        channel: String,
        platformUserID: String? = nil,
        emoteSetID: String? = nil,
        emoteSetName: String? = nil,
        syncedAt: Date,
        emotes: [CachedEmoteRecord]
    ) {
        self.channel = channel
        self.platformUserID = platformUserID
        self.emoteSetID = emoteSetID
        self.emoteSetName = emoteSetName
        self.syncedAt = syncedAt
        self.emotes = emotes
    }

    public var emoteMap: [String: ChatEmote] {
        var out: [String: ChatEmote] = [:]
        out.reserveCapacity(emotes.count)
        for record in emotes {
            out[record.name] = record.chatEmote
        }
        return out
    }

    /// URLs ordered with animated emotes first so animations become ready before static tiles.
    public var prioritizedURLs: [URL] {
        var animated: [URL] = []
        var still: [URL] = []
        animated.reserveCapacity(emotes.count / 2)
        still.reserveCapacity(emotes.count / 2)
        for e in emotes {
            if e.animated {
                animated.append(e.url)
            } else {
                still.append(e.url)
            }
        }
        return animated + still
    }
}

/// Off-main actor managing favourite streams, durable offline 7TV emote set JSON snapshots, pinned `.webp` files in
/// `EmoteCache`, and background/live synchronization.
public actor OfflineEmoteSetEngine {
    public static let shared: OfflineEmoteSetEngine = OfflineEmoteSetEngine()

    /// Isolated temporary engine for SwiftUI previews and unit tests (never touches real user storage).
    public static func ephemeral() -> OfflineEmoteSetEngine {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("cobalt-emotesets-ephemeral-\(UUID().uuidString)", isDirectory: true)
        let cache = EmoteCache(
            directory: base.appendingPathComponent("cache", isDirectory: true),
            pinnedDirectory: base.appendingPathComponent("files", isDirectory: true)
        )
        return OfflineEmoteSetEngine(directory: base, emoteCache: cache)
    }

    /// Automatic background refresh interval for favourite streams and 7TV global emotes (6 hours).
    public static let defaultStaleInterval: TimeInterval = 6 * 3600
    /// Retention window for cross-device unfavourite tombstones (30 days, matching `/twitch/favorites`).
    public static let tombstoneTTL: TimeInterval = 30 * 24 * 3600

    private struct Manifest: Codable {
        var version: Int = 1
        var favorites: [FavoriteStream] = []
        var tombstones: [String: Date] = [:]
        var globalSetName: String? = nil
        var globalEmoteCount: Int = 0
        var globalCachedEmoteCount: Int = 0
        var globalAnimatedEmoteCount: Int = 0
        var globalDiskBytes: Int64 = 0
        var globalSyncedAt: Date? = nil

        init() {}

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 1
            favorites = try c.decodeIfPresent([FavoriteStream].self, forKey: .favorites) ?? []
            tombstones = try c.decodeIfPresent([String: Date].self, forKey: .tombstones) ?? [:]
            globalSetName = try c.decodeIfPresent(String.self, forKey: .globalSetName)
            globalEmoteCount = try c.decodeIfPresent(Int.self, forKey: .globalEmoteCount) ?? 0
            globalCachedEmoteCount = try c.decodeIfPresent(Int.self, forKey: .globalCachedEmoteCount) ?? 0
            globalAnimatedEmoteCount = try c.decodeIfPresent(Int.self, forKey: .globalAnimatedEmoteCount) ?? 0
            globalDiskBytes = try c.decodeIfPresent(Int64.self, forKey: .globalDiskBytes) ?? 0
            globalSyncedAt = try c.decodeIfPresent(Date.self, forKey: .globalSyncedAt)
        }
    }

    public nonisolated let snapshots: AsyncStream<OfflineEmoteSetsSnapshot>
    private let continuation: AsyncStream<OfflineEmoteSetsSnapshot>.Continuation

    private let directory: URL
    private let setsDirectory: URL
    private let manifestURL: URL
    private let emoteCache: EmoteCache
    private let session: URLSession
    private let now: @Sendable () -> Date

    private var loaded = false
    private var manifest = Manifest()
    private var cachedSets: [String: OfflineEmoteSet] = [:]
    private var globalSet: OfflineEmoteSet?
    private var syncingChannels: Set<String> = []
    private var isSyncingGlobal = false
    private var globalSyncTask: Task<Void, Never>?
    private var progressByChannel: [String: EmoteSyncProgress] = [:]
    private var syncJobsByChannel: [String: EmoteSyncJob] = [:]
    private var syncTasks: [String: Task<Void, Never>] = [:]
    private var syncGeneration: [String: Int] = [:]
    private var totalDiskBytes: Int64 = 0
    private var lowPowerMode = false
    private var powerPolicy: PowerPolicy

    public init(
        directory: URL? = nil,
        emoteCache: EmoteCache = .shared,
        session: URLSession = .shared,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        let root: URL
        if let directory {
            root = directory
        } else if RunningTests.now {
            root = FileManager.default.temporaryDirectory
                .appendingPathComponent("cobalt-emotesets-test-\(UUID().uuidString)", isDirectory: true)
        } else {
            root = AppGroup.directory("EmoteSets")
        }
        self.directory = root
        self.setsDirectory = root.appendingPathComponent("sets", isDirectory: true)
        self.manifestURL = root.appendingPathComponent("favorites.json")
        self.emoteCache = emoteCache
        self.session = session
        self.now = now
        let initialPolicy = RunningTests.now ? PowerPolicy.forTier(.standard) : AppLifecycle.currentPowerPolicy()
        self.powerPolicy = initialPolicy
        self.lowPowerMode = !initialPolicy.allowBackgroundEmoteSync
        (snapshots, continuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
    }

    // MARK: - lifecycle & snapshot

    @discardableResult
    public func boot() async -> OfflineEmoteSetsSnapshot {
        MainThreadGuard.assertOffMain()
        await ensureLoaded()
        let snap = makeSnapshot()
        continuation.yield(snap)
        return snap
    }

    public func currentSnapshot() async -> OfflineEmoteSetsSnapshot {
        MainThreadGuard.assertOffMain()
        await ensureLoaded()
        return makeSnapshot()
    }

    public func setPowerPolicy(_ policy: PowerPolicy) {
        powerPolicy = policy
        lowPowerMode = !policy.allowBackgroundEmoteSync
    }

    public func setLowPowerMode(_ enabled: Bool) {
        setPowerPolicy(PowerPolicy.forTier(enabled ? .lowPower : .standard))
    }

    public func isFavorite(_ channel: String) async -> Bool {
        MainThreadGuard.assertOffMain()
        await ensureLoaded()
        let key = StreamAddress.canonicalKey(for: channel)
        return manifest.favorites.contains { $0.channel == key }
    }

    // MARK: - favourites management

    /// Adds (or updates) a favourite stream and immediately kicks off offline 7TV emote set syncing.
    @discardableResult
    public func addFavorite(
        channel rawChannel: String,
        displayName: String? = nil,
        platformUserID: String? = nil,
        credentials: TwitchCredentials? = nil,
        syncImmediately: Bool = true
    ) async -> OfflineEmoteSetsSnapshot {
        MainThreadGuard.assertOffMain()
        await ensureLoaded()
        let key = StreamAddress.canonicalKey(for: rawChannel)
        guard !key.isEmpty else { return makeSnapshot() }
        let platform = StreamAddress.platform(for: key)
        let resolvedName = (displayName?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
            ?? StreamAddress.displayLabel(for: key)

        let stamped = now()
        manifest.tombstones.removeValue(forKey: key)
        if let idx = manifest.favorites.firstIndex(where: { $0.channel == key }) {
            if let displayName, !displayName.isEmpty {
                manifest.favorites[idx].displayName = displayName
            }
            if let platformUserID, !platformUserID.isEmpty {
                manifest.favorites[idx].platformUserID = platformUserID
            }
            manifest.favorites[idx].updatedAt = stamped
        } else {
            let entry = FavoriteStream(
                channel: key,
                displayName: resolvedName,
                platform: platform,
                platformUserID: platformUserID,
                addedAt: stamped,
                updatedAt: stamped
            )
            manifest.favorites.append(entry)
        }
        saveManifest()
        publish()

        if syncImmediately {
            startSyncTask(for: key, credentials: credentials, force: true)
        }
        return makeSnapshot()
    }

    /// Removes a stream from favourites, deletes its saved set JSON, and prunes any pinned emote files no longer
    /// referenced by other favourite streams or the global 7TV set.
    @discardableResult
    public func removeFavorite(_ rawChannel: String) async -> OfflineEmoteSetsSnapshot {
        MainThreadGuard.assertOffMain()
        await ensureLoaded()
        let key = StreamAddress.canonicalKey(for: rawChannel)
        let stamped = now()
        syncGeneration[key, default: 0] += 1
        syncTasks[key]?.cancel()
        syncTasks[key] = nil
        syncingChannels.remove(key)
        progressByChannel[key] = nil
        syncJobsByChannel[key] = nil

        manifest.favorites.removeAll { $0.channel == key }
        if !key.isEmpty {
            manifest.tombstones[key] = stamped
        }
        pruneExpiredTombstones(at: stamped)
        cachedSets.removeValue(forKey: key)
        try? FileManager.default.removeItem(at: setFileURL(for: key))
        saveManifest()

        let keep = allReferencedURLs()
        totalDiskBytes = await emoteCache.prunePinned(keeping: keep)
        publish()
        return makeSnapshot()
    }

    // MARK: - cross-device sync

    private static func epochMs(_ date: Date) -> Int64 {
        Int64((date.timeIntervalSince1970 * 1000.0).rounded())
    }

    private static func date(fromEpochMs ms: Int64) -> Date {
        Date(timeIntervalSince1970: Double(ms) / 1000.0)
    }

    private func pruneExpiredTombstones(at reference: Date) {
        manifest.tombstones = manifest.tombstones.filter { _, removedAt in
            reference.timeIntervalSince(removedAt) <= Self.tombstoneTTL
        }
    }

    /// Exports all local favourite streams and active unfavourite tombstones for `PUT /twitch/favorites`.
    public func exportSyncRecords() async -> [SyncedTwitchFavorite] {
        MainThreadGuard.assertOffMain()
        await ensureLoaded()
        let current = now()
        pruneExpiredTombstones(at: current)

        var out: [SyncedTwitchFavorite] = []
        out.reserveCapacity(manifest.favorites.count + manifest.tombstones.count)
        var activeKeys = Set<String>()
        for fav in manifest.favorites {
            activeKeys.insert(fav.channel)
            out.append(
                SyncedTwitchFavorite(
                    channel: fav.channel,
                    displayName: fav.displayName,
                    platform: fav.platform,
                    platformUserID: fav.platformUserID,
                    addedAtMs: Self.epochMs(fav.addedAt),
                    updatedAtMs: Self.epochMs(fav.updatedAt),
                    removed: false
                )
            )
        }
        for (channel, removedAt) in manifest.tombstones where !activeKeys.contains(channel) {
            out.append(
                SyncedTwitchFavorite(
                    channel: channel,
                    displayName: StreamAddress.displayLabel(for: channel),
                    platform: StreamAddress.platform(for: channel),
                    platformUserID: nil,
                    addedAtMs: 0,
                    updatedAtMs: Self.epochMs(removedAt),
                    removed: true
                )
            )
        }
        return out
    }

    /// Merges server-synced favourite records into local state using per-channel LWW timestamps.
    /// Newly arrived favourites trigger offline 7TV emote syncing when `syncNew` and the current `PowerPolicy` allow.
    @discardableResult
    public func mergeRemoteFavorites(
        _ remote: [SyncedTwitchFavorite],
        credentials: TwitchCredentials? = nil,
        syncNew: Bool = true
    ) async -> FavoritesSyncMergeResult {
        MainThreadGuard.assertOffMain()
        await ensureLoaded()
        let current = now()
        pruneExpiredTombstones(at: current)

        var remoteByChannel: [String: SyncedTwitchFavorite] = [:]
        remoteByChannel.reserveCapacity(remote.count)
        for item in remote {
            let key = StreamAddress.canonicalKey(for: item.channel)
            guard !key.isEmpty else { continue }
            var normalized = item
            normalized.channel = key
            if let existing = remoteByChannel[key] {
                if normalized.updatedAtMs >= existing.updatedAtMs {
                    remoteByChannel[key] = normalized
                }
            } else {
                remoteByChannel[key] = normalized
            }
        }

        var changed = false
        var localHadNewer = false
        var addedChannels: [String] = []
        var removedChannels: [String] = []

        // Any local active favourite or non-expired tombstone missing on the server must be pushed.
        for fav in manifest.favorites where remoteByChannel[fav.channel] == nil {
            localHadNewer = true
        }
        for (key, _) in manifest.tombstones where remoteByChannel[key] == nil {
            localHadNewer = true
        }

        for (key, rem) in remoteByChannel {
            let remoteUpdatedDate = Self.date(fromEpochMs: rem.updatedAtMs)
            if rem.removed, current.timeIntervalSince(remoteUpdatedDate) > Self.tombstoneTTL {
                continue
            }

            let localIdx = manifest.favorites.firstIndex(where: { $0.channel == key })
            let localTomb = manifest.tombstones[key]

            if rem.removed {
                if let idx = localIdx {
                    let localMs = Self.epochMs(manifest.favorites[idx].updatedAt)
                    if rem.updatedAtMs >= localMs {
                        syncGeneration[key, default: 0] += 1
                        syncTasks[key]?.cancel()
                        syncTasks[key] = nil
                        syncingChannels.remove(key)
                        progressByChannel[key] = nil
                        syncJobsByChannel[key] = nil
                        manifest.favorites.remove(at: idx)
                        cachedSets.removeValue(forKey: key)
                        try? FileManager.default.removeItem(at: setFileURL(for: key))
                        manifest.tombstones[key] = remoteUpdatedDate
                        removedChannels.append(key)
                        changed = true
                    } else {
                        localHadNewer = true
                    }
                } else if let tomb = localTomb {
                    let tombMs = Self.epochMs(tomb)
                    if rem.updatedAtMs > tombMs {
                        manifest.tombstones[key] = remoteUpdatedDate
                        changed = true
                    } else if tombMs > rem.updatedAtMs {
                        localHadNewer = true
                    }
                } else {
                    manifest.tombstones[key] = remoteUpdatedDate
                    changed = true
                }
            } else {
                let remoteAddedDate = rem.addedAtMs > 0 ? Self.date(fromEpochMs: rem.addedAtMs) : remoteUpdatedDate
                let resolvedName = rem.displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? StreamAddress.displayLabel(for: key)
                    : rem.displayName.trimmingCharacters(in: .whitespacesAndNewlines)

                if let idx = localIdx {
                    let localMs = Self.epochMs(manifest.favorites[idx].updatedAt)
                    if rem.updatedAtMs > localMs {
                        manifest.favorites[idx].updatedAt = remoteUpdatedDate
                        if !resolvedName.isEmpty, manifest.favorites[idx].displayName != resolvedName {
                            manifest.favorites[idx].displayName = resolvedName
                        }
                        if let uid = rem.platformUserID, !uid.isEmpty, manifest.favorites[idx].platformUserID != uid {
                            manifest.favorites[idx].platformUserID = uid
                        }
                        if rem.addedAtMs > 0, rem.addedAtMs < Self.epochMs(manifest.favorites[idx].addedAt) {
                            manifest.favorites[idx].addedAt = remoteAddedDate
                        }
                        changed = true
                    } else {
                        if localMs > rem.updatedAtMs {
                            localHadNewer = true
                        }
                        if manifest.favorites[idx].platformUserID == nil, let uid = rem.platformUserID, !uid.isEmpty {
                            manifest.favorites[idx].platformUserID = uid
                            changed = true
                        }
                        if rem.addedAtMs > 0, rem.addedAtMs < Self.epochMs(manifest.favorites[idx].addedAt) {
                            manifest.favorites[idx].addedAt = remoteAddedDate
                            changed = true
                        }
                    }
                } else if let tomb = localTomb {
                    let tombMs = Self.epochMs(tomb)
                    if rem.updatedAtMs > tombMs {
                        manifest.tombstones.removeValue(forKey: key)
                        let entry = FavoriteStream(
                            channel: key,
                            displayName: resolvedName,
                            platform: StreamAddress.platform(for: key),
                            platformUserID: rem.platformUserID,
                            addedAt: remoteAddedDate,
                            updatedAt: remoteUpdatedDate
                        )
                        manifest.favorites.append(entry)
                        addedChannels.append(key)
                        changed = true
                    } else if tombMs > rem.updatedAtMs {
                        localHadNewer = true
                    }
                } else {
                    let entry = FavoriteStream(
                        channel: key,
                        displayName: resolvedName,
                        platform: StreamAddress.platform(for: key),
                        platformUserID: rem.platformUserID,
                        addedAt: remoteAddedDate,
                        updatedAt: remoteUpdatedDate
                    )
                    manifest.favorites.append(entry)
                    addedChannels.append(key)
                    changed = true
                }
            }
        }

        if changed {
            manifest.favorites.sort { lhs, rhs in
                let lm = Self.epochMs(lhs.addedAt)
                let rm = Self.epochMs(rhs.addedAt)
                if lm != rm { return lm < rm }
                return lhs.channel < rhs.channel
            }
            saveManifest()
            if !removedChannels.isEmpty {
                let keep = allReferencedURLs()
                totalDiskBytes = await emoteCache.prunePinned(keeping: keep)
            }
            publish()
        }

        if syncNew, !addedChannels.isEmpty, powerPolicy.allowBackgroundEmoteSync {
            for key in addedChannels {
                if manifest.favorites.first(where: { $0.channel == key })?.supportsSevenTv == true {
                    startSyncTask(for: key, credentials: credentials, force: false)
                }
            }
        }

        return FavoritesSyncMergeResult(
            snapshot: makeSnapshot(),
            localHadNewer: localHadNewer,
            addedChannels: addedChannels,
            removedChannels: removedChannels
        )
    }

    /// Updates cached display name / platform user ID for a favourited stream when learned during live browsing/watching.
    public func updateMetadata(channel rawChannel: String, displayName: String? = nil, platformUserID: String? = nil) async {
        MainThreadGuard.assertOffMain()
        await ensureLoaded()
        let key = StreamAddress.canonicalKey(for: rawChannel)
        guard let idx = manifest.favorites.firstIndex(where: { $0.channel == key }) else { return }
        var changed = false
        if let displayName, !displayName.isEmpty, manifest.favorites[idx].displayName != displayName {
            manifest.favorites[idx].displayName = displayName
            changed = true
        }
        if let platformUserID, !platformUserID.isEmpty, manifest.favorites[idx].platformUserID != platformUserID {
            manifest.favorites[idx].platformUserID = platformUserID
            changed = true
        }
        if changed {
            saveManifest()
            publish()
        }
    }

    // MARK: - instant offline reads for chat engines

    /// Loads a channel's saved 7TV emote set from memory or disk (no network), for instant startup in chat/picker.
    public func cachedChannelEmotes(for rawChannel: String) async -> (setID: String?, emotes: [String: ChatEmote])? {
        MainThreadGuard.assertOffMain()
        await ensureLoaded()
        let key = StreamAddress.canonicalKey(for: rawChannel)
        guard let set = loadSet(for: key) else { return nil }
        return (set.emoteSetID, set.emoteMap)
    }

    /// Loads the saved 7TV global emote set from memory or disk (no network).
    public func cachedGlobalEmotes() async -> [String: ChatEmote]? {
        MainThreadGuard.assertOffMain()
        await ensureLoaded()
        guard let set = loadGlobalSet() else { return nil }
        return set.emoteMap
    }

    /// Loads the full persisted 7TV global emote set metadata + ordered records from memory or disk (no network).
    public func cachedGlobalEmoteSet() async -> OfflineEmoteSet? {
        MainThreadGuard.assertOffMain()
        await ensureLoaded()
        return loadGlobalSet()
    }

    /// Warms `EmoteCache`'s synchronous RAM layer with cached 7TV global animated emotes.
    public func warmGlobalEmotesInMemory() async {
        MainThreadGuard.assertOffMain()
        guard powerPolicy.allowBackgroundEmoteSync else { return }
        await ensureLoaded()
        guard let global = loadGlobalSet() else { return }
        let urls = global.emotes.filter(\.animated).map(\.url)
        guard !urls.isEmpty else { return }
        await emoteCache.warmMemory(urls)
    }

    /// Synchronizes 7TV's global emote set and pins all global emote image files locally (no favourite streams required).
    @discardableResult
    public func syncGlobalEmotes(force: Bool = true) async -> OfflineEmoteSetsSnapshot {
        MainThreadGuard.assertOffMain()
        await ensureLoaded()
        if !force, !powerPolicy.allowBackgroundEmoteSync { return makeSnapshot() }
        if let existing = globalSyncTask {
            await existing.value
            return makeSnapshot()
        }
        isSyncingGlobal = true
        publish()
        let task = Task(priority: .utility) { [weak self] in
            guard let self else { return }
            await self.syncGlobalSet(force: force)
        }
        globalSyncTask = task
        await task.value
        globalSyncTask = nil
        isSyncingGlobal = false
        totalDiskBytes = await emoteCache.prunePinned(keeping: allReferencedURLs())
        publish()
        return makeSnapshot()
    }

    /// Warms `EmoteCache`'s synchronous RAM layer with a channel's cached animated emotes (plus global animated emotes)
    /// so `AnimatedEmotePicture` starts animating on the first tick with zero disk or actor latency.
    /// Skipped when `powerPolicy.allowBackgroundEmoteSync` is false to avoid disk/RAM churn while conserving power.
    public func warmChannelEmotesInMemory(for rawChannel: String) async {
        MainThreadGuard.assertOffMain()
        guard powerPolicy.allowBackgroundEmoteSync else { return }
        await ensureLoaded()
        let key = StreamAddress.canonicalKey(for: rawChannel)
        var urls: [URL] = []
        if let set = loadSet(for: key) {
            urls.append(contentsOf: set.emotes.filter(\.animated).map(\.url))
        }
        if let global = loadGlobalSet() {
            urls.append(contentsOf: global.emotes.filter(\.animated).map(\.url))
        }
        guard !urls.isEmpty else { return }
        await emoteCache.warmMemory(urls)
    }

    // MARK: - syncing

    /// Synchronizes one favourited stream's 7TV emote set and pins all of its emote files locally (animated first).
    @discardableResult
    public func syncChannel(
        _ rawChannel: String,
        credentials: TwitchCredentials? = nil,
        force: Bool = false
    ) async -> OfflineEmoteSetsSnapshot {
        MainThreadGuard.assertOffMain()
        await ensureLoaded()
        let key = StreamAddress.canonicalKey(for: rawChannel)
        guard manifest.favorites.contains(where: { $0.channel == key }) else { return makeSnapshot() }
        if !force, !powerPolicy.allowBackgroundEmoteSync { return makeSnapshot() }
        if let existing = syncTasks[key] {
            await existing.value
            return makeSnapshot()
        }
        startSyncTask(for: key, credentials: credentials, force: force)
        if let task = syncTasks[key] {
            await task.value
        }
        return makeSnapshot()
    }

    /// Cancels an active emote sync for `rawChannel` and clears its Activity / Queue row.
    @discardableResult
    public func cancelSync(_ rawChannel: String) async -> OfflineEmoteSetsSnapshot {
        MainThreadGuard.assertOffMain()
        await ensureLoaded()
        let key = StreamAddress.canonicalKey(for: rawChannel)
        syncGeneration[key, default: 0] += 1
        syncTasks[key]?.cancel()
        syncTasks[key] = nil
        syncingChannels.remove(key)
        progressByChannel[key] = nil
        syncJobsByChannel[key] = nil
        publish()
        return makeSnapshot()
    }

    /// Removes a settled (done or failed) emote sync row from Activity / Queue.
    @discardableResult
    public func dismissSyncJob(_ rawChannel: String) async -> OfflineEmoteSetsSnapshot {
        MainThreadGuard.assertOffMain()
        await ensureLoaded()
        let key = StreamAddress.canonicalKey(for: rawChannel)
        if let job = syncJobsByChannel[key], !job.isActive {
            syncJobsByChannel[key] = nil
            publish()
        }
        return makeSnapshot()
    }

    /// Synchronizes 7TV's global set and all stale favourite streams (or every favourite when `force` is `true`).
    /// Syncs 7TV's global emote set even when no streams are favourited.
    @discardableResult
    public func syncAllFavorites(
        credentials: TwitchCredentials? = nil,
        force: Bool = false,
        staleAfter: TimeInterval = OfflineEmoteSetEngine.defaultStaleInterval
    ) async -> OfflineEmoteSetsSnapshot {
        MainThreadGuard.assertOffMain()
        await ensureLoaded()
        if !force, !powerPolicy.allowBackgroundEmoteSync { return makeSnapshot() }

        let current = now()
        let globalStale = force
            || manifest.globalSyncedAt == nil
            || manifest.globalEmoteCount == 0
            || manifest.globalCachedEmoteCount < manifest.globalEmoteCount
            || current.timeIntervalSince(manifest.globalSyncedAt!) >= staleAfter

        let targets = manifest.favorites.filter { fav in
            guard fav.supportsSevenTv else { return false }
            if force { return true }
            guard let synced = fav.lastSyncedAt else { return true }
            if !fav.isFullyCached { return true }
            return current.timeIntervalSince(synced) >= staleAfter
        }

        for fav in targets {
            if Task.isCancelled { break }
            if !force, !powerPolicy.allowBackgroundEmoteSync { break }
            _ = await syncChannel(fav.channel, credentials: credentials, force: force)
        }

        if globalStale, !Task.isCancelled, (force || powerPolicy.allowBackgroundEmoteSync) {
            isSyncingGlobal = true
            publish()
            await syncGlobalSet(force: force)
            isSyncingGlobal = false
        }

        let keep = allReferencedURLs()
        totalDiskBytes = await emoteCache.prunePinned(keeping: keep)
        publish()
        return makeSnapshot()
    }

    /// Persists live 7TV channel emotes (from initial chat load or live EventAPI `emote_set.update`) whenever the
    /// channel is favourited, keeping metadata up to date and pinning emote files when `powerPolicy.allowBackgroundEmoteSync` allows.
    public func applyLiveChannelEmotes(
        channel rawChannel: String,
        platformUserID: String? = nil,
        emoteSetID: String? = nil,
        emoteSetName: String? = nil,
        emotes: [String: ChatEmote]
    ) async {
        MainThreadGuard.assertOffMain()
        await ensureLoaded()
        let key = StreamAddress.canonicalKey(for: rawChannel)
        guard let idx = manifest.favorites.firstIndex(where: { $0.channel == key }) else { return }

        let records = emotes.values
            .sorted { $0.lowercasedName < $1.lowercasedName }
            .map(CachedEmoteRecord.init(from:))
        let set = OfflineEmoteSet(
            channel: key,
            platformUserID: platformUserID ?? manifest.favorites[idx].platformUserID,
            emoteSetID: emoteSetID ?? manifest.favorites[idx].emoteSetID,
            emoteSetName: emoteSetName ?? manifest.favorites[idx].emoteSetName,
            syncedAt: now(),
            emotes: records
        )
        saveSet(set, for: key)

        let orderedURLs = set.prioritizedURLs
        let shouldPin = powerPolicy.allowBackgroundEmoteSync
        let cachedCount: Int
        let bytes: Int64
        if shouldPin {
            let result = await emoteCache.pinBatch(orderedURLs, concurrency: 4)
            cachedCount = result.cached
            bytes = await emoteCache.pinnedDiskBytes(for: orderedURLs)
        } else {
            cachedCount = manifest.favorites[idx].cachedEmoteCount
            bytes = manifest.favorites[idx].diskBytes
        }

        if let currentIdx = manifest.favorites.firstIndex(where: { $0.channel == key }) {
            if let platformUserID, !platformUserID.isEmpty {
                manifest.favorites[currentIdx].platformUserID = platformUserID
            }
            if let emoteSetID { manifest.favorites[currentIdx].emoteSetID = emoteSetID }
            if let emoteSetName { manifest.favorites[currentIdx].emoteSetName = emoteSetName }
            manifest.favorites[currentIdx].lastSyncedAt = set.syncedAt
            manifest.favorites[currentIdx].emoteCount = records.count
            manifest.favorites[currentIdx].cachedEmoteCount = cachedCount
            manifest.favorites[currentIdx].animatedEmoteCount = records.reduce(0) { $0 + ($1.animated ? 1 : 0) }
            manifest.favorites[currentIdx].diskBytes = bytes
            saveManifest()
        }
        if shouldPin {
            totalDiskBytes = await emoteCache.prunePinned(keeping: allReferencedURLs())
        }
        publish()
    }

    /// Persists live 7TV global emotes and pins their image files offline (no favourite streams required).
    /// Skips background file pinning when `!force && !powerPolicy.allowBackgroundEmoteSync`.
    public func applyLiveGlobalEmotes(_ emotes: [String: ChatEmote], setName: String? = nil, force: Bool = false) async {
        MainThreadGuard.assertOffMain()
        await ensureLoaded()
        guard !emotes.isEmpty else { return }
        let resolvedName = setName.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.flatMap { $0.isEmpty ? nil : $0 }
            ?? globalSet?.emoteSetName
            ?? manifest.globalSetName
        let records = emotes.values
            .sorted { $0.lowercasedName < $1.lowercasedName }
            .map(CachedEmoteRecord.init(from:))
        let animatedCount = records.reduce(0) { $0 + ($1.animated ? 1 : 0) }
        let set = OfflineEmoteSet(
            channel: "_global",
            emoteSetName: resolvedName,
            syncedAt: now(),
            emotes: records
        )
        saveGlobalSet(set)
        manifest.globalSetName = resolvedName
        manifest.globalEmoteCount = records.count
        manifest.globalAnimatedEmoteCount = animatedCount
        manifest.globalSyncedAt = set.syncedAt

        let orderedURLs = set.prioritizedURLs
        if force || powerPolicy.allowBackgroundEmoteSync {
            let result = await emoteCache.pinBatch(orderedURLs, concurrency: 4)
            manifest.globalCachedEmoteCount = result.cached
            manifest.globalDiskBytes = await emoteCache.pinnedDiskBytes(for: orderedURLs)
            totalDiskBytes = await emoteCache.totalPinnedDiskBytes()
        } else {
            manifest.globalDiskBytes = await emoteCache.pinnedDiskBytes(for: orderedURLs)
        }
        saveManifest()
        publish()
    }

    // MARK: - internal sync pipeline

    private func startSyncTask(for key: String, credentials: TwitchCredentials?, force: Bool) {
        let gen = syncGeneration[key, default: 0] + 1
        syncGeneration[key] = gen
        syncTasks[key]?.cancel()
        syncingChannels.insert(key)
        let displayName = manifest.favorites.first(where: { $0.channel == key })?.displayName
            ?? StreamAddress.displayLabel(for: key)
        let startedAt = now()
        syncJobsByChannel[key] = EmoteSyncJob(
            channel: key,
            displayName: displayName,
            state: .syncing(cached: 0, total: 0),
            startedAt: startedAt,
            updatedAt: startedAt
        )
        publish()

        syncTasks[key] = Task(priority: .utility) { [weak self] in
            guard let self else { return }
            await self.performSyncChannel(key, generation: gen, credentials: credentials, force: force)
        }
    }

    private func performSyncChannel(_ key: String, generation gen: Int, credentials: TwitchCredentials?, force: Bool) async {
        defer {
            if syncGeneration[key] == gen {
                syncingChannels.remove(key)
                progressByChannel[key] = nil
                syncTasks[key] = nil
                if syncJobsByChannel[key]?.isActive == true {
                    syncJobsByChannel[key] = nil
                }
                publish()
            }
        }

        guard let favorite = manifest.favorites.first(where: { $0.channel == key }) else { return }

        // Ensure 7TV global set is cached alongside the first favourite sync.
        if manifest.globalSyncedAt == nil || (force && globalSet == nil) {
            await syncGlobalSet(force: force)
        }

        guard favorite.supportsSevenTv else {
            let doneAt = now()
            if let idx = manifest.favorites.firstIndex(where: { $0.channel == key }) {
                manifest.favorites[idx].lastSyncedAt = doneAt
                saveManifest()
            }
            if syncGeneration[key] == gen, var job = syncJobsByChannel[key] {
                job.state = .done(emoteCount: 0, animatedCount: 0, finishedAt: doneAt)
                job.updatedAt = doneAt
                syncJobsByChannel[key] = job
            }
            return
        }

        let resolved = await resolvePlatformIdentity(for: favorite, credentials: credentials)
        guard !Task.isCancelled, syncGeneration[key] == gen else { return }
        guard let userID = resolved.userID, !userID.isEmpty else {
            let failedAt = now()
            if var job = syncJobsByChannel[key] {
                job.state = .failed(message: "could not find channel", failedAt: failedAt)
                job.updatedAt = failedAt
                syncJobsByChannel[key] = job
            }
            return
        }

        if let idx = manifest.favorites.firstIndex(where: { $0.channel == key }) {
            manifest.favorites[idx].platformUserID = userID
            if let name = resolved.displayName, !name.isEmpty {
                manifest.favorites[idx].displayName = name
                syncJobsByChannel[key]?.displayName = name
            }
            saveManifest()
        }

        let fetched = await fetchChannelSevenTvSet(platform: favorite.platform, userID: userID)
        guard !Task.isCancelled, syncGeneration[key] == gen else { return }
        guard let fetched else {
            let failedAt = now()
            if var job = syncJobsByChannel[key] {
                job.state = .failed(message: "could not reach 7tv", failedAt: failedAt)
                job.updatedAt = failedAt
                syncJobsByChannel[key] = job
            }
            return
        }

        let records = fetched.emotes
            .sorted { $0.lowercasedName < $1.lowercasedName }
            .map(CachedEmoteRecord.init(from:))
        let set = OfflineEmoteSet(
            channel: key,
            platformUserID: userID,
            emoteSetID: fetched.setID,
            emoteSetName: fetched.setName,
            syncedAt: now(),
            emotes: records
        )
        saveSet(set, for: key)

        let orderedURLs = set.prioritizedURLs
        if var job = syncJobsByChannel[key] {
            job.state = .syncing(cached: 0, total: orderedURLs.count)
            job.updatedAt = now()
            syncJobsByChannel[key] = job
            publish()
        }
        let result = await emoteCache.pinBatch(orderedURLs, concurrency: 4) { [weak self] cached, total in
            await self?.reportProgress(channel: key, generation: gen, cached: cached, total: total)
        }
        guard !Task.isCancelled, syncGeneration[key] == gen else { return }

        let bytes = await emoteCache.pinnedDiskBytes(for: orderedURLs)
        let animatedCount = records.reduce(0) { $0 + ($1.animated ? 1 : 0) }
        let doneAt = now()
        if let idx = manifest.favorites.firstIndex(where: { $0.channel == key }) {
            manifest.favorites[idx].platformUserID = userID
            manifest.favorites[idx].emoteSetID = fetched.setID
            manifest.favorites[idx].emoteSetName = fetched.setName
            manifest.favorites[idx].lastSyncedAt = doneAt
            manifest.favorites[idx].emoteCount = records.count
            manifest.favorites[idx].cachedEmoteCount = result.cached
            manifest.favorites[idx].animatedEmoteCount = animatedCount
            manifest.favorites[idx].diskBytes = bytes
            saveManifest()
        }
        if var job = syncJobsByChannel[key] {
            job.state = .done(emoteCount: records.count, animatedCount: animatedCount, finishedAt: doneAt)
            job.updatedAt = doneAt
            syncJobsByChannel[key] = job
        }
        totalDiskBytes = await emoteCache.prunePinned(keeping: allReferencedURLs())
    }

    private func reportProgress(channel key: String, generation gen: Int, cached: Int, total: Int) {
        guard syncGeneration[key] == gen else { return }
        let next = EmoteSyncProgress(cached: cached, total: total)
        guard progressByChannel[key] != next else { return }
        progressByChannel[key] = next
        if var job = syncJobsByChannel[key], job.isActive {
            job.state = .syncing(cached: cached, total: total)
            job.updatedAt = now()
            syncJobsByChannel[key] = job
        }
        publish()
    }

    private func syncGlobalSet(force: Bool = false) async {
        guard let data = await httpGet(SevenTvChatWire.globalURL),
              let wire = try? SevenTvChatWire.decoder().decode(SevenTvChatWire.EmoteSet.self, from: data)
        else { return }
        var map: [String: ChatEmote] = [:]
        for e in wire.emotes ?? [] {
            if let emote = e.emote(global: true) {
                map[emote.name] = emote
            }
        }
        guard !map.isEmpty else { return }
        await applyLiveGlobalEmotes(map, setName: wire.name, force: force)
    }

    private func resolvePlatformIdentity(
        for favorite: FavoriteStream,
        credentials: TwitchCredentials?
    ) async -> (userID: String?, displayName: String?) {
        if let existing = favorite.platformUserID, !existing.isEmpty {
            return (existing, favorite.displayName)
        }
        let address = StreamAddress.parse(favorite.channel)
        switch favorite.platform {
        case .twitch:
            let login = address?.identifier ?? favorite.channel
            if let credentials {
                if let info = await TwitchDirectory(credentials: credentials, session: session).channel(login: login) {
                    return (info.id, info.displayName)
                }
            }
            // Signed-out fallback: Twitch public GQL resolves login -> numeric broadcaster id.
            if let body = TwitchBadgeGQL.channelRequestBody(login: login),
               let data = await httpPost(
                TwitchBadgeGQL.url,
                body: body,
                headers: ["Client-ID": TwitchStreamResolver.webClientID]
               ),
               let response = try? JSONDecoder().decode(TwitchBadgeGQL.ChannelResponse.self, from: data),
               let id = response.data?.user?.id, !id.isEmpty {
                return (id, nil)
            }
            return (nil, nil)
        case .kick:
            let slug = address?.identifier ?? StreamAddress.displayLabel(for: favorite.channel)
            if let payload = try? await KickStreamResolver(session: session).fetchChannel(slug: slug) {
                return (payload.metadata.kickUserID.map(String.init), payload.metadata.displayName)
            }
            return (nil, nil)
        case .youtube:
            return (nil, nil)
        }
    }

    private func fetchChannelSevenTvSet(
        platform: StreamPlatform,
        userID: String
    ) async -> (setID: String?, setName: String?, emotes: [ChatEmote])? {
        switch platform {
        case .twitch:
            guard let data = await httpGet(SevenTvChatWire.userURL(twitchID: userID)),
                  let user = try? SevenTvChatWire.decoder().decode(SevenTvChatWire.User.self, from: data)
            else { return nil }
            let emotes = (user.emoteSet?.emotes ?? []).compactMap { $0.emote(global: false) }
            return (user.emoteSet?.id, user.emoteSet?.name, emotes)
        case .kick:
            guard let url = URL(string: "https://7tv.io/v3/users/kick/\(userID)"),
                  let data = await httpGet(url)
            else { return nil }
            let wireUser = try? SevenTvChatWire.decoder().decode(SevenTvChatWire.User.self, from: data)
            let emotes = Array(KickChatParser.parseSevenTvEmotes(data, source: .sevenTv).values)
            return (wireUser?.emoteSet?.id, wireUser?.emoteSet?.name, emotes)
        case .youtube:
            return nil
        }
    }

    // MARK: - HTTP helpers

    private func httpGet(_ url: URL, headers: [String: String] = [:]) async -> Data? {
        MainThreadGuard.assertOffMain()
        var req = URLRequest(url: url, timeoutInterval: 20)
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        guard let (data, response) = try? await session.data(for: req),
              let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode)
        else { return nil }
        return data
    }

    private func httpPost(_ url: URL, body: Data, headers: [String: String] = [:]) async -> Data? {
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

    // MARK: - disk persistence

    private func ensureLoaded() async {
        guard !loaded else { return }
        loaded = true
        EngineClock.measure("emotes.load") {
            let fm = FileManager.default
            if let data = try? Data(contentsOf: manifestURL),
               let decoded = try? JSONDecoder().decode(Manifest.self, from: data) {
                manifest = decoded
            } else {
                manifest = Manifest()
            }
            if fm.fileExists(atPath: globalSetFileURL().path),
               let data = try? Data(contentsOf: globalSetFileURL()),
               let decoded = try? JSONDecoder().decode(OfflineEmoteSet.self, from: data) {
                globalSet = decoded
                if manifest.globalSetName == nil {
                    manifest.globalSetName = decoded.emoteSetName
                }
                if manifest.globalEmoteCount == 0 {
                    manifest.globalEmoteCount = decoded.emotes.count
                }
                if manifest.globalAnimatedEmoteCount == 0 {
                    manifest.globalAnimatedEmoteCount = decoded.emotes.reduce(0) { $0 + ($1.animated ? 1 : 0) }
                }
                if manifest.globalSyncedAt == nil {
                    manifest.globalSyncedAt = decoded.syncedAt
                }
            }
        }
        if let global = globalSet, manifest.globalDiskBytes == 0, !global.emotes.isEmpty {
            let urls = global.prioritizedURLs
            manifest.globalDiskBytes = await emoteCache.pinnedDiskBytes(for: urls)
        }
        totalDiskBytes = await emoteCache.totalPinnedDiskBytes()
    }

    private func ensureDirectories() {
        let fm = FileManager.default
        if !fm.fileExists(atPath: directory.path) {
            try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
            var dirCopy = directory
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? dirCopy.setResourceValues(values)
        }
        if !fm.fileExists(atPath: setsDirectory.path) {
            try? fm.createDirectory(at: setsDirectory, withIntermediateDirectories: true)
        }
    }

    private func saveManifest() {
        EngineClock.measure("emotes.saveManifest") {
            ensureDirectories()
            if let data = try? JSONEncoder().encode(manifest) {
                try? data.write(to: manifestURL, options: .atomic)
            }
        }
    }

    private func setFileURL(for channel: String) -> URL {
        let digest = SHA256.hash(data: Data(channel.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
        return setsDirectory.appendingPathComponent("\(digest).json")
    }

    private func globalSetFileURL() -> URL {
        setsDirectory.appendingPathComponent("_global.json")
    }

    private func loadSet(for key: String) -> OfflineEmoteSet? {
        if let hit = cachedSets[key] { return hit }
        let file = setFileURL(for: key)
        guard let data = try? Data(contentsOf: file),
              let decoded = try? JSONDecoder().decode(OfflineEmoteSet.self, from: data)
        else { return nil }
        cachedSets[key] = decoded
        return decoded
    }

    private func saveSet(_ set: OfflineEmoteSet, for key: String) {
        EngineClock.measure("emotes.saveSet") {
            ensureDirectories()
            cachedSets[key] = set
            if let data = try? JSONEncoder().encode(set) {
                try? data.write(to: setFileURL(for: key), options: .atomic)
            }
        }
    }

    private func loadGlobalSet() -> OfflineEmoteSet? {
        if let hit = globalSet { return hit }
        let file = globalSetFileURL()
        guard let data = try? Data(contentsOf: file),
              let decoded = try? JSONDecoder().decode(OfflineEmoteSet.self, from: data)
        else { return nil }
        globalSet = decoded
        return decoded
    }

    private func saveGlobalSet(_ set: OfflineEmoteSet) {
        EngineClock.measure("emotes.saveGlobal") {
            ensureDirectories()
            globalSet = set
            if let data = try? JSONEncoder().encode(set) {
                try? data.write(to: globalSetFileURL(), options: .atomic)
            }
        }
    }

    private func allReferencedURLs() -> Set<URL> {
        var keep = Set<URL>()
        for fav in manifest.favorites {
            if let set = loadSet(for: fav.channel) {
                for emote in set.emotes { keep.insert(emote.url) }
            }
        }
        if let global = loadGlobalSet() {
            for emote in global.emotes { keep.insert(emote.url) }
        }
        return keep
    }

    private func makeSnapshot() -> OfflineEmoteSetsSnapshot {
        let sortedJobs = syncJobsByChannel.values.sorted { a, b in
            if a.isActive != b.isActive { return a.isActive }
            if a.isActive { return a.startedAt < b.startedAt }
            return a.lastMoment > b.lastMoment
        }
        return OfflineEmoteSetsSnapshot(
            favorites: manifest.favorites,
            syncingChannels: syncingChannels,
            progressByChannel: progressByChannel,
            syncJobs: sortedJobs,
            globalSetName: manifest.globalSetName,
            globalEmoteCount: manifest.globalEmoteCount,
            globalCachedEmoteCount: manifest.globalCachedEmoteCount,
            globalAnimatedEmoteCount: manifest.globalAnimatedEmoteCount,
            globalDiskBytes: manifest.globalDiskBytes,
            globalSyncedAt: manifest.globalSyncedAt,
            isSyncingGlobal: isSyncingGlobal,
            totalDiskBytes: totalDiskBytes
        )
    }

    private func publish() {
        continuation.yield(makeSnapshot())
    }
}
