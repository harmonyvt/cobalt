import CryptoKit
import Foundation
import Synchronization
import Testing
@testable import CobaltKit

// MARK: - Deterministic Test Doubles

private final class FakeManifestFetcher: LocalModelManifestFetcher, @unchecked Sendable {
    let result: Result<LocalModelResolvedManifest, Error>
    init(manifest: LocalModelResolvedManifest) { self.result = .success(manifest) }
    init(error: Error) { self.result = .failure(error) }
    func fetchManifest(repoID: String, revision: String) async throws -> LocalModelResolvedManifest {
        try result.get()
    }
}

private final class FakeBackgroundExecution: LocalModelBackgroundExecution, @unchecked Sendable {
    let notifiedModels = Mutex<[String]>([])
    let verificationCount = Mutex<Int>(0)

    func runProtectedVerification(
        modelID: String,
        displayName: String,
        work: @escaping @Sendable (@Sendable (Int64, Int64) -> Void) async throws -> Void
    ) async throws {
        verificationCount.withLock { $0 += 1 }
        try await work { _, _ in }
    }

    func notifyDownloadReady(modelID: String, displayName: String) async {
        notifiedModels.withLock { $0.append(modelID) }
    }
}

private final class FakeDownloadSession: LocalModelDownloadSession, @unchecked Sendable {
    let identifier: String
    weak var events: (any LocalModelDownloadEvents)?

    struct StartedTask {
        let id: Int
        let label: String
        let usedResumeData: Bool
        let url: URL?
    }

    private struct State {
        var nextID = 1
        var started: [StartedTask] = []
        var live: [Int: String] = [:]
        var pausedIDs: [Int] = []
        var cancelledIDs: [Int] = []
        var resumeDataToReturn = Data("fake-resume-blob".utf8)
        var wakeWaitCount = 0
    }
    private let state = Mutex<State>(State())

    init(identifier: String, events: any LocalModelDownloadEvents) {
        self.identifier = identifier
        self.events = events
    }

    var startedTasks: [StartedTask] { state.withLock { $0.started } }
    var wakeCount: Int { state.withLock { $0.wakeWaitCount } }

    func start(_ request: URLRequest, label: String, expectedBytes: Int64) -> Int {
        state.withLock { s in
            let id = s.nextID
            s.nextID += 1
            s.started.append(StartedTask(id: id, label: label, usedResumeData: false, url: request.url))
            s.live[id] = label
            return id
        }
    }

    func resume(_ resumeData: Data, label: String, expectedBytes: Int64) -> Int {
        state.withLock { s in
            let id = s.nextID
            s.nextID += 1
            s.started.append(StartedTask(id: id, label: label, usedResumeData: true, url: nil))
            s.live[id] = label
            return id
        }
    }

    func liveTasks() async -> [Int: String] {
        state.withLock { $0.live }
    }

    func pause(taskID: Int) async -> Data? {
        state.withLock { s in
            s.live.removeValue(forKey: taskID)
            s.pausedIDs.append(taskID)
            return s.resumeDataToReturn
        }
    }

    func cancel(taskID: Int) {
        state.withLock { s in
            s.live.removeValue(forKey: taskID)
            s.cancelledIDs.append(taskID)
        }
    }

    func waitForEvents(timeout: Double) async {
        state.withLock { $0.wakeWaitCount += 1 }
    }

    /// Simulates iOS delivering a downloaded temp file to `didFinishDownloadingTo:` and deleting it right after.
    func deliverFile(taskID: Int, label: String, bytes: Data, status: Int = 200) throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("cobalt-test-\(UUID().uuidString).tmp")
        try bytes.write(to: tmp)
        state.withLock { _ = $0.live.removeValue(forKey: taskID) }
        events?.finished(sessionID: identifier, taskID: taskID, label: label, status: status, tempFile: tmp)
        // Mirror iOS deleting tempFile immediately after delegate returns if not moved.
        if FileManager.default.fileExists(atPath: tmp.path) {
            try? FileManager.default.removeItem(at: tmp)
        }
    }

    func deliverFailure(
        taskID: Int,
        label: String,
        status: Int? = nil,
        domain: String = NSURLErrorDomain,
        code: Int = NSURLErrorNetworkConnectionLost,
        networkUnavailableReason: String? = nil,
        backgroundTaskCancelledReason: String? = nil,
        resumeData: Data? = nil
    ) {
        state.withLock { _ = $0.live.removeValue(forKey: taskID) }
        events?.failed(
            sessionID: identifier,
            taskID: taskID,
            label: label,
            failure: LocalModelDownloadFailure(
                status: status,
                domain: domain,
                code: code,
                networkUnavailableReason: networkUnavailableReason,
                backgroundTaskCancelledReason: backgroundTaskCancelledReason,
                resumeData: resumeData
            )
        )
    }
}

