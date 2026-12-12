import CobaltKit
import Foundation
import Observation

// Process/screen coordinator for the Apple TV Stage Ambient Wallpaper.
// Wraps `StageAmbientEngine` (`CobaltKit`), observes `AppLifecycle.shared` so decoding pauses when
// backgrounded, auto-recovers if the owner rotates the stage link token, and keeps the TV experience
// silent by default (matching macOS `StageWallpaper`) with an optional Spotlight Audio toggle.

@MainActor @Observable
final class TVWallpaperModel: LifecycleAware {
    enum LoadPhase: Equatable {
        case idle
        case loadingStage
        case running
        case stageUnavailable
        case failed(String)
    }

    private(set) var phase: LoadPhase = .idle
    private(set) var snapshot: StageAmbientSnapshot = .empty
    /// Silent by default like macOS desktop wallpaper (`?ambient=1`); owner can optionally unmute the spotlight on TV.
    var spotlightSoundEnabled: Bool = false

    @ObservationIgnored private let engine: StageAmbientEngine
    @ObservationIgnored private var listenTask: Task<Void, Never>?
    @ObservationIgnored private var startTask: Task<Void, Never>?
    @ObservationIgnored private var activeLiveURL: URL?
    @ObservationIgnored private var isVisible = false
    @ObservationIgnored private var userPaused = false
    @ObservationIgnored private weak var appModel: AppModel?
    @ObservationIgnored private var lastConnectionState: StageAmbientConnectionState = .idle
    @ObservationIgnored private var lastReportedPoolCount: Int?
    @ObservationIgnored private var lastReportedDensity: Int?

    private static let hardwareVideoCap = 5

    init() {
        // Apple TV 4K handles up to 5 scatter videos + 1 spotlight video smoothly in hardware without dropping frames.
        self.engine = StageAmbientEngine(hardwareVideoCap: Self.hardwareVideoCap, enableWebSocket: true)
        AppLifecycle.shared.register(self, order: .media)
        self.listenTask = Task { [weak self, engine] in
            for await snap in engine.snapshots {
                guard let self else { return }
                self.observeSnapshotTransition(snap)
                if snap != self.snapshot {
                    self.snapshot = snap
                }
                if snap.connectionState == .rotated {
                    await self.handleRotatedToken()
                }
            }
        }
    }

    func activate(with model: AppModel) {
        appModel = model
        isVisible = true
        syncPausedState()

        if let existing = model.stage.stage?.liveURL, existing == activeLiveURL, phase == .running {
            return
        }
        startOrReload(with: model)
    }

    func deactivate() {
        isVisible = false
        syncPausedState()
    }

    func stopCompletely() {
        isVisible = false
        startTask?.cancel()
        startTask = nil
        activeLiveURL = nil
        lastConnectionState = .idle
        lastReportedPoolCount = nil
        lastReportedDensity = nil
        phase = .idle
        let eng = engine
        Task { await eng.stop() }
    }

    func startOrReload(with model: AppModel) {
        appModel = model
        let isReload = activeLiveURL != nil
        startTask?.cancel()
        startTask = Task { @MainActor [weak self] in
            guard let self else { return }
            self.phase = .loadingStage
            await model.stage.load()
            guard !Task.isCancelled else { return }
            if let stage = model.stage.stage {
                self.activeLiveURL = stage.liveURL
                self.lastReportedPoolCount = nil
                self.lastReportedDensity = nil
                self.phase = .running
                TVAnalytics.event("tv_wallpaper_started", values: [
                    "hardware_video_cap": .int(Self.hardwareVideoCap),
                    "is_reload": .bool(isReload),
                ])
                Telemetry.log(.info, .ui, "tv wallpaper started", data: [
                    "is_reload": .bool(isReload),
                ])
                let eng = self.engine
                let url = stage.liveURL
                Task { await eng.start(liveURL: url) }
                self.syncPausedState()
                return
            }
            switch model.stage.state {
            case .failed(.off):
                self.phase = .stageUnavailable
                Telemetry.log(.warn, .net, "tv wallpaper stage unavailable")
            case .failed(let err):
                self.phase = .failed(Self.message(for: err))
                Telemetry.log(.warn, .net, "tv wallpaper stage load failed", data: [
                    "reason": .string(Self.stageErrorCode(err)),
                ])
            default:
                self.phase = .failed("Could not load stage settings.")
                Telemetry.log(.warn, .net, "tv wallpaper stage load failed", data: ["reason": .string("unknown")])
            }
        }
    }

