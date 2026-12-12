import CobaltKit
import CoreGraphics
import Foundation
import Observation

// Process/screen coordinator for the standalone Apple TV Gallery Ambient Wallpaper.
// Runs 100% locally off the user's Capystore Gallery / Library (`appModel.library` & `appModel.shareSets`)
// with zero calls to OBS or Stage (`GET /stage`, `<liveURL>/state`, `<liveURL>/ws`).
// Persists wallpaper preferences in `UserDefaults` and observes `AppLifecycle.shared` so decoding pauses
// immediately when backgrounded or when switching away from the Wallpaper tab.

@MainActor @Observable
final class TVWallpaperModel: LifecycleAware {
    enum LoadPhase: Equatable {
        case idle
        case loadingLibrary
        case running
        case empty(String)
        case failed(String)
    }

    private enum DefaultsKey {
        static let layoutStyle = "tv.wallpaper.layoutStyle"
        static let density = "tv.wallpaper.density"
        static let tileSeconds = "tv.wallpaper.tileSeconds"
        static let tileScale = "tv.wallpaper.tileScale"
        static let spotlightAuto = "tv.wallpaper.spotlightAuto"
        static let spotlightSeconds = "tv.wallpaper.spotlightSeconds"
        static let playThrough = "tv.wallpaper.playThrough"
        static let spotlightSound = "tv.wallpaper.spotlightSound"
        static let sourceKind = "tv.wallpaper.sourceKind"
        static let sourceID = "tv.wallpaper.sourceID"
        static let sourceName = "tv.wallpaper.sourceName"
        static let kindFilter = "tv.wallpaper.kindFilter"
        static let animatedOnly = "tv.wallpaper.animatedOnly"
    }

    private(set) var phase: LoadPhase = .idle
    private(set) var snapshot: StageAmbientSnapshot = .empty
    private(set) var poolItems: [StageItem] = []
    private(set) var slideSeed: Int = 0
    private(set) var slideStep: Int = 0

    /// Persisted local wallpaper settings (Apple TV only; never tied to Stage/OBS).
    private(set) var layoutStyle: TVWallpaperLayoutStyle
    private(set) var source: TVGallerySource
    private(set) var kindFilter: TVGalleryMediaKind
    private(set) var animatedOnly: Bool
    private(set) var isUserPaused: Bool = false
    private(set) var density: Int
    private(set) var tileSeconds: Int
    private(set) var tileScale: Double
    private(set) var spotlightAuto: Bool
    private(set) var spotlightSeconds: Int
    private(set) var playThrough: Bool
    var spotlightSoundEnabled: Bool {
        didSet {
            guard spotlightSoundEnabled != oldValue else { return }
            defaults.set(spotlightSoundEnabled, forKey: DefaultsKey.spotlightSound)
            onStateChanged?()
        }
    }

    @ObservationIgnored var onStateChanged: (() -> Void)?

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let engine: StageAmbientEngine
    @ObservationIgnored private var listenTask: Task<Void, Never>?
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var activeTokens: Set<UUID> = []
    @ObservationIgnored private var legacyVisible = false
    @ObservationIgnored private var userPaused = false
    @ObservationIgnored private var hasLoadedPool = false
    @ObservationIgnored private weak var appModel: AppModel?
    @ObservationIgnored private var lastConnectionState: StageAmbientConnectionState = .idle
    @ObservationIgnored private var lastReportedPoolCount: Int?
    @ObservationIgnored private var lastReportedDensity: Int?

    private static let hardwareVideoCap = 5

    private var isVisible: Bool { !activeTokens.isEmpty || legacyVisible }

