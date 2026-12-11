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

/// Events delivered on the background `URLSession`'s delegate queue (never main).
public protocol LocalModelDownloadEvents: AnyObject, Sendable {
    func progress(sessionID: String, taskID: Int, label: String, bytesWritten: Int64, totalExpected: Int64)
    /// Called synchronously inside `urlSession(_:downloadTask:didFinishDownloadingTo:)`.
    /// MUST synchronously move `tempFile` before returning because iOS deletes it immediately.
    func finished(sessionID: String, taskID: Int, label: String, status: Int, tempFile: URL)
    func failed(sessionID: String, taskID: Int, label: String, status: Int?, domain: String, code: Int, resumeData: Data?)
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
        config.isDiscretionary = discretionary
        config.sessionSendsLaunchEvents = true
        config.allowsCellularAccess = allowsCellular
        config.allowsExpensiveNetworkAccess = allowsCellular
        config.allowsConstrainedNetworkAccess = false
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
        var waiters: [CheckedContinuation<Void, Never>] = []
    }
    private let waitState = Mutex<WaitState>(WaitState())

    init(sessionID: String, events: any LocalModelDownloadEvents) {
        self.sessionID = sessionID
        self.events = events
    }

    func waitForEventsFinish() async {
        await withCheckedContinuation { cont in
            let shouldResumeNow = waitState.withLock { state -> Bool in
                if state.signaled {
                    state.signaled = false
                    return true
                }
                state.waiters.append(cont)
                return false
            }
            if shouldResumeNow {
                cont.resume()
            }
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
        events?.finished(
            sessionID: sessionID,
            taskID: downloadTask.taskIdentifier,
            label: label,
            status: status,
            tempFile: location
        )
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        guard let error, let label = task.taskDescription else { return }
        let nsError = error as NSError
        let resumeData = nsError.userInfo[NSURLSessionDownloadTaskResumeData] as? Data
        let status = (task.response as? HTTPURLResponse)?.statusCode
        events?.failed(
            sessionID: sessionID,
            taskID: task.taskIdentifier,
            label: label,
            status: status,
            domain: nsError.domain,
            code: nsError.code,
            resumeData: resumeData
        )
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        events?.eventsFinished(sessionID: sessionID)
        let pending = waitState.withLock { state -> [CheckedContinuation<Void, Never>] in
            if state.waiters.isEmpty {
                state.signaled = true
                return []
            }
            let out = state.waiters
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

#if os(iOS)
private final class UncheckedBGContinuedTaskBox: @unchecked Sendable {
    let task: BGContinuedProcessingTask
    init(_ task: BGContinuedProcessingTask) { self.task = task }
}
#endif

/// Live iOS/macOS implementation using `BGContinuedProcessingTask` (iOS 26+) and `UNUserNotificationCenter`.
public struct SystemLocalModelBackgroundExecution: LocalModelBackgroundExecution {
    public static let identifierPrefix = "com.capybaraharmony.cobalt.models.verify."

    public init() {}

    public func runProtectedVerification(
        modelID: String,
        displayName: String,
        work: @escaping @Sendable (@Sendable (Int64, Int64) -> Void) async throws -> Void
    ) async throws {
        #if os(iOS)
        let sanitized = modelID.replacingOccurrences(of: "[^A-Za-z0-9_-]", with: "-", options: .regularExpression)
        let taskID = Self.identifierPrefix + sanitized
        let req = BGContinuedProcessingTaskRequest(
            identifier: taskID,
            title: "verifying \(displayName)",
            subtitle: "checking sha-256 integrity…"
        )
        req.strategy = .queue

        let taskBox = Mutex<UncheckedBGContinuedTaskBox?>(nil)
        _ = BGTaskScheduler.shared.register(forTaskWithIdentifier: taskID, using: nil) { @Sendable bgTask in
            guard let continued = bgTask as? BGContinuedProcessingTask else {
                bgTask.setTaskCompleted(success: false)
                return
            }
            let wrapped = UncheckedBGContinuedTaskBox(continued)
            taskBox.withLock { $0 = wrapped }
        }
        // Best-effort submission; if the system declines (e.g. simulator or background wake),
        // we still run the fast streaming hash directly.
        try? BGTaskScheduler.shared.submit(req)

        do {
            try await work { completed, total in
                taskBox.withLock { wrapped in
                    guard let task = wrapped?.task else { return }
                    task.progress.totalUnitCount = max(1, total)
                    task.progress.completedUnitCount = min(max(0, completed), max(1, total))
                }
            }
            taskBox.withLock { wrapped in
                wrapped?.task.setTaskCompleted(success: true)
                wrapped = nil
            }
        } catch {
            taskBox.withLock { wrapped in
                wrapped?.task.setTaskCompleted(success: false)
                wrapped = nil
            }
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
        guard let values = try? directory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
              let bytes = values.volumeAvailableCapacityForImportantUsage
        else {
            return nil
        }
        return bytes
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
