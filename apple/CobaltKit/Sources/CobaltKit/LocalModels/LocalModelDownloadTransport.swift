import CryptoKit
import Foundation
import Synchronization
#if os(iOS)
import BackgroundTasks
import UserNotifications
#endif

// MARK: - Hugging Face Tree Manifest Seam

/// One downloadable file inside a Hugging Face MLX repository.
public struct LocalModelRemoteFile: Sendable, Equatable, Codable {
    public let path: String
    public let url: URL
    public let expectedBytes: Int64
    /// LFS SHA-256 hex digest when provided by Hugging Face `lfs.oid`.
    public let expectedSHA256: String?

    public init(path: String, url: URL, expectedBytes: Int64, expectedSHA256: String?) {
        self.path = path
        self.url = url
        self.expectedBytes = expectedBytes
        self.expectedSHA256 = expectedSHA256
    }
}

public struct LocalModelResolvedManifest: Sendable, Equatable, Codable {
    public let repoID: String
    public let revision: String
    public let files: [LocalModelRemoteFile]

    public var totalBytes: Int64 {
        files.reduce(0) { $0 + max(0, $1.expectedBytes) }
    }

    public init(repoID: String, revision: String, files: [LocalModelRemoteFile]) {
        self.repoID = repoID
        self.revision = revision
        self.files = files
    }
}

public protocol LocalModelManifestFetcher: Sendable {
    func fetchManifest(repoID: String, revision: String) async throws -> LocalModelResolvedManifest
}

/// Fetches the exact file list, byte sizes, and LFS SHA-256 digests from Hugging Face's tree API.
public struct HuggingFaceManifestFetcher: LocalModelManifestFetcher {
    private let session: URLSession

    public init(session: URLSession = .shared) {
        self.session = session
    }

    private struct HFTreeEntry: Decodable {
        struct LFS: Decodable {
            let oid: String?
            let size: Int64?
        }
        let type: String
        let path: String
        let size: Int64?
        let lfs: LFS?
    }

    private struct HFModelMeta: Decodable {
        let sha: String?
    }

    public func fetchManifest(repoID: String, revision: String) async throws -> LocalModelResolvedManifest {
        MainThreadGuard.assertOffMain()
        let encodedRepo = repoID.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? repoID

        // Resolve commit SHA when revision is a mutable branch name like "main" so all shards come from one immutable snapshot.
        var pinnedRevision = revision
        if revision == "main",
           let metaURL = URL(string: "https://huggingface.co/api/models/\(encodedRepo)") {
            var metaReq = URLRequest(url: metaURL)
            metaReq.timeoutInterval = 20
            metaReq.setValue("Cobalt/1.0 (Apple; MLX)", forHTTPHeaderField: "User-Agent")
            if let (data, resp) = try? await session.data(for: metaReq),
               let http = resp as? HTTPURLResponse,
               (200..<300).contains(http.statusCode),
               let meta = try? JSONDecoder().decode(HFModelMeta.self, from: data),
               let sha = meta.sha, !sha.isEmpty {
                pinnedRevision = sha
            }
        }

        let encodedRev = pinnedRevision.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? pinnedRevision
        guard let treeURL = URL(string: "https://huggingface.co/api/models/\(encodedRepo)/tree/\(encodedRev)?recursive=true") else {
            throw LocalModelDownloadError.invalidRepository(repoID)
        }

        var request = URLRequest(url: treeURL)
        request.timeoutInterval = 30
        request.setValue("Cobalt/1.0 (Apple; MLX)", forHTTPHeaderField: "User-Agent")

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw LocalModelDownloadError.manifestFailed("No HTTP response from Hugging Face.")
        }
        guard (200..<300).contains(http.statusCode) else {
            throw LocalModelDownloadError.httpError(status: http.statusCode, detail: "Hugging Face tree API rejected \(repoID).")
        }

