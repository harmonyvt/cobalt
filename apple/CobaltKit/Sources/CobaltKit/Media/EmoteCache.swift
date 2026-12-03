import CryptoKit
import Foundation

/// 7TV pictures kept on this device (APP-API-CONTRACT 57.13), so a grid paints at once and works offline. This is not the
/// library: the files live in the app's caches folder (`Caches/cobalt-emotes`), capped at `limit` bytes, and the least
/// recently used go first once the cap is passed. The system may also clear them when the disk runs low; they are fetched
/// again on the next look.
///
/// - `data(for:)`: memory, then disk, then the network (one fetch per URL however many tiles ask). A failure is `nil`.
/// - `memoryData(for:)`: memory only, synchronous, for a tile's first frame (no blank flash when it scrolls back).
/// - `prefetch(_:)`: fills the disk in the background, four at a time, skipping what is already there. The live client
///   calls it with every 7TV set page and emote search answer it reads, and `SevenTvStore` pages through a channel's
///   sets once a launch, so the emotes in the owner's sets are on the device before they are looked at.
public actor EmoteCache {
    /// The app's cache. Its memory copies go when the app leaves the screen and on a memory warning (`purgeMemory`, through
    /// a `PurgeHook`: AppLifecycle's purgeables are main-actor objects, this is an actor); the files on disk stay.
    public static let shared: EmoteCache = {
        let pinned = RunningTests.now
            ? nil
            : AppGroup.directory("EmoteSets").appendingPathComponent("files", isDirectory: true)
        let cache = EmoteCache(pinnedDirectory: pinned)
        Task { @MainActor in
            PurgeHook.register { [weak cache] _ in cache?.purgeMemory() }
        }
        return cache
    }()
    /// 200 MB: a 2x 7TV preview is 5 to 100 KB, so several thousand emotes.
    public static let defaultLimit = 200 * 1024 * 1024
    /// Prefetch keeps at most this many URLs waiting; more are dropped (the next look fetches them).
    static let queueMax = 4000
    static let prefetchWidth = 4

    public typealias Fetch = @Sendable (URL) async throws -> Data

    private let dir: URL
    /// Durable offline folder for pinned favourite-stream and global 7TV emote files (never LRU-trimmed by `trim()`,
    /// excluded from iCloud backup). Nil in isolated tests unless provided.
    private let pinnedDir: URL?
    private let limit: Int
    private let fetch: Fetch
    /// Thread-safe on its own; read synchronously by `memoryData(for:)`.
    nonisolated(unsafe) private let memory: NSCache<NSURL, NSData>

    private var flights: [URL: Task<Data?, Never>] = [:]
    /// Bytes on disk; measured on first need.
    private var total: Int?
    private var queue: [URL] = []
    private var queued: Set<URL> = []
    private var workers = 0
    /// Prefetch fetches that failed in a row; at `prefetchGiveUp` the waiting queue is dropped (offline, or 7TV's CDN down),
    /// so a dead network is not tried four thousand times. The next look queues them again.
    private var failuresInARow = 0
    static let prefetchGiveUp = 8

    public init(
        directory: URL? = nil,
        pinnedDirectory: URL? = nil,
        limit: Int = EmoteCache.defaultLimit,
        fetch: Fetch? = nil
    ) {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first ?? FileManager.default.temporaryDirectory
        dir = directory ?? caches.appendingPathComponent("cobalt-emotes", isDirectory: true)
        pinnedDir = pinnedDirectory
        self.limit = limit
        self.fetch = fetch ?? EmoteCache.networkFetch
        let memory = NSCache<NSURL, NSData>()
        memory.totalCostLimit = 32 * 1024 * 1024
        memory.countLimit = 600
        self.memory = memory
    }

    /// Plain HTTPS, no `URLCache` (this cache is the copy on disk), 20 s a request; anything but a 2xx is a failure.
    static let networkFetch: Fetch = { url in
        let (data, response) = try await session.data(from: url)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw URLError(.badServerResponse)
        }
        return data
    }

    private static let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 20
        config.waitsForConnectivity = false
        return URLSession(configuration: config)
    }()

    // MARK: reading

    nonisolated public func memoryData(for url: URL) -> Data? {
        memory.object(forKey: url as NSURL) as Data?
    }

    /// Lets go of the copies held in memory; the files on disk stay, and the next look reads them back. Synchronous (the
    /// NSCache is thread safe), so a purge never waits on the actor behind a fetch.
    nonisolated public func purgeMemory() {
        memory.removeAllObjects()
    }

    /// The picture's bytes: memory, durable pinned offline folder, LRU cache disk, else one network fetch shared by
    /// every caller. `nil` when it cannot be had.
    public func data(for url: URL) async -> Data? {
        if let hit = memoryData(for: url) { return hit }
        if let hit = readPinnedDisk(url) {
            remember(hit, url)
            return hit
        }
        if let hit = readDisk(url) {
            remember(hit, url)
            return hit
        }
        return await download(url)
    }

    /// The picture is on this device (memory, pinned offline folder, or LRU cache disk).
    public func has(_ url: URL) -> Bool {
        memoryData(for: url) != nil || hasPinned(url) || FileManager.default.fileExists(atPath: path(url).path)
    }

    /// The picture is stored durably in the pinned offline folder (immune to LRU cache eviction).
    public func hasPinned(_ url: URL) -> Bool {
        guard let file = pinnedPath(url) else { return false }
        return FileManager.default.fileExists(atPath: file.path)
    }

    private func fetchSingleFlight(_ url: URL) async -> Data? {
        if let flight = flights[url] { return await flight.value }
        let fetch = self.fetch
        // an empty body is a failure for every caller waiting on it, not only the one that writes
        let flight = Task<Data?, Never> {
            guard let data = try? await fetch(url), !data.isEmpty else { return nil }
            return data
        }
        flights[url] = flight
        let data = await flight.value
        flights[url] = nil
        return data
    }

    private func download(_ url: URL) async -> Data? {
        guard let data = await fetchSingleFlight(url) else { return nil }
        remember(data, url)
        writeDisk(data, url)
        return data
    }

    private func remember(_ data: Data, _ url: URL) {
        memory.setObject(data as NSData, forKey: url as NSURL, cost: data.count)
    }

    // MARK: pinned offline emotes (favourite streams & global set)

    /// Ensures `url` is stored in the durable `pinnedDir` (promoting from memory or LRU disk with zero network if
    /// already cached). Returns `true` when the bytes are on pinned disk.
    @discardableResult
    public func pin(_ url: URL) async -> Bool {
        MainThreadGuard.assertOffMain()
        guard pinnedDir != nil else { return false }
        if hasPinned(url) { return true }
        if let existing = memoryData(for: url) ?? readDisk(url) {
            return writePinnedDisk(existing, url)
        }
        guard let data = await fetchSingleFlight(url) else { return false }
        remember(data, url)
        return writePinnedDisk(data, url)
    }

    /// Pins a batch of emote URLs into `pinnedDir` in order (callers should place animated emotes first so they are
    /// ready immediately), skipping already-pinned URLs and downloading missing ones with bounded concurrency.
    public func pinBatch(
        _ urls: [URL],
        concurrency: Int = 4,
        onProgress: (@Sendable (Int, Int) async -> Void)? = nil
    ) async -> (cached: Int, failed: Int) {
        MainThreadGuard.assertOffMain()
        guard pinnedDir != nil else { return (0, urls.count) }
        var unique: [URL] = []
        var seen = Set<URL>()
        unique.reserveCapacity(urls.count)
        for url in urls where seen.insert(url).inserted {
            unique.append(url)
        }
        let totalCount = unique.count
        guard totalCount > 0 else { return (0, 0) }

        var missing: [URL] = []
        var cachedCount = 0
        for url in unique {
            if hasPinned(url) {
                cachedCount += 1
            } else if let existing = memoryData(for: url) ?? readDisk(url), writePinnedDisk(existing, url) {
                cachedCount += 1
            } else {
                missing.append(url)
            }
        }
        if let onProgress {
            await onProgress(cachedCount, totalCount)
        }
        guard !missing.isEmpty else { return (cachedCount, 0) }

        let width = max(1, min(concurrency, missing.count))
        var failedCount = 0
        var nextIndex = 0
        var lastReported = cachedCount

        await withTaskGroup(of: Bool.self) { group in
            for _ in 0..<width {
                guard nextIndex < missing.count, !Task.isCancelled else { break }
                let url = missing[nextIndex]
                nextIndex += 1
                group.addTask { [self] in
                    await self.pin(url)
                }
            }

            while let ok = await group.next() {
                if ok {
                    cachedCount += 1
                } else {
                    failedCount += 1
                }
                if let onProgress, (cachedCount - lastReported >= 4 || cachedCount + failedCount == totalCount) {
                    lastReported = cachedCount
                    await onProgress(cachedCount, totalCount)
                }
                if !Task.isCancelled, nextIndex < missing.count {
                    let url = missing[nextIndex]
                    nextIndex += 1
                    group.addTask { [self] in
                        await self.pin(url)
                    }
                }
            }
        }
        if let onProgress, lastReported != cachedCount {
            await onProgress(cachedCount, totalCount)
        }
        return (cachedCount, failedCount)
    }

    /// Pre-loads already-cached emote bytes from disk into the synchronous `NSCache` memory layer (up to `maxBytes`),
    /// so animated emotes in an open stream start playing with zero disk or actor latency.
    public func warmMemory(_ urls: [URL], maxBytes: Int = 12 * 1024 * 1024) {
        MainThreadGuard.assertOffMain()
        guard maxBytes > 0 else { return }
        var loaded = 0
        for url in urls {
            guard !Task.isCancelled, loaded < maxBytes else { break }
            if memoryData(for: url) != nil { continue }
            guard let data = readPinnedDisk(url) ?? readDisk(url) else { continue }
            remember(data, url)
            loaded += data.count
        }
    }

    /// Total bytes stored in `pinnedDir` for the given emote URLs.
    public func pinnedDiskBytes(for urls: [URL]) -> Int64 {
        MainThreadGuard.assertOffMain()
        guard pinnedDir != nil else { return 0 }
        var seen = Set<String>()
        var bytes: Int64 = 0
        for url in urls {
            let name = fileName(url)
            guard seen.insert(name).inserted, let file = pinnedPath(url) else { continue }
            if let size = (try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize {
                bytes += Int64(size)
            }
        }
        return bytes
    }

    /// Total bytes stored across all files in `pinnedDir`.
    public func totalPinnedDiskBytes() -> Int64 {
        MainThreadGuard.assertOffMain()
        guard let pinnedDir else { return 0 }
        let keys: Set<URLResourceKey> = [.fileSizeKey]
        let files = (try? FileManager.default.contentsOfDirectory(at: pinnedDir, includingPropertiesForKeys: Array(keys))) ?? []
        var bytes: Int64 = 0
        for file in files where file.pathExtension == "emote" {
            if let size = (try? file.resourceValues(forKeys: keys))?.fileSize {
                bytes += Int64(size)
            }
        }
        return bytes
    }

    /// Removes pinned files in `pinnedDir` that are no longer referenced by `keeping`, returning remaining bytes.
    @discardableResult
    public func prunePinned(keeping urls: Set<URL>) -> Int64 {
        MainThreadGuard.assertOffMain()
        guard let pinnedDir else { return 0 }
        let keepNames = Set(urls.map { fileName($0) })
        let keys: Set<URLResourceKey> = [.fileSizeKey]
        let files = (try? FileManager.default.contentsOfDirectory(at: pinnedDir, includingPropertiesForKeys: Array(keys))) ?? []
        var remaining: Int64 = 0
        for file in files where file.pathExtension == "emote" {
            if !keepNames.contains(file.lastPathComponent) {
                try? FileManager.default.removeItem(at: file)
            } else if let size = (try? file.resourceValues(forKeys: keys))?.fileSize {
                remaining += Int64(size)
            }
        }
        return remaining
    }

    // MARK: prefetch

    /// Fetches these onto the disk in the background (what is already there is skipped). Never throws, never blocks.
    /// The shared cache does nothing here under test, so a test of the client never reaches 7TV's CDN.
    public func prefetch(_ urls: [URL]) {
        if self === EmoteCache.shared, RunningTests.now { return }
        if ProcessInfo.processInfo.isLowPowerModeEnabled { return }
        let thermal = ProcessInfo.processInfo.thermalState
        if thermal == .serious || thermal == .critical { return }
        for url in urls where !queued.contains(url) && queue.count < Self.queueMax {
            queued.insert(url)
            queue.append(url)
        }
        while workers < Self.prefetchWidth, !queue.isEmpty {
            workers += 1
            Task(priority: .utility) { await self.drain() }
        }
    }

    private func drain() async {
        while !queue.isEmpty {
            if ProcessInfo.processInfo.isLowPowerModeEnabled {
                queue.removeAll()
                queued.removeAll()
                break
            }
            let url = queue.removeFirst()
            queued.remove(url)
            if has(url) { continue }
            if await download(url) == nil {
                failuresInARow += 1
                if failuresInARow >= Self.prefetchGiveUp {
                    queue.removeAll()
                    queued.removeAll()
                }
            } else {
                failuresInARow = 0
            }
        }
        workers -= 1
    }

    /// The prefetch queue is empty and nothing is fetching (tests).
    public var isIdle: Bool { queue.isEmpty && workers == 0 && flights.isEmpty }

    // MARK: disk

    private func fileName(_ url: URL) -> String {
        let digest = SHA256.hash(data: Data(url.absoluteString.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
        return digest + ".emote"
    }

    func path(_ url: URL) -> URL {
        dir.appendingPathComponent(fileName(url))
    }

    func pinnedPath(_ url: URL) -> URL? {
        pinnedDir?.appendingPathComponent(fileName(url))
    }

    private func readPinnedDisk(_ url: URL) -> Data? {
        guard let file = pinnedPath(url), let data = try? Data(contentsOf: file), !data.isEmpty else { return nil }
        return data
    }

    @discardableResult
    private func writePinnedDisk(_ data: Data, _ url: URL) -> Bool {
        guard var pinnedDir, let file = pinnedPath(url) else { return false }
        let fm = FileManager.default
        if !fm.fileExists(atPath: pinnedDir.path) {
            try? fm.createDirectory(at: pinnedDir, withIntermediateDirectories: true)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? pinnedDir.setResourceValues(values)
        }
        return (try? data.write(to: file, options: .atomic)) != nil
    }

    private func readDisk(_ url: URL) -> Data? {
        let file = path(url)
        guard let data = try? Data(contentsOf: file), !data.isEmpty else { return nil }
        // Only touch mtime once per day so cache hits don't generate flash metadata writes on every emote render.
        let now = Date()
        let mtime = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        if mtime == nil || now.timeIntervalSince(mtime!) > 86_400 {
            try? FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: file.path)
        }
        return data
    }

    private func writeDisk(_ data: Data, _ url: URL) {
        let fm = FileManager.default
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = path(url)
        // measured before this write, so a file already there is replaced in the sum, not added to it
        let before = total ?? measure()
        let replaced = (try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
        guard (try? data.write(to: file, options: .atomic)) != nil else { return }
        let now = max(0, before - replaced) + data.count
        total = now
        if now > limit { trim() }
    }

    private func entries() -> [(url: URL, size: Int, used: Date)] {
        let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey]
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: keys)) ?? []
        return files.compactMap { file in
            // the atomic write's temporary files are not entries
            guard file.pathExtension == "emote", let values = try? file.resourceValues(forKeys: Set(keys)) else { return nil }
            return (file, values.fileSize ?? 0, values.contentModificationDate ?? .distantPast)
        }
    }

    private func measure() -> Int { entries().reduce(0) { $0 + $1.size } }

    /// Deletes the least recently used files until the folder is at 80% of the cap.
    private func trim() {
        var sum = 0
        let all = entries().sorted { $0.used < $1.used }
        sum = all.reduce(0) { $0 + $1.size }
        let target = limit * 4 / 5
        for entry in all where sum > target {
            if (try? FileManager.default.removeItem(at: entry.url)) != nil { sum -= entry.size }
        }
        total = sum
    }

    /// Bytes on disk now.
    public func diskBytes() -> Int {
        let sum = measure()
        total = sum
        return sum
    }

    /// Forgets everything (memory and disk).
    public func clear() {
        memory.removeAllObjects()
        try? FileManager.default.removeItem(at: dir)
        total = 0
    }
}

