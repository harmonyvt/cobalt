import Foundation
import Observation

/// Pure `@MainActor @Observable` view-facing facade over `LocalModelDownloadManager` and
/// `LocalModelRuntimeBackend` (ARCHITECTURE.md Rules 1 & 2: zero disk/JSON on main, equality-gated snapshots).
@MainActor @Observable
public final class LocalModelStore {
    public let downloads: LocalModelDownloadManager
    public private(set) var snapshot: LocalModelLibrarySnapshot = .empty
    public private(set) var lastActionError: String?

    /// Pending model ID awaiting user confirmation to download >1 GB over cellular/5G.
    public var pendingCellularModelID: String?

    @ObservationIgnored private var observeTask: Task<Void, Never>?
    @ObservationIgnored private var onActiveModelChanged: (@MainActor () async -> Void)?
    @ObservationIgnored private var runtimeBackend: any LocalModelRuntimeBackend

    public init(
        downloads: LocalModelDownloadManager = LocalModelDownloadManager(),
        runtimeBackend: any LocalModelRuntimeBackend = UnavailableLocalModelBackend()
    ) {
        self.downloads = downloads
        self.runtimeBackend = runtimeBackend
    }

    public var isRuntimeSupported: Bool {
        runtimeBackend.isRuntimeSupported
    }

    public func setRuntimeBackend(_ backend: any LocalModelRuntimeBackend) {
        self.runtimeBackend = backend
    }

    public func setActiveModelChangedHandler(_ handler: @escaping @MainActor () async -> Void) {
        self.onActiveModelChanged = handler
    }

    public func startObserving() {
        guard observeTask == nil else { return }
        observeTask = Task { [weak self] in
            guard let self else { return }
            await self.downloads.boot()
            let stream = await self.downloads.snapshotStream()
            for await next in stream {
                guard !Task.isCancelled else { break }
                if next != self.snapshot {
                    self.snapshot = next
                }
            }
        }
    }

    public func stopObserving() {
        observeTask?.cancel()
        observeTask = nil
    }

    public func refresh() async {
        let next = await downloads.currentSnapshot()
        if next != snapshot {
            snapshot = next
        }
    }

    public func handleBackgroundWake(identifier: String) async {
        await downloads.handleWake(identifier: identifier)
        await refresh()
    }

    public func startDownload(
        modelID: String,
        allowsCellular: Bool = true,
        waitForWiFi: Bool = false
    ) async {
        lastActionError = nil
        do {
            try await downloads.startDownload(
                modelID: modelID,
                allowsCellular: allowsCellular,
                waitForWiFi: waitForWiFi
            )
            await refresh()
        } catch {
            await refresh()
            lastActionError = snapshot.item(for: modelID)?.errorMessage ?? error.localizedDescription
        }
    }

    public func pauseDownload(modelID: String) async {
        lastActionError = nil
        await downloads.pauseDownload(modelID: modelID)
        await refresh()
    }

    public func resumeDownload(
        modelID: String,
        allowsCellular: Bool? = nil,
        waitForWiFi: Bool? = nil
    ) async {
        lastActionError = nil
        do {
            try await downloads.resumeDownload(
                modelID: modelID,
                allowsCellular: allowsCellular,
                waitForWiFi: waitForWiFi
            )
            await refresh()
        } catch {
            await refresh()
            lastActionError = snapshot.item(for: modelID)?.errorMessage ?? error.localizedDescription
        }
    }

    public func cancelDownload(modelID: String) async {
        lastActionError = nil
        await downloads.cancelDownload(modelID: modelID)
        await refresh()
    }

    public func deleteModel(modelID: String) async {
        lastActionError = nil
        if await runtimeBackend.loadedModelID() == modelID {
            await runtimeBackend.unloadModel()
        }
        await downloads.deleteInstalledModel(modelID: modelID)
        await refresh()
        await onActiveModelChanged?()
    }

    public func addCustomRepository(_ repoID: String) async -> LocalModelDescriptor? {
        lastActionError = nil
        do {
            let desc = try await downloads.addCustomRepository(repoID)
            await refresh()
            return desc
        } catch {
            lastActionError = error.localizedDescription
            return nil
        }
    }

    /// Synchronously updates whether on-device MLX GPU execution is allowed (false while backgrounded on iOS).
    public func setExecutionAllowed(_ allowed: Bool) {
        runtimeBackend.setExecutionAllowed(allowed)
    }

    /// Cancels any active MLX load/prefill/generation and waits for Metal GPU work to drain without unloading weights.
    public func cancelActiveGenerationAndDrain() async {
        await runtimeBackend.cancelActiveWorkAndDrain()
    }

    /// Safely quiesces active MLX GPU work when entering background, optionally evicting resident weights afterwards.
    public func quiesceForBackground(evictWeights: Bool) async {
        runtimeBackend.setExecutionAllowed(false)
        if evictWeights {
            await evictLoadedWeights()
        } else {
            await runtimeBackend.cancelActiveWorkAndDrain()
        }
    }

    /// Unloads GPU/unified-memory weights (e.g., on memory warning or app backgrounding) while keeping files on disk.
    public func evictLoadedWeights() async {
        await runtimeBackend.unloadModel()
        await downloads.setLoadedModelID(nil)
        await refresh()
    }

    public func clearError() {
        lastActionError = nil
    }
}
