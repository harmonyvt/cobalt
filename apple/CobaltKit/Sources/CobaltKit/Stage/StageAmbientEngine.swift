import CoreGraphics
import Foundation

// Native Swift implementation of the Stage ambient canvas (`?ambient=1`, `deploy/cloudflare/api/src/stage-pages.ts`).
//
// Powers the Apple TV Wallpaper mode without WebKit: fetches `<liveURL>/state`, connects to the `StageRoom` WebSocket
// (`<liveURL>/ws`) with 30 s ping/pong heartbeats, places scattered tiles on the same 32×18 coarse coverage grid so
// random library content fills the 16:9 display evenly, caps simultaneous video decoders safely for Apple TV hardware,
// and drives the spotlight tile and live studio events (settings, pool, summon, chaos, shuffle, pin, unpin, skip,
// rotated). All network, JSON, WebSocket, and scheduling logic lives inside this actor off the main thread
// (`apple/ARCHITECTURE.md` rules 1 & 2); the UI only renders immutable, `Equatable` snapshots.

public enum StageAmbientConnectionState: Sendable, Equatable {
    case idle
    case connecting
    case live
    case reconnecting
    /// The owner rotated the stage link token; the caller should re-fetch `GET /stage` for the new `liveURL`.
    case rotated
    case failed(String)
}

public struct StageAmbientConfig: Sendable, Equatable {
    public var density: Int
    public var tileSeconds: Int
    public var tileScale: Double
    public var spotlightAuto: Bool
    public var spotlightSeconds: Int
    public var sound: Bool
    public var soundAll: Bool
    public var playThrough: Bool
    public var videoMax: Int

    public init(
        density: Int = 30,
        tileSeconds: Int = 10,
        tileScale: Double = 1.0,
        spotlightAuto: Bool = true,
        spotlightSeconds: Int = 20,
        sound: Bool = false,
        soundAll: Bool = false,
        playThrough: Bool = false,
        videoMax: Int = 12
    ) {
        self.density = StageRule.clamp(density, to: StageRule.densityRange)
        self.tileSeconds = StageRule.clamp(tileSeconds, to: StageRule.tileSecondsRange)
        self.tileScale = StageRule.clamp(tileScale, to: StageRule.tileScaleRange)
        self.spotlightAuto = spotlightAuto
        self.spotlightSeconds = StageRule.clamp(spotlightSeconds, to: StageRule.spotlightSecondsRange)
        self.sound = sound
        self.soundAll = soundAll
        self.playThrough = playThrough
        self.videoMax = StageRule.clamp(videoMax, to: StageRule.videoMaxRange)
    }
}

public struct StageAmbientTile: Sendable, Equatable, Identifiable {
    public let id: UUID
    public let slotIndex: Int
    public let item: StageItem
    /// Frame in logical 1920 × 1080 stage coordinates.
    public let rect: CGRect
    public let zIndex: Int
    /// Whether this tile should decode and play video (false falls back to poster/still image to stay within decoder cap).
    public let playsVideo: Bool
    public let playThrough: Bool
    public let staggerMs: Int

    public init(
        id: UUID = UUID(),
        slotIndex: Int,
        item: StageItem,
        rect: CGRect,
        zIndex: Int,
        playsVideo: Bool,
        playThrough: Bool,
        staggerMs: Int = 0
    ) {
        self.id = id
        self.slotIndex = slotIndex
        self.item = item
        self.rect = rect
        self.zIndex = zIndex
        self.playsVideo = playsVideo
        self.playThrough = playThrough
        self.staggerMs = staggerMs
    }
}

public struct StageAmbientSpotlight: Sendable, Equatable, Identifiable {
    public let id: UUID
    public let item: StageItem
    /// Frame in logical 1920 × 1080 stage coordinates.
    public let rect: CGRect
    public let by: String?
    public let isPinned: Bool
    public let playThrough: Bool

    public init(
        id: UUID = UUID(),
        item: StageItem,
        rect: CGRect,
        by: String? = nil,
        isPinned: Bool = false,
        playThrough: Bool = false
    ) {
        self.id = id
        self.item = item
        self.rect = rect
        self.by = by
        self.isPinned = isPinned
        self.playThrough = playThrough
    }
}

public struct StageAmbientSnapshot: Sendable, Equatable {
    public static let canvasSize = CGSize(width: 1920, height: 1080)

    public var connectionState: StageAmbientConnectionState
    public var config: StageAmbientConfig
    public var effectiveDensity: Int
    public var localDensityOverride: Int?
    public var poolCount: Int
    public var tiles: [StageAmbientTile]
    public var spotlight: StageAmbientSpotlight?
    public var isChaosActive: Bool
    public var isPaused: Bool

    public static let empty = StageAmbientSnapshot(
        connectionState: .idle,
        config: StageAmbientConfig(),
        effectiveDensity: 30,
        localDensityOverride: nil,
        poolCount: 0,
        tiles: [],
        spotlight: nil,
        isChaosActive: false,
        isPaused: false
    )