    var ambientConfig: StageAmbientConfig {
        StageAmbientConfig(
            density: density,
            tileSeconds: tileSeconds,
            tileScale: tileScale,
            spotlightAuto: spotlightAuto,
            spotlightSeconds: spotlightSeconds,
            sound: spotlightSoundEnabled,
            soundAll: false,
            playThrough: playThrough,
            videoMax: 5
        )
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.layoutStyle = defaults.string(forKey: DefaultsKey.layoutStyle)
            .flatMap(TVWallpaperLayoutStyle.init(rawValue:)) ?? .scatter

        let savedDensity = defaults.object(forKey: DefaultsKey.density) as? Int
        self.density = StageRule.clamp(savedDensity ?? 30, to: StageRule.densityRange)

        let savedSeconds = defaults.object(forKey: DefaultsKey.tileSeconds) as? Int
        self.tileSeconds = StageRule.clamp(savedSeconds ?? 10, to: StageRule.tileSecondsRange)

        let savedScale = defaults.object(forKey: DefaultsKey.tileScale) as? Double
        self.tileScale = StageRule.clamp(savedScale ?? 1.0, to: StageRule.tileScaleRange)

        self.spotlightAuto = (defaults.object(forKey: DefaultsKey.spotlightAuto) as? Bool) ?? true

        let savedSpotSecs = defaults.object(forKey: DefaultsKey.spotlightSeconds) as? Int
        self.spotlightSeconds = StageRule.clamp(savedSpotSecs ?? 20, to: StageRule.spotlightSecondsRange)

        self.playThrough = (defaults.object(forKey: DefaultsKey.playThrough) as? Bool) ?? false
        self.spotlightSoundEnabled = (defaults.object(forKey: DefaultsKey.spotlightSound) as? Bool) ?? false
        self.kindFilter = defaults.string(forKey: DefaultsKey.kindFilter)
            .flatMap(TVGalleryMediaKind.init(rawValue:)) ?? .all
        self.animatedOnly = (defaults.object(forKey: DefaultsKey.animatedOnly) as? Bool) ?? false
        self.source = Self.loadSavedSource(from: defaults)

        // Apple TV 4K handles up to 5 scatter videos + 1 spotlight video smoothly in hardware without dropping frames.
        self.engine = StageAmbientEngine(hardwareVideoCap: Self.hardwareVideoCap, enableWebSocket: false)
        AppLifecycle.shared.register(self, order: .media)
        self.listenTask = Task { [weak self, engine] in
            for await snap in engine.snapshots {
                guard let self else { return }
                self.observeSnapshotTransition(snap)
                if snap != self.snapshot {
                    self.snapshot = snap
                }
            }
        }
    }

    // MARK: - Presentation & Lifecycle

    func activate(with model: AppModel) {
        legacyVisible = true
        activateCommon(with: model)
    }

    func activate(token: UUID, with model: AppModel) {
        activeTokens.insert(token)
        activateCommon(with: model)
    }

    private func activateCommon(with model: AppModel) {
        appModel = model
        syncPausedState()

        if hasLoadedPool, phase == .running, max(poolItems.count, snapshot.poolCount) > 0 {
            return
        }
        reloadPool(with: model, replaceExisting: false)
    }

    func deactivate() {
        legacyVisible = false
        activeTokens.removeAll()
        syncPausedState()
    }

    func deactivate(token: UUID) {
        activeTokens.remove(token)
        syncPausedState()
    }

    func stopCompletely() {
        legacyVisible = false
        activeTokens.removeAll()
        loadTask?.cancel()
        loadTask = nil
        hasLoadedPool = false
        poolItems = []
        lastConnectionState = .idle
        lastReportedPoolCount = nil
        lastReportedDensity = nil
        phase = .idle
        let eng = engine
        Task { await eng.stop() }
        onStateChanged?()
    }

    // MARK: - Gallery Integration & Pool Loading

