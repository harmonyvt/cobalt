import CoreGraphics
import Foundation
import Testing
@testable import CobaltKit

@Suite struct StageAmbientAndPairingTests {
    // MARK: - StageAmbientLayout

    @Test func tileSizeRespectsAspectAndBounds() {
        let wide = StageItem(id: "1", title: "wide", kind: .image, url: URL(string: "https://media.example.com/1.jpg"), width: 1920, height: 1080)
        let tall = StageItem(id: "2", title: "tall", kind: .image, url: URL(string: "https://media.example.com/2.jpg"), width: 720, height: 1280)

        let wideSize = StageAmbientLayout.tileSize(for: wide, density: 20, tileScale: 1.0, factor: 1.0)
        #expect(wideSize.width > wideSize.height)
        #expect(wideSize.width <= StageAmbientLayout.width * 0.9)
        #expect(wideSize.height <= 900)

        let tallSize = StageAmbientLayout.tileSize(for: tall, density: 20, tileScale: 1.0, factor: 1.0)
        #expect(tallSize.height > tallSize.width)
        #expect(tallSize.height <= 900)
    }

    @Test func placeTileAvoidsCoveredRegion() {
        var rng = SeededRNG(seed: 42)
        // Cover the entire left half of the 1920x1080 canvas.
        let leftHalf = [CGRect(x: 0, y: 0, width: 960, height: 1080)]
        let placed = StageAmbientLayout.placeTile(
            size: CGSize(width: 300, height: 200),
            existingTiles: leftHalf,
            spotlight: nil,
            using: &rng
        )
        // Best candidate should land predominantly on the uncovered right half.
        #expect(placed.midX > 900)
    }

    @Test func engineIngestsStateAndCapsSimultaneousVideos() async throws {
        let engine = StageAmbientEngine(hardwareVideoCap: 3, enableWebSocket: false)
        var items: [[String: Any]] = []
        for i in 0..<12 {
            items.append([
                "id": "vid-\(i)",
                "title": "Clip \(i)",
                "kind": "video",
                "url": "https://media.example.com/vid-\(i).mp4",
                "poster_url": "https://media.example.com/vid-\(i).jpg",
                "width": 1280,
                "height": 720,
            ])
        }
        let payload: [String: Any] = [
            "stage": [
                "on_air": false, // ambient mode plays even when off_air is false
                "density": 10,
                "tile_seconds": 12,
                "tile_scale": 1.0,
                "spotlight_auto": true,
                "spotlight_seconds": 20,
                "video_max": 12,
            ],
            "pool": items,
            "now": Date().timeIntervalSince1970 * 1000,
        ]
        let data = try JSONSerialization.data(withJSONObject: payload)
        try await engine.ingestStateJSON(data)

        let snap = await engine.currentSnapshot()
        #expect(snap.poolCount == 12)
        #expect(snap.tiles.count == 10)
        // Respects hardwareVideoCap (3) even though server video_max is 12.
        let playingCount = snap.tiles.filter(\.playsVideo).count
        #expect(playingCount == 3)
        #expect(snap.spotlight != nil)
        #expect(snap.spotlight?.item.kind == .video)
    }