    public init(
        connectionState: StageAmbientConnectionState,
        config: StageAmbientConfig,
        effectiveDensity: Int,
        localDensityOverride: Int?,
        poolCount: Int,
        tiles: [StageAmbientTile],
        spotlight: StageAmbientSpotlight?,
        isChaosActive: Bool,
        isPaused: Bool
    ) {
        self.connectionState = connectionState
        self.config = config
        self.effectiveDensity = effectiveDensity
        self.localDensityOverride = localDensityOverride
        self.poolCount = poolCount
        self.tiles = tiles
        self.spotlight = spotlight
        self.isChaosActive = isChaosActive
        self.isPaused = isPaused
    }
}

// MARK: - Pure Placement Solver (testable parity with stage-pages.ts)

public enum StageAmbientLayout {
    public static let width: CGFloat = 1920
    public static let height: CGFloat = 1080
    public static let gridCols = 32
    public static let gridRows = 18
    public static let candidateSpots = 16

    public static func aspectRatio(for item: StageItem) -> CGFloat {
        if let w = item.width, let h = item.height, w > 0, h > 0 {
            return CGFloat(w) / CGFloat(h)
        }
        return 1.0
    }

    public static func tileSize(
        for item: StageItem,
        density: Int,
        tileScale: Double,
        factor: CGFloat
    ) -> CGSize {
        let d = CGFloat(max(1, density))
        let scale = CGFloat(StageRule.clamp(tileScale, to: StageRule.tileScaleRange))
        let area = min(900 * 700, max(90 * 90, (width * height * 1.8 / d) * scale * scale))
        let a = aspectRatio(for: item)
        var w = sqrt(area * a) * factor
        var h = w / a
        if h > 900 {
            h = 900
            w = h * a
        }
        if w > width * 0.9 {
            w = width * 0.9
            h = w / a
        }
        return CGSize(width: w.rounded(), height: h.rounded())
    }

    public static func spotlightRect<R: RandomNumberGenerator>(
        for item: StageItem,
        using rng: inout R
    ) -> CGRect {
        let a = aspectRatio(for: item)
        var w = sqrt(560 * 640 * a)
        var h = w / a
        if h > 700 {
            h = 700
            w = h * a
        }
        if w > 900 {
            w = 900
            h = w / a
        }
        let maxX = max(101, width - w - 100)
        let maxY = max(70, height - h - 160)
        let x = CGFloat.random(in: 100...maxX, using: &rng)
        let y = CGFloat.random(in: 60...maxY, using: &rng)
        return CGRect(x: x.rounded(), y: y.rounded(), width: w.rounded(), height: h.rounded())
    }

    public static func buildCoverageGrid(
        tiles: [CGRect],
        spotlight: CGRect?
    ) -> [Int] {
        var grid = [Int](repeating: 0, count: gridCols * gridRows)
        let cw = width / CGFloat(gridCols)
        let ch = height / CGFloat(gridRows)

        func add(_ rect: CGRect, weight: Int) {
            let c0 = max(0, Int(ceil(rect.minX / cw - 0.5)))
            let c1 = min(gridCols - 1, Int(floor(rect.maxX / cw - 0.5)))
            let r0 = max(0, Int(ceil(rect.minY / ch - 0.5)))
            let r1 = min(gridRows - 1, Int(floor(rect.maxY / ch - 0.5)))
            guard c0 <= c1, r0 <= r1 else { return }
            for r in r0...r1 {
                let rowOffset = r * gridCols
                for c in c0...c1 {
                    grid[rowOffset + c] += weight
                }
            }
        }

        for rect in tiles { add(rect, weight: 1) }
        if let spotlight { add(spotlight, weight: 2) }
        return grid
    }

    public static func score(grid: [Int], rect: CGRect) -> Double {
        let cw = width / CGFloat(gridCols)
        let ch = height / CGFloat(gridRows)
        let c0 = max(0, Int(ceil(rect.minX / cw - 0.5)))
        let c1 = min(gridCols - 1, Int(floor(rect.maxX / cw - 0.5)))
        let r0 = max(0, Int(ceil(rect.minY / ch - 0.5)))
        let r1 = min(gridRows - 1, Int(floor(rect.maxY / ch - 0.5)))
        guard c0 <= c1, r0 <= r1 else { return 0 }
        var total = 0.0
        for r in r0...r1 {
            let rowOffset = r * gridCols
            for c in c0...c1 {
                let k = grid[rowOffset + c]
                if k == 0 {
                    total += 1.0
                } else if k == 1 {
                    total += 0.12
                }
            }
        }
        return total
    }