        let entries = try JSONDecoder().decode([HFTreeEntry].self, from: data)
        let files = entries.compactMap { entry -> LocalModelRemoteFile? in
            guard entry.type == "file", Self.shouldDownload(path: entry.path) else {
                return nil
            }
            let safePath = entry.path
                .split(separator: "/")
                .map { String($0).addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? String($0) }
                .joined(separator: "/")
            guard let downloadURL = URL(string: "https://huggingface.co/\(encodedRepo)/resolve/\(encodedRev)/\(safePath)") else {
                return nil
            }
            let bytes = entry.lfs?.size ?? entry.size ?? 0
            let sha = entry.lfs?.oid?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let validSHA = (sha?.count == 64) ? sha : nil
            return LocalModelRemoteFile(
                path: entry.path,
                url: downloadURL,
                expectedBytes: bytes,
                expectedSHA256: validSHA
            )
        }
        .sorted { lhs, rhs in
            // Queue small config/tokenizer files first, large safetensor shards after.
            if lhs.expectedBytes != rhs.expectedBytes {
                return lhs.expectedBytes < rhs.expectedBytes
            }
            return lhs.path < rhs.path
        }

        guard !files.isEmpty else {
            throw LocalModelDownloadError.manifestFailed("No MLX runtime files found in \(repoID).")
        }
        return LocalModelResolvedManifest(repoID: repoID, revision: pinnedRevision, files: files)
    }

    public static func shouldDownload(path: String) -> Bool {
        guard !path.isEmpty, !path.contains(".."), !path.hasPrefix("/") else { return false }
        let lower = path.lowercased()
        let fileName = (lower as NSString).lastPathComponent
        if fileName.hasPrefix(".") || fileName == "readme.md" || fileName == "license" || fileName == "license.txt" || fileName.hasSuffix(".md") {
            return false
        }
        let allowedExts = [".json", ".safetensors", ".tiktoken", ".model", ".txt", ".jinja", ".bin"]
        return allowedExts.contains(where: { lower.hasSuffix($0) })
    }
}

// MARK: - Background URLSession Transport Seam

/// Structured transport failure metadata extracted from `URLSessionTask` / `NSError` on the delegate queue.
public struct LocalModelDownloadFailure: Sendable, Equatable {
    public let status: Int?
    public let domain: String
    public let code: Int
    /// `"cellular"`, `"expensive"`, or `"constrained"` when `URLError.networkUnavailableReason` is set.
    public let networkUnavailableReason: String?
    /// `"user_force_quit"`, `"background_updates_disabled"`, or `"insufficient_system_resources"`
    /// when `URLError.backgroundTaskCancelledReason` is set.
    public let backgroundTaskCancelledReason: String?
    public let resumeData: Data?

    public init(
        status: Int? = nil,
        domain: String,
        code: Int,
        networkUnavailableReason: String? = nil,
        backgroundTaskCancelledReason: String? = nil,
        resumeData: Data? = nil
    ) {
        self.status = status
        self.domain = domain
        self.code = code
        self.networkUnavailableReason = networkUnavailableReason
        self.backgroundTaskCancelledReason = backgroundTaskCancelledReason
        self.resumeData = resumeData
    }

    public static func from(error: any Error, status: Int? = nil) -> LocalModelDownloadFailure {
        let nsError = error as NSError
        let resumeData = nsError.userInfo[NSURLSessionDownloadTaskResumeData] as? Data
        return LocalModelDownloadFailure(
            status: status,
            domain: nsError.domain,
            code: nsError.code,
            networkUnavailableReason: networkUnavailableReasonName(from: error),
            backgroundTaskCancelledReason: backgroundTaskCancelledReasonName(from: error),
            resumeData: resumeData
        )
    }

    public static func networkUnavailableReasonName(from error: any Error) -> String? {
        if let urlError = error as? URLError, let reason = urlError.networkUnavailableReason {
            return networkUnavailableReasonName(reason)
        }
        let nsError = error as NSError
        if let raw = nsError.userInfo[NSURLErrorNetworkUnavailableReasonKey] as? Int,
           let reason = URLError.NetworkUnavailableReason(rawValue: raw) {
            return networkUnavailableReasonName(reason)
        }
        return nil
    }

    public static func backgroundTaskCancelledReasonName(from error: any Error) -> String? {
        if let urlError = error as? URLError, let reason = urlError.backgroundTaskCancelledReason {
            return backgroundTaskCancelledReasonName(reason)
        }
        let nsError = error as NSError
        if let raw = nsError.userInfo[NSURLErrorBackgroundTaskCancelledReasonKey] as? Int,
           let reason = URLError.BackgroundTaskCancelledReason(rawValue: raw) {
            return backgroundTaskCancelledReasonName(reason)
        }
        return nil
    }