private final class FakeDownloadTransport: LocalModelDownloadTransport, @unchecked Sendable {
    struct SessionConfig: Equatable {
        let identifier: String
        let allowsCellular: Bool
        let discretionary: Bool
    }

    private struct State {
        var sessions: [String: FakeDownloadSession] = [:]
        var configs: [String: SessionConfig] = [:]
    }
    private let state = Mutex<State>(State())

    func session(
        identifier: String,
        allowsCellular: Bool,
        discretionary: Bool,
        events: any LocalModelDownloadEvents
    ) -> any LocalModelDownloadSession {
        state.withLock { s in
            if let existing = s.sessions[identifier] { return existing }
            let created = FakeDownloadSession(identifier: identifier, events: events)
            s.sessions[identifier] = created
            s.configs[identifier] = SessionConfig(
                identifier: identifier,
                allowsCellular: allowsCellular,
                discretionary: discretionary
            )
            return created
        }
    }

    func fakeSession(_ identifier: String) -> FakeDownloadSession? {
        state.withLock { $0.sessions[identifier] }
    }

    func sessionConfig(_ identifier: String) -> SessionConfig? {
        state.withLock { $0.configs[identifier] }
    }
}

private struct FakeLocalMLXBackend: LocalModelRuntimeBackend {
    var isRuntimeSupported: Bool { true }
    func loadedModelID() async -> String? { "ternary-bonsai-2-4b" }
    func loadModel(descriptor: LocalModelDescriptor, directory: URL, options: LocalModelInferenceOptions) async throws {}
    func unloadModel() async {}

    func streamCompletion(
        _ request: OpenAIChatCompletionRequest,
        descriptor: LocalModelDescriptor,
        directory: URL,
        options: LocalModelInferenceOptions
    ) -> AsyncThrowingStream<OpenAIStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            continuation.yield(.contentDelta("hello from "))
            continuation.yield(.contentDelta(descriptor.id))
            continuation.yield(.toolCallDelta(index: 0, id: "call_mlx_1", name: "shell", argumentsDelta: "{\"cmd\":\"ls\"}"))
            continuation.yield(.usage(OpenAIUsage(promptTokens: 12, completionTokens: 6, totalTokens: 18)))
            continuation.yield(.finish(reason: "tool_calls"))
            continuation.finish()
        }
    }
}

