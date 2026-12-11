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
}

// MARK: - Download Manager Actor (Off-Main)

/// Off-main actor managing reliable multi-GB on-device MLX model downloads via
/// `URLSessionConfiguration.background`, durable ledger persistence, synchronous temp-file
/// staging, `resumeData` pause/resume, stale-CDN redirect retry, streaming SHA-256 verification,
/// and atomic staging → installed promotion.
public actor LocalModelDownloadManager {
    public static let immediateSessionID = BackgroundSessionID.localModels
    public static let wifiOnlySessionID = BackgroundSessionID.localModelsWifi
    public static let maxFileRetries = 5
    public static let maxConcurrentFilesPerModel = 2
    public static let minimumDiskHeadroomBytes: Int64 = 1_000_000_000 // 1 GB headroom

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

    private var bridge: DownloadEventBridge!
    private var immediateSession: (any LocalModelDownloadSession)?
    private var wifiSession: (any LocalModelDownloadSession)?

    private var ledger: LocalModelLedger = LocalModelLedger()
    private var verifyProgressByModel: [String: Double] = [:]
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
        deviceProfileProvider: (@Sendable () -> LocalModelDeviceProfile)? = nil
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
        attachBackgroundSessions(allowsCellular: true)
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
    ///   - allowsCellular: When `true`, uses the immediate session with cellular allowed.
    ///   - waitForWiFi: When `true`, schedules on the Wi-Fi-only discretionary background session.
    public func startDownload(
        modelID: String,
        allowsCellular: Bool = false,
        waitForWiFi: Bool = false
    ) async throws {
        MainThreadGuard.assertOffMain()
        if !didBoot { await boot() }
        guard let descriptor = LocalModelCatalog.descriptor(for: modelID, custom: ledger.customModels) else {
            throw LocalModelDownloadError.modelNotFound(modelID)
        }
        guard !descriptor.isBuiltIn else { return }

        if let existing = ledger.entries[modelID], existing.phase == .paused {
            try await resumeDownload(modelID: modelID, allowsCellular: allowsCellular, waitForWiFi: waitForWiFi)
            return
        }

        // Transition immediately to `.resolving` so the UI shows feedback while HF tree API answers.
        ledger.entries[modelID] = LocalModelLedgerEntry(
            modelID: modelID,
            repoID: descriptor.repoID,
            revision: descriptor.pinnedRevision,
            phase: .resolving,
            waitingForWiFi: waitForWiFi,
            allowsCellular: allowsCellular,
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
                    retries: 0
                )
            }

            ledger.entries[modelID] = LocalModelLedgerEntry(
                modelID: modelID,
                repoID: manifest.repoID,
                revision: manifest.revision,
                phase: .downloading,
                waitingForWiFi: waitForWiFi,
                allowsCellular: allowsCellular,
                files: fileEntries,
                installedBytes: 0,
                errorMessage: nil
            )
            persistLedger()
            enqueueNextFiles(for: modelID)
            publishSnapshotIfChanged()
        } catch {
            ledger.entries[modelID]?.phase = .failed
            ledger.entries[modelID]?.errorMessage = error.localizedDescription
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
            try await startDownload(modelID: modelID, allowsCellular: allowsCellular ?? false, waitForWiFi: waitForWiFi ?? false)
            return
        }
        guard entry.phase == .paused || entry.phase == .failed else { return }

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
        entry.phase = .downloading
        entry.errorMessage = nil

        for idx in entry.files.indices where entry.files[idx].status == .paused || entry.files[idx].status == .failed {
            entry.files[idx].status = .pending
            entry.files[idx].retries = 0
            entry.files[idx].taskID = nil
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

    private func attachBackgroundSessions(allowsCellular: Bool) {
        if immediateSession == nil {
            immediateSession = transport.session(
                identifier: Self.immediateSessionID,
                allowsCellular: allowsCellular,
                discretionary: false,
                events: bridge
            )
        }
        if wifiSession == nil {
            wifiSession = transport.session(
                identifier: Self.wifiOnlySessionID,
                allowsCellular: false,
                discretionary: true,
                events: bridge
            )
        }
    }

    private func sessionFor(entry: LocalModelLedgerEntry) -> any LocalModelDownloadSession {
        attachBackgroundSessions(allowsCellular: entry.allowsCellular)
        if entry.waitingForWiFi, let wifi = wifiSession {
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

            if let resumeName = file.resumeFileName, let resumeData = loadResumeData(resumeName) {
                let taskID = session.resume(resumeData, label: label, expectedBytes: file.expectedBytes)
                removeResumeFile(resumeName)
                entry.files[idx].resumeFileName = nil
                entry.files[idx].taskID = taskID
                entry.files[idx].status = .downloading
                activeCount += 1
            } else if let url = URL(string: file.urlString) {
                var req = URLRequest(url: url)
                req.setValue("Cobalt/1.0 (Apple; MLX)", forHTTPHeaderField: "User-Agent")
                let taskID = session.start(req, label: label, expectedBytes: file.expectedBytes)
                entry.files[idx].taskID = taskID
                entry.files[idx].status = .downloading
                activeCount += 1
            } else {
                entry.files[idx].status = .failed
            }
        }

        ledger.entries[modelID] = entry
        persistLedger()
    }

    // MARK: - Delegate Callbacks (called via DownloadEventBridge)

    fileprivate func handleProgress(label: String, bytesWritten: Int64, totalExpected: Int64) {
        guard let (modelID, path) = Self.parseTaskLabel(label),
              var entry = ledger.entries[modelID],
              entry.phase == .downloading,
              let idx = entry.files.firstIndex(where: { $0.path == path })
        else { return }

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

    fileprivate func handleStagedFileCompleted(label: String, status: Int, stagedURL: URL?, moveError: String?) async {
        guard let (modelID, path) = Self.parseTaskLabel(label),
              var entry = ledger.entries[modelID],
              let idx = entry.files.firstIndex(where: { $0.path == path })
        else { return }

        entry.files[idx].taskID = nil

        if let moveError {
            entry.files[idx].status = .failed
            entry.phase = .failed
            entry.errorMessage = moveError
            ledger.entries[modelID] = entry
            persistLedger()
            publishSnapshotIfChanged()
            return
        }

        // Handle non-2xx HTTP status (e.g., expired signed CDN URL on resume -> retry fresh URL).
        guard (200..<300).contains(status), stagedURL != nil else {
            if let stagedURL {
                try? FileManager.default.removeItem(at: stagedURL)
            }
            if (status == 403 || status == 410 || status == 416 || status >= 500),
               entry.files[idx].retries < Self.maxFileRetries {
                removeResumeFile(entry.files[idx].resumeFileName)
                entry.files[idx].resumeFileName = nil
                entry.files[idx].retries += 1
                entry.files[idx].bytesWritten = 0
                entry.files[idx].status = .pending
                ledger.entries[modelID] = entry
                persistLedger()
                enqueueNextFiles(for: modelID)
                publishSnapshotIfChanged()
                return
            }
            entry.files[idx].status = .failed
            entry.phase = .failed
            entry.errorMessage = "HTTP \(status) while downloading \(path)."
            ledger.entries[modelID] = entry
            persistLedger()
            publishSnapshotIfChanged()
            return
        }

        entry.files[idx].status = .downloaded
        if let stagedURL {
            let actualSize = (try? stagedURL.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? entry.files[idx].expectedBytes
            entry.files[idx].bytesWritten = max(actualSize, entry.files[idx].expectedBytes)
            if entry.files[idx].expectedBytes <= 0 {
                entry.files[idx].expectedBytes = actualSize
            }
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
        label: String,
        status: Int?,
        domain: String,
        code: Int,
        resumeData: Data?
    ) {
        guard let (modelID, path) = Self.parseTaskLabel(label),
              var entry = ledger.entries[modelID],
              let idx = entry.files.firstIndex(where: { $0.path == path })
        else { return }

        // User-initiated pause/cancel already updated state; ignore NSURLErrorCancelled.
        if domain == NSURLErrorDomain && code == NSURLErrorCancelled {
            if entry.phase == .paused {
                if let resumeData, !resumeData.isEmpty, entry.files[idx].resumeFileName == nil {
                    entry.files[idx].resumeFileName = saveResumeData(resumeData, modelID: modelID, filePath: path)
                    ledger.entries[modelID] = entry
                    persistLedger()
                    publishSnapshotIfChanged()
                }
            }
            return
        }

        entry.files[idx].taskID = nil

        // If HF's signed redirect URL expired (403/410) or range failed (416), discard stale resumeData.
        let discardResume = (status == 403 || status == 410 || status == 416)
        if !discardResume, let resumeData, !resumeData.isEmpty {
            entry.files[idx].resumeFileName = saveResumeData(resumeData, modelID: modelID, filePath: path)
        } else if discardResume {
            removeResumeFile(entry.files[idx].resumeFileName)
            entry.files[idx].resumeFileName = nil
            entry.files[idx].bytesWritten = 0
        }

        if entry.files[idx].retries < Self.maxFileRetries {
            entry.files[idx].retries += 1
            entry.files[idx].status = .pending
            ledger.entries[modelID] = entry
            persistLedger()
            enqueueNextFiles(for: modelID)
            publishSnapshotIfChanged()
            return
        }

        entry.files[idx].status = .failed
        entry.phase = .failed
        entry.errorMessage = "Download failed (\(domain) \(code)) on \(path). Tap resume to continue."
        ledger.entries[modelID] = entry
        persistLedger()
        publishSnapshotIfChanged()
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

            // Atomic promotion: .staging/<modelID> → Installed/<modelID>
            let finalDir = installedDirectory.appendingPathComponent(safeFolderName(modelID), isDirectory: true)
            let fm = FileManager.default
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
            for idx in updated.files.indices {
                updated.files[idx].status = .verified
                removeResumeFile(updated.files[idx].resumeFileName)
                updated.files[idx].resumeFileName = nil
            }
            verifyProgressByModel.removeValue(forKey: modelID)
            ledger.entries[modelID] = updated
            persistLedger()
            publishSnapshotIfChanged()

            await backgroundExecution.notifyDownloadReady(modelID: modelID, displayName: displayName)
        } catch let LocalModelDownloadError.checksumMismatch(badFile, expected, actual) {
            // Re-download only the corrupted shard automatically if retries remain.
            verifyProgressByModel.removeValue(forKey: modelID)
            if var updated = ledger.entries[modelID],
               let idx = updated.files.firstIndex(where: { $0.path == badFile }),
               updated.files[idx].retries < Self.maxFileRetries {
                let badURL = modelStaging.appendingPathComponent(badFile, isDirectory: false)
                try? FileManager.default.removeItem(at: badURL)
                updated.files[idx].retries += 1
                updated.files[idx].status = .pending
                updated.files[idx].bytesWritten = 0
                updated.phase = .downloading
                ledger.entries[modelID] = updated
                persistLedger()
                enqueueNextFiles(for: modelID)
                publishSnapshotIfChanged()
                return
            }
            ledger.entries[modelID]?.phase = .failed
            ledger.entries[modelID]?.errorMessage = LocalModelDownloadError.checksumMismatch(
                file: badFile,
                expected: expected,
                actual: actual
            ).localizedDescription
            persistLedger()
            publishSnapshotIfChanged()
        } catch {
            verifyProgressByModel.removeValue(forKey: modelID)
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
        for (modelID, var entry) in ledger.entries where entry.phase == .downloading || entry.phase == .verifying {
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
    private let stagingDirectory: URL
    private let managerBox = Mutex<LocalModelDownloadManager?>(nil)

    init(stagingDirectory: URL) {
        self.stagingDirectory = stagingDirectory
    }

    func attach(manager: LocalModelDownloadManager) {
        managerBox.withLock { $0 = manager }
    }

    func progress(sessionID: String, taskID: Int, label: String, bytesWritten: Int64, totalExpected: Int64) {
        guard let manager = managerBox.withLock({ $0 }) else { return }
        Task {
            await manager.handleProgress(label: label, bytesWritten: bytesWritten, totalExpected: totalExpected)
        }
    }

    func finished(sessionID: String, taskID: Int, label: String, status: Int, tempFile: URL) {
        guard let manager = managerBox.withLock({ $0 }) else { return }
        guard let (modelID, filePath) = LocalModelDownloadManager.parseTaskLabel(label) else { return }

        // CRITICAL iOS rule: move `tempFile` synchronously BEFORE returning from `didFinishDownloadingTo:`.
        var stagedURL: URL?
        var moveError: String?
        if (200..<300).contains(status) {
            let safeModel = modelID.replacingOccurrences(of: "[^A-Za-z0-9._-]", with: "_", options: .regularExpression)
            let dest = stagingDirectory
                .appendingPathComponent(safeModel, isDirectory: true)
                .appendingPathComponent(filePath, isDirectory: false)
            let parent = dest.deletingLastPathComponent()
            let fm = FileManager.default
            do {
                if !fm.fileExists(atPath: parent.path) {
                    try fm.createDirectory(at: parent, withIntermediateDirectories: true)
                }
                if fm.fileExists(atPath: dest.path) {
                    try fm.removeItem(at: dest)
                }
                try fm.moveItem(at: tempFile, to: dest)
                stagedURL = dest
            } catch {
                moveError = "Failed to stage \(filePath): \(error.localizedDescription)"
            }
        }

        let capturedStaged = stagedURL
        let capturedError = moveError
        Task {
            await manager.handleStagedFileCompleted(
                label: label,
                status: status,
                stagedURL: capturedStaged,
                moveError: capturedError
            )
        }
    }

    func failed(
        sessionID: String,
        taskID: Int,
        label: String,
        status: Int?,
        domain: String,
        code: Int,
        resumeData: Data?
    ) {
        guard let manager = managerBox.withLock({ $0 }) else { return }
        Task {
            await manager.handleTaskFailed(
                label: label,
                status: status,
                domain: domain,
                code: code,
                resumeData: resumeData
            )
        }
    }

    func eventsFinished(sessionID: String) {}
}