    private static func networkUnavailableReasonName(_ reason: URLError.NetworkUnavailableReason) -> String {
        switch reason {
        case .cellular: return "cellular"
        case .expensive: return "expensive"
        case .constrained: return "constrained"
        case .ultraConstrained: return "ultra_constrained"
        @unknown default: return "unknown"
        }
    }

    private static func backgroundTaskCancelledReasonName(_ reason: URLError.BackgroundTaskCancelledReason) -> String {
        switch reason {
        case .userForceQuitApplication: return "user_force_quit"
        case .backgroundUpdatesDisabled: return "background_updates_disabled"
        case .insufficientSystemResources: return "insufficient_system_resources"
        @unknown default: return "unknown"
        }
    }
}

/// Events delivered on the background `URLSession`'s delegate queue (never main).
public protocol LocalModelDownloadEvents: AnyObject, Sendable {
    func progress(sessionID: String, taskID: Int, label: String, bytesWritten: Int64, totalExpected: Int64)
    /// Called synchronously inside `urlSession(_:downloadTask:didFinishDownloadingTo:)`.
    /// MUST synchronously move `tempFile` before returning because iOS deletes it immediately.
    func finished(sessionID: String, taskID: Int, label: String, status: Int, tempFile: URL)
    func failed(sessionID: String, taskID: Int, label: String, failure: LocalModelDownloadFailure)
    func eventsFinished(sessionID: String)
}

public protocol LocalModelDownloadSession: Sendable {
    var identifier: String { get }
    func start(_ request: URLRequest, label: String, expectedBytes: Int64) -> Int
    func resume(_ resumeData: Data, label: String, expectedBytes: Int64) -> Int
    func liveTasks() async -> [Int: String]
    func pause(taskID: Int) async -> Data?
    func cancel(taskID: Int)
    func waitForEvents(timeout: Double) async
}

public protocol LocalModelDownloadTransport: Sendable {
    func session(
        identifier: String,
        allowsCellular: Bool,
        discretionary: Bool,
        events: any LocalModelDownloadEvents
    ) -> any LocalModelDownloadSession
}

/// Real Apple `URLSessionConfiguration.background(withIdentifier:)` transport for multi-GB model weights.
public struct URLSessionLocalModelTransport: LocalModelDownloadTransport {
    private static let cache = Mutex<[String: any LocalModelDownloadSession]>([:])

    public init() {}

    public static func backgroundConfiguration(
        identifier: String,
        allowsCellular: Bool,
        discretionary: Bool
    ) -> URLSessionConfiguration {
        let config = URLSessionConfiguration.background(withIdentifier: identifier)
        // Main-app-only session (never created in an extension) and model weights live under the app's
        // Application Support/LocalModels directory, so leave `sharedContainerIdentifier` nil (matching
        // `BackgroundUploads`) to keep `nsurlsessiond` temp files in the same app sandbox container.
        config.isDiscretionary = discretionary
        config.sessionSendsLaunchEvents = true
        config.allowsCellularAccess = allowsCellular
        config.allowsExpensiveNetworkAccess = allowsCellular
        // Match the rest of CobaltKit (OfflineTransport, OriginalFetcher, InstantSave, BackgroundUploads):
        // the user explicitly tapped Download, so iOS Low Data Mode must not immediately reject shards.
        config.allowsConstrainedNetworkAccess = true
        config.timeoutIntervalForRequest = 120
        config.timeoutIntervalForResource = 7 * 24 * 60 * 60
        config.httpMaximumConnectionsPerHost = 2
        return config
    }

    public func session(
        identifier: String,
        allowsCellular: Bool,
        discretionary: Bool,
        events: any LocalModelDownloadEvents
    ) -> any LocalModelDownloadSession {
        if let hit = Self.cache.withLock({ $0[identifier] }) {
            return hit
        }
        let delegate = LocalModelURLDelegate(sessionID: identifier, events: events)
        let queue = OperationQueue()
        queue.name = "com.capybaraharmony.cobalt.localmodels.urlsession.\(identifier)"
        queue.maxConcurrentOperationCount = 1
        let config = Self.backgroundConfiguration(
            identifier: identifier,
            allowsCellular: allowsCellular,
            discretionary: discretionary
        )
        let urlSession = URLSession(configuration: config, delegate: delegate, delegateQueue: queue)
        let wrapped = SystemLocalModelSession(identifier: identifier, session: urlSession, delegate: delegate)
        return Self.cache.withLock { map in
            if let existing = map[identifier] { return existing }
            map[identifier] = wrapped
            return wrapped
        }
    }
}