    @Test func engineHandlesChaosShufflePinUnpinAndRotatedEvents() async throws {
        let engine = StageAmbientEngine(hardwareVideoCap: 2, enableWebSocket: false)
        let payload: [String: Any] = [
            "stage": [
                "density": 5,
                "tile_seconds": 10,
                "spotlight_auto": true,
                "spotlight_seconds": 20,
                "video_max": 4,
            ],
            "pool": (0..<10).map { i -> [String: Any] in
                [
                    "id": "item-\(i)",
                    "title": "Item \(i)",
                    "kind": i % 2 == 0 ? "video" : "image",
                    "url": "https://media.example.com/\(i).\(i % 2 == 0 ? "mp4" : "jpg")",
                    "width": 1000,
                    "height": 1000,
                ]
            },
        ]
        try await engine.ingestStateJSON(try JSONSerialization.data(withJSONObject: payload))
        let before = await engine.currentSnapshot()
        #expect(before.tiles.count == 5)
        #expect(!before.isChaosActive)

        // Chaos event pushes density to 100.
        let futureMs = (Date().timeIntervalSince1970 + 30) * 1000
        let chaosData = try JSONSerialization.data(withJSONObject: ["type": "chaos", "until": futureMs])
        await engine.ingestEventJSON(chaosData)
        let chaosSnap = await engine.currentSnapshot()
        #expect(chaosSnap.isChaosActive)
        #expect(chaosSnap.effectiveDensity == 100)
        #expect(chaosSnap.tiles.count == 100)

        // Pin & unpin spotlight.
        let pinData = try JSONSerialization.data(withJSONObject: ["type": "pin", "pinned_until": futureMs])
        await engine.ingestEventJSON(pinData)
        #expect(await engine.currentSnapshot().spotlight?.isPinned == true)

        let unpinData = try JSONSerialization.data(withJSONObject: ["type": "unpin"])
        await engine.ingestEventJSON(unpinData)
        #expect(await engine.currentSnapshot().spotlight?.isPinned == false)

        // Rotated event stops engine and reports `.rotated`.
        let rotData = try JSONSerialization.data(withJSONObject: ["type": "rotated"])
        await engine.ingestEventJSON(rotData)
        #expect(await engine.currentSnapshot().connectionState == .rotated)
    }

    @Test func webSocketURLDerivesFromLiveURL() {
        let live = URL(string: "https://studio.capybaraharmony.com/live/abc123?ambient=1")!
        let ws = StageAmbientEngine.webSocketURL(from: live)
        #expect(ws?.absoluteString == "wss://studio.capybaraharmony.com/live/abc123/ws")
    }

    @Test func curNextSlotSwapKeepsOldTileUntilReplacementIsReady() async throws {
        let engine = StageAmbientEngine(hardwareVideoCap: 2, enableWebSocket: false, readyTimeoutMs: 60_000)
        let payload: [String: Any] = [
            "stage": [
                "density": 2,
                "tile_seconds": 10,
                "spotlight_auto": false,
            ],
            "pool": (0..<8).map { i -> [String: Any] in
                [
                    "id": "img-\(i)",
                    "title": "Pic \(i)",
                    "kind": "image",
                    "url": "https://media.example.com/\(i).webp",
                    "width": 800,
                    "height": 600,
                ]
            },
        ]
        try await engine.ingestStateJSON(try JSONSerialization.data(withJSONObject: payload))

        // Initial fill starts in the hidden `next` lane (`isReady == false`).
        let initial = await engine.currentSnapshot()
        #expect(initial.tiles.count == 2)
        #expect(initial.tiles.allSatisfy { !$0.isReady })

        // Mark both initial tiles ready -> promoted to `cur` (`isReady == true`).
        for tile in initial.tiles {
            await engine.reportTileReady(tile.id)
        }
        let settled = await engine.currentSnapshot()
        #expect(settled.tiles.count == 2)
        #expect(settled.tiles.allSatisfy { $0.isReady })
        let oldIDs = Set(settled.tiles.map(\.id))

        // Shuffle places replacement tiles in `next` while keeping old `cur` tiles visible (zero black flash).
        await engine.localShuffle()
        let duringSwap = await engine.currentSnapshot()
        let curDuring = duringSwap.tiles.filter(\.isReady)
        let nextDuring = duringSwap.tiles.filter { !$0.isReady }
        #expect(curDuring.count == 2)
        #expect(Set(curDuring.map(\.id)) == oldIDs)
        #expect(nextDuring.count == 2)

        // If a replacement fails, the existing `cur` tile stays on screen!
        let failedNext = nextDuring[0]
        await engine.reportTileFailed(failedNext.id)
        let afterFail = await engine.currentSnapshot()
        #expect(afterFail.tiles.contains { $0.id == curDuring.first(where: { $0.slotIndex == failedNext.slotIndex })?.id && $0.isReady })
        #expect(!afterFail.tiles.contains { $0.id == failedNext.id })

        // When the other replacement reports ready, it promotes to `cur` and retires its slot's old `cur`.
        let readyNext = nextDuring[1]
        let replacedOld = curDuring.first(where: { $0.slotIndex == readyNext.slotIndex })
        await engine.reportTileReady(readyNext.id)
        let afterPromote = await engine.currentSnapshot()
        #expect(afterPromote.tiles.contains { $0.id == readyNext.id && $0.isReady })
        #expect(!afterPromote.tiles.contains { $0.id == replacedOld?.id })
    }

