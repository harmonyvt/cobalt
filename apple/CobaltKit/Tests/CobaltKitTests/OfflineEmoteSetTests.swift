import Foundation
import Synchronization
import Testing
@testable import CobaltKit

// Offline 7TV emote sets, favourite streams, durable pinned EmoteCache storage, and SharedEmoteAnimationHub.

private func makeTempDir(_ prefix: String) -> URL {
    FileManager.default.temporaryDirectory
        .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
}

private final class CallLog: Sendable {
    private let items = Mutex<[URL]>([])
    var all: [URL] { items.withLock { $0 } }
    func append(_ url: URL) { items.withLock { $0.append(url) } }
}

private final class OfflineEmoteStubProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var handler: (@Sendable (URLRequest, Data?) -> (Int, Data))?

    static func setHandler(_ block: (@Sendable (URLRequest, Data?) -> (Int, Data))?) {
        lock.lock()
        handler = block
        lock.unlock()
    }

    static func makeSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [OfflineEmoteStubProtocol.self]
        return URLSession(configuration: config)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        let block = Self.handler
        Self.lock.unlock()

        let body = request.httpBody ?? Self.readBodyStream(request.httpBodyStream)
        let (status, data) = block?(request, body) ?? (404, Data())
        let response = HTTPURLResponse(
            url: request.url ?? URL(string: "https://example.com")!,
            statusCode: status,
            httpVersion: nil,
            headerFields: ["Content-Type": "application/json"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    private static func readBodyStream(_ stream: InputStream?) -> Data? {
        guard let stream else { return nil }
        stream.open()
        defer { stream.close() }
        var out = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let n = stream.read(&buf, maxLength: buf.count)
            if n <= 0 { break }
            out.append(buf, count: n)
        }
        return out
    }
}

@Suite struct EmoteCachePinnedTests {
    private func emoteURL(_ name: String) -> URL {
        URL(string: "https://cdn.7tv.app/emote/\(name)/2x.webp")!
    }

    @Test func pinnedEmotesSurviveLRUTrimAndPromoteWithoutRefetching() async throws {
        let root = makeTempDir("emote-pinned")
        defer { try? FileManager.default.removeItem(at: root) }
        let lruDir = root.appendingPathComponent("lru", isDirectory: true)
        let pinDir = root.appendingPathComponent("pinned", isDirectory: true)
        let log = CallLog()

        let cache = EmoteCache(
            directory: lruDir,
            pinnedDirectory: pinDir,
            limit: 600,
            fetch: { url in
                log.append(url)
                return Data(repeating: 9, count: 300)
            }
        )

        // Fetch emote "a" into LRU cache, then pin it -> should promote from memory/LRU with zero extra fetch
        _ = await cache.data(for: emoteURL("a"))
        #expect(log.all == [emoteURL("a")])
        #expect(await cache.pin(emoteURL("a")))
        #expect(log.all == [emoteURL("a")])
        #expect(await cache.hasPinned(emoteURL("a")))

        // Overflow the LRU cache with other emotes so "a" gets trimmed from LRU
        for name in ["b", "c", "d"] {
            try await Task.sleep(for: .milliseconds(15))
            _ = await cache.data(for: emoteURL(name))
        }

        // Fresh launch offline: pinned emote "a" still reads back from pinnedDir and warms memory synchronously
        let offline = EmoteCache(
            directory: lruDir,
            pinnedDirectory: pinDir,
            limit: 600,
            fetch: { _ in throw URLError(.notConnectedToInternet) }
        )
        #expect(await offline.hasPinned(emoteURL("a")))
        #expect(offline.memoryData(for: emoteURL("a")) == nil)
        await offline.warmMemory([emoteURL("a")])
        #expect(offline.memoryData(for: emoteURL("a"))?.count == 300)
        #expect(await offline.data(for: emoteURL("a"))?.count == 300)

        // Pruning with empty keep set removes orphaned pinned files
        let remaining = await offline.prunePinned(keeping: [])
        #expect(remaining == 0)
        #expect(await !offline.hasPinned(emoteURL("a")))
    }

    @Test func pinBatchOrdersAnimatedFirstAndSkipsExisting() async throws {
        let root = makeTempDir("emote-pinbatch")
        defer { try? FileManager.default.removeItem(at: root) }
        let log = CallLog()
        let cache = EmoteCache(
            directory: root.appendingPathComponent("lru", isDirectory: true),
            pinnedDirectory: root.appendingPathComponent("pinned", isDirectory: true),
            fetch: { url in
                log.append(url)
                return Data(url.absoluteString.utf8)
            }
        )

        let a = emoteURL("anim1")
        let b = emoteURL("still1")
        _ = await cache.pin(a)
        let result = await cache.pinBatch([a, b, a], concurrency: 2)
        #expect(result.cached == 2)
        #expect(result.failed == 0)
        #expect(log.all == [a, b])
        #expect(await cache.pinnedDiskBytes(for: [a, b]) == Int64(a.absoluteString.utf8.count + b.absoluteString.utf8.count))
    }
}