    func togglePause() {
        userPaused.toggle()
        syncPausedState()
    }

    func shuffleNow() {
        let eng = engine
        Task { await eng.localShuffle() }
    }

    func skipSpotlight() {
        let eng = engine
        Task { await eng.localSkipSpotlight() }
    }

    func setDensityOverride(_ density: Int?) {
        let eng = engine
        Task { await eng.setLocalDensityOverride(density) }
    }

    func reportTileVideoEnded(_ id: UUID) {
        let eng = engine
        Task { await eng.reportTileVideoEnded(id) }
    }

    func reportTileFailed(_ id: UUID) {
        let tile = snapshot.tiles.first { $0.id == id }
        let mediaKind = tile.map { $0.item.kind == .video ? "video" : "image" } ?? "unknown"
        let playsVideo = tile?.playsVideo ?? false
        var values: [String: TelemetryValue] = [
            "media_kind": .string(mediaKind),
            "plays_video": .bool(playsVideo),
        ]
        if let slotIndex = tile?.slotIndex {
            values["slot_index"] = .int(slotIndex)
        }
        TVAnalytics.event("tv_wallpaper_tile_failed", values: values)
        Telemetry.log(.warn, .ui, "tv wallpaper tile failed", data: values)
        let eng = engine
        Task { await eng.reportTileFailed(id) }
    }

    func reportVideoError(role: String, source: String, domain: String, code: Int) {
        let values: [String: TelemetryValue] = [
            "role": .string(role),
            "source": .string(source),
            "error_domain": .string(TVAnalytics.sanitizedReason(domain, maxChars: 64)),
            "error_code": .int(code),
        ]
        TVAnalytics.event("tv_wallpaper_video_error", values: values)
        Telemetry.log(.warn, .ui, "tv wallpaper video error", data: values)
    }

    func reportSpotlightEnded(_ id: UUID) {
        let eng = engine
        Task { await eng.reportSpotlightEnded(id) }
    }

    func lifecycle(_ event: LifecycleEvent, snapshot: LifecycleSnapshot) {
        syncPausedState(foreground: snapshot.isForeground)
    }

    private func observeSnapshotTransition(_ next: StageAmbientSnapshot) {
        let prev = lastConnectionState
        let curr = next.connectionState
        if prev != curr {
            lastConnectionState = curr
            if prev == .live, curr != .live, curr != .idle {
                let values: [String: TelemetryValue] = [
                    "previous_state": .string(Self.connectionLabel(prev)),
                    "new_state": .string(Self.connectionLabel(curr)),
                    "poolCount": .int(next.poolCount),
                ]
                TVAnalytics.event("tv_wallpaper_ws_disconnected", values: values)
                Telemetry.log(.warn, .net, "tv wallpaper ws disconnected", data: values)
            }
        }

        if curr == .live, next.poolCount > 0 {
            let changed = lastReportedPoolCount != next.poolCount || lastReportedDensity != next.effectiveDensity
            if changed {
                lastReportedPoolCount = next.poolCount
                lastReportedDensity = next.effectiveDensity
                TVAnalytics.event("tv_wallpaper_state_loaded", values: [
                    "poolCount": .int(next.poolCount),
                    "density": .int(next.effectiveDensity),
                    "tileCount": .int(next.tiles.count),
                    "hasSpotlight": .bool(next.spotlight != nil),
                ])
            }
        }
    }

    private static func connectionLabel(_ state: StageAmbientConnectionState) -> String {
        switch state {
        case .idle: "idle"
        case .connecting: "connecting"
        case .live: "live"
        case .reconnecting: "reconnecting"
        case .rotated: "rotated"
        case .failed: "failed"
        }
    }

    private static func stageErrorCode(_ error: StageError) -> String {
        switch error {
        case .off: "off"
        case .offline: "offline"
        case .unavailable: "unavailable"
        default: "other"
        }
    }

    private func syncPausedState(foreground: Bool? = nil) {
        let fg = foreground ?? AppLifecycle.shared.snapshot.isForeground
        let shouldPause = !isVisible || !fg || userPaused
        let eng = engine
        Task { await eng.setPaused(shouldPause) }
    }

    private func handleRotatedToken() async {
        guard let model = appModel, isVisible else { return }
        activeLiveURL = nil
        startOrReload(with: model)
    }

    private static func message(for error: StageError) -> String {
        switch error {
        case .off: "Studio is turned off on this server."
        case .offline: "Could not reach your Capystore server."
        case .unavailable: "Your Capystore server is temporarily unavailable."
        default: "Could not load Studio right now."
        }
    }
}