    /// Launches the Ambient Wallpaper directly from the Gallery tab with the user's current view (Whole Library,
    /// Search, Collection, or Set + Kind filter). Starts immediately with zero extra network wait.
    func launchFromGallery(
        source nextSource: TVGallerySource,
        kindFilter nextKind: TVGalleryMediaKind,
        items: [TVGalleryItem],
        appModel model: AppModel
    ) {
        self.appModel = model
        animatedOnly = false
        defaults.set(false, forKey: DefaultsKey.animatedOnly)
        setSourceAndKind(nextSource, kindFilter: nextKind)
        loadTask?.cancel()
        loadTask = nil

        let stageItems = items.map(\.stageItem)
        if stageItems.isEmpty {
            hasLoadedPool = true
            poolItems = []
            phase = .empty("No matching items in \(nextSource.displayName).")
            let eng = engine
            Task { await eng.updatePool([], replaceExisting: true) }
            onStateChanged?()
            return
        }

        let wasRunning = hasLoadedPool && phase == .running
        hasLoadedPool = true
        lastReportedPoolCount = nil
        lastReportedDensity = nil
        poolItems = stageItems
        phase = .running
        TVAnalytics.event("tv_wallpaper_started", values: [
            "hardware_video_cap": .int(Self.hardwareVideoCap),
            "is_reload": .bool(wasRunning),
            "source_kind": .string(Self.sourceAnalyticsKind(nextSource)),
            "item_count": .int(stageItems.count),
        ])
        Telemetry.log(.info, .ui, "tv wallpaper started", data: [
            "is_reload": .bool(wasRunning),
            "source_kind": .string(Self.sourceAnalyticsKind(nextSource)),
            "item_count": .int(stageItems.count),
        ])
        let cfg = ambientConfig
        let eng = engine
        Task {
            if wasRunning {
                await eng.updateConfig(cfg)
                await eng.updatePool(stageItems, replaceExisting: true)
            } else {
                await eng.start(items: stageItems, config: cfg)
            }
        }
        syncPausedState()
        onStateChanged?()

        // Silently page more library items in the background when browsing Whole Library so random variety grows up to 400 posts.
        if case .all = nextSource, model.library.hasMore, model.library.posts.count < 400 {
            loadTask = Task { @MainActor [weak self] in
                await model.library.loadAll(cap: 400)
                guard !Task.isCancelled, let self, self.source == .all else { return }
                let resolved = TVGalleryMapper.resolveItems(
                    source: .all,
                    kindFilter: self.kindFilter,
                    appModel: model,
                    expandGalleries: true
                )
                let enriched = self.stageItems(from: resolved)
                if !enriched.isEmpty {
                    self.mergePoolItems(enriched)
                    let eng = self.engine
                    Task { await eng.updatePool(enriched, replaceExisting: false) }
                }
            }
        }
    }

    func selectSource(_ nextSource: TVGallerySource, kindFilter nextKind: TVGalleryMediaKind? = nil) {
        if let nextKind {
            animatedOnly = false
            defaults.set(false, forKey: DefaultsKey.animatedOnly)
            setSourceAndKind(nextSource, kindFilter: nextKind)
        } else {
            setSourceAndKind(nextSource, kindFilter: kindFilter)
        }
        guard let model = appModel else { return }
        reloadPool(with: model, replaceExisting: true)
    }

    func setKindFilter(_ kind: TVGalleryMediaKind) {
        let changed = kindFilter != kind || animatedOnly
        animatedOnly = false
        defaults.set(false, forKey: DefaultsKey.animatedOnly)
        setSourceAndKind(source, kindFilter: kind)
        guard changed, let model = appModel else { return }
        reloadPool(with: model, replaceExisting: true)
    }