    @Test func readyTimeoutPromotesPendingTileAutomatically() async throws {
        let engine = StageAmbientEngine(hardwareVideoCap: 2, enableWebSocket: false, readyTimeoutMs: 60)
        let payload: [String: Any] = [
            "stage": ["density": 1, "spotlight_auto": false],
            "pool": [[
                "id": "slow-1",
                "title": "Slow",
                "kind": "image",
                "url": "https://media.example.com/slow.webp",
                "width": 1000,
                "height": 1000,
            ]],
        ]
        try await engine.ingestStateJSON(try JSONSerialization.data(withJSONObject: payload))
        #expect(await engine.currentSnapshot().tiles.first?.isReady == false)

        // Wait up to 1.5s for the 60ms ready timeout task to promote the pending tile even under parallel test load.
        var after = await engine.currentSnapshot()
        for _ in 0..<60 {
            if after.tiles.first?.isReady == true { break }
            try await Task.sleep(for: .milliseconds(25))
            after = await engine.currentSnapshot()
        }
        #expect(after.tiles.count == 1)
        #expect(after.tiles.first?.isReady == true)
    }

    @Test func videoDegradationFreesDecoderCapAndNaturalSizeRefitsTile() async throws {
        let engine = StageAmbientEngine(hardwareVideoCap: 1, enableWebSocket: false, readyTimeoutMs: 60_000)
        let payload: [String: Any] = [
            "stage": [
                "density": 2,
                "spotlight_auto": false,
                "video_max": 4,
            ],
            "pool": [
                [
                    "id": "v1",
                    "title": "NoDims",
                    "kind": "video",
                    "url": "https://media.example.com/v1.mp4",
                    "poster_url": "https://media.example.com/v1.jpg",
                ],
                [
                    "id": "v2",
                    "title": "Second",
                    "kind": "video",
                    "url": "https://media.example.com/v2.mp4",
                    "poster_url": "https://media.example.com/v2.jpg",
                ],
            ],
        ]
        try await engine.ingestStateJSON(try JSONSerialization.data(withJSONObject: payload))
        let snap = await engine.currentSnapshot()
        guard let playing = snap.tiles.first(where: \.playsVideo) else {
            Issue.record("Expected one video tile to play under cap 1")
            return
        }
        // Initially square because width/height were omitted.
        #expect(abs(playing.rect.width - playing.rect.height) <= 2)

        // Report 16:9 natural size -> refits wide while staying centered.
        let oldCenter = CGPoint(x: playing.rect.midX, y: playing.rect.midY)
        await engine.reportTileNaturalSize(playing.id, size: CGSize(width: 1920, height: 1080))
        let refitted = await engine.currentSnapshot().tiles.first(where: { $0.id == playing.id })!
        #expect(refitted.rect.width > refitted.rect.height)
        #expect(abs(refitted.rect.midX - oldCenter.x) <= 2)
        #expect(abs(refitted.rect.midY - oldCenter.y) <= 2)

        // Degrade playing video to poster -> frees decoder slot without dropping the tile.
        await engine.reportTileVideoDegraded(playing.id)
        let degraded = await engine.currentSnapshot()
        #expect(degraded.tiles.count == 2)
        #expect(degraded.tiles.filter(\.playsVideo).isEmpty)
    }