/// The last answer of each 7TV read (`GET /7tv`, a channel's sets, a set's pages), kept on disk so the 7tv tab still shows
/// the owner's account, sets and emotes when the server cannot be reached (APP-API-CONTRACT 57.13). Only a 2xx answer is
/// kept; it is read back only when the request fails for lack of network. Keyed by the full URL (server, path and query)
/// and by the key the request was signed with (`scope`), so another server or another sign-in never sees these. Forgotten
/// when the server says no account is linked and when the account is linked or unlinked. At most `maxFiles` files and
/// `maxBytes`; the least recently used go first (a set searched with many different words does not pile up).
///
/// A value, not a global: the live client holds `.standard`, which keeps nothing while tests run; a test passes its own
/// folder.
public struct SevenTvAnswerCache: Sendable {
    /// Where the answers live; nil keeps nothing.
    let directory: URL?
    static let maxFiles = 400
    static let maxBytes = 24 * 1024 * 1024

    init(directory: URL?) { self.directory = directory }

    /// `Caches/cobalt-7tv-answers`; nothing at all in a test run (so a stubbed server never reads another test's answer).
    public static let standard: SevenTvAnswerCache = {
        if RunningTests.now { return SevenTvAnswerCache(directory: nil) }
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first ?? FileManager.default.temporaryDirectory
        return SevenTvAnswerCache(directory: caches.appendingPathComponent("cobalt-7tv-answers", isDirectory: true))
    }()