private final class SystemLocalModelSession: LocalModelDownloadSession, @unchecked Sendable {
    let identifier: String
    let session: URLSession
    let delegate: LocalModelURLDelegate

    init(identifier: String, session: URLSession, delegate: LocalModelURLDelegate) {
        self.identifier = identifier
        self.session = session
        self.delegate = delegate
    }

    func start(_ request: URLRequest, label: String, expectedBytes: Int64) -> Int {
        let task = session.downloadTask(with: request)
        task.taskDescription = label
        if expectedBytes > 0 {
            task.countOfBytesClientExpectsToReceive = expectedBytes
        }
        task.resume()
        return task.taskIdentifier
    }

    func resume(_ resumeData: Data, label: String, expectedBytes: Int64) -> Int {
        let task = session.downloadTask(withResumeData: resumeData)
        task.taskDescription = label
        if expectedBytes > 0 {
            task.countOfBytesClientExpectsToReceive = expectedBytes
        }
        task.resume()
        return task.taskIdentifier
    }

    func liveTasks() async -> [Int: String] {
        let (_, _, downloads) = await session.tasks
        var out: [Int: String] = [:]
        for t in downloads where t.state == .running || t.state == .suspended {
            out[t.taskIdentifier] = t.taskDescription ?? ""
        }
        return out
    }

    func pause(taskID: Int) async -> Data? {
        let (_, _, downloads) = await session.tasks
        guard let target = downloads.first(where: { $0.taskIdentifier == taskID }) else {
            return nil
        }
        return await target.cancelByProducingResumeData()
    }

    func cancel(taskID: Int) {
        session.getTasksWithCompletionHandler { _, _, downloads in
            downloads.first(where: { $0.taskIdentifier == taskID })?.cancel()
        }
    }

    func waitForEvents(timeout: Double) async {
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await self.delegate.waitForEventsFinish() }
            group.addTask { try? await Task.sleep(for: .seconds(timeout)) }
            await group.next()
            group.cancelAll()
        }
    }
}

private final class LocalModelURLDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    let sessionID: String
    weak var events: (any LocalModelDownloadEvents)?

    private struct WaitState {
        var signaled = false
        var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    }
    private let waitState = Mutex<WaitState>(WaitState())
    private let finishedTaskIDs = Mutex<Set<Int>>([])

    init(sessionID: String, events: any LocalModelDownloadEvents) {
        self.sessionID = sessionID
        self.events = events
    }

    func waitForEventsFinish() async {
        let waiterID = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { cont in
                let shouldResumeNow = waitState.withLock { state -> Bool in
                    if state.signaled {
                        state.signaled = false
                        return true
                    }
                    if Task.isCancelled {
                        return true
                    }
                    state.waiters[waiterID] = cont
                    return false
                }
                if shouldResumeNow {
                    cont.resume()
                }
            }
        } onCancel: {
            let cancelled = waitState.withLock { state in
                state.waiters.removeValue(forKey: waiterID)
            }
            cancelled?.resume()
        }
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        guard let label = downloadTask.taskDescription else { return }
        events?.progress(
            sessionID: sessionID,
            taskID: downloadTask.taskIdentifier,
            label: label,
            bytesWritten: totalBytesWritten,
            totalExpected: totalBytesExpectedToWrite
        )
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        guard let label = downloadTask.taskDescription else { return }
        let status = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 200
        finishedTaskIDs.withLock { _ = $0.insert(downloadTask.taskIdentifier) }
        events?.finished(
            sessionID: sessionID,
            taskID: downloadTask.taskIdentifier,
            label: label,
            status: status,
            tempFile: location
        )
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        let alreadyFinished = finishedTaskIDs.withLock { $0.remove(task.taskIdentifier) != nil }
        guard !alreadyFinished, let error, let label = task.taskDescription else { return }
        let status = (task.response as? HTTPURLResponse)?.statusCode
        let failure = LocalModelDownloadFailure.from(error: error, status: status)
        events?.failed(
            sessionID: sessionID,
            taskID: task.taskIdentifier,
            label: label,
            failure: failure
        )
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        events?.eventsFinished(sessionID: sessionID)
        let pending = waitState.withLock { state -> [CheckedContinuation<Void, Never>] in
            if state.waiters.isEmpty {
                state.signaled = true
                return []
            }
            let out = Array(state.waiters.values)
            state.waiters.removeAll()
            return out
        }
        for cont in pending {
            cont.resume()
        }
    }
}