    @Test func spotlightFailureRotatesAndLiveEventsUpdateEngine() async throws {
        let engine = StageAmbientEngine(hardwareVideoCap: 2, enableWebSocket: false, readyTimeoutMs: 60_000)
        let payload: [String: Any] = [
            "stage": [
                "density": 2,
                "spotlight_auto": true,
                "spotlight_seconds": 30,
                "play_through": false,
            ],
            "pool": [
                [
                    "id": "v-a",
                    "title": "A",
                    "kind": "video",
                    "url": "https://media.example.com/a.mp4",
                    "width": 1280,
                    "height": 720,
                ],
                [
                    "id": "v-b",
                    "title": "B",
                    "kind": "video",
                    "url": "https://media.example.com/b.mp4",
                    "width": 1280,
                    "height": 720,
                ],
            ],
        ]
        try await engine.ingestStateJSON(try JSONSerialization.data(withJSONObject: payload))
        let firstSpot = await engine.currentSnapshot().spotlight
        #expect(firstSpot != nil)

        // Spotlight failure rotates immediately to another video.
        await engine.reportSpotlightFailed(firstSpot!.id)
        let secondSpot = await engine.currentSnapshot().spotlight
        #expect(secondSpot != nil)
        #expect(secondSpot?.id != firstSpot?.id)
        #expect(secondSpot?.item.id != firstSpot?.item.id)

        // Settings event propagates play_through and density live.
        let settingsEvent = try JSONSerialization.data(withJSONObject: [
            "type": "settings",
            "stage": ["density": 4, "play_through": true],
        ])
        await engine.ingestEventJSON(settingsEvent)
        let afterSettings = await engine.currentSnapshot()
        #expect(afterSettings.effectiveDensity == 4)
        #expect(afterSettings.config.playThrough == true)
        #expect(afterSettings.tiles.allSatisfy { $0.playThrough })
        #expect(afterSettings.spotlight?.playThrough == true)

        // Summon event replaces spotlight with summoned item.
        let summonEvent = try JSONSerialization.data(withJSONObject: [
            "type": "summon",
            "spotlight": [
                "item": [
                    "id": "v-summon",
                    "title": "Summoned",
                    "kind": "video",
                    "url": "https://media.example.com/summon.mp4",
                    "width": 1920,
                    "height": 1080,
                ],
                "by": "viewer1",
                "action": "summon",
                "at": Date().timeIntervalSince1970 * 1000,
            ],
        ])
        await engine.ingestEventJSON(summonEvent)
        let afterSummon = await engine.currentSnapshot()
        #expect(afterSummon.spotlight?.item.id == "v-summon")
        #expect(afterSummon.spotlight?.by == "viewer1")

        // Skip event rotates away from summoned spotlight.
        await engine.ingestEventJSON(try JSONSerialization.data(withJSONObject: ["type": "skip"]))
        let afterSkip = await engine.currentSnapshot()
        #expect(afterSkip.spotlight?.item.id != "v-summon")
    }

    @Test func startFetchesLiveStateAndHandlesPoolReloadEvent() async throws {
        let fetchCount = PollCounter()
        let engine = StageAmbientEngine(
            hardwareVideoCap: 2,
            enableWebSocket: false,
            readyTimeoutMs: 60_000,
            fetchState: { url in
                #expect(url.absoluteString == "https://studio.capybaraharmony.com/live/tok123/state")
                let n = fetchCount.next()
                let body: [String: Any] = [
                    "stage": ["density": 2, "spotlight_auto": false],
                    "pool": (0..<n).map { i -> [String: Any] in
                        [
                            "id": "p-\(i)",
                            "title": "Pool \(i)",
                            "kind": "image",
                            "url": "https://media.example.com/p-\(i).webp",
                            "width": 640,
                            "height": 640,
                        ]
                    },
                    "now": Date().timeIntervalSince1970 * 1000,
                ]
                let data = try JSONSerialization.data(withJSONObject: body)
                let http = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (data, http)
            }
        )

        await engine.start(liveURL: URL(string: "https://studio.capybaraharmony.com/live/tok123?ambient=1")!)
        try await Task.sleep(for: .milliseconds(120))
        let snap1 = await engine.currentSnapshot()
        #expect(snap1.connectionState == .live)
        #expect(snap1.poolCount == 1)

        // Pool event triggers a state reload.
        await engine.ingestEventJSON(try JSONSerialization.data(withJSONObject: ["type": "pool"]))
        try await Task.sleep(for: .milliseconds(120))
        let snap2 = await engine.currentSnapshot()
        #expect(snap2.poolCount == 2)

        await engine.stop()
        #expect(await engine.currentSnapshot().connectionState == .idle)
    }