    /// The key the request was signed with, reduced to a short fingerprint (the key itself is never written anywhere).
    static func scope(of request: URLRequest) -> String {
        guard let auth = request.value(forHTTPHeaderField: "Authorization") else { return "" }
        return SHA256.hash(data: Data(auth.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    func file(for url: URL, scope: String) -> URL? {
        guard let directory else { return nil }
        let digest = SHA256.hash(data: Data("\(scope)\n\(url.absoluteString)".utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent(digest + ".json")
    }

    func save(_ data: Data, for url: URL?, scope: String) {
        guard let url, let directory, let file = file(for: url, scope: scope) else { return }
        let fm = FileManager.default
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
        guard (try? data.write(to: file, options: .atomic)) != nil else { return }
        trim()
    }

    func load(for url: URL?, scope: String) -> Data? {
        guard let url, let file = file(for: url, scope: scope), let data = try? Data(contentsOf: file), !data.isEmpty else { return nil }
        // used now: the trim keeps it over older ones
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: file.path)
        return data
    }

    func clear() {
        guard let directory else { return }
        try? FileManager.default.removeItem(at: directory)
    }

    /// Past the file or byte cap: the least recently used go until 80% of both are left.
    private func trim() {
        guard let directory else { return }
        let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey]
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys)) ?? []
        var entries: [(url: URL, size: Int, used: Date)] = files.compactMap { file in
            guard file.pathExtension == "json", let values = try? file.resourceValues(forKeys: Set(keys)) else { return nil }
            return (file, values.fileSize ?? 0, values.contentModificationDate ?? .distantPast)
        }
        var bytes = entries.reduce(0) { $0 + $1.size }
        guard entries.count > Self.maxFiles || bytes > Self.maxBytes else { return }
        entries.sort { $0.used < $1.used }
        var count = entries.count
        for entry in entries where count > Self.maxFiles * 4 / 5 || bytes > Self.maxBytes * 4 / 5 {
            if (try? FileManager.default.removeItem(at: entry.url)) != nil {
                count -= 1
                bytes -= entry.size
            }
        }
    }
}

/// This process is a test run (`swift test` or an Xcode test host).
enum RunningTests {
    static let now: Bool = {
        let info = ProcessInfo.processInfo
        return info.environment["XCTestConfigurationFilePath"] != nil || info.environment["XCTestBundlePath"] != nil
            || info.processName.lowercased().contains("xctest") || info.processName.contains("swiftpm-testing-helper") || NSClassFromString("XCTestCase") != nil
    }()
}