    public static func placeTile<R: RandomNumberGenerator>(
        size: CGSize,
        existingTiles: [CGRect],
        spotlight: CGRect?,
        using rng: inout R
    ) -> CGRect {
        let grid = buildCoverageGrid(tiles: existingTiles, spotlight: spotlight)
        var holes: [Int] = []
        holes.reserveCapacity(grid.count)
        for idx in grid.indices where grid[idx] == 0 {
            holes.append(idx)
        }

        let x0 = -0.08 * size.width
        let x1 = max(x0, width - 0.92 * size.width)
        let y0 = -0.08 * size.height
        let y1 = max(y0, height - 0.92 * size.height)
        let cw = width / CGFloat(gridCols)
        let ch = height / CGFloat(gridRows)

        var bestOrigin = CGPoint(x: x0, y: y0)
        var bestScore = -1.0

        for i in 0..<candidateSpots {
            let x: CGFloat
            let y: CGFloat
            if !holes.isEmpty, i % 2 == 1 {
                let cell = holes[Int.random(in: 0..<holes.count, using: &rng)]
                let col = CGFloat(cell % gridCols) + 0.5
                let row = CGFloat(cell / gridCols) + 0.5
                let rawX = col * cw - size.width * CGFloat.random(in: 0.25...0.75, using: &rng)
                let rawY = row * ch - size.height * CGFloat.random(in: 0.25...0.75, using: &rng)
                x = min(max(rawX, x0), x1)
                y = min(max(rawY, y0), y1)
            } else {
                x = x0 == x1 ? x0 : CGFloat.random(in: x0...x1, using: &rng)
                y = y0 == y1 ? y0 : CGFloat.random(in: y0...y1, using: &rng)
            }
            let candidate = CGRect(x: x.rounded(), y: y.rounded(), width: size.width, height: size.height)
            let sc = score(grid: grid, rect: candidate) + Double.random(in: 0...0.01, using: &rng)
            if sc > bestScore {
                bestScore = sc
                bestOrigin = candidate.origin
            }
        }

        return CGRect(origin: bestOrigin, size: size)
    }
}

// MARK: - Wire Models (internal, parsed off-main)

struct StageCanvasStateWire: Decodable, Sendable {
    var stage: StageCanvasConfigWire?
    var pool: [Lossy<StageItem>]?
    var spotlight: StageCanvasSpotlightWire?
    var chaosUntil: Double?
    var chaosBy: String?
    var now: Double?
}

struct StageCanvasConfigWire: Decodable, Sendable {
    var onAir: Bool?
    var density: Int?
    var tileSeconds: Int?
    var tileScale: Double?
    var spotlightAuto: Bool?
    var spotlightSeconds: Int?
    var sound: Bool?
    var soundAll: Bool?
    var playThrough: Bool?
    var videoMax: Int?
}

struct StageCanvasSpotlightWire: Decodable, Sendable {
    var item: StageItem?
    var by: String?
    var action: String?
    var pinnedUntil: Double?
    var at: Double?
}

struct StageRoomEventWire: Decodable, Sendable {
    var type: String
    var stage: StageCanvasConfigWire?
    var spotlight: StageCanvasSpotlightWire?
    var until: Double?
    var pinnedUntil: Double?
}

// MARK: - StageAmbientEngine Actor

