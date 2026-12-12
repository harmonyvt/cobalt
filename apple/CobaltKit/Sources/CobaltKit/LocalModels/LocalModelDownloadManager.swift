import Foundation
import Synchronization

// MARK: - Durable Download Ledger Models

struct LocalModelLedger: Sendable, Codable {
    var version: Int = 1
    var customModels: [LocalModelDescriptor] = []
    var entries: [String: LocalModelLedgerEntry] = [:]
}

struct LocalModelLedgerEntry: Sendable, Codable {
    var modelID: String
    var repoID: String
    var revision: String
    var phase: LocalModelInstallPhase
    var waitingForWiFi: Bool
    var allowsCellular: Bool
    var files: [LocalModelFileLedgerEntry]
    var installedBytes: Int64
    var errorMessage: String?

    var totalExpectedBytes: Int64 {
        files.reduce(0) { $0 + max(0, $1.expectedBytes) }
    }

    var totalBytesReceived: Int64 {
        files.reduce(0) { sum, file in
            switch file.status {
            case .downloaded, .verified:
                return sum + max(file.expectedBytes, file.bytesWritten)
            case .pending, .downloading, .paused, .failed:
                return sum + max(0, file.bytesWritten)
            }
        }
    }

    var filesCompleted: Int {
        files.filter { $0.status == .downloaded || $0.status == .verified }.count
    }
}

enum LocalModelFileStatus: String, Sendable, Codable {
    case pending
    case downloading
    case paused
    case downloaded
    case verified
    case failed
}

struct LocalModelFileLedgerEntry: Sendable, Codable {
    var path: String
    var urlString: String
    var expectedBytes: Int64
    var expectedSHA256: String?
    var bytesWritten: Int64
    var status: LocalModelFileStatus
    var taskID: Int?
    var resumeFileName: String?
    var retries: Int
    /// Optional for backward-compatible decoding of existing `ledger.json` files on disk.
    /// Tracks whether the in-flight task was started from `resumeData` so a failed resume attempt
    /// always discards stale CDN `resumeData` and falls back to a fresh Hugging Face `resolve/` request.
    var usedResumeData: Bool?
}

// MARK: - Download Manager Actor (Off-Main)