// MARK: - Post-Download Background Verification & Notification Seam

public protocol LocalModelBackgroundExecution: Sendable {
    /// Runs streaming SHA-256 verification inside an iOS 26/27 `BGContinuedProcessingTask` when available.
    func runProtectedVerification(
        modelID: String,
        displayName: String,
        work: @escaping @Sendable (@Sendable (Int64, Int64) -> Void) async throws -> Void
    ) async throws

    /// Posts a local notification when a multi-GB download completes while the user is out of the app.
    func notifyDownloadReady(modelID: String, displayName: String) async
}

/// Process-wide once-per-identifier registration guard for `BGTaskScheduler.register(forTaskWithIdentifier:)`.
/// `BGTaskScheduler` forbids duplicate registrations for the same identifier within one process.
public final class LocalModelVerificationTaskRegistrar: Sendable {
    public static let shared = LocalModelVerificationTaskRegistrar()

    private let registeredIDs = Mutex<Set<String>>([])

    public init() {}

    /// Ensures `register` runs at most once per `taskID` (unless an earlier registration returned `false`).
    /// Returns `true` when `taskID` is registered (now or previously) and safe to submit.
    public func ensureRegistered(taskID: String, register: () -> Bool) -> Bool {
        registeredIDs.withLock { ids in
            if ids.contains(taskID) {
                return true
            }
            let ok = register()
            if ok {
                ids.insert(taskID)
            }
            return ok
        }
    }

    public func isRegistered(taskID: String) -> Bool {
        registeredIDs.withLock { $0.contains(taskID) }
    }
}

#if os(iOS)
private final class UncheckedBGContinuedTaskBox: @unchecked Sendable {
    let task: BGContinuedProcessingTask
    init(_ task: BGContinuedProcessingTask) { self.task = task }
}
#endif

/// Live iOS/macOS implementation using `BGContinuedProcessingTask` (iOS 26+) and `UNUserNotificationCenter`.
public struct SystemLocalModelBackgroundExecution: LocalModelBackgroundExecution {
    public static let identifierPrefix = "com.capybaraharmony.cobalt.models.verify."

    #if os(iOS)
    private static let activeTasks = Mutex<[String: UncheckedBGContinuedTaskBox]>([:])
    #endif

    public init() {}

    public static func verificationTaskIdentifier(for modelID: String) -> String {
        let sanitized = modelID
            .replacingOccurrences(of: "[^A-Za-z0-9_-]", with: "-", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "-_"))
        return identifierPrefix + (sanitized.isEmpty ? "model" : sanitized)
    }

    public func runProtectedVerification(
        modelID: String,
        displayName: String,
        work: @escaping @Sendable (@Sendable (Int64, Int64) -> Void) async throws -> Void
    ) async throws {
        #if os(iOS)
        let taskID = Self.verificationTaskIdentifier(for: modelID)
        let registered = LocalModelVerificationTaskRegistrar.shared.ensureRegistered(taskID: taskID) {
            BGTaskScheduler.shared.register(forTaskWithIdentifier: taskID, using: nil) { @Sendable bgTask in
                guard let continued = bgTask as? BGContinuedProcessingTask else {
                    bgTask.setTaskCompleted(success: false)
                    return
                }
                let wrapped = UncheckedBGContinuedTaskBox(continued)
                continued.expirationHandler = { @Sendable in
                    let expired = Self.activeTasks.withLock { $0.removeValue(forKey: taskID) }
                    expired?.task.setTaskCompleted(success: false)
                }
                Self.activeTasks.withLock { $0[taskID] = wrapped }
            }
        }
        // Only submit when registration succeeded (`BGTaskScheduler.submit` raises an uncatchable ObjC exception
        // if the concrete identifier was not registered). If submission declines (simulator / background wake),
        // we still run the fast streaming hash directly.
        if registered {
            let req = BGContinuedProcessingTaskRequest(
                identifier: taskID,
                title: "verifying \(displayName)",
                subtitle: "checking sha-256 integrity…"
            )
            req.strategy = .queue
            try? BGTaskScheduler.shared.submit(req)
        }

        do {
            try await work { completed, total in
                Self.activeTasks.withLock { map in
                    guard let task = map[taskID]?.task else { return }
                    task.progress.totalUnitCount = max(1, total)
                    task.progress.completedUnitCount = min(max(0, completed), max(1, total))
                }
            }
            let finished = Self.activeTasks.withLock { $0.removeValue(forKey: taskID) }
            finished?.task.setTaskCompleted(success: true)
        } catch {
            let failed = Self.activeTasks.withLock { $0.removeValue(forKey: taskID) }
            failed?.task.setTaskCompleted(success: false)
            throw error
        }
        #else
        try await work { _, _ in }
        #endif
    }

    public func notifyDownloadReady(modelID: String, displayName: String) async {
        #if os(iOS)
        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        guard settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional else {
            return
        }
        let content = UNMutableNotificationContent()
        content.title = "\(displayName) is ready"
        content.body = "verified on-device and ready for chat & fx."
        content.sound = .default
        let req = UNNotificationRequest(
            identifier: "cobalt.localmodel.ready.\(modelID)",
            content: content,
            trigger: nil
        )
        try? await center.add(req)
        #endif
    }
}