@MainActor @Suite struct SharedEmoteAnimationHubTests {
    @Test func duplicateEmotesShareOneMotionBudgetSlot() {
        let budget = MotionBudget(limit: 2, watchPower: false)
        let dir = makeTempDir("shared-anim")
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = EmoteCache(directory: dir, fetch: { _ in throw URLError(.notConnectedToInternet) })
        let hub = SharedEmoteAnimationHub(budget: budget, emotes: cache)

        let catJAM = URL(string: "https://cdn.7tv.app/emote/catJAM/2x.webp")!
        let kekw = URL(string: "https://cdn.7tv.app/emote/KEKW/2x.webp")!
        let pog = URL(string: "https://cdn.7tv.app/emote/Pog/2x.webp")!

        // 5 visible copies of catJAM consume only 1 MotionBudget slot
        let leases = (0..<5).map { _ in EmoteAnimationLease(hub: hub) }
        for lease in leases {
            lease.update(url: catJAM, maxPixel: 84, want: true)
        }
        #expect(hub.activeEntryCount == 1)
        #expect(budget.playingCount == 1)
        #expect(leases[0].active === leases[4].active)
        #expect(leases[0].active?.isGranted == true)

        // A second distinct emote (KEKW) takes the 2nd slot; a third (Pog) waits
        let kekwLease = EmoteAnimationLease(hub: hub)
        let pogLease = EmoteAnimationLease(hub: hub)
        kekwLease.update(url: kekw, maxPixel: 84, want: true)
        pogLease.update(url: pog, maxPixel: 84, want: true)
        #expect(hub.activeEntryCount == 3)
        #expect(budget.playingCount == 2)
        #expect(kekwLease.active?.isGranted == true)
        #expect(pogLease.active?.isGranted == false)

        // Releasing 4 of 5 catJAM copies keeps catJAM playing; releasing the 5th promotes Pog
        for i in 0..<4 { leases[i].release() }
        #expect(hub.activeEntryCount == 3)
        #expect(pogLease.active?.isGranted == false)

        leases[4].release()
        #expect(hub.activeEntryCount == 2)
        #expect(budget.playingCount == 2)
        #expect(pogLease.active?.isGranted == true)

        kekwLease.release()
        pogLease.release()
        #expect(hub.activeEntryCount == 0)
        #expect(budget.playingCount == 0)
    }
}