/// Off-main actor managing reliable multi-GB on-device MLX model downloads via
/// `URLSessionConfiguration.background`, durable ledger persistence, synchronous temp-file
/// staging, `resumeData` pause/resume, stale-CDN redirect retry with bounded exponential backoff,
/// streaming SHA-256 verification, and atomic staging → installed promotion.
public actor LocalModelDownloadManager {
    public static let immediateSessionID = BackgroundSessionID.localModels
    public static let wifiOnlySessionID = BackgroundSessionID.localModelsWifi
    public static let maxFileRetries = 5
    public static let maxConcurrentFilesPerModel = 2
    public static let minimumDiskHeadroomBytes: Int64 = 1_000_000_000 // 1 GB headroom
    public static let retryBackoffBaseSeconds: Double = 2.0
    public static let retryBackoffMaxSeconds: Double = 30.0

    public static func defaultRetryDelay(attempt: Int) -> Duration {
        let clamped = max(1, attempt)
        let seconds = min(retryBackoffMaxSeconds, retryBackoffBaseSeconds * pow(2.0, Double(clamped - 1)))
        return .seconds(seconds)
    }

    private let rootDirectory: URL
    private let stagingDirectory: URL
    private let installedDirectory: URL
    private let resumeDirectory: URL
    private let ledgerURL: URL

    private let transport: any LocalModelDownloadTransport
    private let manifestFetcher: any LocalModelManifestFetcher
    private let backgroundExecution: any LocalModelBackgroundExecution
    private let diskAvailableProvider: @Sendable (URL) -> Int64?
    private let deviceProfileProvider: @Sendable () -> LocalModelDeviceProfile
    private let retryDelayProvider: @Sendable (Int) -> Duration
    private let retrySleep: @Sendable (Duration) async throws -> Void

    private var bridge: DownloadEventBridge!
    private var immediateSession: (any LocalModelDownloadSession)?
    private var wifiSession: (any LocalModelDownloadSession)?

    private var ledger: LocalModelLedger = LocalModelLedger()
    private var verifyProgressByModel: [String: Double] = [:]
    private var retryTasks: [String: Task<Void, Never>] = [:]
    private var loadedModelID: String?
    private var didBoot = false
    private var lastProgressPublishByModel: [String: ContinuousClock.Instant] = [:]

    private var subscribers: [UUID: AsyncStream<LocalModelLibrarySnapshot>.Continuation] = [:]
    private var lastPublishedSnapshot: LocalModelLibrarySnapshot?

    public init(
        rootDirectory: URL? = nil,
        transport: (any LocalModelDownloadTransport)? = nil,
        manifestFetcher: (any LocalModelManifestFetcher)? = nil,
        backgroundExecution: (any LocalModelBackgroundExecution)? = nil,
        diskAvailableProvider: (@Sendable (URL) -> Int64?)? = nil,
        deviceProfileProvider: (@Sendable () -> LocalModelDeviceProfile)? = nil,
        retryDelayProvider: (@Sendable (Int) -> Duration)? = nil,
        retrySleep: (@Sendable (Duration) async throws -> Void)? = nil
    ) {
        let root = rootDirectory ?? LocalModelDiskHelper.defaultRootDirectory()
        self.rootDirectory = root
        self.stagingDirectory = root.appendingPathComponent(".staging", isDirectory: true)
        self.installedDirectory = root.appendingPathComponent("Installed", isDirectory: true)
        self.resumeDirectory = root.appendingPathComponent(".resume", isDirectory: true)
        self.ledgerURL = root.appendingPathComponent("ledger.json", isDirectory: false)
        self.transport = transport ?? URLSessionLocalModelTransport()
        self.manifestFetcher = manifestFetcher ?? HuggingFaceManifestFetcher()
        self.backgroundExecution = backgroundExecution ?? SystemLocalModelBackgroundExecution()
        self.diskAvailableProvider = diskAvailableProvider ?? { LocalModelDiskHelper.availableDiskBytes(at: $0) }
        self.deviceProfileProvider = deviceProfileProvider ?? { LocalModelDeviceProfile.current() }
        self.retryDelayProvider = retryDelayProvider ?? { Self.defaultRetryDelay(attempt: $0) }
        self.retrySleep = retrySleep ?? { try await Task.sleep(for: $0) }
        self.bridge = DownloadEventBridge(stagingDirectory: self.stagingDirectory)
    }

    // MARK: - Boot & Background Wake

    /// Loads durable ledger, ensures `isExcludedFromBackup = true`, re-attaches live background
    /// `URLSession` tasks from any prior launch, and publishes the initial snapshot.
    public func boot() async {
        MainThreadGuard.assertOffMain()
        guard !didBoot else { return }
        didBoot = true
        bridge.attach(manager: self)

        try? LocalModelDiskHelper.ensureDirectoryExcludedFromBackup(rootDirectory)
        try? LocalModelDiskHelper.ensureDirectoryExcludedFromBackup(stagingDirectory)
        try? LocalModelDiskHelper.ensureDirectoryExcludedFromBackup(installedDirectory)
        try? LocalModelDiskHelper.ensureDirectoryExcludedFromBackup(resumeDirectory)

        loadLedgerFromDisk()
        reconcileInstalledDirectories()
        attachBackgroundSessions()
        await reconcileLiveTasksOnLaunch()
        publishSnapshotIfChanged()
    }

    /// Called from `CobaltApp.backgroundTask(.urlSession(matching:))` → `AppModel.handleBackgroundDownloads`.
    public func handleWake(identifier: String) async {
        MainThreadGuard.assertOffMain()
        await boot()
        let targetSession: (any LocalModelDownloadSession)?
        if identifier == Self.wifiOnlySessionID {
            targetSession = wifiSession
        } else {
            targetSession = immediateSession
        }
        await targetSession?.waitForEvents(timeout: 25)
        publishSnapshotIfChanged()
    }

    public func setLoadedModelID(_ id: String?) {
        loadedModelID = id
        publishSnapshotIfChanged()
    }

    public func currentSnapshot() async -> LocalModelLibrarySnapshot {
        MainThreadGuard.assertOffMain()
        if !didBoot { await boot() }
        return makeSnapshot()
    }

    public func snapshotStream() async -> AsyncStream<LocalModelLibrarySnapshot> {
        MainThreadGuard.assertOffMain()
        if !didBoot { await boot() }
        let id = UUID()
        let initial = makeSnapshot()
        return AsyncStream { continuation in
            subscribers[id] = continuation
            continuation.yield(initial)
            continuation.onTermination = { [weak self] _ in
                Task { await self?.removeSubscriber(id) }
            }
        }
    }

    private func removeSubscriber(_ id: UUID) {
        subscribers.removeValue(forKey: id)
    }

    // MARK: - Catalog & Custom Repos

    public func addCustomRepository(_ repoID: String) async throws -> LocalModelDescriptor {
        MainThreadGuard.assertOffMain()
        if !didBoot { await boot() }
        guard let descriptor = LocalModelDescriptor.custom(repoID: repoID) else {
            throw LocalModelDownloadError.invalidRepository(repoID)
        }
        if !LocalModelCatalog.curated.contains(where: { $0.id == descriptor.id })
            && !ledger.customModels.contains(where: { $0.id == descriptor.id }) {
            ledger.customModels.append(descriptor)
            persistLedger()
            publishSnapshotIfChanged()
        }
        return descriptor
    }

    public func installedDirectoryURL(for modelID: String) async -> URL? {
        MainThreadGuard.assertOffMain()
        if !didBoot { await boot() }
        guard let entry = ledger.entries[modelID], entry.phase == .installed else {
            return nil
        }
        let dir = installedDirectory.appendingPathComponent(safeFolderName(modelID), isDirectory: true)
        guard FileManager.default.fileExists(atPath: dir.path) else {
            return nil
        }
        return dir
    }

    public func descriptor(for modelID: String) async -> LocalModelDescriptor? {
        MainThreadGuard.assertOffMain()
        if !didBoot { await boot() }
        return LocalModelCatalog.descriptor(for: modelID, custom: ledger.customModels)
    }

    // MARK: - Download Lifecycle Actions

    /// Starts a reliable background download for `modelID`.
    /// - Parameters:
    ///   - allowsCellular: When `true` (and `waitForWiFi` is `false`), uses the immediate session with cellular allowed.
    ///   - waitForWiFi: When `true` (or `allowsCellular` is `false`), schedules on the non-discretionary Wi-Fi-only background session.
    public func startDownload(
        modelID: String,
        allowsCellular: Bool = true,
        waitForWiFi: Bool = false
    ) async throws {
        MainThreadGuard.assertOffMain()
        if !didBoot { await boot() }
        guard let descriptor = LocalModelCatalog.descriptor(for: modelID, custom: ledger.customModels) else {
            throw LocalModelDownloadError.modelNotFound(modelID)
        }
        guard !descriptor.isBuiltIn else { return }

        if let existing = ledger.entries[modelID] {
            switch existing.phase {
            case .resolving, .downloading, .verifying:
                return
            case .paused:
                try await resumeDownload(modelID: modelID, allowsCellular: allowsCellular, waitForWiFi: waitForWiFi)
                return
            case .failed:
                cancelRetryTasks(for: modelID)
                let oldSession = sessionFor(entry: existing)
                for file in existing.files {
                    if let taskID = file.taskID {
                        oldSession.cancel(taskID: taskID)
                    }
                    removeResumeFile(file.resumeFileName)
                }
            case .available, .installed:
                break
            }
        }

        let wifiOnly = waitForWiFi || !allowsCellular
        let effectiveCellular = !wifiOnly

        // Transition immediately to `.resolving` so the UI shows feedback while HF tree API answers.
        ledger.entries[modelID] = LocalModelLedgerEntry(
            modelID: modelID,
            repoID: descriptor.repoID,
            revision: descriptor.pinnedRevision,
            phase: .resolving,
            waitingForWiFi: wifiOnly,
            allowsCellular: effectiveCellular,
            files: [],
            installedBytes: 0,
            errorMessage: nil
        )
        persistLedger()
        publishSnapshotIfChanged()

        do {
            let manifest = try await manifestFetcher.fetchManifest(
                repoID: descriptor.repoID,
                revision: descriptor.pinnedRevision
            )

            // Pre-flight disk space check: require totalBytes + 1 GB headroom.
            let required = manifest.totalBytes + Self.minimumDiskHeadroomBytes
            if let available = diskAvailableProvider(rootDirectory), available < required {
                throw LocalModelDownloadError.insufficientDiskSpace(
                    requiredBytes: required,
                    availableBytes: available
                )
            }

            let modelStaging = stagingDirectory.appendingPathComponent(safeFolderName(modelID), isDirectory: true)
            try? FileManager.default.removeItem(at: modelStaging)
            try LocalModelDiskHelper.ensureDirectoryExcludedFromBackup(modelStaging)

            let fileEntries = manifest.files.map { file in
                LocalModelFileLedgerEntry(
                    path: file.path,
                    urlString: file.url.absoluteString,
                    expectedBytes: file.expectedBytes,
                    expectedSHA256: file.expectedSHA256,
                    bytesWritten: 0,
                    status: .pending,
                    taskID: nil,
                    resumeFileName: nil,
                    retries: 0,
                    usedResumeData: false
                )
            }

            ledger.entries[modelID] = LocalModelLedgerEntry(
                modelID: modelID,
                repoID: manifest.repoID,
                revision: manifest.revision,
                phase: .downloading,
                waitingForWiFi: wifiOnly,
                allowsCellular: effectiveCellular,
                files: fileEntries,
                installedBytes: 0,
                errorMessage: nil
            )
            persistLedger()
            emitTelemetry(
                stage: "start",
                modelID: modelID,
                values: [
                    "file_count": .int(fileEntries.count),
                    "total_mb": .int(Int((Double(manifest.totalBytes) / 1_000_000.0).rounded())),
                    "wifi_only": .bool(wifiOnly),
                    "allows_cellular": .bool(effectiveCellular),
                ]
            )
            enqueueNextFiles(for: modelID)
            publishSnapshotIfChanged()
        } catch {
            let nsError = error as NSError
            var telemetry: [String: TelemetryValue] = [
                "error_code": .string(UnkernelTelemetry.errorCode(error)),
                "error_domain": .string(nsError.domain),
                "error_code_num": .int(nsError.code),
                "wifi_only": .bool(wifiOnly),
                "allows_cellular": .bool(effectiveCellular),
            ]
            if case let LocalModelDownloadError.httpError(status, _) = error {
                telemetry["http_status"] = .int(status)
            }
            if let reason = LocalModelDownloadFailure.networkUnavailableReasonName(from: error) {
                telemetry["network_unavailable_reason"] = .string(reason)
            }
            emitTelemetry(stage: "manifest_error", modelID: modelID, values: telemetry)

            ledger.entries[modelID]?.phase = .failed
            ledger.entries[modelID]?.errorMessage = Self.userFacingManifestErrorMessage(error)
            persistLedger()
            publishSnapshotIfChanged()
            throw error
        }
    }

    /// Pauses an active download, capturing `resumeData` for every in-flight shard so resumption picks up byte-accurately.
    public func pauseDownload(modelID: String) async {
        MainThreadGuard.assertOffMain()
        if !didBoot { await boot() }
        guard var entry = ledger.entries[modelID],
              entry.phase == .downloading || entry.phase == .resolving
        else { return }

        cancelRetryTasks(for: modelID)
        let session = sessionFor(entry: entry)
        entry.phase = .paused
        entry.errorMessage = nil

        for idx in entry.files.indices where entry.files[idx].status == .downloading {
            if let taskID = entry.files[idx].taskID {
                let resumeData = await session.pause(taskID: taskID)
                if let resumeData, !resumeData.isEmpty {
                    let name = saveResumeData(resumeData, modelID: modelID, filePath: entry.files[idx].path)
                    entry.files[idx].resumeFileName = name
                }
            }
            entry.files[idx].taskID = nil
            entry.files[idx].usedResumeData = false
            entry.files[idx].status = .paused
        }

        ledger.entries[modelID] = entry
        persistLedger()
        publishSnapshotIfChanged()
    }

    /// Resumes a paused or failed download using saved `resumeData` where available.
    public func resumeDownload(
        modelID: String,
        allowsCellular: Bool? = nil,
        waitForWiFi: Bool? = nil
    ) async throws {
        MainThreadGuard.assertOffMain()
        if !didBoot { await boot() }
        guard var entry = ledger.entries[modelID] else {
            try await startDownload(modelID: modelID, allowsCellular: allowsCellular ?? true, waitForWiFi: waitForWiFi ?? false)
            return
        }
        guard entry.phase == .paused || entry.phase == .failed else { return }

        cancelRetryTasks(for: modelID)

        if entry.files.isEmpty {
            try await startDownload(
                modelID: modelID,
                allowsCellular: allowsCellular ?? entry.allowsCellular,
                waitForWiFi: waitForWiFi ?? entry.waitingForWiFi
            )
            return
        }

        if let allowsCellular { entry.allowsCellular = allowsCellular }
        if let waitForWiFi { entry.waitingForWiFi = waitForWiFi }
        let wifiOnly = entry.waitingForWiFi || !entry.allowsCellular
        entry.waitingForWiFi = wifiOnly
        entry.allowsCellular = !wifiOnly
        entry.phase = .downloading
        entry.errorMessage = nil

        for idx in entry.files.indices where entry.files[idx].status == .paused || entry.files[idx].status == .failed {
            if entry.files[idx].status == .failed {
                // Failed shards always retry fresh from the canonical Hugging Face URL.
                removeResumeFile(entry.files[idx].resumeFileName)
                entry.files[idx].resumeFileName = nil
                entry.files[idx].bytesWritten = 0
            }
            entry.files[idx].status = .pending
            entry.files[idx].retries = 0
            entry.files[idx].taskID = nil
            entry.files[idx].usedResumeData = false
        }

        ledger.entries[modelID] = entry
        persistLedger()
        enqueueNextFiles(for: modelID)
        publishSnapshotIfChanged()
    }

    /// Cancels an active/paused download and deletes all staged files & resume blobs.
    public func cancelDownload(modelID: String) async {
        MainThreadGuard.assertOffMain()
        if !didBoot { await boot() }
        cancelRetryTasks(for: modelID)
        if let entry = ledger.entries[modelID] {
            let session = sessionFor(entry: entry)
            for file in entry.files {
                if let taskID = file.taskID {
                    session.cancel(taskID: taskID)
                }
                removeResumeFile(file.resumeFileName)
            }
        }
        let staged = stagingDirectory.appendingPathComponent(safeFolderName(modelID), isDirectory: true)
        try? FileManager.default.removeItem(at: staged)
        verifyProgressByModel.removeValue(forKey: modelID)
        ledger.entries.removeValue(forKey: modelID)
        persistLedger()
        publishSnapshotIfChanged()
    }

    /// Deletes an installed model's weights from disk and reclaims storage immediately.
    public func deleteInstalledModel(modelID: String) async {
        MainThreadGuard.assertOffMain()
        if !didBoot { await boot() }
        await cancelDownload(modelID: modelID)
        let installed = installedDirectory.appendingPathComponent(safeFolderName(modelID), isDirectory: true)
        try? FileManager.default.removeItem(at: installed)
        if loadedModelID == modelID {
            loadedModelID = nil
        }
        persistLedger()
        publishSnapshotIfChanged()
    }

    // MARK: - Internal Session Queueing

    private func attachBackgroundSessions() {
        if immediateSession == nil {
            immediateSession = transport.session(
                identifier: Self.immediateSessionID,
                allowsCellular: true,
                discretionary: false,
                events: bridge
            )
        }
        if wifiSession == nil {
            // Non-discretionary Wi-Fi-only session: starts immediately when on Wi-Fi (never stalls waiting
            // for power/idle), and waits for Wi-Fi without touching cellular when off Wi-Fi.
            wifiSession = transport.session(
                identifier: Self.wifiOnlySessionID,
                allowsCellular: false,
                discretionary: false,
                events: bridge
            )
        }
    }

    private func sessionFor(entry: LocalModelLedgerEntry) -> any LocalModelDownloadSession {
        attachBackgroundSessions()
        if entry.waitingForWiFi || !entry.allowsCellular, let wifi = wifiSession {
            return wifi
        }
        return immediateSession!
    }

    private func enqueueNextFiles(for modelID: String) {
        guard var entry = ledger.entries[modelID], entry.phase == .downloading else { return }
        let session = sessionFor(entry: entry)

        var activeCount = entry.files.filter { $0.status == .downloading }.count
        guard activeCount < Self.maxConcurrentFilesPerModel else { return }

        for idx in entry.files.indices where entry.files[idx].status == .pending {
            guard activeCount < Self.maxConcurrentFilesPerModel else { break }
            let file = entry.files[idx]
            let label = Self.taskLabel(modelID: modelID, filePath: file.path)

            // Do not bypass a scheduled exponential backoff timer for this shard.
            if retryTasks[label] != nil {
                continue
            }

            if let resumeName = file.resumeFileName, let resumeData = loadResumeData(resumeName), !resumeData.isEmpty {
                let taskID = session.resume(resumeData, label: label, expectedBytes: file.expectedBytes)
                removeResumeFile(resumeName)
                entry.files[idx].resumeFileName = nil
                entry.files[idx].taskID = taskID
                entry.files[idx].usedResumeData = true
                entry.files[idx].status = .downloading
                activeCount += 1
            } else if let url = URL(string: file.urlString) {
                removeResumeFile(file.resumeFileName)
                entry.files[idx].resumeFileName = nil
                var req = URLRequest(url: url)
                req.setValue("Cobalt/1.0 (Apple; MLX)", forHTTPHeaderField: "User-Agent")
                let taskID = session.start(req, label: label, expectedBytes: file.expectedBytes)
                entry.files[idx].taskID = taskID
                entry.files[idx].usedResumeData = false
                entry.files[idx].status = .downloading
                activeCount += 1
            } else {
                entry.files[idx].status = .failed
            }
        }

        ledger.entries[modelID] = entry
        persistLedger()
    }

    private func scheduleRetry(modelID: String, filePath: String, delay: Duration) {
        let label = Self.taskLabel(modelID: modelID, filePath: filePath)
        retryTasks[label]?.cancel()
        let sleepFn = retrySleep
        retryTasks[label] = Task { [weak self] in
            do {
                try await sleepFn(delay)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            await self?.executeScheduledRetry(modelID: modelID, filePath: filePath, label: label)
        }
    }

    private func executeScheduledRetry(modelID: String, filePath: String, label: String) {
        retryTasks.removeValue(forKey: label)
        guard let entry = ledger.entries[modelID],
              entry.phase == .downloading,
              let idx = entry.files.firstIndex(where: { $0.path == filePath }),
              entry.files[idx].status == .pending
        else { return }
        enqueueNextFiles(for: modelID)
        publishSnapshotIfChanged()
    }

    private func cancelRetryTasks(for modelID: String) {
        let prefix = "\(modelID)|"
        let matching = retryTasks.keys.filter { $0.hasPrefix(prefix) }
        for key in matching {
            retryTasks[key]?.cancel()
            retryTasks.removeValue(forKey: key)
        }
    }

    private func pauseOtherInFlightFiles(modelID: String, excludingPath: String) async {
        guard let entry = ledger.entries[modelID] else { return }
        let session = sessionFor(entry: entry)
        let targets: [(path: String, taskID: Int)] = entry.files.compactMap { file in
            guard file.path != excludingPath, file.status == .downloading, let taskID = file.taskID else { return nil }
            return (file.path, taskID)
        }
        guard !targets.isEmpty else { return }

        for target in targets {
            let resumeData = await session.pause(taskID: target.taskID)
            guard var current = ledger.entries[modelID],
                  current.phase == .failed,
                  let idx = current.files.firstIndex(where: { $0.path == target.path }),
                  current.files[idx].taskID == target.taskID
            else { continue }

            if let resumeData, !resumeData.isEmpty {
                removeResumeFile(current.files[idx].resumeFileName)
                current.files[idx].resumeFileName = saveResumeData(resumeData, modelID: modelID, filePath: target.path)
            }
            current.files[idx].taskID = nil
            current.files[idx].usedResumeData = false
            current.files[idx].status = .paused
            ledger.entries[modelID] = current
        }
        persistLedger()
        publishSnapshotIfChanged()
    }

    // MARK: - Delegate Callbacks (called via DownloadEventBridge)

    fileprivate func handleProgress(taskID: Int, label: String, bytesWritten: Int64, totalExpected: Int64) {
        guard let (modelID, path) = Self.parseTaskLabel(label),
              var entry = ledger.entries[modelID],
              entry.phase == .downloading,
              let idx = entry.files.firstIndex(where: { $0.path == path })
        else { return }

        if let currentTaskID = entry.files[idx].taskID, currentTaskID != taskID {
            return
        }

        entry.files[idx].bytesWritten = max(0, bytesWritten)
        if totalExpected > 0, entry.files[idx].expectedBytes <= 0 {
            entry.files[idx].expectedBytes = totalExpected
        }
        ledger.entries[modelID] = entry

        // Throttle snapshot publishes to ~4 Hz so SwiftUI stays smooth at 120 Hz.
        let now = ContinuousClock.now
        if let last = lastProgressPublishByModel[modelID], now - last < .milliseconds(250) {
            return
        }
        lastProgressPublishByModel[modelID] = now
        publishSnapshotIfChanged()
    }

    fileprivate func handleStagedFileCompleted(
        taskID: Int,
        label: String,
        status: Int,
        incomingURL: URL?,
        moveError: String?
    ) async {
        guard let (modelID, path) = Self.parseTaskLabel(label),
              var entry = ledger.entries[modelID],
              let idx = entry.files.firstIndex(where: { $0.path == path })
        else {
            if let incomingURL { try? FileManager.default.removeItem(at: incomingURL) }
            return
        }

        // Ignore stale or duplicate completions (e.g. from a cancelled or superseded task).
        guard entry.phase == .downloading,
              entry.files[idx].status != .downloaded,
              entry.files[idx].status != .verified,
              entry.files[idx].taskID == nil || entry.files[idx].taskID == taskID
        else {
            if let incomingURL { try? FileManager.default.removeItem(at: incomingURL) }
            return
        }

        let wasResumed = entry.files[idx].usedResumeData ?? false
        entry.files[idx].taskID = nil
        entry.files[idx].usedResumeData = false

        if let moveError {
            if let incomingURL { try? FileManager.default.removeItem(at: incomingURL) }
            entry.files[idx].status = .failed
            entry.phase = .failed
            entry.errorMessage = moveError
            cancelRetryTasks(for: modelID)
            ledger.entries[modelID] = entry
            persistLedger()
            publishSnapshotIfChanged()
            emitTelemetry(
                stage: "shard_error",
                modelID: modelID,
                values: [
                    "file_path": .string(path),
                    "file_count": .int(entry.files.count),
                    "files_completed": .int(entry.filesCompleted),
                    "retries": .int(entry.files[idx].retries),
                    "used_resume": .bool(wasResumed),
                    "http_status": .int(status),
                    "error_code": .string("stage_move_failed"),
                    "wifi_only": .bool(entry.waitingForWiFi),
                ]
            )
            await pauseOtherInFlightFiles(modelID: modelID, excludingPath: path)
            return
        }

        // Handle non-2xx HTTP status (e.g., expired signed CDN URL on resume, rate limit, or 5xx -> retry fresh URL with backoff).
        guard (200..<300).contains(status), let incomingURL else {
            if let incomingURL {
                try? FileManager.default.removeItem(at: incomingURL)
            }
            let retryableHTTP = (status == 403 || status == 408 || status == 410 || status == 416 || status == 429 || status >= 500)
            removeResumeFile(entry.files[idx].resumeFileName)
            entry.files[idx].resumeFileName = nil
            entry.files[idx].bytesWritten = 0

            if retryableHTTP, entry.files[idx].retries < Self.maxFileRetries {
                entry.files[idx].retries += 1
                entry.files[idx].status = .pending
                let attempt = entry.files[idx].retries
                let delay = retryDelayProvider(attempt)
                ledger.entries[modelID] = entry
                persistLedger()
                emitTelemetry(
                    stage: "shard_retry",
                    modelID: modelID,
                    values: [
                        "file_path": .string(path),
                        "file_count": .int(entry.files.count),
                        "retry": .int(attempt),
                        "backoff_s": .double(Self.durationSeconds(delay)),
                        "used_resume": .bool(wasResumed),
                        "discarded_resume": .bool(true),
                        "http_status": .int(status),
                        "wifi_only": .bool(entry.waitingForWiFi),
                    ]
                )
                scheduleRetry(modelID: modelID, filePath: path, delay: delay)
                publishSnapshotIfChanged()
                return
            }

            entry.files[idx].status = .failed
            entry.phase = .failed
            entry.errorMessage = Self.userFacingHTTPErrorMessage(path: path, status: status)
            cancelRetryTasks(for: modelID)
            ledger.entries[modelID] = entry
            persistLedger()
            publishSnapshotIfChanged()
            emitTelemetry(
                stage: "shard_error",
                modelID: modelID,
                values: [
                    "file_path": .string(path),
                    "file_count": .int(entry.files.count),
                    "files_completed": .int(entry.filesCompleted),
                    "retries": .int(entry.files[idx].retries),
                    "used_resume": .bool(wasResumed),
                    "http_status": .int(status),
                    "wifi_only": .bool(entry.waitingForWiFi),
                ]
            )
            await pauseOtherInFlightFiles(modelID: modelID, excludingPath: path)
            return
        }

        // Promote task-scoped incoming file into the canonical staged file path inside the actor.
        let dest = stagingDirectory
            .appendingPathComponent(safeFolderName(modelID), isDirectory: true)
            .appendingPathComponent(path, isDirectory: false)
        let parent = dest.deletingLastPathComponent()
        let fm = FileManager.default
        do {
            if !fm.fileExists(atPath: parent.path) {
                try fm.createDirectory(at: parent, withIntermediateDirectories: true)
            }
            if fm.fileExists(atPath: dest.path) {
                try fm.removeItem(at: dest)
            }
            try fm.moveItem(at: incomingURL, to: dest)
        } catch {
            try? fm.removeItem(at: incomingURL)
            let ns = error as NSError
            entry.files[idx].status = .failed
            entry.phase = .failed
            entry.errorMessage = Self.userFacingStageMoveErrorMessage(path: path, error: error)
            cancelRetryTasks(for: modelID)
            ledger.entries[modelID] = entry
            persistLedger()
            publishSnapshotIfChanged()
            emitTelemetry(
                stage: "shard_error",
                modelID: modelID,
                values: [
                    "file_path": .string(path),
                    "file_count": .int(entry.files.count),
                    "files_completed": .int(entry.filesCompleted),
                    "retries": .int(entry.files[idx].retries),
                    "used_resume": .bool(wasResumed),
                    "error_domain": .string(ns.domain),
                    "error_code_num": .int(ns.code),
                    "error_code": .string("stage_move_failed"),
                    "wifi_only": .bool(entry.waitingForWiFi),
                ]
            )
            await pauseOtherInFlightFiles(modelID: modelID, excludingPath: path)
            return
        }

        entry.files[idx].status = .downloaded
        let actualSize = (try? dest.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? entry.files[idx].expectedBytes
        entry.files[idx].bytesWritten = max(actualSize, entry.files[idx].expectedBytes)
        if entry.files[idx].expectedBytes <= 0 {
            entry.files[idx].expectedBytes = actualSize
        }
        removeResumeFile(entry.files[idx].resumeFileName)
        entry.files[idx].resumeFileName = nil
        ledger.entries[modelID] = entry
        persistLedger()

        if entry.files.allSatisfy({ $0.status == .downloaded || $0.status == .verified }) {
            await verifyAndInstall(modelID: modelID)
        } else {
            enqueueNextFiles(for: modelID)
            publishSnapshotIfChanged()
        }
    }

    fileprivate func handleTaskFailed(
        taskID: Int,
        label: String,
        failure: LocalModelDownloadFailure
    ) async {
        guard let (modelID, path) = Self.parseTaskLabel(label),
              var entry = ledger.entries[modelID],
              let idx = entry.files.firstIndex(where: { $0.path == path })
        else { return }

        // User-initiated pause already updated state; preserve late resumeData if needed.
        if entry.phase == .paused {
            if failure.domain == NSURLErrorDomain && failure.code == NSURLErrorCancelled,
               let resumeData = failure.resumeData, !resumeData.isEmpty,
               entry.files[idx].resumeFileName == nil {
                entry.files[idx].resumeFileName = saveResumeData(resumeData, modelID: modelID, filePath: path)
                ledger.entries[modelID] = entry
                persistLedger()
                publishSnapshotIfChanged()
            }
            return
        }

        guard entry.phase == .downloading else { return }

        // Ignore stale failures from an already-superseded task.
        if let currentTaskID = entry.files[idx].taskID, currentTaskID != taskID {
            return
        }

        // Plain user cancel when the shard is no longer marked downloading.
        if failure.domain == NSURLErrorDomain,
           failure.code == NSURLErrorCancelled,
           failure.backgroundTaskCancelledReason == nil,
           failure.resumeData == nil,
           entry.files[idx].status != .downloading {
            return
        }

        let wasResumed = entry.files[idx].usedResumeData ?? false
        entry.files[idx].taskID = nil
        entry.files[idx].usedResumeData = false

        // Discard resumeData whenever:
        // 1. This task was already a resume attempt (signed HF CDN URL expired or partial temp file invalid), OR
        // 2. An HTTP 4xx status was returned (403/410/416/etc.), OR
        // 3. The transport error is not a recoverable transient interruption (e.g. corrupt stream / file missing / POSIX error).
        let is4xxStatus = failure.status.map { (400..<500).contains($0) } ?? false
        let shouldDiscardResume = wasResumed || is4xxStatus || !Self.isResumeDataRecoverableError(failure)

        var discardedResume = false
        if shouldDiscardResume {
            discardedResume = wasResumed || entry.files[idx].resumeFileName != nil || (failure.resumeData?.isEmpty == false)
            removeResumeFile(entry.files[idx].resumeFileName)
            entry.files[idx].resumeFileName = nil
            entry.files[idx].bytesWritten = 0
        } else if let resumeData = failure.resumeData, !resumeData.isEmpty {
            removeResumeFile(entry.files[idx].resumeFileName)
            entry.files[idx].resumeFileName = saveResumeData(resumeData, modelID: modelID, filePath: path)
        }

        let permanentFailure = Self.isPermanentFailure(failure)

        if !permanentFailure, entry.files[idx].retries < Self.maxFileRetries {
            entry.files[idx].retries += 1
            entry.files[idx].status = .pending
            let attempt = entry.files[idx].retries
            let delay = retryDelayProvider(attempt)
            ledger.entries[modelID] = entry
            persistLedger()

            var telemetry: [String: TelemetryValue] = [
                "file_path": .string(path),
                "file_count": .int(entry.files.count),
                "retry": .int(attempt),
                "backoff_s": .double(Self.durationSeconds(delay)),
                "used_resume": .bool(wasResumed),
                "discarded_resume": .bool(discardedResume),
                "error_domain": .string(failure.domain),
                "error_code_num": .int(failure.code),
                "wifi_only": .bool(entry.waitingForWiFi),
            ]
            if let status = failure.status {
                telemetry["http_status"] = .int(status)
            }
            if let reason = failure.networkUnavailableReason {
                telemetry["network_unavailable_reason"] = .string(reason)
            }
            if let bgReason = failure.backgroundTaskCancelledReason {
                telemetry["bg_cancel_reason"] = .string(bgReason)
            }
            emitTelemetry(stage: "shard_retry", modelID: modelID, values: telemetry)

            scheduleRetry(modelID: modelID, filePath: path, delay: delay)
            publishSnapshotIfChanged()
            return
        }

        entry.files[idx].status = .failed
        entry.phase = .failed
        entry.errorMessage = Self.userFacingErrorMessage(path: path, failure: failure)
        cancelRetryTasks(for: modelID)
        ledger.entries[modelID] = entry
        persistLedger()
        publishSnapshotIfChanged()

        var telemetry: [String: TelemetryValue] = [
            "file_path": .string(path),
            "file_count": .int(entry.files.count),
            "files_completed": .int(entry.filesCompleted),
            "retries": .int(entry.files[idx].retries),
            "used_resume": .bool(wasResumed),
            "error_domain": .string(failure.domain),
            "error_code_num": .int(failure.code),
            "wifi_only": .bool(entry.waitingForWiFi),
        ]
        if let status = failure.status {
            telemetry["http_status"] = .int(status)
        }
        if let reason = failure.networkUnavailableReason {
            telemetry["network_unavailable_reason"] = .string(reason)
        }
        if let bgReason = failure.backgroundTaskCancelledReason {
            telemetry["bg_cancel_reason"] = .string(bgReason)
        }
        emitTelemetry(stage: "shard_error", modelID: modelID, values: telemetry)

        await pauseOtherInFlightFiles(modelID: modelID, excludingPath: path)
    }

    // MARK: - Streaming SHA-256 Verification & Atomic Promotion

    private func verifyAndInstall(modelID: String) async {
        guard var entry = ledger.entries[modelID] else { return }
        entry.phase = .verifying
        entry.errorMessage = nil
        verifyProgressByModel[modelID] = 0
        ledger.entries[modelID] = entry
        persistLedger()
        publishSnapshotIfChanged()

        let displayName = LocalModelCatalog.descriptor(for: modelID, custom: ledger.customModels)?.displayName ?? modelID
        let modelStaging = stagingDirectory.appendingPathComponent(safeFolderName(modelID), isDirectory: true)
        let filesToCheck = entry.files
        let totalVerifyBytes = max(1, filesToCheck.reduce(Int64(0)) { $0 + max(1, $1.expectedBytes) })

        do {
            try await backgroundExecution.runProtectedVerification(modelID: modelID, displayName: displayName) { [weak self] reportBGProgress in
                let verifiedBytes = Mutex<Int64>(0)
                for file in filesToCheck {
                    let localFile = modelStaging.appendingPathComponent(file.path, isDirectory: false)
                    guard FileManager.default.fileExists(atPath: localFile.path) else {
                        throw LocalModelDownloadError.manifestFailed("Missing staged file: \(file.path)")
                    }
                    if let expected = file.expectedSHA256, !expected.isEmpty {
                        let actual = try LocalModelDiskHelper.streamingSHA256(of: localFile) { chunkBytes in
                            let current = verifiedBytes.withLock { value -> Int64 in
                                value += chunkBytes
                                return value
                            }
                            reportBGProgress(current, totalVerifyBytes)
                        }
                        if actual.lowercased() != expected.lowercased() {
                            throw LocalModelDownloadError.checksumMismatch(
                                file: file.path,
                                expected: expected,
                                actual: actual
                            )
                        }
                    } else {
                        let current = verifiedBytes.withLock { value -> Int64 in
                            value += max(1, file.expectedBytes)
                            return value
                        }
                        reportBGProgress(current, totalVerifyBytes)
                    }
                    let done = verifiedBytes.withLock { $0 }
                    let frac = min(1.0, Double(done) / Double(totalVerifyBytes))
                    await self?.updateVerifyProgress(modelID: modelID, progress: frac)
                }
            }

            // Remove any leftover task-scoped `.incoming-*.part` files before promoting the folder.
            let fm = FileManager.default
            if let contents = try? fm.contentsOfDirectory(at: modelStaging, includingPropertiesForKeys: nil) {
                for url in contents where url.lastPathComponent.hasPrefix(".incoming-") {
                    try? fm.removeItem(at: url)
                }
            }

            // Atomic promotion: .staging/<modelID> → Installed/<modelID>
            let finalDir = installedDirectory.appendingPathComponent(safeFolderName(modelID), isDirectory: true)
            if fm.fileExists(atPath: finalDir.path) {
                try fm.removeItem(at: finalDir)
            }
            try fm.moveItem(at: modelStaging, to: finalDir)
            try? LocalModelDiskHelper.ensureDirectoryExcludedFromBackup(finalDir)

            let verifiedMarker = finalDir.appendingPathComponent(".cobalt-verified", isDirectory: false)
            try? Data(entry.revision.utf8).write(to: verifiedMarker, options: [.atomic])

            let bytesOnDisk = LocalModelDiskHelper.directorySizeBytes(at: finalDir)
            guard var updated = ledger.entries[modelID] else { return }
            updated.phase = .installed
            updated.installedBytes = bytesOnDisk
            updated.errorMessage = nil
            let totalRetries = updated.files.reduce(0) { $0 + $1.retries }
            for idx in updated.files.indices {
                updated.files[idx].status = .verified
                removeResumeFile(updated.files[idx].resumeFileName)
                updated.files[idx].resumeFileName = nil
                updated.files[idx].usedResumeData = false
            }
            verifyProgressByModel.removeValue(forKey: modelID)
            ledger.entries[modelID] = updated
            persistLedger()
            publishSnapshotIfChanged()

            emitTelemetry(
                stage: "complete",
                modelID: modelID,
                values: [
                    "ok": .bool(true),
                    "file_count": .int(updated.files.count),
                    "installed_mb": .int(Int((Double(bytesOnDisk) / 1_000_000.0).rounded())),
                    "total_retries": .int(totalRetries),
                    "wifi_only": .bool(updated.waitingForWiFi),
                ]
            )

            await backgroundExecution.notifyDownloadReady(modelID: modelID, displayName: displayName)
        } catch let LocalModelDownloadError.checksumMismatch(badFile, expected, actual) {
            // Re-download only the corrupted shard automatically with backoff if retries remain.
            verifyProgressByModel.removeValue(forKey: modelID)
            if var updated = ledger.entries[modelID],
               let idx = updated.files.firstIndex(where: { $0.path == badFile }),
               updated.files[idx].retries < Self.maxFileRetries {
                let badURL = modelStaging.appendingPathComponent(badFile, isDirectory: false)
                try? FileManager.default.removeItem(at: badURL)
                removeResumeFile(updated.files[idx].resumeFileName)
                updated.files[idx].resumeFileName = nil
                updated.files[idx].retries += 1
                updated.files[idx].status = .pending
                updated.files[idx].bytesWritten = 0
                updated.files[idx].usedResumeData = false
                updated.phase = .downloading
                let attempt = updated.files[idx].retries
                let delay = retryDelayProvider(attempt)
                ledger.entries[modelID] = updated
                persistLedger()
                emitTelemetry(
                    stage: "shard_retry",
                    modelID: modelID,
                    values: [
                        "file_path": .string(badFile),
                        "file_count": .int(updated.files.count),
                        "retry": .int(attempt),
                        "backoff_s": .double(Self.durationSeconds(delay)),
                        "discarded_resume": .bool(true),
                        "error_code": .string("checksum_mismatch"),
                        "wifi_only": .bool(updated.waitingForWiFi),
                    ]
                )
                scheduleRetry(modelID: modelID, filePath: badFile, delay: delay)
                publishSnapshotIfChanged()
                return
            }
            let err = LocalModelDownloadError.checksumMismatch(
                file: badFile,
                expected: expected,
                actual: actual
            )
            emitTelemetry(
                stage: "verify_error",
                modelID: modelID,
                values: [
                    "file_path": .string(badFile),
                    "file_count": .int(filesToCheck.count),
                    "error_code": .string("checksum_mismatch"),
                    "wifi_only": .bool(entry.waitingForWiFi),
                ]
            )
            ledger.entries[modelID]?.phase = .failed
            ledger.entries[modelID]?.errorMessage = err.localizedDescription
            persistLedger()
            publishSnapshotIfChanged()
        } catch {
            verifyProgressByModel.removeValue(forKey: modelID)
            let ns = error as NSError
            emitTelemetry(
                stage: "verify_error",
                modelID: modelID,
                values: [
                    "file_count": .int(filesToCheck.count),
                    "error_code": .string(UnkernelTelemetry.errorCode(error)),
                    "error_domain": .string(ns.domain),
                    "error_code_num": .int(ns.code),
                    "wifi_only": .bool(entry.waitingForWiFi),
                ]
            )
            ledger.entries[modelID]?.phase = .failed
            ledger.entries[modelID]?.errorMessage = error.localizedDescription
            persistLedger()
            publishSnapshotIfChanged()
        }
    }

    private func updateVerifyProgress(modelID: String, progress: Double) {
        verifyProgressByModel[modelID] = progress
        publishSnapshotIfChanged()
    }

    // MARK: - Cold Relaunch Reconciliation

    private func reconcileInstalledDirectories() {
        let fm = FileManager.default
        for (modelID, entry) in ledger.entries where entry.phase == .installed {
            let dir = installedDirectory.appendingPathComponent(safeFolderName(modelID), isDirectory: true)
            if !fm.fileExists(atPath: dir.path) {
                ledger.entries.removeValue(forKey: modelID)
            }
        }
    }

    private func reconcileLiveTasksOnLaunch() async {
        var liveByLabel: [String: Int] = [:]
        if let immediateSession {
            for (tid, label) in await immediateSession.liveTasks() where !label.isEmpty {
                liveByLabel[label] = tid
            }
        }
        if let wifiSession {
            for (tid, label) in await wifiSession.liveTasks() where !label.isEmpty {
                liveByLabel[label] = tid
            }
        }

        var changed = false
        for (modelID, var entry) in ledger.entries {
            if entry.phase == .resolving {
                // Process died during manifest resolution before any shards started; clear so user isn't stuck spinning.
                ledger.entries.removeValue(forKey: modelID)
                changed = true
                continue
            }
            guard entry.phase == .downloading || entry.phase == .verifying else { continue }
            if entry.phase == .verifying {
                // Re-run verification cleanly after process death during SHA-256 pass.
                Task { await self.verifyAndInstall(modelID: modelID) }
                continue
            }
            for idx in entry.files.indices where entry.files[idx].status == .downloading {
                let label = Self.taskLabel(modelID: modelID, filePath: entry.files[idx].path)
                if let liveID = liveByLabel[label] {
                    entry.files[idx].taskID = liveID
                } else {
                    // Check if the staged file already landed before termination.
                    let staged = stagingDirectory
                        .appendingPathComponent(safeFolderName(modelID), isDirectory: true)
                        .appendingPathComponent(entry.files[idx].path, isDirectory: false)
                    if FileManager.default.fileExists(atPath: staged.path) {
                        entry.files[idx].status = .downloaded
                        entry.files[idx].taskID = nil
                    } else {
                        entry.files[idx].status = .pending
                        entry.files[idx].taskID = nil
                    }
                    changed = true
                }
            }
            ledger.entries[modelID] = entry
            if entry.files.allSatisfy({ $0.status == .downloaded || $0.status == .verified }) {
                Task { await self.verifyAndInstall(modelID: modelID) }
            } else {
                enqueueNextFiles(for: modelID)
            }
        }
        if changed {
            persistLedger()
        }
    }

    // MARK: - Snapshot & Ledger Persistence

    private func makeSnapshot() -> LocalModelLibrarySnapshot {
        let allDescriptors = LocalModelCatalog.curated + ledger.customModels
        var items: [LocalModelItemState] = []
        var totalInstalled: Int64 = 0
        var activeCount = 0

        for desc in allDescriptors {
            if desc.isBuiltIn {
                items.append(
                    LocalModelItemState(
                        descriptor: desc,
                        phase: .installed,
                        bytesReceived: 0,
                        totalBytes: 0,
                        filesCompleted: 1,
                        filesTotal: 1,
                        verifyProgress: 1
                    )
                )
                continue
            }
            if let entry = ledger.entries[desc.id] {
                let installedDir = entry.phase == .installed
                    ? installedDirectory.appendingPathComponent(safeFolderName(desc.id), isDirectory: true).path
                    : nil
                if entry.phase == .installed {
                    totalInstalled += entry.installedBytes
                }
                if entry.phase == .resolving || entry.phase == .downloading || entry.phase == .verifying {
                    activeCount += 1
                }
                let hasResume = entry.files.contains(where: { $0.resumeFileName != nil })
                items.append(
                    LocalModelItemState(
                        descriptor: desc,
                        phase: entry.phase,
                        bytesReceived: entry.totalBytesReceived,
                        totalBytes: entry.totalExpectedBytes > 0 ? entry.totalExpectedBytes : desc.estimatedDownloadBytes,
                        filesCompleted: entry.filesCompleted,
                        filesTotal: entry.files.count,
                        verifyProgress: verifyProgressByModel[desc.id] ?? (entry.phase == .installed ? 1 : 0),
                        hasResumeData: hasResume,
                        installedBytesOnDisk: entry.installedBytes,
                        installedDirectoryPath: installedDir,
                        resolvedRevision: entry.revision,
                        errorMessage: entry.errorMessage,
                        waitingForWiFi: entry.waitingForWiFi
                    )
                )
            } else {
                items.append(
                    LocalModelItemState(
                        descriptor: desc,
                        phase: .available,
                        totalBytes: desc.estimatedDownloadBytes
                    )
                )
            }
        }

        return LocalModelLibrarySnapshot(
            device: deviceProfileProvider(),
            items: items,
            totalInstalledBytes: totalInstalled,
            loadedModelID: loadedModelID,
            activeDownloadCount: activeCount
        )
    }

    private func publishSnapshotIfChanged() {
        let snapshot = makeSnapshot()
        guard snapshot != lastPublishedSnapshot else { return }
        lastPublishedSnapshot = snapshot
        for cont in subscribers.values {
            cont.yield(snapshot)
        }
    }

    private func loadLedgerFromDisk() {
        guard let data = try? Data(contentsOf: ledgerURL),
              let decoded = try? JSONDecoder().decode(LocalModelLedger.self, from: data)
        else {
            ledger = LocalModelLedger()
            return
        }
        ledger = decoded
    }

    private func persistLedger() {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(ledger) else { return }
        try? data.write(to: ledgerURL, options: [.atomic])
    }

    // MARK: - Helpers

    private func safeFolderName(_ modelID: String) -> String {
        modelID.replacingOccurrences(of: "[^A-Za-z0-9._-]", with: "_", options: .regularExpression)
    }

    private func saveResumeData(_ data: Data, modelID: String, filePath: String) -> String? {
        let key = "\(modelID)|\(filePath)"
        let name = "\(abs(key.hashValue))-\(UUID().uuidString.prefix(8)).resume"
        let url = resumeDirectory.appendingPathComponent(name, isDirectory: false)
        do {
            try data.write(to: url, options: [.atomic])
            return name
        } catch {
            return nil
        }
    }

    private func loadResumeData(_ name: String) -> Data? {
        let url = resumeDirectory.appendingPathComponent(name, isDirectory: false)
        return try? Data(contentsOf: url)
    }

    private func removeResumeFile(_ name: String?) {
        guard let name else { return }
        let url = resumeDirectory.appendingPathComponent(name, isDirectory: false)
        try? FileManager.default.removeItem(at: url)
    }

    // MARK: - Telemetry & Actionable Error Classification

    private func emitTelemetry(stage: String, modelID: String, values: [String: TelemetryValue] = [:]) {
        let isCurated = LocalModelCatalog.curated.contains(where: { $0.id == modelID })
        var payload = values
        payload["stage"] = .string(stage)
        payload["model_id"] = .string(isCurated ? modelID : "custom")
        UnkernelTelemetry.capture("local_model_download", payload)
    }

    private static func durationSeconds(_ duration: Duration) -> Double {
        let c = duration.components
        return Double(c.seconds) + Double(c.attoseconds) / 1e18
    }

    static func isResumeDataRecoverableError(_ failure: LocalModelDownloadFailure) -> Bool {
        guard failure.domain == NSURLErrorDomain else { return false }
        switch failure.code {
        case NSURLErrorTimedOut,
             NSURLErrorCannotConnectToHost,
             NSURLErrorNetworkConnectionLost,
             NSURLErrorDNSLookupFailed,
             NSURLErrorNotConnectedToInternet,
             NSURLErrorInternationalRoamingOff,
             NSURLErrorCallIsActive,
             NSURLErrorDataNotAllowed:
            return true
        case NSURLErrorCancelled:
            return failure.backgroundTaskCancelledReason != "background_updates_disabled" && failure.resumeData != nil
        default:
            return false
        }
    }

    static func isPermanentFailure(_ failure: LocalModelDownloadFailure) -> Bool {
        if failure.domain == NSCocoaErrorDomain && failure.code == NSFileWriteOutOfSpaceError {
            return true
        }
        if failure.domain == NSPOSIXErrorDomain && failure.code == Int(ENOSPC) {
            return true
        }
        if failure.backgroundTaskCancelledReason == "background_updates_disabled" {
            return true
        }
        if let status = failure.status, status == 401 || status == 404 {
            return true
        }
        return false
    }

    static func userFacingHTTPErrorMessage(path: String, status: Int) -> String {
        switch status {
        case 401, 403:
            return "Hugging Face rejected \(path) (HTTP \(status)). Tap retry to refresh the download link."
        case 404:
            return "File \(path) was not found in this Hugging Face repository (HTTP 404)."
        case 429:
            return "Hugging Face rate-limited \(path) (HTTP 429). Wait a moment and tap retry."
        case 500..<600:
            return "Hugging Face CDN returned HTTP \(status) on \(path). Tap retry to continue."
        default:
            return "Download failed with HTTP \(status) on \(path). Tap retry to continue."
        }
    }

    static func userFacingStageMoveErrorMessage(path: String, error: any Error) -> String {
        let ns = error as NSError
        if (ns.domain == NSCocoaErrorDomain && ns.code == NSFileWriteOutOfSpaceError)
            || (ns.domain == NSPOSIXErrorDomain && ns.code == Int(ENOSPC)) {
            return "Not enough free storage to save \(path). Free up space on this device and tap retry."
        }
        return "Could not save \(path) to local storage (\(ns.domain) \(ns.code)). Tap retry to continue."
    }

    static func userFacingManifestErrorMessage(_ error: any Error) -> String {
        if let localErr = error as? LocalModelDownloadError {
            return localErr.localizedDescription
        }
        let failure = LocalModelDownloadFailure.from(error: error)
        return userFacingErrorMessage(path: "model manifest", failure: failure)
    }

    static func userFacingErrorMessage(path: String, failure: LocalModelDownloadFailure) -> String {
        if let status = failure.status, !(200..<300).contains(status) {
            return userFacingHTTPErrorMessage(path: path, status: status)
        }
        if let reason = failure.networkUnavailableReason {
            switch reason {
            case "constrained", "ultra_constrained":
                return "Low Data Mode blocked \(path). Tap retry, or turn off Low Data Mode in Settings."
            case "cellular", "expensive":
                return "Wi-Fi is required for \(path). Connect to Wi-Fi or allow 5G downloads in model settings."
            default:
                break
            }
        }
        if let bgReason = failure.backgroundTaskCancelledReason {
            switch bgReason {
            case "background_updates_disabled":
                return "Background App Refresh is disabled for Capystore. Keep the app open or enable Background App Refresh, then tap retry."
            case "insufficient_system_resources":
                return "iOS paused the background download for \(path) due to low battery or system resources. Tap retry to continue."
            case "user_force_quit":
                return "Download was interrupted when the app closed on \(path). Tap retry to continue."
            default:
                break
            }
        }
        if (failure.domain == NSCocoaErrorDomain && failure.code == NSFileWriteOutOfSpaceError)
            || (failure.domain == NSPOSIXErrorDomain && failure.code == Int(ENOSPC)) {
            return "Not enough free storage to save \(path). Free up space on this device and tap retry."
        }
        if failure.domain == NSURLErrorDomain {
            switch failure.code {
            case NSURLErrorNotConnectedToInternet:
                return "No internet connection while downloading \(path). Check your network and tap retry."
            case NSURLErrorTimedOut:
                return "Connection timed out while downloading \(path). Tap retry to continue."
            case NSURLErrorNetworkConnectionLost:
                return "Network connection dropped while downloading \(path). Tap retry to continue."
            case NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed:
                return "Could not reach Hugging Face (DNS error \(failure.code)) for \(path). Check your network and tap retry."
            case NSURLErrorCannotConnectToHost:
                return "Could not connect to Hugging Face while downloading \(path). Tap retry to continue."
            case NSURLErrorSecureConnectionFailed,
                 NSURLErrorServerCertificateHasBadDate,
                 NSURLErrorServerCertificateUntrusted,
                 NSURLErrorServerCertificateHasUnknownRoot,
                 NSURLErrorServerCertificateNotYetValid:
                return "Secure TLS connection to Hugging Face failed (\(failure.code)) on \(path). Check VPN or device clock and tap retry."
            case NSURLErrorDataNotAllowed, NSURLErrorInternationalRoamingOff:
                return "Cellular data is restricted for Capystore while downloading \(path). Connect to Wi-Fi or enable cellular data, then tap retry."
            case NSURLErrorFileDoesNotExist, NSURLErrorResourceUnavailable:
                return "Temporary download data expired for \(path). Tap retry to restart this file."
            default:
                break
            }
        }
        return "Download failed (\(failure.domain) \(failure.code)) on \(path). Tap retry to continue."
    }

    static func taskLabel(modelID: String, filePath: String) -> String {
        "\(modelID)|\(filePath)"
    }

    static func parseTaskLabel(_ label: String) -> (modelID: String, filePath: String)? {
        guard let sep = label.firstIndex(of: "|") else { return nil }
        let modelID = String(label[..<sep])
        let filePath = String(label[label.index(after: sep)...])
        guard !modelID.isEmpty, !filePath.isEmpty else { return nil }
        return (modelID, filePath)
    }
}

// MARK: - Synchronous Delegate Bridge

/// Bridges synchronous `URLSessionDownloadDelegate` callbacks (especially `didFinishDownloadingTo:`,
/// which MUST move the temporary file before returning) onto `LocalModelDownloadManager`.
private final class DownloadEventBridge: LocalModelDownloadEvents, @unchecked Sendable {
    private struct WeakManager {
        weak var manager: LocalModelDownloadManager?
    }

    private let stagingDirectory: URL
    private let managerBox = Mutex<WeakManager>(WeakManager())

    init(stagingDirectory: URL) {
        self.stagingDirectory = stagingDirectory
    }

    func attach(manager: LocalModelDownloadManager) {
        managerBox.withLock { $0.manager = manager }
    }

    func progress(sessionID: String, taskID: Int, label: String, bytesWritten: Int64, totalExpected: Int64) {
        guard let manager = managerBox.withLock({ $0.manager }) else { return }
        Task {
            await manager.handleProgress(taskID: taskID, label: label, bytesWritten: bytesWritten, totalExpected: totalExpected)
        }
    }

    func finished(sessionID: String, taskID: Int, label: String, status: Int, tempFile: URL) {
        guard let manager = managerBox.withLock({ $0.manager }) else { return }
        guard let (modelID, filePath) = LocalModelDownloadManager.parseTaskLabel(label) else { return }

        // CRITICAL iOS rule: move `tempFile` synchronously BEFORE returning from `didFinishDownloadingTo:`.
        // Move to a task-scoped `.incoming-<taskID>-<uuid>.part` file so a stale task can never overwrite
        // an already-staged shard; the actor validates `taskID` and promotes it atomically.
        var incomingURL: URL?
        var moveError: String?
        if (200..<300).contains(status) {
            let safeModel = modelID.replacingOccurrences(of: "[^A-Za-z0-9._-]", with: "_", options: .regularExpression)
            let modelStaging = stagingDirectory.appendingPathComponent(safeModel, isDirectory: true)
            let tempDest = modelStaging.appendingPathComponent(
                ".incoming-\(taskID)-\(UUID().uuidString.prefix(8)).part",
                isDirectory: false
            )
            let fm = FileManager.default
            do {
                if !fm.fileExists(atPath: modelStaging.path) {
                    try fm.createDirectory(at: modelStaging, withIntermediateDirectories: true)
                }
                if fm.fileExists(atPath: tempDest.path) {
                    try fm.removeItem(at: tempDest)
                }
                try fm.moveItem(at: tempFile, to: tempDest)
                incomingURL = tempDest
            } catch {
                moveError = LocalModelDownloadManager.userFacingStageMoveErrorMessage(path: filePath, error: error)
            }
        }

        let capturedIncoming = incomingURL
        let capturedError = moveError
        Task {
            await manager.handleStagedFileCompleted(
                taskID: taskID,
                label: label,
                status: status,
                incomingURL: capturedIncoming,
                moveError: capturedError
            )
        }
    }

    func failed(
        sessionID: String,
        taskID: Int,
        label: String,
        failure: LocalModelDownloadFailure
    ) {
        guard let manager = managerBox.withLock({ $0.manager }) else { return }
        Task {
            await manager.handleTaskFailed(
                taskID: taskID,
                label: label,
                failure: failure
            )
        }
    }

    func eventsFinished(sessionID: String) {}
}