// MARK: - Streaming SHA-256 & Disk Helpers

public enum LocalModelDownloadError: Error, LocalizedError, Sendable, Equatable {
    case invalidRepository(String)
    case modelNotFound(String)
    case insufficientDiskSpace(requiredBytes: Int64, availableBytes: Int64)
    case httpError(status: Int, detail: String)
    case manifestFailed(String)
    case checksumMismatch(file: String, expected: String, actual: String)
    case cancelled

    public var errorDescription: String? {
        switch self {
        case let .invalidRepository(repo):
            return "Invalid Hugging Face repository: \(repo)"
        case let .modelNotFound(id):
            return "Local model not found: \(id)"
        case let .insufficientDiskSpace(required, available):
            let reqGB = String(format: "%.2f", Double(required) / 1_000_000_000.0)
            let availGB = String(format: "%.2f", Double(available) / 1_000_000_000.0)
            return "Not enough free storage (\(availGB) GB free, need ~\(reqGB) GB with headroom)."
        case let .httpError(status, detail):
            return "Download failed (HTTP \(status)): \(detail)"
        case let .manifestFailed(reason):
            return reason
        case let .checksumMismatch(file, expected, actual):
            return "SHA-256 mismatch for \(file) (expected \(expected.prefix(10))…, got \(actual.prefix(10))…)."
        case .cancelled:
            return "Download cancelled."
        }
    }
}

public enum LocalModelDiskHelper: Sendable {
    /// Default root directory under `Application Support/LocalModels`, excluded from iCloud Backup.
    public static func defaultRootDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("LocalModels", isDirectory: true)
    }

    public static func ensureDirectoryExcludedFromBackup(_ url: URL) throws {
        let fm = FileManager.default
        if !fm.fileExists(atPath: url.path) {
            try fm.createDirectory(at: url, withIntermediateDirectories: true)
        }
        var mutable = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? mutable.setResourceValues(values)
    }

    /// Streams a file in 1 MB chunks to compute SHA-256 without spiking memory on 3.5 GB shards.
    public static func streamingSHA256(of fileURL: URL, onChunk: (Int64) -> Void = { _ in }) throws -> String {
        MainThreadGuard.assertOffMain()
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        var hasher = SHA256()
        let chunkSize = 1_048_576
        while true {
            let data = try autoreleasepool { () -> Data? in
                try handle.read(upToCount: chunkSize)
            }
            guard let data, !data.isEmpty else { break }
            hasher.update(data: data)
            onChunk(Int64(data.count))
        }
        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    public static func availableDiskBytes(at directory: URL) -> Int64? {
        #if !os(tvOS)
        if let values = try? directory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
           let bytes = values.volumeAvailableCapacityForImportantUsage,
           bytes > 0 {
            return bytes
        }
        #endif
        if let values = try? directory.resourceValues(forKeys: [.volumeAvailableCapacityKey]),
           let bytes = values.volumeAvailableCapacity {
            return Int64(bytes)
        }
        return nil
    }

    public static func directorySizeBytes(at directory: URL) -> Int64 {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: directory,
            includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            guard let values = try? fileURL.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
                  values.isRegularFile == true,
                  let size = values.fileSize
            else { continue }
            total += Int64(size)
        }
        return total
    }
}