@Suite(.serialized)
struct OfflineEmoteSetEngineTests {
    @Test func favouriteSyncsChannelAndGlobalSetsPersistsOfflineAndPrunesOnRemoval() async throws {
        defer { OfflineEmoteStubProtocol.setHandler(nil) }
        let root = makeTempDir("offline-sets")
        defer { try? FileManager.default.removeItem(at: root) }

        OfflineEmoteStubProtocol.setHandler { req, body in
            let url = req.url?.absoluteString ?? ""
            if req.url?.host() == "gql.twitch.tv" {
                let text = body.map { String(decoding: $0, as: UTF8.self) } ?? ""
                if text.contains("caedrel") {
                    return (200, Data(#"{"data":{"user":{"id":"99001","broadcastBadges":[]}}}"#.utf8))
                }
                if text.contains("xqc") {
                    return (200, Data(#"{"data":{"user":{"id":"99002","broadcastBadges":[]}}}"#.utf8))
                }
            }
            if url == "https://7tv.io/v3/emote-sets/global" {
                return (200, Data("""
                {"id":"global","name":"Global","emotes":[
                  {"id":"g1","name":"EZ","flags":0,"data":{"id":"g1","animated":false,"host":{"url":"//cdn.7tv.app/emote/g1","files":[{"name":"2x.webp","width":64,"height":64,"format":"WEBP"}]}}}
                ]}
                """.utf8))
            }
            if url == "https://7tv.io/v3/users/twitch/99001" {
                return (200, Data("""
                {"id":"u1","emote_set":{"id":"set-caedrel","name":"Caedrel Set","emotes":[
                  {"id":"e-anim","name":"catJAM","flags":0,"data":{"id":"e-anim","animated":true,"host":{"url":"//cdn.7tv.app/emote/e-anim","files":[{"name":"2x.webp","width":64,"height":64,"format":"WEBP"}]}}},
                  {"id":"e-shared","name":"SharedEmote","flags":0,"data":{"id":"e-shared","animated":true,"host":{"url":"//cdn.7tv.app/emote/e-shared","files":[{"name":"2x.webp","width":64,"height":64,"format":"WEBP"}]}}}
                ]}}
                """.utf8))
            }
            if url == "https://7tv.io/v3/users/twitch/99002" {
                return (200, Data("""
                {"id":"u2","emote_set":{"id":"set-xqc","name":"xQc Set","emotes":[
                  {"id":"e-shared","name":"SharedEmote","flags":0,"data":{"id":"e-shared","animated":true,"host":{"url":"//cdn.7tv.app/emote/e-shared","files":[{"name":"2x.webp","width":64,"height":64,"format":"WEBP"}]}}}
                ]}}
                """.utf8))
            }
            return (404, Data())
        }

        let fetched = CallLog()
        let cache = EmoteCache(
            directory: root.appendingPathComponent("lru", isDirectory: true),
            pinnedDirectory: root.appendingPathComponent("files", isDirectory: true),
            fetch: { url in
                fetched.append(url)
                return Data("webp-\(url.lastPathComponent)".utf8)
            }
        )
        let engine = OfflineEmoteSetEngine(
            directory: root,
            emoteCache: cache,
            session: OfflineEmoteStubProtocol.makeSession()
        )

        _ = await engine.addFavorite(channel: "Caedrel", syncImmediately: false)
        let snap1 = await engine.syncChannel("caedrel", force: true)
        let fav1 = try #require(snap1.favorite(for: "caedrel"))
        #expect(fav1.platformUserID == "99001")
        #expect(fav1.emoteSetID == "set-caedrel")
        #expect(fav1.emoteCount == 2)
        #expect(fav1.cachedEmoteCount == 2)
        #expect(fav1.animatedEmoteCount == 2)
        #expect(fav1.isFullyCached)
        #expect(snap1.globalEmoteCount == 1)

        // Add second favourite that shares "e-shared"
        _ = await engine.addFavorite(channel: "xqc", syncImmediately: false)
        _ = await engine.syncChannel("xqc", force: true)

        // Fresh engine instance (simulated app relaunch offline) reads persisted favourites & sets from disk
        let relaunched = OfflineEmoteSetEngine(
            directory: root,
            emoteCache: cache,
            session: OfflineEmoteStubProtocol.makeSession()
        )
        let booted = await relaunched.boot()
        #expect(booted.favorites.map(\.channel) == ["caedrel", "xqc"])
        let cachedCaedrel = try #require(await relaunched.cachedChannelEmotes(for: "caedrel"))
        #expect(cachedCaedrel.setID == "set-caedrel")
        #expect(cachedCaedrel.emotes["catJAM"]?.animated == true)
        let cachedGlobal = try #require(await relaunched.cachedGlobalEmotes())
        #expect(cachedGlobal["EZ"] != nil)

        // TwitchChatEngine immediately resolves 7TV emotes from offline disk cache before IRC/network finishes
        let chat = TwitchChatEngine(
            channel: "caedrel",
            credentials: nil,
            session: OfflineEmoteStubProtocol.makeSession(),
            offlineEmotes: relaunched,
            emoteCache: cache
        )
        defer { Task { await chat.stop() } }
        await chat.loadCachedOfflineEmotesForTesting()
        await chat.ingestIRCForTesting("@display-name=Viewer;id=m1 :viewer!viewer@viewer.tmi.twitch.tv PRIVMSG #caedrel :vibing catJAM EZ")
        let fragments = try #require(await chat.currentSnapshot().lines.first?.fragments)
        #expect(fragments.contains { if case .emote(let e) = $0 { return e.name == "catJAM" }; return false })
        #expect(fragments.contains { if case .emote(let e) = $0 { return e.name == "EZ" }; return false })

        // Removing caedrel prunes "e-anim" (unique to caedrel) while preserving "e-shared" (still needed by xqc)
        let afterRemove = await relaunched.removeFavorite("caedrel")
        #expect(!afterRemove.isFavorite("caedrel"))
        #expect(afterRemove.isFavorite("xqc"))
        #expect(await !cache.hasPinned(URL(string: "https://cdn.7tv.app/emote/e-anim/2x.webp")!))
        #expect(await cache.hasPinned(URL(string: "https://cdn.7tv.app/emote/e-shared/2x.webp")!))
    }

    @Test func liveEmoteSetUpdatePersistsToFavouritedChannel() async throws {
        let root = makeTempDir("offline-live-update")
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = EmoteCache(
            directory: root.appendingPathComponent("lru", isDirectory: true),
            pinnedDirectory: root.appendingPathComponent("files", isDirectory: true),
            fetch: { url in Data(url.absoluteString.utf8) }
        )
        let engine = OfflineEmoteSetEngine(directory: root, emoteCache: cache)
        _ = await engine.addFavorite(channel: "capy", syncImmediately: false)

        let e1 = ChatEmote(
            id: "e1",
            name: "CapyJam",
            url: URL(string: "https://cdn.7tv.app/emote/e1/2x.webp")!,
            animated: true,
            source: .sevenTv
        )
        await engine.applyLiveChannelEmotes(
            channel: "capy",
            platformUserID: "42",
            emoteSetID: "set1",
            emoteSetName: "Main",
            emotes: ["CapyJam": e1]
        )

        let snap = await engine.currentSnapshot()
        let fav = try #require(snap.favorite(for: "capy"))
        #expect(fav.emoteCount == 1)
        #expect(fav.cachedEmoteCount == 1)
        #expect(fav.animatedEmoteCount == 1)
        #expect(await cache.hasPinned(e1.url))

        // Low Power Mode skips non-forced background sync
        await engine.setLowPowerMode(true)
        let lpmSnap = await engine.syncAllFavorites(force: false, staleAfter: 0)
        #expect(lpmSnap.syncingChannels.isEmpty)
    }

    @Test func syncJobTracksCompletionFailureAndDismiss() async throws {
        defer { OfflineEmoteStubProtocol.setHandler(nil) }
        let root = makeTempDir("offline-sync-job-lifecycle")
        defer { try? FileManager.default.removeItem(at: root) }

        OfflineEmoteStubProtocol.setHandler { req, _ in
            let url = req.url?.absoluteString ?? ""
            if url == "https://7tv.io/v3/emote-sets/global" {
                return (200, Data(#"{"id":"global","name":"Global","emotes":[]}"#.utf8))
            }
            if url == "https://7tv.io/v3/users/twitch/777" {
                return (200, Data("""
                {"id":"u777","emote_set":{"id":"set-777","name":"Set","emotes":[
                  {"id":"e1","name":"CapySpin","flags":0,"data":{"id":"e1","animated":true,"host":{"url":"//cdn.7tv.app/emote/e1","files":[{"name":"2x.webp","width":64,"height":64,"format":"WEBP"}]}}}
                ]}}
                """.utf8))
            }
            return (500, Data())
        }

        let cache = EmoteCache(
            directory: root.appendingPathComponent("lru", isDirectory: true),
            pinnedDirectory: root.appendingPathComponent("files", isDirectory: true),
            fetch: { url in Data("bytes-\(url.lastPathComponent)".utf8) }
        )
        let engine = OfflineEmoteSetEngine(
            directory: root,
            emoteCache: cache,
            session: OfflineEmoteStubProtocol.makeSession()
        )

        // Successful sync publishes a .done EmoteSyncJob
        _ = await engine.addFavorite(channel: "goodchan", displayName: "GoodChan", platformUserID: "777", syncImmediately: false)
        let doneSnap = await engine.syncChannel("goodchan", force: true)
        let doneJob = try #require(doneSnap.syncJobs.first { $0.channel == "goodchan" })
        if case .done(let count, let animated, _) = doneJob.state {
            #expect(count == 1)
            #expect(animated == 1)
        } else {
            Issue.record("expected .done sync job, got \(doneJob.state)")
        }

        // Dismiss clears settled job
        let dismissedSnap = await engine.dismissSyncJob("goodchan")
        #expect(dismissedSnap.syncJobs.isEmpty)

        // Failed 7TV fetch publishes a .failed EmoteSyncJob
        _ = await engine.addFavorite(channel: "badchan", displayName: "BadChan", platformUserID: "888", syncImmediately: false)
        let failSnap = await engine.syncChannel("badchan", force: true)
        let failJob = try #require(failSnap.syncJobs.first { $0.channel == "badchan" })
        if case .failed(let message, _) = failJob.state {
            #expect(message == "could not reach 7tv")
        } else {
            Issue.record("expected .failed sync job, got \(failJob.state)")
        }
    }

    @Test func globalEmotesSyncCacheOfflineWithoutFavoritesAndSurviveLastFavoriteRemoval() async throws {
        defer { OfflineEmoteStubProtocol.setHandler(nil) }
        let root = makeTempDir("offline-global-standalone")
        defer { try? FileManager.default.removeItem(at: root) }

        OfflineEmoteStubProtocol.setHandler { req, _ in
            let url = req.url?.absoluteString ?? ""
            if url == "https://7tv.io/v3/emote-sets/global" {
                return (200, Data("""
                {"id":"01JH0VF0VXCK1WM83GC8WFMCDR","name":"Christmas Global Emotes","emotes":[
                  {"id":"g1","name":"EZ","flags":0,"data":{"id":"g1","name":"EZ","flags":0,"animated":false,"host":{"url":"//cdn.7tv.app/emote/g1","files":[{"name":"2x.webp","width":64,"height":64,"format":"WEBP"}]}}},
                  {"id":"g2","name":"Clap","flags":0,"data":{"id":"g2","name":"Clap","flags":256,"animated":true,"host":{"url":"//cdn.7tv.app/emote/g2","files":[{"name":"2x.webp","width":64,"height":64,"format":"WEBP"}]}}},
                  {"id":"g3","name":"","flags":0,"data":{"id":"g3","name":"FallbackName","flags":0,"animated":false,"host":{"url":"//cdn.7tv.app/emote/g3","files":[{"name":"2x.webp","width":64,"height":64,"format":"WEBP"}]}}}
                ]}
                """.utf8))
            }
            if url == "https://7tv.io/v3/users/twitch/555" {
                return (200, Data("""
                {"id":"u555","emote_set":{"id":"set-555","name":"TempSet","emotes":[
                  {"id":"c1","name":"OnlyHere","flags":0,"data":{"id":"c1","animated":false,"host":{"url":"//cdn.7tv.app/emote/c1","files":[{"name":"2x.webp","width":64,"height":64,"format":"WEBP"}]}}}
                ]}}
                """.utf8))
            }
            return (404, Data())
        }

        let cache = EmoteCache(
            directory: root.appendingPathComponent("lru", isDirectory: true),
            pinnedDirectory: root.appendingPathComponent("files", isDirectory: true),
            fetch: { url in Data("webp-\(url.absoluteString)".utf8) }
        )
        let engine = OfflineEmoteSetEngine(
            directory: root,
            emoteCache: cache,
            session: OfflineEmoteStubProtocol.makeSession()
        )

        // With zero favourite streams, syncAllFavorites / syncGlobalEmotes still caches 7TV global emotes offline
        let snap = await engine.syncAllFavorites(force: true)
        #expect(snap.favorites.isEmpty)
        #expect(snap.globalSetName == "Christmas Global Emotes")
        #expect(snap.globalEmoteCount == 3)
        #expect(snap.globalCachedEmoteCount == 3)
        #expect(snap.globalAnimatedEmoteCount == 1)
        #expect(snap.globalDiskBytes > 0)
        #expect(snap.isGlobalFullyCached)
        #expect(!snap.isSyncingGlobal)

        let ezURL = URL(string: "https://cdn.7tv.app/emote/g1/2x.webp")!
        let clapURL = URL(string: "https://cdn.7tv.app/emote/g2/2x.webp")!
        #expect(await cache.hasPinned(ezURL))
        #expect(await cache.hasPinned(clapURL))

        // Cached set persists across relaunch with name fallback + zero-width flag preserved
        let relaunched = OfflineEmoteSetEngine(
            directory: root,
            emoteCache: cache,
            session: OfflineEmoteStubProtocol.makeSession()
        )
        let booted = await relaunched.boot()
        #expect(booted.globalSetName == "Christmas Global Emotes")
        #expect(booted.globalEmoteCount == 3)
        #expect(booted.globalAnimatedEmoteCount == 1)
        let set = try #require(await relaunched.cachedGlobalEmoteSet())
        #expect(set.emoteSetName == "Christmas Global Emotes")
        #expect(set.emoteMap["Clap"]?.zeroWidth == true)
        #expect(set.emoteMap["FallbackName"]?.id == "g3")

        // Adding then removing the sole favourite prunes channel-only files while KEEPING 7TV global files pinned
        _ = await relaunched.addFavorite(channel: "tempchan", displayName: "TempChan", platformUserID: "555", syncImmediately: false)
        _ = await relaunched.syncChannel("tempchan", force: true)
        let chanURL = URL(string: "https://cdn.7tv.app/emote/c1/2x.webp")!
        #expect(await cache.hasPinned(chanURL))

        _ = await relaunched.removeFavorite("tempchan")
        #expect(await !cache.hasPinned(chanURL))
        #expect(await cache.hasPinned(ezURL))
        #expect(await cache.hasPinned(clapURL))
    }

    @Test func kickChatParsesGlobalZeroWidthAndRefragmentsMessagesOnLateLoad() async throws {
        defer { OfflineEmoteStubProtocol.setHandler(nil) }
        let root = makeTempDir("kick-global-emotes")
        defer { try? FileManager.default.removeItem(at: root) }

        OfflineEmoteStubProtocol.setHandler { req, _ in
            if req.url?.absoluteString == "https://7tv.io/v3/emote-sets/global" {
                return (200, Data("""
                {"id":"global","name":"Global","emotes":[
                  {"id":"g1","name":"EZ","flags":0,"data":{"id":"g1","name":"EZ","flags":0,"animated":false,"host":{"url":"//cdn.7tv.app/emote/g1","files":[{"name":"2x.webp","width":64,"height":64,"format":"WEBP"}]}}},
                  {"id":"g2","name":"Clap","flags":0,"data":{"id":"g2","name":"Clap","flags":256,"animated":true,"host":{"url":"//cdn.7tv.app/emote/g2","files":[{"name":"2x.webp","width":64,"height":64,"format":"WEBP"}]}}}
                ]}
                """.utf8))
            }
            return (404, Data())
        }

        // KickChatParser preserves data.flags bit 256 even when top-level flags is 0
        let sampleJSON = Data("""
        {"id":"global","emotes":[
          {"id":"g2","name":"Clap","flags":0,"data":{"id":"g2","name":"Clap","flags":256,"animated":true,"host":{"url":"//cdn.7tv.app/emote/g2","files":[{"name":"2x.webp","width":64,"height":64,"format":"WEBP"}]}}}
        ]}
        """.utf8)
        let parsed = KickChatParser.parseSevenTvEmotes(sampleJSON, source: .sevenTvGlobal)
        #expect(parsed["Clap"]?.zeroWidth == true)
        #expect(parsed["Clap"]?.source == .sevenTvGlobal)

        // KickChatEngine re-fragments earlier lines when 7TV global emotes arrive and exposes them in emotes()
        let cache = EmoteCache(
            directory: root.appendingPathComponent("lru", isDirectory: true),
            pinnedDirectory: root.appendingPathComponent("files", isDirectory: true),
            fetch: { _ in Data("webp".utf8) }
        )
        let offline = OfflineEmoteSetEngine(directory: root, emoteCache: cache, session: OfflineEmoteStubProtocol.makeSession())
        let address = try #require(StreamAddress.parse("kick:xqc"))
        let engine = KickChatEngine(
            address: address,
            session: OfflineEmoteStubProtocol.makeSession(),
            assetCache: TwitchChatAssetCache(),
            offlineEmotes: offline,
            emoteCache: cache
        )
        defer { Task { await engine.stop() } }

        let frame = ##"{"event":"App\\Events\\ChatMessageEvent","data":{"id":"km1","content":"gg EZ Clap","created_at":"2026-12-11T00:00:00Z","sender":{"username":"Viewer","slug":"viewer","identity":{"color":"#FFFFFF"}}}}"##
        await engine.ingestFrameForTesting(frame)
        let before = await engine.currentSnapshotForTesting().lines.first?.fragments ?? []
        #expect(before == [.text("gg EZ Clap")])

        await engine.loadSevenTvEmotesForTesting(kickUserID: nil)
        let after = await engine.currentSnapshotForTesting().lines.first?.fragments ?? []
        #expect(after.contains {
            if case .stack(let base, let overlays) = $0 {
                return base.name == "EZ" && overlays.map(\.name) == ["Clap"]
            }
            return false
        })

        let list = await engine.emotes()
        #expect(list.sections.contains { $0.kind == .sevenTvGlobal && $0.emotes.count == 2 })
    }
}

// MARK: - Activity Pill, Activity Sheet & UnifiedQueue integration

@MainActor @Suite struct EmoteSyncActivityAndQueueTests {
    @Test func jobStatusProjectionAndStepperForEmoteSync() throws {
        let t0 = Date(timeIntervalSince1970: 1_000)
        let t1 = Date(timeIntervalSince1970: 1_005)

        // Fetching metadata (total == 0 -> indeterminate deviceCopy)
        let fetching = EmoteSyncJob(channel: "caedrel", displayName: "Caedrel", state: .syncing(cached: 0, total: 0), startedAt: t0, updatedAt: t1)
        let fetchingStatus = JobStatus(emoteSync: fetching, now: t1)
        #expect(fetchingStatus.id == "emote-sync:caedrel")
        #expect(fetchingStatus.kind == .emoteSync)
        #expect(fetchingStatus.isActive)
        #expect(fetchingStatus.fraction == nil)
        #expect(fetchingStatus.canCancel)
        #expect(fetchingStatus.steps.map(\.id) == [.queued, .device])
        #expect(fetchingStatus.steps.last?.state == .active)

        // Caching emotes (cached / total -> fraction + item count on .device step)
        let syncing = EmoteSyncJob(channel: "caedrel", displayName: "Caedrel", state: .syncing(cached: 25, total: 50), startedAt: t0, updatedAt: t1)
        let syncingStatus = JobStatus(emoteSync: syncing, now: t1)
        #expect(syncingStatus.isActive)
        #expect(syncingStatus.fraction == 0.5)
        #expect(syncingStatus.steps.last?.detail == .items(done: 25, total: 50, currentBytes: nil, currentTotal: nil))

        // Activity Pill shows 50% active when this is the sole running job
        let summary = ActivitySummary.build(pipelines: [], downloads: [syncingStatus], server: [], recent: [])
        let pill = ActivityPillState.resolve(.init(summary: summary, offline: false, sync: nil, waking: false))
        #expect(pill == .active(count: 1, fraction: 0.5))

        // Done -> settled with savedOnDevice receipt
        let done = EmoteSyncJob(channel: "caedrel", displayName: "Caedrel", state: .done(emoteCount: 50, animatedCount: 20, finishedAt: t1), startedAt: t0, updatedAt: t1)
        let doneStatus = JobStatus(emoteSync: done, now: t1)
        #expect(!doneStatus.isActive)
        #expect(!doneStatus.needsAttention)
        #expect(doneStatus.bucket == .settled)
        #expect(doneStatus.canDismiss)
        #expect(doneStatus.stage == .completed(cloudSaved: false, deviceCopy: .savedOnDevice))

        // Failed -> attention bucket + retryable + pill attention
        let failed = EmoteSyncJob(channel: "caedrel", displayName: "Caedrel", state: .failed(message: "could not reach 7tv", failedAt: t1), startedAt: t0, updatedAt: t1)
        let failedStatus = JobStatus(emoteSync: failed, now: t1)
        #expect(failedStatus.needsAttention)
        #expect(failedStatus.bucket == .attention)
        #expect(failedStatus.canRetry && failedStatus.canDismiss)
        let failSummary = ActivitySummary.build(pipelines: [], downloads: [failedStatus], server: [], recent: [])
        let failPill = ActivityPillState.resolve(.init(summary: failSummary, offline: false, sync: nil, waking: false))
        #expect(failPill == .attention(retries: 1, sync: false))
    }

    @Test func unifiedQueueBuildsAndExpiresEmoteSyncRows() throws {
        let t0 = Date(timeIntervalSince1970: 10_000)
        let tNow = t0.addingTimeInterval(30)
        let expiredAt = t0.addingTimeInterval(-UnifiedQueue.finishedLinger - 60)

        let syncing = EmoteSyncJob(channel: "caedrel", displayName: "Caedrel", state: .syncing(cached: 10, total: 40), startedAt: t0, updatedAt: tNow)
        let doneRecent = EmoteSyncJob(channel: "xqc", displayName: "xQc", state: .done(emoteCount: 120, animatedCount: 60, finishedAt: t0), startedAt: t0, updatedAt: t0)
        let doneExpired = EmoteSyncJob(channel: "old", displayName: "Old", state: .done(emoteCount: 10, animatedCount: 2, finishedAt: expiredAt), startedAt: expiredAt, updatedAt: expiredAt)
        let failed = EmoteSyncJob(channel: "kick:train", displayName: "Train", state: .failed(message: "could not reach 7tv", failedAt: t0), startedAt: t0, updatedAt: t0)

        let rows = UnifiedQueue.build(
            jobs: [],
            snapshot: nil,
            downloads: [],
            photos: .init(access: .notAsked, enabled: false),
            finished: [],
            now: tNow,
            emoteSyncs: [syncing, doneRecent, doneExpired, failed]
        )

        #expect(rows.map(\.id) == ["emote-sync:caedrel", "emote-sync:xqc", "emote-sync:kick:train"])

        let activeRow = try #require(rows.first { $0.id == "emote-sync:caedrel" })
        #expect(activeRow.section == .downloads)
        #expect(activeRow.actions == [.cancel])

        let finishedRow = try #require(rows.first { $0.id == "emote-sync:xqc" })
        #expect(finishedRow.section == .finished)
        #expect(finishedRow.actions == [.open, .dismiss])
        #expect(finishedRow.destination == .twitch)

        let failedRow = try #require(rows.first { $0.id == "emote-sync:kick:train" })
        #expect(failedRow.section == .failed)
        #expect(failedRow.actions == [.retry, .dismiss])

        let summary = UnifiedQueue.summary(of: rows)
        #expect(summary.running == 1)
        #expect(summary.finished == 1)
        #expect(summary.failed == 1)
    }
}

// MARK: - Cross-Device Favourites Sync (LWW + Tombstones)

@Suite struct CrossDeviceFavoritesSyncTests {
    @Test func mergeAddsRemovesAndRespectsNewerLocalWrites() async throws {
        let root = makeTempDir("fav-sync")
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = Mutex<Date>(Date(timeIntervalSince1970: 1_750_000_000))
        let cache = EmoteCache(
            directory: root.appendingPathComponent("lru", isDirectory: true),
            pinnedDirectory: root.appendingPathComponent("pinned", isDirectory: true)
        )
        let engine = OfflineEmoteSetEngine(
            directory: root.appendingPathComponent("sets", isDirectory: true),
            emoteCache: cache,
            now: { clock.withLock { $0 } }
        )

        // Device already has "caedrel" locally at t = 1_750_000_000s.
        _ = await engine.addFavorite(channel: "caedrel", displayName: "Caedrel", platformUserID: "92038375", syncImmediately: false)
        let exported = await engine.exportSyncRecords()
        #expect(exported.count == 1)
        #expect(exported[0].channel == "caedrel")
        #expect(exported[0].removed == false)
        #expect(exported[0].updatedAtMs == 1_750_000_000_000)

        // Remote has "xqc" (added earlier) and does NOT know about "caedrel" yet -> localHadNewer is true.
        let r1 = await engine.mergeRemoteFavorites(
            [
                SyncedTwitchFavorite(
                    channel: "xqc",
                    displayName: "xQc",
                    platform: .twitch,
                    platformUserID: "71092938",
                    addedAtMs: 1_749_999_990_000,
                    updatedAtMs: 1_750_000_005_000,
                    removed: false
                ),
            ],
            syncNew: false
        )
        #expect(r1.localHadNewer == true)
        #expect(r1.addedChannels == ["xqc"])
        #expect(r1.snapshot.favorites.map(\.channel) == ["xqc", "caedrel"])

        // Remote tombstone for "caedrel" newer than local add removes "caedrel" locally.
        let r2 = await engine.mergeRemoteFavorites(
            [
                SyncedTwitchFavorite(
                    channel: "xqc",
                    displayName: "xQc",
                    platform: .twitch,
                    platformUserID: "71092938",
                    addedAtMs: 1_749_999_990_000,
                    updatedAtMs: 1_750_000_005_000,
                    removed: false
                ),
                SyncedTwitchFavorite(
                    channel: "caedrel",
                    displayName: "Caedrel",
                    platform: .twitch,
                    addedAtMs: 0,
                    updatedAtMs: 1_750_000_010_000,
                    removed: true
                ),
            ],
            syncNew: false
        )
        #expect(r2.localHadNewer == false)
        #expect(r2.removedChannels == ["caedrel"])
        #expect(r2.snapshot.favorites.map(\.channel) == ["xqc"])

        // User explicitly re-favourites "caedrel" at t + 20s -> survives an older remote tombstone and flags push.
        clock.withLock { $0 = Date(timeIntervalSince1970: 1_750_000_020) }
        _ = await engine.addFavorite(channel: "caedrel", displayName: "Caedrel", syncImmediately: false)
        let r3 = await engine.mergeRemoteFavorites(
            [
                SyncedTwitchFavorite(
                    channel: "xqc",
                    displayName: "xQc",
                    platform: .twitch,
                    platformUserID: "71092938",
                    addedAtMs: 1_749_999_990_000,
                    updatedAtMs: 1_750_000_005_000,
                    removed: false
                ),
                SyncedTwitchFavorite(
                    channel: "caedrel",
                    displayName: "Caedrel",
                    platform: .twitch,
                    addedAtMs: 0,
                    updatedAtMs: 1_750_000_010_000,
                    removed: true
                ),
            ],
            syncNew: false
        )
        #expect(r3.localHadNewer == true)
        #expect(r3.snapshot.isFavorite("caedrel"))

        // Removing locally emits a tombstone in exportSyncRecords().
        clock.withLock { $0 = Date(timeIntervalSince1970: 1_750_000_030) }
        _ = await engine.removeFavorite("xqc")
        let afterRemove = await engine.exportSyncRecords()
        let xqcTomb = try #require(afterRemove.first { $0.channel == "xqc" })
        #expect(xqcTomb.removed == true)
        #expect(xqcTomb.updatedAtMs == 1_750_000_030_000)
    }

    @Test func legacyFavoritesManifestDecodesWithoutUpdatedAtOrTombstones() throws {
        let legacyJSON = """
        {
            "channel": "caedrel",
            "displayName": "Caedrel",
            "platform": "twitch",
            "addedAt": 750000000,
            "emoteCount": 42,
            "cachedEmoteCount": 42,
            "animatedEmoteCount": 12,
            "diskBytes": 123456
        }
        """
        let fav = try JSONDecoder().decode(FavoriteStream.self, from: Data(legacyJSON.utf8))
        #expect(fav.channel == "caedrel")
        #expect(fav.updatedAt == fav.addedAt)
        #expect(fav.emoteCount == 42)
    }
}