private func sha256Hex(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

// MARK: - Test Suite

@Suite("Local Models Catalog, Background Downloader & MLX Server Tests")
struct LocalModelsTests {
    @Test("Device RAM tiers gate 8 GB iPhone, 12 GB iPhone Duo, and 24 GB Mac accurately")
    func ramTierGating() {
        let phone8 = LocalModelDeviceProfile.from(
            physicalMemoryBytes: 8 * 1_073_741_824,
            isMac: false
        )
        // iPhone Duo reports ~11.30 GB on 12 GB hardware
        let phoneDuo = LocalModelDeviceProfile.from(
            physicalMemoryBytes: UInt64(11.30 * 1_073_741_824.0),
            isMac: false
        )
        let mac24 = LocalModelDeviceProfile.from(
            physicalMemoryBytes: 24 * 1_073_741_824,
            isMac: true
        )

        #expect(phone8.tier == .phone8GB)
        #expect(phoneDuo.tier == .phone12GBDuo)
        #expect(mac24.tier == .mac24GBPlus)

        let bonsai4 = LocalModelCatalog.descriptor(for: "ternary-bonsai-2-4b")!
        let bonsai9 = LocalModelCatalog.descriptor(for: "ternary-bonsai-2-9b")!
        let qwen9 = LocalModelCatalog.descriptor(for: "qwen35-9b")!
        let bonsai27 = LocalModelCatalog.descriptor(for: "bonsai-2.5-27b")!

        #expect(bonsai4.isSupported(on: phone8))
        #expect(!bonsai9.isSupported(on: phone8))
        #expect(bonsai9.isSupported(on: phoneDuo))
        #expect(!qwen9.isSupported(on: phoneDuo))
        #expect(qwen9.isSupported(on: mac24))
        #expect(bonsai27.isSupported(on: mac24))

        #expect(LocalModelDescriptor.custom(repoID: "mlx-community/Qwen3.5-4B-MLX-4bit") != nil)
        #expect(LocalModelDescriptor.custom(repoID: "not-a-repo") == nil)
        #expect(LocalModelDescriptor.custom(repoID: "../evil/repo") == nil)
    }

    @Test("Background downloader verifies SHA-256, promotes atomically, and excludes storage from iCloud")
    func backgroundDownloadHappyPathAndVerification() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cobalt-localmodels-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let configData = Data("{\"model_type\":\"prism_hadamard_qwen35\"}".utf8)
        let weightsData = Data(repeating: 0xAB, count: 65_536)
        let manifest = LocalModelResolvedManifest(
            repoID: "prism-ml/Ternary-Bonsai-2-4B-mlx-2bit",
            revision: "deadbeef123456",
            files: [
                LocalModelRemoteFile(
                    path: "config.json",
                    url: URL(string: "https://huggingface.co/prism-ml/Ternary-Bonsai-2-4B-mlx-2bit/resolve/deadbeef123456/config.json")!,
                    expectedBytes: Int64(configData.count),
                    expectedSHA256: nil
                ),
                LocalModelRemoteFile(
                    path: "model.safetensors",
                    url: URL(string: "https://huggingface.co/prism-ml/Ternary-Bonsai-2-4B-mlx-2bit/resolve/deadbeef123456/model.safetensors")!,
                    expectedBytes: Int64(weightsData.count),
                    expectedSHA256: sha256Hex(weightsData)
                ),
            ]
        )

        let transport = FakeDownloadTransport()
        let bgExec = FakeBackgroundExecution()
        let manager = LocalModelDownloadManager(
            rootDirectory: root,
            transport: transport,
            manifestFetcher: FakeManifestFetcher(manifest: manifest),
            backgroundExecution: bgExec,
            diskAvailableProvider: { _ in 20_000_000_000 }
        )

        try await manager.startDownload(modelID: "ternary-bonsai-2-4b", allowsCellular: true, waitForWiFi: false)
        let session = try #require(transport.fakeSession(LocalModelDownloadManager.immediateSessionID))
        #expect(session.startedTasks.count == 2)

        try session.deliverFile(taskID: session.startedTasks[0].id, label: session.startedTasks[0].label, bytes: configData)
        try session.deliverFile(taskID: session.startedTasks[1].id, label: session.startedTasks[1].label, bytes: weightsData)

        // Wait briefly for async actor verification + atomic move.
        for _ in 0..<40 {
            let snap = await manager.currentSnapshot()
            if snap.item(for: "ternary-bonsai-2-4b")?.phase == .installed { break }
            try await Task.sleep(for: .milliseconds(25))
        }

        let finalSnap = await manager.currentSnapshot()
        let item = try #require(finalSnap.item(for: "ternary-bonsai-2-4b"))
        #expect(item.phase == .installed)
        #expect(item.resolvedRevision == "deadbeef123456")
        #expect(bgExec.verificationCount.withLock { $0 } == 1)
        #expect(bgExec.notifiedModels.withLock { $0 } == ["ternary-bonsai-2-4b"])

        let installedDir = try #require(await manager.installedDirectoryURL(for: "ternary-bonsai-2-4b"))
        #expect(FileManager.default.fileExists(atPath: installedDir.appendingPathComponent("model.safetensors").path))
        let backupFlag = try? root.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup
        #expect(backupFlag == true)

        // Cold wake drains background session events.
        await manager.handleWake(identifier: LocalModelDownloadManager.immediateSessionID)
        #expect(session.wakeCount == 1)
    }

    @Test("Pause persists resumeData, resume reuses it, and 403/410 discards stale resumeData")
    func pauseResumeAndStaleCDNRecovery() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cobalt-localmodels-resume-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let shard = Data(repeating: 0xCD, count: 16_384)
        let manifest = LocalModelResolvedManifest(
            repoID: "LiquidAI/LFM3-1.7B-MLX-4bit",
            revision: "rev1",
            files: [
                LocalModelRemoteFile(
                    path: "model.safetensors",
                    url: URL(string: "https://huggingface.co/LiquidAI/LFM3-1.7B-MLX-4bit/resolve/rev1/model.safetensors")!,
                    expectedBytes: Int64(shard.count),
                    expectedSHA256: sha256Hex(shard)
                ),
            ]
        )

        let transport = FakeDownloadTransport()
        let manager = LocalModelDownloadManager(
            rootDirectory: root,
            transport: transport,
            manifestFetcher: FakeManifestFetcher(manifest: manifest),
            backgroundExecution: FakeBackgroundExecution(),
            diskAvailableProvider: { _ in 20_000_000_000 },
            retrySleep: { _ in }
        )

        try await manager.startDownload(modelID: "lfm3-1.7b")
        let session = try #require(transport.fakeSession(LocalModelDownloadManager.immediateSessionID))
        #expect(session.startedTasks.count == 1)
        #expect(session.startedTasks[0].usedResumeData == false)

        await manager.pauseDownload(modelID: "lfm3-1.7b")
        let paused = await manager.currentSnapshot().item(for: "lfm3-1.7b")
        #expect(paused?.phase == .paused)
        #expect(paused?.hasResumeData == true)

        try await manager.resumeDownload(modelID: "lfm3-1.7b")
        #expect(session.startedTasks.count == 2)
        #expect(session.startedTasks[1].usedResumeData == true)

        // Simulate expired HF signed redirect URL (HTTP 403) -> manager must discard resumeData and retry fresh URL.
        session.deliverFailure(
            taskID: session.startedTasks[1].id,
            label: session.startedTasks[1].label,
            status: 403,
            resumeData: Data("stale-cdn-blob".utf8)
        )
        for _ in 0..<40 {
            if session.startedTasks.count >= 3 { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(session.startedTasks.count == 3)
        #expect(session.startedTasks[2].usedResumeData == false)
    }

    @Test("Background URLSession config allows constrained networks and keeps Wi-Fi session non-discretionary")
    func backgroundSessionConfigurationAndWifiRouting() async throws {
        let immediateCfg = URLSessionLocalModelTransport.backgroundConfiguration(
            identifier: LocalModelDownloadManager.immediateSessionID,
            allowsCellular: true,
            discretionary: false
        )
        #expect(immediateCfg.allowsConstrainedNetworkAccess == true)
        #expect(immediateCfg.allowsCellularAccess == true)
        #expect(immediateCfg.allowsExpensiveNetworkAccess == true)
        #expect(immediateCfg.isDiscretionary == false)
        #expect(immediateCfg.sessionSendsLaunchEvents == true)

        let wifiCfg = URLSessionLocalModelTransport.backgroundConfiguration(
            identifier: LocalModelDownloadManager.wifiOnlySessionID,
            allowsCellular: false,
            discretionary: false
        )
        #expect(wifiCfg.allowsConstrainedNetworkAccess == true)
        #expect(wifiCfg.allowsCellularAccess == false)
        #expect(wifiCfg.allowsExpensiveNetworkAccess == false)
        #expect(wifiCfg.isDiscretionary == false)

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cobalt-localmodels-wifi-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let manifest = LocalModelResolvedManifest(
            repoID: "prism-ml/Ternary-Bonsai-2-4B-mlx-2bit",
            revision: "rev-wifi",
            files: [
                LocalModelRemoteFile(
                    path: "config.json",
                    url: URL(string: "https://huggingface.co/prism-ml/Ternary-Bonsai-2-4B-mlx-2bit/resolve/rev-wifi/config.json")!,
                    expectedBytes: 128,
                    expectedSHA256: nil
                ),
            ]
        )

        let transport = FakeDownloadTransport()
        let manager = LocalModelDownloadManager(
            rootDirectory: root,
            transport: transport,
            manifestFetcher: FakeManifestFetcher(manifest: manifest),
            backgroundExecution: FakeBackgroundExecution(),
            diskAvailableProvider: { _ in 20_000_000_000 }
        )

        // Wait-for-Wi-Fi must route to the non-discretionary Wi-Fi-only session.
        try await manager.startDownload(modelID: "ternary-bonsai-2-4b", allowsCellular: false, waitForWiFi: true)
        let wifiConfig = try #require(transport.sessionConfig(LocalModelDownloadManager.wifiOnlySessionID))
        #expect(wifiConfig.allowsCellular == false)
        #expect(wifiConfig.discretionary == false)

        let immediateConfig = try #require(transport.sessionConfig(LocalModelDownloadManager.immediateSessionID))
        #expect(immediateConfig.allowsCellular == true)
        #expect(immediateConfig.discretionary == false)

        let wifiSession = try #require(transport.fakeSession(LocalModelDownloadManager.wifiOnlySessionID))
        let immediateSession = try #require(transport.fakeSession(LocalModelDownloadManager.immediateSessionID))
        #expect(wifiSession.startedTasks.count == 1)
        #expect(immediateSession.startedTasks.isEmpty)

        // Explicitly disabling cellular without waitForWiFi also respects the user's choice via wifiSession.
        try await manager.startDownload(modelID: "qwen35-2b", allowsCellular: false, waitForWiFi: false)
        #expect(wifiSession.startedTasks.count == 2)
        #expect(immediateSession.startedTasks.isEmpty)

        // Allowing cellular routes to immediateSession.
        try await manager.startDownload(modelID: "lfm3-1.7b", allowsCellular: true, waitForWiFi: false)
        #expect(immediateSession.startedTasks.count == 1)
    }

    @Test("Bounded exponential backoff retries and discards stale resumeData after a failed resume or non-recoverable transport error")
    func boundedBackoffAndStaleResumeDataFallback() async throws {
        // Verify default backoff curve: 2s, 4s, 8s, 16s, 30s, 30s (bounded).
        let expectedCurve: [Double] = [2, 4, 8, 16, 30, 30]
        for (i, expectedSec) in expectedCurve.enumerated() {
            let d = LocalModelDownloadManager.defaultRetryDelay(attempt: i + 1)
            #expect(d == .seconds(expectedSec))
        }

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cobalt-localmodels-backoff-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let shard = Data(repeating: 0xEF, count: 4_096)
        let manifest = LocalModelResolvedManifest(
            repoID: "LiquidAI/LFM3-1.7B-MLX-4bit",
            revision: "rev-backoff",
            files: [
                LocalModelRemoteFile(
                    path: "model.safetensors",
                    url: URL(string: "https://huggingface.co/LiquidAI/LFM3-1.7B-MLX-4bit/resolve/rev-backoff/model.safetensors")!,
                    expectedBytes: Int64(shard.count),
                    expectedSHA256: sha256Hex(shard)
                ),
            ]
        )

        let recordedDelays = Mutex<[Duration]>([])
        let transport = FakeDownloadTransport()
        let manager = LocalModelDownloadManager(
            rootDirectory: root,
            transport: transport,
            manifestFetcher: FakeManifestFetcher(manifest: manifest),
            backgroundExecution: FakeBackgroundExecution(),
            diskAvailableProvider: { _ in 20_000_000_000 },
            retrySleep: { duration in
                recordedDelays.withLock { $0.append(duration) }
            }
        )

        try await manager.startDownload(modelID: "lfm3-1.7b", allowsCellular: true, waitForWiFi: false)
        let session = try #require(transport.fakeSession(LocalModelDownloadManager.immediateSessionID))
        #expect(session.startedTasks.count == 1)
        #expect(session.startedTasks[0].usedResumeData == false)

        // 1. Fresh request drops connection with resumeData -> retry #1 (2s backoff) tries resumeData.
        session.deliverFailure(
            taskID: session.startedTasks[0].id,
            label: session.startedTasks[0].label,
            code: NSURLErrorNetworkConnectionLost,
            resumeData: Data("resume-v1".utf8)
        )
        for _ in 0..<40 {
            if session.startedTasks.count >= 2 { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(session.startedTasks.count == 2)
        #expect(session.startedTasks[1].usedResumeData == true)

        // 2. Resumed task fails even with a transient error & new resumeData -> MUST discard stale resumeData
        //    and fall back to a fresh canonical Hugging Face resolve/ URL on retry #2 (4s backoff).
        session.deliverFailure(
            taskID: session.startedTasks[1].id,
            label: session.startedTasks[1].label,
            code: NSURLErrorNetworkConnectionLost,
            resumeData: Data("stale-signed-cdn-resume".utf8)
        )
        for _ in 0..<40 {
            if session.startedTasks.count >= 3 { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(session.startedTasks.count == 3)
        #expect(session.startedTasks[2].usedResumeData == false)
        #expect(session.startedTasks[2].url?.absoluteString.contains("huggingface.co/") == true)

        // 3. Fresh request fails with a non-recoverable error (NSURLErrorBadServerResponse) carrying resumeData ->
        //    MUST discard resumeData immediately on retry #3 (8s backoff).
        session.deliverFailure(
            taskID: session.startedTasks[2].id,
            label: session.startedTasks[2].label,
            code: NSURLErrorBadServerResponse,
            resumeData: Data("corrupt-resume".utf8)
        )
        for _ in 0..<40 {
            if session.startedTasks.count >= 4 { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(session.startedTasks.count == 4)
        #expect(session.startedTasks[3].usedResumeData == false)

        // 4. Stale failure from task #1 must be ignored while task #4 is in flight.
        session.deliverFailure(
            taskID: session.startedTasks[0].id,
            label: session.startedTasks[0].label,
            code: NSURLErrorTimedOut
        )
        try await Task.sleep(for: .milliseconds(30))
        #expect(session.startedTasks.count == 4)

        // 5. HTTP 429 on didFinishDownloadingTo backs off and retries fresh on retry #4 (16s backoff).
        try session.deliverFile(taskID: session.startedTasks[3].id, label: session.startedTasks[3].label, bytes: Data("rate limited".utf8), status: 429)
        for _ in 0..<40 {
            if session.startedTasks.count >= 5 { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(session.startedTasks.count == 5)
        #expect(session.startedTasks[4].usedResumeData == false)

        let sleeps = recordedDelays.withLock { $0 }
        #expect(sleeps == [.seconds(2), .seconds(4), .seconds(8), .seconds(16)])
    }

    @Test("Actionable error reporting and local_model_download telemetry capture manifest, shard, retry, and completion events")
    func errorReportingAndTelemetry() async throws {
        // Verify URLError metadata extraction & actionable user-facing copy.
        let constrainedErr = NSError(
            domain: NSURLErrorDomain,
            code: NSURLErrorNotConnectedToInternet,
            userInfo: [NSURLErrorNetworkUnavailableReasonKey: URLError.NetworkUnavailableReason.constrained.rawValue]
        )
        let constrainedFailure = LocalModelDownloadFailure.from(error: constrainedErr)
        #expect(constrainedFailure.networkUnavailableReason == "constrained")
        let constrainedCopy = LocalModelDownloadManager.userFacingErrorMessage(path: "model.safetensors", failure: constrainedFailure)
        #expect(constrainedCopy.lowercased().contains("low data mode"))

        let bgDisabledErr = NSError(
            domain: NSURLErrorDomain,
            code: NSURLErrorCancelled,
            userInfo: [NSURLErrorBackgroundTaskCancelledReasonKey: URLError.BackgroundTaskCancelledReason.backgroundUpdatesDisabled.rawValue]
        )
        let bgDisabledFailure = LocalModelDownloadFailure.from(error: bgDisabledErr)
        #expect(bgDisabledFailure.backgroundTaskCancelledReason == "background_updates_disabled")
        let bgDisabledCopy = LocalModelDownloadManager.userFacingErrorMessage(path: "model.safetensors", failure: bgDisabledFailure)
        #expect(bgDisabledCopy.lowercased().contains("background app refresh"))

        // Observe PostHog telemetry events via UnkernelTelemetry (scoped to a dedicated model ID so parallel tests don't collide).
        let telemetryModelID = "qwen35-0.8b"
        let captured = Mutex<[(String, [String: TelemetryValue])]>([])
        let observerID = UnkernelTelemetry.addTestObserver { name, values in
            guard name == "local_model_download",
                  values["model_id"] == .string(telemetryModelID)
            else { return }
            captured.withLock { $0.append((name, values)) }
        }
        defer { UnkernelTelemetry.removeTestObserver(observerID) }

        // 1. Manifest failure emits `manifest_error` and stores actionable text.
        let root1 = FileManager.default.temporaryDirectory
            .appendingPathComponent("cobalt-localmodels-manifest-err-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root1) }
        let failingManager = LocalModelDownloadManager(
            rootDirectory: root1,
            transport: FakeDownloadTransport(),
            manifestFetcher: FakeManifestFetcher(error: constrainedErr),
            backgroundExecution: FakeBackgroundExecution(),
            diskAvailableProvider: { _ in 20_000_000_000 }
        )
        do {
            try await failingManager.startDownload(modelID: telemetryModelID)
            Issue.record("Expected manifest error")
        } catch {}
        let failedSnap = await failingManager.currentSnapshot().item(for: telemetryModelID)
        #expect(failedSnap?.phase == .failed)
        #expect(failedSnap?.errorMessage?.lowercased().contains("low data mode") == true)

        // 2. Permanent shard failure (Background App Refresh disabled) fails immediately with `shard_error`.
        let root2 = FileManager.default.temporaryDirectory
            .appendingPathComponent("cobalt-localmodels-shard-err-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root2) }
        let shardData = Data(repeating: 0x33, count: 1024)
        let manifest = LocalModelResolvedManifest(
            repoID: "mlx-community/Qwen3.5-0.8B-MLX-4bit",
            revision: "rev-tel",
            files: [
                LocalModelRemoteFile(
                    path: "model.safetensors",
                    url: URL(string: "https://huggingface.co/mlx-community/Qwen3.5-0.8B-MLX-4bit/resolve/rev-tel/model.safetensors")!,
                    expectedBytes: Int64(shardData.count),
                    expectedSHA256: sha256Hex(shardData)
                ),
            ]
        )
        let transport2 = FakeDownloadTransport()
        let manager2 = LocalModelDownloadManager(
            rootDirectory: root2,
            transport: transport2,
            manifestFetcher: FakeManifestFetcher(manifest: manifest),
            backgroundExecution: FakeBackgroundExecution(),
            diskAvailableProvider: { _ in 20_000_000_000 },
            retrySleep: { _ in }
        )
        try await manager2.startDownload(modelID: telemetryModelID)
        let session2 = try #require(transport2.fakeSession(LocalModelDownloadManager.immediateSessionID))
        session2.deliverFailure(
            taskID: session2.startedTasks[0].id,
            label: session2.startedTasks[0].label,
            domain: NSURLErrorDomain,
            code: NSURLErrorCancelled,
            backgroundTaskCancelledReason: "background_updates_disabled"
        )
        for _ in 0..<40 {
            if await manager2.currentSnapshot().item(for: telemetryModelID)?.phase == .failed { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        let item2 = try #require(await manager2.currentSnapshot().item(for: telemetryModelID))
        #expect(item2.phase == .failed)
        #expect(item2.errorMessage?.lowercased().contains("background app refresh") == true)

        // 3. Resume -> transient retry -> complete emits `shard_retry` and `complete`.
        try await manager2.resumeDownload(modelID: telemetryModelID)
        #expect(session2.startedTasks.count == 2)
        session2.deliverFailure(
            taskID: session2.startedTasks[1].id,
            label: session2.startedTasks[1].label,
            domain: NSURLErrorDomain,
            code: NSURLErrorNotConnectedToInternet,
            networkUnavailableReason: "constrained"
        )
        for _ in 0..<40 {
            if session2.startedTasks.count >= 3 { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        try session2.deliverFile(taskID: session2.startedTasks[2].id, label: session2.startedTasks[2].label, bytes: shardData)
        for _ in 0..<40 {
            if await manager2.currentSnapshot().item(for: telemetryModelID)?.phase == .installed { break }
            try await Task.sleep(for: .milliseconds(15))
        }

        let events = captured.withLock { $0 }
        let stages = events.compactMap { entry -> String? in
            if case let .string(s) = entry.1["stage"] { return s }
            return nil
        }
        #expect(stages.contains("manifest_error"))
        #expect(stages.contains("start"))
        #expect(stages.contains("shard_error"))
        #expect(stages.contains("shard_retry"))
        #expect(stages.contains("complete"))

        let retryEvent = try #require(events.first {
            if case .string("shard_retry") = $0.1["stage"] { return true }
            return false
        })
        #expect(retryEvent.1["model_id"] == .string(telemetryModelID))
        #expect(retryEvent.1["file_path"] == .string("model.safetensors"))
        #expect(retryEvent.1["network_unavailable_reason"] == .string("constrained"))
    }

    @Test("BGTaskScheduler verification registration guard registers each identifier at most once per process")
    func bgTaskRegistrationGuard() {
        let registrar = LocalModelVerificationTaskRegistrar()
        var registerCalls: [String] = []
        let idA = SystemLocalModelBackgroundExecution.verificationTaskIdentifier(for: "ternary-bonsai-2-4b")
        let idB = SystemLocalModelBackgroundExecution.verificationTaskIdentifier(for: "qwen35-2b")
        #expect(idA == "com.capybaraharmony.cobalt.models.verify.ternary-bonsai-2-4b")
        #expect(idB == "com.capybaraharmony.cobalt.models.verify.qwen35-2b")

        // First call fails -> not cached, so a subsequent call can still register.
        #expect(registrar.ensureRegistered(taskID: idA) {
            registerCalls.append("fail:\(idA)")
            return false
        } == false)
        #expect(registrar.isRegistered(taskID: idA) == false)

        // Second call succeeds -> cached; third call must NOT invoke closure again.
        #expect(registrar.ensureRegistered(taskID: idA) {
            registerCalls.append("ok:\(idA)")
            return true
        } == true)
        #expect(registrar.ensureRegistered(taskID: idA) {
            registerCalls.append("duplicate:\(idA)")
            return true
        } == true)

        // Distinct identifier registers independently once.
        #expect(registrar.ensureRegistered(taskID: idB) {
            registerCalls.append("ok:\(idB)")
            return true
        } == true)

        #expect(registerCalls == ["fail:\(idA)", "ok:\(idA)", "ok:\(idB)"])
    }

    @Test("Preflight disk space check rejects downloads without 1 GB headroom")
    func preflightDiskSpaceRejection() async {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cobalt-localmodels-disk-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let manifest = LocalModelResolvedManifest(
            repoID: "prism-ml/Ternary-Bonsai-2-9B-mlx-2bit",
            revision: "rev1",
            files: [
                LocalModelRemoteFile(
                    path: "model.safetensors",
                    url: URL(string: "https://huggingface.co/prism-ml/Ternary-Bonsai-2-9B-mlx-2bit/resolve/rev1/model.safetensors")!,
                    expectedBytes: 3_500_000_000,
                    expectedSHA256: nil
                ),
            ]
        )

        let manager = LocalModelDownloadManager(
            rootDirectory: root,
            transport: FakeDownloadTransport(),
            manifestFetcher: FakeManifestFetcher(manifest: manifest),
            backgroundExecution: FakeBackgroundExecution(),
            diskAvailableProvider: { _ in 2_000_000_000 } // only 2 GB free
        )

        do {
            try await manager.startDownload(modelID: "ternary-bonsai-2-9b")
            Issue.record("Expected insufficientDiskSpace error")
        } catch let error as LocalModelDownloadError {
            if case .insufficientDiskSpace = error {
                // expected
            } else {
                Issue.record("Unexpected LocalModelDownloadError: \(error)")
            }
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
    }

    @Test("UnkernelLLMServer serves /mlx/v1/models and streaming /mlx/v1/chat/completions + FxSettingsWriter")
    func mlxServerRoutesAndFxSettingsMerge() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cobalt-mlx-dir-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let descriptor = try #require(LocalModelCatalog.descriptor(for: "ternary-bonsai-2-4b"))
        let server = UnkernelLLMServer(mlxBackend: FakeLocalMLXBackend())
        await server.configureMLX(
            descriptor: descriptor,
            directory: dir,
            options: LocalModelInferenceOptions(contextCap: 8_192, disableThinkingForFx: true)
        )
        let port = try await server.start()
        defer { Task { await server.stop() } }

        // 1. GET /mlx/v1/models
        let (modelsData, modelsResp) = try await URLSession.shared.data(
            from: URL(string: "http://127.0.0.1:\(port)/mlx/v1/models")!
        )
        let httpModels = try #require(modelsResp as? HTTPURLResponse)
        #expect(httpModels.statusCode == 200)
        let list = try JSONDecoder().decode(OpenAIModelListResponse.self, from: modelsData)
        #expect(list.data.first?.id == "ternary-bonsai-2-4b")
        #expect(list.data.first?.supportsVision == true)
        #expect(list.data.first?.supportsToolUse == true)

        // 2. POST /mlx/v1/chat/completions (streaming SSE)
        var req = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/mlx/v1/chat/completions")!)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body = OpenAIChatCompletionRequest(
            model: "ternary-bonsai-2-4b",
            messages: [OpenAIMessage(role: "user", content: .text("list files"))],
            stream: true
        )
        req.httpBody = try JSONEncoder().encode(body)
        let (sseData, sseResp) = try await URLSession.shared.data(for: req)
        let httpSSE = try #require(sseResp as? HTTPURLResponse)
        #expect(httpSSE.statusCode == 200)
        let sseText = String(decoding: sseData, as: UTF8.self)
        #expect(sseText.contains("hello from "))
        #expect(sseText.contains("ternary-bonsai-2-4b"))
        #expect(sseText.contains("call_mlx_1"))
        #expect(sseText.contains("data: [DONE]"))

        // 3. FxSettingsWriter merges on-device-mlx without clobbering existing cloud keys.
        let existingCloud = Data("""
        {
          "provider": "anthropic",
          "providers": {
            "anthropic": { "api_key": "sk-ant-secret" }
          }
        }
        """.utf8)
        let status = await server.currentStatus()
        let merged = try FxSettingsWriter.mergeSettingsData(
            existingCloud,
            configuration: FxSettingsWriter.Configuration(
                appleStatus: status.appleStatus,
                mlxStatus: status.mlxStatus,
                activePreset: .onDeviceMLX
            )
        )
        let decoded = try JSONDecoder().decode(OpenAIJSONValue.self, from: merged)
        let root = try #require(decoded.objectValue)
        #expect(root["provider"]?.stringValue == "on-device-mlx")
        #expect(root["models"]?.objectValue?["on-device-mlx"]?.stringValue == "ternary-bonsai-2-4b")
        #expect(root["providers"]?.objectValue?["anthropic"]?.objectValue?["api_key"]?.stringValue == "sk-ant-secret")
        #expect(root["providers"]?.objectValue?["on-device-mlx"]?.objectValue?["base_url"]?.stringValue == "http://127.0.0.1:11435/mlx/v1")
    }
}