    @Test func localGalleryPoolModeRunsWithoutStageNetworkAndSupportsKeyedStream() async throws {
        let fetchCalled = PollCounter()
        let engine = StageAmbientEngine(
            hardwareVideoCap: 2,
            enableWebSocket: false,
            readyTimeoutMs: 60_000,
            fetchState: { url in
                _ = fetchCalled.next()
                let http = HTTPURLResponse(url: url, statusCode: 500, httpVersion: nil, headerFields: nil)!
                return (Data(), http)
            }
        )

        let privateVidURL = KeyedStream.url(itemID: "priv-1", ext: "mp4")!
        let privateImgURL = KeyedStream.url(itemID: "priv-2", ext: "webp")!
        let initialItems: [StageItem] = [
            StageItem(id: "priv-1", title: "Private Clip", kind: .video, url: privateVidURL, width: 1920, height: 1080),
            StageItem(id: "priv-2", title: "Private WebP", kind: .image, url: privateImgURL, width: 800, height: 800),
            StageItem(id: "pub-3", title: "Public Clip", kind: .video, url: URL(string: "https://media.example.com/3.mp4"), width: 1280, height: 720),
            StageItem(id: "pub-4", title: "Public Clip 2", kind: .video, url: URL(string: "https://media.example.com/4.mp4"), width: 1280, height: 720),
        ]
        let cfg = StageAmbientConfig(density: 3, tileSeconds: 5, spotlightAuto: true, spotlightSeconds: 15, videoMax: 5)
        await engine.start(items: initialItems, config: cfg)

        let snap1 = await engine.currentSnapshot()
        #expect(snap1.connectionState == .live)
        #expect(snap1.poolCount == 4)
        #expect(snap1.effectiveDensity == 3)
        #expect(snap1.tiles.count == 3)
        #expect(snap1.tiles.filter(\.playsVideo).count <= 2)
        #expect(snap1.spotlight != nil)

        // Promote initial tiles to `cur`.
        for t in snap1.tiles {
            await engine.reportTileReady(t.id)
        }
        let settled = await engine.currentSnapshot()
        #expect(settled.tiles.allSatisfy { $0.isReady })

        // Switch source via `updatePool(..., replaceExisting: true)` -> keeps old `cur` visible while `next` loads.
        let collectionItems: [StageItem] = [
            StageItem(id: "col-1", title: "Cat 1", kind: .image, url: URL(string: "https://media.example.com/cat1.webp"), width: 640, height: 640),
            StageItem(id: "col-2", title: "Cat 2", kind: .image, url: URL(string: "https://media.example.com/cat2.jpg"), width: 1000, height: 800),
        ]
        await engine.updatePool(collectionItems, replaceExisting: true)
        let swapping = await engine.currentSnapshot()
        #expect(swapping.poolCount == 2)
        #expect(swapping.tiles.filter(\.isReady).count == 3)
        #expect(swapping.tiles.filter { !$0.isReady }.count == 3)
        // Images-only collection clears video spotlight.
        #expect(swapping.spotlight == nil)

        // Live local config update changes density & tile speed immediately.
        let denseCfg = StageAmbientConfig(density: 12, tileSeconds: 20, spotlightAuto: false, videoMax: 5)
        await engine.updateConfig(denseCfg)
        let afterCfg = await engine.currentSnapshot()
        #expect(afterCfg.effectiveDensity == 12)
        #expect(afterCfg.config.tileSeconds == 20)
        #expect(afterCfg.config.spotlightAuto == false)

        await engine.stop()
        #expect(await engine.currentSnapshot().connectionState == .idle)
        // Zero Stage network requests were ever made!
        #expect(fetchCalled.next() == 1)
    }