    func reloadPool(with model: AppModel? = nil, replaceExisting: Bool = true) {
        guard let model = model ?? appModel else { return }
        self.appModel = model
        loadTask?.cancel()

        let currentSource = source
        let currentKind = kindFilter
        let shouldShowLoading = !hasLoadedPool || phase != .running

        loadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            if shouldShowLoading {
                self.phase = .loadingLibrary
            }

            switch currentSource {
            case .all:
                await self.loadLibraryPool(model: model, kind: currentKind, replaceExisting: replaceExisting)
            case .search(let query):
                await self.loadSearchPool(query: query, model: model, kind: currentKind, replaceExisting: replaceExisting)
            case .collection, .group:
                await self.loadShareSourcePool(source: currentSource, model: model, kind: currentKind, replaceExisting: replaceExisting)
            }
        }
    }

    private func stageItems(from galleryItems: [TVGalleryItem]) -> [StageItem] {
        if animatedOnly {
            return galleryItems.filter(\.isAnimatedHint).map(\.stageItem)
        }
        return galleryItems.map(\.stageItem)
    }

    private func mergePoolItems(_ next: [StageItem]) {
        guard next.map(\.id) != poolItems.map(\.id) else { return }
        let prevCount = poolItems.count
        poolItems = next
        if prevCount != next.count {
            onStateChanged?()
        }
    }

    private var activeKindEmptyLabel: String {
        if animatedOnly { return "animated media" }
        return kindFilter == .all ? "media" : kindFilter.label.lowercased()
    }

    private func loadLibraryPool(model: AppModel, kind: TVGalleryMediaKind, replaceExisting: Bool) async {
        if model.library.posts.isEmpty {
            await model.library.refresh()
            guard !Task.isCancelled else { return }
        }

        let initialItems = stageItems(from: TVGalleryMapper.resolveItems(
            source: .all,
            kindFilter: kind,
            appModel: model,
            expandGalleries: true
        ))

        if !initialItems.isEmpty {
            applyLoadedPool(initialItems, replaceExisting: replaceExisting)
        } else if let failure = model.library.failure {
            hasLoadedPool = false
            poolItems = []
            phase = .failed(Self.message(for: failure))
            onStateChanged?()
            return
        }

        // Page up to 400 posts in the background so the wallpaper showcases deep variety across the library.
        if model.library.hasMore && model.library.posts.count < 400 {
            await model.library.loadAll(cap: 400)
            guard !Task.isCancelled, self.source == .all else { return }
        }

        let fullItems = stageItems(from: TVGalleryMapper.resolveItems(
            source: .all,
            kindFilter: self.kindFilter,
            appModel: model,
            expandGalleries: true
        ))

        if fullItems.isEmpty {
            if let failure = model.library.failure {
                phase = .failed(Self.message(for: failure))
            } else {
                hasLoadedPool = true
                poolItems = []
                phase = .empty("No \(activeKindEmptyLabel) found in your library yet.")
            }
            onStateChanged?()
            return
        }

        if initialItems.isEmpty {
            applyLoadedPool(fullItems, replaceExisting: replaceExisting)
        } else {
            mergePoolItems(fullItems)
            let eng = engine
            Task { await eng.updatePool(fullItems, replaceExisting: false) }
        }
    }

    private func loadSearchPool(query: String, model: AppModel, kind: TVGalleryMediaKind, replaceExisting: Bool) async {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            await loadLibraryPool(model: model, kind: kind, replaceExisting: replaceExisting)
            return
        }
        if model.library.posts.isEmpty {
            await model.library.refresh()
            guard !Task.isCancelled else { return }
        }
        if model.library.query.trimmingCharacters(in: .whitespacesAndNewlines) != trimmed {
            model.library.query = trimmed
            // Wait briefly for server semantic search debounce/response while local title matches remain ready.
            try? await Task.sleep(for: .milliseconds(700))
            guard !Task.isCancelled else { return }
        }
        let items = stageItems(from: TVGalleryMapper.resolveItems(
            source: .search(trimmed),
            kindFilter: kind,
            appModel: model,
            expandGalleries: true
        ))

        if items.isEmpty {
            hasLoadedPool = true
            poolItems = []
            phase = .empty("No matches for \"\(trimmed)\" (\(animatedOnly ? "Animated" : kind.label)).")
            let eng = engine
            Task { await eng.updatePool([], replaceExisting: true) }
            onStateChanged?()
        } else {
            applyLoadedPool(items, replaceExisting: replaceExisting)
        }
    }

    private func loadShareSourcePool(
        source currentSource: TVGallerySource,
        model: AppModel,
        kind: TVGalleryMediaKind,
        replaceExisting: Bool
    ) async {
        if model.shareSets.state == .idle || model.shareSets.sets.isEmpty {
            await model.shareSets.refresh()
            guard !Task.isCancelled else { return }
        }
        if model.library.posts.isEmpty {
            await model.library.refresh()
            guard !Task.isCancelled else { return }
        }

        let items = stageItems(from: TVGalleryMapper.resolveItems(
            source: currentSource,
            kindFilter: kind,
            appModel: model,
            expandGalleries: true
        ))

        if items.isEmpty {
            if case .failed(let msg) = model.shareSets.state {
                phase = .failed(msg)
            } else {
                hasLoadedPool = true
                poolItems = []
                phase = .empty("No \(activeKindEmptyLabel) found in \(currentSource.displayName).")
                let eng = engine
                Task { await eng.updatePool([], replaceExisting: true) }
            }
            onStateChanged?()
            return
        }

        applyLoadedPool(items, replaceExisting: replaceExisting)
    }

    private func applyLoadedPool(_ items: [StageItem], replaceExisting: Bool) {
        let wasRunning = hasLoadedPool && phase == .running
        hasLoadedPool = true
        lastReportedPoolCount = nil
        lastReportedDensity = nil
        poolItems = items
        phase = .running
        TVAnalytics.event("tv_wallpaper_started", values: [
            "hardware_video_cap": .int(Self.hardwareVideoCap),
            "is_reload": .bool(wasRunning),
            "source_kind": .string(Self.sourceAnalyticsKind(source)),
            "item_count": .int(items.count),
        ])
        Telemetry.log(.info, .ui, "tv wallpaper started", data: [
            "is_reload": .bool(wasRunning),
            "source_kind": .string(Self.sourceAnalyticsKind(source)),
            "item_count": .int(items.count),
        ])
        let cfg = ambientConfig
        let eng = engine
        Task {
            if wasRunning {
                await eng.updateConfig(cfg)
                await eng.updatePool(items, replaceExisting: replaceExisting)
            } else {
                await eng.start(items: items, config: cfg)
            }
        }
        syncPausedState()
        onStateChanged?()
    }

    // MARK: - Settings & Controls

    func setLayoutStyle(_ style: TVWallpaperLayoutStyle) {
        guard layoutStyle != style else { return }
        layoutStyle = style
        defaults.set(style.rawValue, forKey: DefaultsKey.layoutStyle)
        syncPausedState()
        TVAnalytics.event("tv_wallpaper_layout_changed", values: [
            "layout": .string(style.rawValue),
        ])
        onStateChanged?()
    }

    func setPaused(_ paused: Bool) {
        guard userPaused != paused else { return }
        userPaused = paused
        isUserPaused = paused
        syncPausedState()
        onStateChanged?()
    }

    func setDensity(_ next: Int) {
        let clamped = StageRule.clamp(next, to: StageRule.densityRange)
        guard density != clamped else { return }
        density = clamped
        defaults.set(clamped, forKey: DefaultsKey.density)
        pushConfigToEngine()
        onStateChanged?()
    }

    func setTileSeconds(_ next: Int) {
        let clamped = StageRule.clamp(next, to: StageRule.tileSecondsRange)
        guard tileSeconds != clamped else { return }
        tileSeconds = clamped
        defaults.set(clamped, forKey: DefaultsKey.tileSeconds)
        pushConfigToEngine()
        onStateChanged?()
    }

    func setTileScale(_ next: Double) {
        let clamped = StageRule.clamp(next, to: StageRule.tileScaleRange)
        guard tileScale != clamped else { return }
        tileScale = clamped
        defaults.set(clamped, forKey: DefaultsKey.tileScale)
        pushConfigToEngine()
    }

    func setSpotlightAuto(_ next: Bool) {
        guard spotlightAuto != next else { return }
        spotlightAuto = next
        defaults.set(next, forKey: DefaultsKey.spotlightAuto)
        pushConfigToEngine()
    }

    func setPlayThrough(_ next: Bool) {
        guard playThrough != next else { return }
        playThrough = next
        defaults.set(next, forKey: DefaultsKey.playThrough)
        pushConfigToEngine()
    }

    private func pushConfigToEngine() {
        let cfg = ambientConfig
        let eng = engine
        Task { await eng.updateConfig(cfg) }
    }

    func togglePause() {
        setPaused(!userPaused)
    }

    func shuffleNow() {
        if poolItems.count > 1 {
            poolItems.shuffle()
        }
        slideSeed += 1
        let eng = engine
        Task { await eng.localShuffle() }
        onStateChanged?()
    }

    func skipSpotlight() {
        slideStep += 1
        let eng = engine
        Task { await eng.localSkipSpotlight() }
    }

    func nextSlide() {
        slideStep += 1
        if layoutStyle == .scatter {
            let eng = engine
            Task { await eng.localSkipSpotlight() }
        }
    }

    // MARK: - Remote State & Control (iPhone / iPad / Mac)

    func buildRemoteState(isPureFullscreen: Bool) -> TVWallpaperRemoteState {
        let sourceKind: String
        let sourceID: String?
        switch source {
        case .all:
            sourceKind = "all"
            sourceID = nil
        case .search(let query):
            sourceKind = "search"
            sourceID = query
        case .collection(let id, _):
            sourceKind = "collection"
            sourceID = id
        case .group(let id, _):
            sourceKind = "group"
            sourceID = id
        }

        let remoteKind: String
        if animatedOnly {
            remoteKind = "animated"
        } else {
            switch kindFilter {
            case .all: remoteKind = "all"
            case .videos: remoteKind = "video"
            case .images: remoteKind = "image"
            }
        }

        return TVWallpaperRemoteState(
            layout: layoutStyle,
            isPaused: userPaused,
            isPureFullscreen: isPureFullscreen,
            spotlightSound: spotlightSoundEnabled,
            density: density,
            tileSeconds: tileSeconds,
            sourceKind: sourceKind,
            sourceID: sourceID,
            sourceLabel: source.displayName,
            kindFilter: remoteKind,
            poolCount: max(poolItems.count, snapshot.poolCount)
        )
    }

    func applyRemoteAction(_ action: TVWallpaperRemoteAction, setPureFullscreen: (Bool) -> Void) {
        switch action {
        case .setLayout(let style):
            setLayoutStyle(style)
        case .setPaused(let paused):
            setPaused(paused)
        case .shuffle:
            shuffleNow()
        case .nextItem:
            nextSlide()
        case .setPureFullscreen(let active):
            setPureFullscreen(active)
            onStateChanged?()
        case .setSpotlightSound(let enabled):
            spotlightSoundEnabled = enabled
        case .setDensity(let value):
            setDensity(value)
        case .setTileSeconds(let seconds):
            setTileSeconds(seconds)
        case .setKindFilter(let raw):
            switch raw.lowercased() {
            case "animated":
                let changed = !animatedOnly || kindFilter != .images
                animatedOnly = true
                defaults.set(true, forKey: DefaultsKey.animatedOnly)
                setSourceAndKind(source, kindFilter: .images)
                if changed, let model = appModel {
                    reloadPool(with: model, replaceExisting: true)
                }
            case "video", "videos":
                setKindFilter(.videos)
            case "image", "images":
                setKindFilter(.images)
            default:
                setKindFilter(.all)
            }
        case .setSourceAll:
            selectSource(.all)
        case .setSourceSearch(let query):
            let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                selectSource(.all)
            } else {
                selectSource(.search(trimmed))
            }
        case .setSourceCollection(let id, let name):
            selectSource(.collection(id: id, name: name))
        case .setSourceGroup(let id, let name):
            selectSource(.group(id: id, name: name))
        }
    }

    func reportTileReady(_ id: UUID) {
        let eng = engine
        Task { await eng.reportTileReady(id) }
    }

    func reportTileVideoDegraded(_ id: UUID) {
        let eng = engine
        Task { await eng.reportTileVideoDegraded(id) }
    }

    func reportTileNaturalSize(_ id: UUID, size: CGSize) {
        let eng = engine
        Task { await eng.reportTileNaturalSize(id, size: size) }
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

    func reportSpotlightReady(_ id: UUID) {
        let eng = engine
        Task { await eng.reportSpotlightReady(id) }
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

    func reportSpotlightFailed(_ id: UUID) {
        let eng = engine
        Task { await eng.reportSpotlightFailed(id) }
    }

    func reportSpotlightNaturalSize(_ id: UUID, size: CGSize) {
        let eng = engine
        Task { await eng.reportSpotlightNaturalSize(id, size: size) }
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
                let poolChanged = lastReportedPoolCount != next.poolCount
                lastReportedPoolCount = next.poolCount
                lastReportedDensity = next.effectiveDensity
                TVAnalytics.event("tv_wallpaper_state_loaded", values: [
                    "poolCount": .int(next.poolCount),
                    "density": .int(next.effectiveDensity),
                    "tileCount": .int(next.tiles.count),
                    "hasSpotlight": .bool(next.spotlight != nil),
                ])
                if poolChanged {
                    onStateChanged?()
                }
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

    private static func sourceAnalyticsKind(_ source: TVGallerySource) -> String {
        switch source {
        case .all: "all"
        case .search: "search"
        case .collection: "collection"
        case .group: "group"
        }
    }

    private func syncPausedState(foreground: Bool? = nil) {
        let fg = foreground ?? AppLifecycle.shared.snapshot.isForeground
        let shouldPause = !isVisible || !fg || userPaused || layoutStyle != .scatter
        let eng = engine
        Task { await eng.setPaused(shouldPause) }
    }

    // MARK: - Persistence Helpers

    private func setSourceAndKind(_ nextSource: TVGallerySource, kindFilter nextKind: TVGalleryMediaKind) {
        let changed = source != nextSource || kindFilter != nextKind
        source = nextSource
        kindFilter = nextKind
        defaults.set(nextKind.rawValue, forKey: DefaultsKey.kindFilter)
        switch nextSource {
        case .all:
            defaults.set("all", forKey: DefaultsKey.sourceKind)
            defaults.removeObject(forKey: DefaultsKey.sourceID)
            defaults.removeObject(forKey: DefaultsKey.sourceName)
        case .search(let q):
            defaults.set("search", forKey: DefaultsKey.sourceKind)
            defaults.set(q, forKey: DefaultsKey.sourceID)
            defaults.removeObject(forKey: DefaultsKey.sourceName)
        case .collection(let id, let name):
            defaults.set("collection", forKey: DefaultsKey.sourceKind)
            defaults.set(id, forKey: DefaultsKey.sourceID)
            defaults.set(name, forKey: DefaultsKey.sourceName)
        case .group(let id, let name):
            defaults.set("group", forKey: DefaultsKey.sourceKind)
            defaults.set(id, forKey: DefaultsKey.sourceID)
            defaults.set(name, forKey: DefaultsKey.sourceName)
        }
        if changed {
            onStateChanged?()
        }
    }

    private static func loadSavedSource(from defaults: UserDefaults) -> TVGallerySource {
        switch defaults.string(forKey: DefaultsKey.sourceKind) {
        case "search":
            if let q = defaults.string(forKey: DefaultsKey.sourceID), !q.isEmpty {
                return .search(q)
            }
            return .all
        case "collection":
            if let id = defaults.string(forKey: DefaultsKey.sourceID), !id.isEmpty {
                return .collection(id: id, name: defaults.string(forKey: DefaultsKey.sourceName) ?? "Collection")
            }
            return .all
        case "group":
            if let id = defaults.string(forKey: DefaultsKey.sourceID), !id.isEmpty {
                return .group(id: id, name: defaults.string(forKey: DefaultsKey.sourceName) ?? "Set")
            }
            return .all
        default:
            return .all
        }
    }

    private static func message(for failure: PipelineFailure) -> String {
        switch failure {
        case .unreachable: "Could not reach your Capystore server."
        case .keyMissing, .keyInvalid: "Your session expired. Sign in again in the Account tab."
        case .serverBusy: "Your Capystore server is temporarily busy."
        default: "Could not load your library right now (\(failure.code))."
        }
    }
}