public actor StageAmbientEngine {
    public typealias FetchState = @Sendable (URL) async throws -> (Data, HTTPURLResponse)

    private struct InternalSlot {
        var tile: StageAmbientTile?
        var bornMs: Double = 0
        var shownAtMs: Double = 0
        var videoEnded: Bool = false
        var failCount: Int = 0
    }

    private struct InternalSpotlight {
        var spotlight: StageAmbientSpotlight
        var itemID: String
        var serverAtMs: Double
        var baseMs: Double
        var shownAtMs: Double
        var pinnedUntilMs: Double
        var playedOnce: Bool
        var hasServerAction: Bool
    }

    public nonisolated let snapshots: AsyncStream<StageAmbientSnapshot>
    private let continuation: AsyncStream<StageAmbientSnapshot>.Continuation

    private let session: URLSession
    private let fetchState: FetchState?
    private let enableWebSocket: Bool
    private var hardwareVideoCap: Int

    private var liveURL: URL?
    private var running = false
    private var paused = false
    private var connectionState: StageAmbientConnectionState = .idle

    private var config = StageAmbientConfig()
    private var localDensityOverride: Int?
    private var pool: [StageItem] = []
    private var slots: [InternalSlot] = []
    private var zCounter = 1
    private var spotlight: InternalSpotlight?
    private var chaosUntilMs: Double = 0
    private var clockOffsetMs: Double = 0
    private var rng = SystemRandomNumberGenerator()

    private var wsTask: URLSessionWebSocketTask?
    private var wsLoopTask: Task<Void, Never>?
    private var pingTask: Task<Void, Never>?
    private var tickTask: Task<Void, Never>?
    private var spotTask: Task<Void, Never>?
    private var stateRefreshTask: Task<Void, Never>?
    private var lastPongMs: Double = 0

    private var lastPublished: StageAmbientSnapshot = .empty

    private static let maxSlots = 100
    private static let maxPool = 2000
    private static let holdMaxMs: Double = 180_000

    public init(
        session: URLSession = .shared,
        hardwareVideoCap: Int = 5,
        enableWebSocket: Bool = true,
        fetchState: FetchState? = nil
    ) {
        self.session = session
        self.hardwareVideoCap = max(0, min(hardwareVideoCap, StageRule.videoMaxRange.upperBound))
        self.enableWebSocket = enableWebSocket
        self.fetchState = fetchState
        var cont: AsyncStream<StageAmbientSnapshot>.Continuation!
        self.snapshots = AsyncStream(bufferingPolicy: .bufferingNewest(1)) { cont = $0 }
        self.continuation = cont
    }

    deinit {
        continuation.finish()
    }

    // MARK: - Lifecycle

    public func start(liveURL: URL) {
        MainThreadGuard.assertOffMain()
        if running && self.liveURL == liveURL { return }
        stopInternal(resetState: false)
        self.liveURL = Self.stripQuery(liveURL)
        self.running = true
        self.connectionState = .connecting
        emit()

        startLoops()
        Task { await self.loadStateWithRetry() }
        if enableWebSocket {
            startWebSocketLoop()
        }
    }

    public func stop() {
        MainThreadGuard.assertOffMain()
        stopInternal(resetState: true)
        emit()
    }

    private func stopInternal(resetState: Bool) {
        running = false
        wsLoopTask?.cancel()
        wsLoopTask = nil
        pingTask?.cancel()
        pingTask = nil
        tickTask?.cancel()
        tickTask = nil
        spotTask?.cancel()
        spotTask = nil
        stateRefreshTask?.cancel()
        stateRefreshTask = nil
        wsTask?.cancel(with: .normalClosure, reason: nil)
        wsTask = nil
        if resetState {
            liveURL = nil
            connectionState = .idle
            pool = []
            slots = []
            spotlight = nil
            chaosUntilMs = 0
        }
    }

    public func setPaused(_ next: Bool) {
        guard paused != next else { return }
        paused = next
        emit()
    }

    public func setLocalDensityOverride(_ density: Int?) {
        let clamped = density.map { StageRule.clamp($0, to: StageRule.densityRange) }
        guard localDensityOverride != clamped else { return }
        localDensityOverride = clamped
        syncSlots(stagger: false)
        emit()
    }

    public func setHardwareVideoCap(_ cap: Int) {
        let clamped = max(0, min(cap, StageRule.videoMaxRange.upperBound))
        guard hardwareVideoCap != clamped else { return }
        hardwareVideoCap = clamped
        enforceVideoCap()
        emit()
    }

    public func localShuffle() {
        guard !pool.isEmpty else { return }
        shuffleSlots()
        emit()
    }

    public func localSkipSpotlight() {
        guard !pool.isEmpty else { return }
        pickAutoSpotlight()
        emit()
    }

    public func reportTileVideoEnded(_ tileID: UUID) {
        guard let idx = slots.firstIndex(where: { $0.tile?.id == tileID }) else { return }
        slots[idx].videoEnded = true
        let t = nowMs()
        if config.playThrough, t - slots[idx].shownAtMs >= tileLifeMs(), !pool.isEmpty {
            fillSlot(idx, staggerMs: 0)
            emit()
        }
    }

    public func reportTileFailed(_ tileID: UUID) {
        guard let idx = slots.firstIndex(where: { $0.tile?.id == tileID }) else { return }
        slots[idx].tile = nil
        guard slots[idx].failCount < 3 else {
            emit()
            return
        }
        slots[idx].failCount += 1
        emit()
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            await self?.retrySlotIfEmpty(idx)
        }
    }

    public func reportSpotlightEnded(_ spotlightID: UUID) {
        guard var sp = spotlight, sp.spotlight.id == spotlightID else { return }
        sp.playedOnce = true
        spotlight = sp
        if config.playThrough, nowMs() >= sp.baseMs + Double(config.spotlightSeconds) * 1000, !sp.spotlight.isPinned {
            if config.spotlightAuto, !pool.isEmpty {
                pickAutoSpotlight()
            } else {
                spotlight = nil
            }
            emit()
        }
    }

    /// Direct state ingestion for deterministic unit tests and offline previews.
    public func ingestStateJSON(_ data: Data, serverNowMs: Double? = nil) throws {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let state = try decoder.decode(StageCanvasStateWire.self, from: data)
        if let serverNowMs {
            let off = serverNowMs - Date().timeIntervalSince1970 * 1000
            clockOffsetMs = abs(off) > 3000 ? off : 0
        }
        applyState(state)
    }

    /// Direct WebSocket event ingestion for unit tests and live room delivery.
    public func ingestEventJSON(_ data: Data) {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard let event = try? decoder.decode(StageRoomEventWire.self, from: data) else { return }
        handleEvent(event)
    }

    public func currentSnapshot() -> StageAmbientSnapshot {
        makeSnapshot()
    }

    // MARK: - Networking & Loops

    private func startLoops() {
        tickTask?.cancel()
        tickTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let delayMs = await self.nextTickIntervalMs()
                try? await Task.sleep(for: .milliseconds(Int(delayMs)))
                guard !Task.isCancelled else { return }
                await self.runScatterTick()
            }
        }

        spotTask?.cancel()
        spotTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
                guard !Task.isCancelled else { return }
                await self?.runSpotlightAndChaosTick()
            }
        }

        stateRefreshTask?.cancel()
        stateRefreshTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(300))
                guard !Task.isCancelled else { return }
                await self?.loadStateOnce()
            }
        }
    }

    private func loadStateWithRetry() async {
        var backoff: Double = 1.0
        while running && !Task.isCancelled {
            let result = await loadStateOnce()
            switch result {
            case .ok, .rotated:
                return
            case .retry:
                try? await Task.sleep(for: .seconds(backoff))
                backoff = min(backoff * 2, 30)
            }
        }
    }

    private enum LoadResult { case ok, rotated, retry }

    @discardableResult
    private func loadStateOnce() async -> LoadResult {
        guard running, let base = liveURL else { return .ok }
        let stateURL = base.appendingPathComponent("state")
        do {
            let (data, http): (Data, HTTPURLResponse)
            if let fetchState {
                (data, http) = try await fetchState(stateURL)
            } else {
                var req = URLRequest(url: stateURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
                req.setValue("application/json", forHTTPHeaderField: "Accept")
                let (d, resp) = try await session.data(for: req)
                guard let h = resp as? HTTPURLResponse else { return .retry }
                (data, http) = (d, h)
            }

            if http.statusCode == 404 {
                connectionState = .rotated
                stopInternal(resetState: false)
                emit()
                return .rotated
            }
            guard (200..<300).contains(http.statusCode) else {
                if connectionState == .connecting {
                    connectionState = .reconnecting
                    emit()
                }
                return .retry
            }

            let decoder = JSONDecoder()
            decoder.keyDecodingStrategy = .convertFromSnakeCase
            let parsed = try decoder.decode(StageCanvasStateWire.self, from: data)
            if let serverNow = parsed.now {
                let off = serverNow - Date().timeIntervalSince1970 * 1000
                clockOffsetMs = abs(off) > 3000 ? off : 0
            }
            connectionState = .live
            applyState(parsed)
            return .ok
        } catch {
            if connectionState == .connecting {
                connectionState = .reconnecting
                emit()
            }
            return .retry
        }
    }

    private func startWebSocketLoop() {
        wsLoopTask?.cancel()
        wsLoopTask = Task { [weak self] in
            var backoff: Double = 1.0
            while !Task.isCancelled {
                guard let self else { return }
                let shouldRun = await self.isRunning()
                guard shouldRun else { return }
                let ok = await self.runOneWebSocketSession()
                if ok { backoff = 1.0 }
                guard await self.isRunning(), !Task.isCancelled else { return }
                try? await Task.sleep(for: .seconds(backoff))
                backoff = min(backoff * 2, 30)
                await self.loadStateOnce()
            }
        }
    }

    private func isRunning() -> Bool { running }

    private func runOneWebSocketSession() async -> Bool {
        guard let base = liveURL, let wsURL = Self.webSocketURL(from: base) else { return false }
        let task = session.webSocketTask(with: wsURL)
        wsTask = task
        lastPongMs = nowMs()
        task.resume()

        // Heartbeat ping every 30s (StageRoom responds "pong" via hibernation auto-response).
        pingTask?.cancel()
        pingTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(30))
                guard !Task.isCancelled, let self else { return }
                await self.sendPing(for: task)
            }
        }

        var receivedAny = false
        while running && !Task.isCancelled {
            do {
                let message = try await task.receive()
                receivedAny = true
                lastPongMs = nowMs()
                if connectionState != .live {
                    connectionState = .live
                    emit()
                }
                switch message {
                case .string(let text):
                    if text == "pong" { continue }
                    if let data = text.data(using: .utf8) {
                        ingestEventJSON(data)
                    }
                case .data(let data):
                    ingestEventJSON(data)
                @unknown default:
                    break
                }
            } catch {
                break
            }
        }

        pingTask?.cancel()
        pingTask = nil
        task.cancel(with: .goingAway, reason: nil)
        if wsTask === task { wsTask = nil }
        if running && connectionState == .live {
            connectionState = .reconnecting
            emit()
        }
        return receivedAny
    }

    private func sendPing(for task: URLSessionWebSocketTask) async {
        guard wsTask === task else { return }
        do {
            try await task.send(.string("ping"))
        } catch {
            task.cancel(with: .goingAway, reason: nil)
            return
        }
        let sentAt = nowMs()
        try? await Task.sleep(for: .seconds(10))
        if wsTask === task, lastPongMs < sentAt {
            task.cancel(with: .goingAway, reason: nil)
        }
    }

    // MARK: - State Application & Events

    private func applyState(_ st: StageCanvasStateWire) {
        let prev = config
        if let wire = st.stage {
            config = mergeConfig(base: StageAmbientConfig(), patch: wire)
        }
        if let rawPool = st.pool {
            let valid = rawPool.compactMap(\.value).filter(Self.isValidItem)
            pool = Array(valid.prefix(Self.maxPool))
        }
        if let until = st.chaosUntil, until > chaosUntilMs {
            chaosUntilMs = until
        }
        if let sp = st.spotlight, let item = sp.item, Self.isValidItem(item), item.kind == .video {
            let at = sp.at ?? nowMs()
            let key = "\(item.id):\(Int64(at))"
            if var cur = spotlight, "\(cur.itemID):\(Int64(cur.serverAtMs))" == key {
                cur.pinnedUntilMs = sp.pinnedUntil ?? 0
                cur.spotlight = StageAmbientSpotlight(
                    id: cur.spotlight.id,
                    item: cur.spotlight.item,
                    rect: cur.spotlight.rect,
                    by: cur.spotlight.by,
                    isPinned: cur.pinnedUntilMs > nowMs(),
                    playThrough: config.playThrough
                )
                spotlight = cur
            } else if spotlight == nil || !spotlight!.hasServerAction || at > spotlight!.serverAtMs {
                setSpotlight(sp)
            }
        }

        let starting = slots.allSatisfy { $0.tile == nil }
        syncSlots(stagger: starting)
        if prev.videoMax != config.videoMax {
            enforceVideoCap()
        }
        if spotlight == nil, config.spotlightAuto, !pool.isEmpty {
            pickAutoSpotlight()
        }
        emit()
    }

    private func handleEvent(_ ev: StageRoomEventWire) {
        switch ev.type {
        case "settings":
            guard let patch = ev.stage else { return }
            let prev = config
            config = mergeConfig(base: config, patch: patch)
            syncSlots(stagger: false)
            if prev.videoMax != config.videoMax {
                enforceVideoCap()
            }
            if spotlight == nil, config.spotlightAuto, !pool.isEmpty {
                pickAutoSpotlight()
            }
            emit()
        case "pool":
            Task { await self.loadStateOnce() }
        case "summon":
            if let sp = ev.spotlight {
                setSpotlight(sp)
                emit()
            }
        case "chaos":
            if let until = ev.until, until > chaosUntilMs {
                chaosUntilMs = until
                syncSlots(stagger: true)
                emit()
            }
        case "shuffle":
            shuffleSlots()
            emit()
        case "pin":
            if var sp = spotlight, let until = ev.pinnedUntil {
                sp.pinnedUntilMs = until
                sp.spotlight = StageAmbientSpotlight(
                    id: sp.spotlight.id,
                    item: sp.spotlight.item,
                    rect: sp.spotlight.rect,
                    by: sp.spotlight.by,
                    isPinned: until > nowMs(),
                    playThrough: config.playThrough
                )
                spotlight = sp
                emit()
            }
        case "unpin":
            if var sp = spotlight {
                sp.pinnedUntilMs = 0
                sp.spotlight = StageAmbientSpotlight(
                    id: sp.spotlight.id,
                    item: sp.spotlight.item,
                    rect: sp.spotlight.rect,
                    by: sp.spotlight.by,
                    isPinned: false,
                    playThrough: config.playThrough
                )
                spotlight = sp
                emit()
            }
        case "skip":
            if config.spotlightAuto, !pool.isEmpty {
                pickAutoSpotlight()
            } else {
                spotlight = nil
            }
            emit()
        case "rotated":
            connectionState = .rotated
            stopInternal(resetState: false)
            emit()
        default:
            break
        }
    }

    // MARK: - Scatter & Spotlight Logic

    private func effectiveDensity() -> Int {
        if chaosUntilMs > nowMs() { return Self.maxSlots }
        let base = localDensityOverride ?? config.density
        return StageRule.clamp(base, to: StageRule.densityRange)
    }

    private func effectiveVideoCap() -> Int {
        min(config.videoMax, hardwareVideoCap)
    }

    private func tileLifeMs() -> Double {
        max(3000, Double(config.tileSeconds) * 1000)
    }

    private func nextTickIntervalMs() -> Double {
        let d = max(1, effectiveDensity())
        return max(80, tileLifeMs() / Double(d))
    }

    private func runScatterTick() {
        guard running, !paused, !pool.isEmpty else { return }
        let d = effectiveDensity()
        guard d > 0 else { return }
        let t = nowMs()
        let life = tileLifeMs()

        ensureSlotCount(d)
        var pickIndex: Int?
        for i in 0..<d {
            let s = slots[i]
            if s.tile == nil {
                pickIndex = i
                break
            }
            if t - s.bornMs < life { continue }
            if holdsVideo(s, now: t) { continue }
            if let existing = pickIndex {
                if s.bornMs < slots[existing].bornMs { pickIndex = i }
            } else {
                pickIndex = i
            }
        }
        if let idx = pickIndex {
            fillSlot(idx, staggerMs: 0)
            emit()
        }
    }

    private func runSpotlightAndChaosTick() {
        guard running, !paused else { return }
        let t = nowMs()
        var changed = false

        if chaosUntilMs > 0, chaosUntilMs <= t {
            chaosUntilMs = 0
            syncSlots(stagger: false)
            changed = true
        }

        if let sp = spotlight {
            let stillPinned = sp.pinnedUntilMs > t
            if stillPinned != sp.spotlight.isPinned {
                var updated = sp
                updated.spotlight = StageAmbientSpotlight(
                    id: sp.spotlight.id,
                    item: sp.spotlight.item,
                    rect: sp.spotlight.rect,
                    by: sp.spotlight.by,
                    isPinned: stillPinned,
                    playThrough: config.playThrough
                )
                spotlight = updated
                changed = true
            }
            if !stillPinned, t >= sp.baseMs + Double(config.spotlightSeconds) * 1000 {
                let waitingForEnd = config.playThrough && !sp.playedOnce && (t - sp.shownAtMs < Self.holdMaxMs)
                if !waitingForEnd {
                    if config.spotlightAuto, !pool.isEmpty {
                        pickAutoSpotlight()
                    } else {
                        spotlight = nil
                    }
                    changed = true
                }
            }
        } else if config.spotlightAuto, !pool.isEmpty {
            pickAutoSpotlight()
            changed = true
        }

        if changed { emit() }
    }

    private func holdsVideo(_ s: InternalSlot, now t: Double) -> Bool {
        guard config.playThrough, let tile = s.tile, tile.playsVideo, !s.videoEnded else { return false }
        return t - s.shownAtMs < Self.holdMaxMs
    }

    private func ensureSlotCount(_ count: Int) {
        while slots.count < count {
            slots.append(InternalSlot())
        }
    }

    private func syncSlots(stagger: Bool) {
        let d = pool.isEmpty ? 0 : effectiveDensity()
        ensureSlotCount(d)
        var added = 0
        for i in 0..<d {
            if slots[i].tile == nil {
                fillSlot(i, staggerMs: stagger ? min(2400, added * 35) : 0)
                added += 1
            }
        }
        if d < slots.count {
            for i in d..<slots.count {
                slots[i].tile = nil
            }
        }
    }

    private func shuffleSlots() {
        let d = effectiveDensity()
        ensureSlotCount(d)
        var n = 0
        for i in 0..<slots.count {
            if i >= d {
                slots[i].tile = nil
                continue
            }
            if slots[i].tile != nil {
                fillSlot(i, staggerMs: min(1200, n * 25))
                n += 1
            }
        }
        syncSlots(stagger: true)
    }

    private func retrySlotIfEmpty(_ index: Int) {
        guard running, !paused, index < effectiveDensity(), index < slots.count, slots[index].tile == nil, !pool.isEmpty else {
            return
        }
        fillSlot(index, staggerMs: 0)
        emit()
    }

    private func playingVideoCount(excluding slotIndex: Int?) -> Int {
        var count = 0
        for (i, s) in slots.enumerated() where i != slotIndex {
            if s.tile?.playsVideo == true { count += 1 }
        }
        return count
    }

    private func enforceVideoCap() {
        let maxVids = effectiveVideoCap()
        var over = playingVideoCount(excluding: nil) - maxVids
        guard over > 0 else { return }
        let indices = slots.indices
            .filter { slots[$0].tile?.playsVideo == true }
            .sorted { slots[$0].bornMs < slots[$1].bornMs }
        for idx in indices where over > 0 {
            fillSlot(idx, staggerMs: 0)
            over -= 1
        }
    }

    private func fillSlot(_ index: Int, staggerMs: Int) {
        guard let item = pickItem(avoidSpotlight: true) else {
            slots[index].tile = nil
            return
        }
        let d = effectiveDensity()
        let factor = CGFloat.random(in: 0.75...1.3, using: &rng)
        let size = StageAmbientLayout.tileSize(
            for: item,
            density: d,
            tileScale: config.tileScale,
            factor: factor
        )
        let otherRects = slots.enumerated().compactMap { $0.offset == index ? nil : $0.element.tile?.rect }
        let rect = StageAmbientLayout.placeTile(
            size: size,
            existingTiles: otherRects,
            spotlight: spotlight?.spotlight.rect,
            using: &rng
        )

        zCounter += 1
        if zCounter > 90_000 { renumberZ() }

        let canPlayVideo = item.kind == .video && playingVideoCount(excluding: index) < effectiveVideoCap()
        let now = nowMs()
        slots[index].tile = StageAmbientTile(
            id: UUID(),
            slotIndex: index,
            item: item,
            rect: rect,
            zIndex: zCounter,
            playsVideo: canPlayVideo,
            playThrough: config.playThrough,
            staggerMs: staggerMs
        )
        slots[index].bornMs = now
        slots[index].shownAtMs = now
        slots[index].videoEnded = false
        slots[index].failCount = 0
    }

    private func renumberZ() {
        let active = slots.indices.filter { slots[$0].tile != nil }
            .sorted { (slots[$0].tile?.zIndex ?? 0) < (slots[$1].tile?.zIndex ?? 0) }
        for (order, idx) in active.enumerated() {
            if let t = slots[idx].tile {
                slots[idx].tile = StageAmbientTile(
                    id: t.id,
                    slotIndex: t.slotIndex,
                    item: t.item,
                    rect: t.rect,
                    zIndex: order + 1,
                    playsVideo: t.playsVideo,
                    playThrough: t.playThrough,
                    staggerMs: t.staggerMs
                )
            }
        }
        zCounter = active.count + 1
    }

    private func pickItem(avoidSpotlight: Bool) -> StageItem? {
        guard !pool.isEmpty else { return nil }
        var onScreen = Set<String>()
        for s in slots {
            if let id = s.tile?.item.id { onScreen.insert(id) }
        }
        if avoidSpotlight, let sp = spotlight {
            onScreen.insert(sp.itemID)
        }
        var picked = pool[Int.random(in: 0..<pool.count, using: &rng)]
        for _ in 0..<8 {
            if !onScreen.contains(picked.id) { return picked }
            picked = pool[Int.random(in: 0..<pool.count, using: &rng)]
        }
        return picked
    }

    private func setSpotlight(_ raw: StageCanvasSpotlightWire) {
        guard let item = raw.item, Self.isValidItem(item), item.kind == .video else { return }
        let rect = StageAmbientLayout.spotlightRect(for: item, using: &rng)
        let now = nowMs()
        let serverAt = raw.at ?? now
        let hasAction = raw.action != nil && !(raw.action?.isEmpty ?? true)
        let pinnedUntil = raw.pinnedUntil ?? 0
        let sp = StageAmbientSpotlight(
            id: UUID(),
            item: item,
            rect: rect,
            by: raw.by?.isEmpty == false ? raw.by : nil,
            isPinned: pinnedUntil > now,
            playThrough: config.playThrough
        )
        spotlight = InternalSpotlight(
            spotlight: sp,
            itemID: item.id,
            serverAtMs: serverAt,
            baseMs: hasAction ? serverAt : now,
            shownAtMs: now,
            pinnedUntilMs: pinnedUntil,
            playedOnce: false,
            hasServerAction: hasAction
        )
    }

    private func pickAutoSpotlight() {
        let videos = pool.filter { $0.kind == .video }
        guard !videos.isEmpty else {
            spotlight = nil
            return
        }
        var chosen = videos[Int.random(in: 0..<videos.count, using: &rng)]
        for _ in 0..<8 {
            if spotlight?.itemID != chosen.id || videos.count == 1 { break }
            chosen = videos[Int.random(in: 0..<videos.count, using: &rng)]
        }
        setSpotlight(StageCanvasSpotlightWire(item: chosen, by: nil, action: nil, pinnedUntil: nil, at: nowMs()))
    }

    // MARK: - Helpers

    private func nowMs() -> Double {
        Date().timeIntervalSince1970 * 1000 + clockOffsetMs
    }

    private func mergeConfig(base: StageAmbientConfig, patch: StageCanvasConfigWire) -> StageAmbientConfig {
        StageAmbientConfig(
            density: patch.density ?? base.density,
            tileSeconds: patch.tileSeconds ?? base.tileSeconds,
            tileScale: patch.tileScale ?? base.tileScale,
            spotlightAuto: patch.spotlightAuto ?? base.spotlightAuto,
            spotlightSeconds: patch.spotlightSeconds ?? base.spotlightSeconds,
            sound: patch.sound ?? base.sound,
            soundAll: patch.soundAll ?? base.soundAll,
            playThrough: patch.playThrough ?? base.playThrough,
            videoMax: patch.videoMax ?? base.videoMax
        )
    }

    private static func isValidItem(_ item: StageItem) -> Bool {
        guard !item.id.isEmpty, let url = item.url, let scheme = url.scheme?.lowercased() else { return false }
        return scheme == "http" || scheme == "https"
    }

    private static func stripQuery(_ url: URL) -> URL {
        guard var comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        comps.query = nil
        comps.fragment = nil
        while comps.path.hasSuffix("/") && comps.path.count > 1 {
            comps.path.removeLast()
        }
        return comps.url ?? url
    }

    static func webSocketURL(from liveURL: URL) -> URL? {
        guard var comps = URLComponents(url: stripQuery(liveURL), resolvingAgainstBaseURL: false) else { return nil }
        comps.scheme = comps.scheme?.lowercased() == "http" ? "ws" : "wss"
        let basePath = comps.path.hasSuffix("/") ? String(comps.path.dropLast()) : comps.path
        comps.path = basePath + "/ws"
        return comps.url
    }

    private func makeSnapshot() -> StageAmbientSnapshot {
        let activeTiles = slots.compactMap(\.tile).sorted { $0.zIndex < $1.zIndex }
        return StageAmbientSnapshot(
            connectionState: connectionState,
            config: config,
            effectiveDensity: effectiveDensity(),
            localDensityOverride: localDensityOverride,
            poolCount: pool.count,
            tiles: activeTiles,
            spotlight: spotlight?.spotlight,
            isChaosActive: chaosUntilMs > nowMs(),
            isPaused: paused
        )
    }

    private func emit() {
        let next = makeSnapshot()
        guard next != lastPublished else { return }
        lastPublished = next
        continuation.yield(next)
    }
}