    // MARK: - DevicePairing

    @Test func matchCodeHasExactFormatAndDeterminism() {
        let code = DevicePairing.matchCode(for: "test-user-code-1234567890abcdef1234567890ab")
        #expect(code.count == 9)
        #expect(code[code.index(code.startIndex, offsetBy: 4)] == "-")
        let allowed = Set("ABCDEFGHJKLMNPQRSTUVWXYZ23456789-")
        #expect(code.allSatisfy { allowed.contains($0) })
        // Deterministic across calls
        #expect(code == DevicePairing.matchCode(for: "test-user-code-1234567890abcdef1234567890ab"))
        // Distinct inputs produce distinct codes
        #expect(code != DevicePairing.matchCode(for: "different-user-code-1234567890abcdef1234567"))
    }

    @Test func pairingClientBeginsAndPollsThroughApproval() async throws {
        let userCode = "AbCdEfGhIjKlMnOpQrStUvWxYz0123456789_-abcde"
        let deviceCode = "1234567890abcdef1234567890abcdef1234567890a"
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)

        let counter = PollCounter()
        let client = DevicePairingClient(
            apiBase: URL(string: "https://api.capybaraharmony.com")!,
            webBase: URL(string: "https://cobalt.capybaraharmony.com")!,
            transport: { req in
                let path = req.url?.path ?? ""
                if path == "/auth/extension/begin" {
                    let body: [String: Any] = [
                        "status": "pending",
                        "device_code": deviceCode,
                        "user_code": userCode,
                        "expires_at": nowMs + 300_000,
                        "interval": 2,
                    ]
                    let data = try JSONSerialization.data(withJSONObject: body)
                    let http = HTTPURLResponse(url: req.url!, statusCode: 201, httpVersion: nil, headerFields: nil)!
                    return (data, http)
                }
                if path == "/auth/extension/poll" {
                    let n = counter.next()
                    if n == 1 {
                        let body: [String: Any] = ["status": "pending", "interval": 2]
                        let data = try JSONSerialization.data(withJSONObject: body)
                        let http = HTTPURLResponse(url: req.url!, statusCode: 202, httpVersion: nil, headerFields: nil)!
                        return (data, http)
                    } else {
                        let body: [String: Any] = [
                            "status": "success",
                            "key": "11111111-2222-3333-4444-555555555555",
                            "session": [
                                "id": "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee",
                                "device": "Browser extension – Safari on iPhone",
                                "platform": "extension",
                                "created_at": nowMs,
                                "last_used_at": nowMs,
                                "expires_at": nowMs + 90 * 86_400_000,
                                "country": "AU",
                                "current": true,
                            ],
                        ]
                        let data = try JSONSerialization.data(withJSONObject: body)
                        let http = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                        return (data, http)
                    }
                }
                let http = HTTPURLResponse(url: req.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!
                return (Data(), http)
            }
        )

        let start = try await client.begin()
        #expect(start.deviceCode == deviceCode)
        #expect(start.userCode == userCode)
        #expect(start.matchCode == DevicePairing.matchCode(for: userCode))
        #expect(start.approveURL.absoluteString == "https://cobalt.capybaraharmony.com/connect/extension?user_code=\(userCode)")

        let first = try await client.poll(start)
        #expect(first == .pending(interval: 2))

        let second = try await client.poll(start)
        if case .approved(let key, let session) = second {
            #expect(key == "11111111-2222-3333-4444-555555555555")
            #expect(session?.device == "Browser extension – Safari on iPhone")
        } else {
            Issue.record("Expected approved poll result, got \(second)")
        }
    }
}

private struct SeededRNG: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { self.state = seed }
    mutating func next() -> UInt64 {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return state
    }
}

private final class PollCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func next() -> Int {
        lock.lock()
        defer { lock.unlock() }
        count += 1
        return count
    }
}
