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
