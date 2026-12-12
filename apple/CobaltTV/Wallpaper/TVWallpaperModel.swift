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

    init() {
        // Apple TV 4K handles up to 5 scatter videos + 1 spotlight video smoothly in hardware without dropping frames.
        self.engine = StageAmbientEngine(hardwareVideoCap: 5, enableWebSocket: true)
        AppLifecycle.shared.register(self, order: .media)
        self.listenTask = Task { [weak self, engine] in
            for await snap in engine.snapshots {
                guard let self else { return }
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
        phase = .idle
        let eng = engine
        Task { await eng.stop() }
    }

    func startOrReload(with model: AppModel) {
        appModel = model
        startTask?.cancel()
        startTask = Task { @MainActor [weak self] in
            guard let self else { return }
            self.phase = .loadingStage
            await model.stage.load()
            guard !Task.isCancelled else { return }
            if let stage = model.stage.stage {
                self.activeLiveURL = stage.liveURL
                self.phase = .running
                let eng = self.engine
                let url = stage.liveURL
                Task { await eng.start(liveURL: url) }
                self.syncPausedState()
                return
            }
            switch model.stage.state {
            case .failed(.off):
                self.phase = .stageUnavailable
            case .failed(let err):
                self.phase = .failed(Self.message(for: err))
            default:
                self.phase = .failed("Could not load stage settings.")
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
        let eng = engine
        Task { await eng.reportTileFailed(id) }
    }

    func reportSpotlightEnded(_ id: UUID) {
        let eng = engine
        Task { await eng.reportSpotlightEnded(id) }
    }

    func lifecycle(_ event: LifecycleEvent, snapshot: LifecycleSnapshot) {
        syncPausedState(foreground: snapshot.isForeground)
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
