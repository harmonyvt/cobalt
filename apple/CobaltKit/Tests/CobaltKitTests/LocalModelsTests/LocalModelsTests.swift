import CryptoKit
import Foundation
import Synchronization
import Testing
@testable import CobaltKit

// MARK: - Deterministic Test Doubles

private final class FakeManifestFetcher: LocalModelManifestFetcher, @unchecked Sendable {
    let manifest: LocalModelResolvedManifest
    init(manifest: LocalModelResolvedManifest) { self.manifest = manifest }
    func fetchManifest(repoID: String, revision: String) async throws -> LocalModelResolvedManifest {
        manifest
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

    func deliverFailure(taskID: Int, label: String, status: Int?, domain: String = NSURLErrorDomain, code: Int = NSURLErrorNetworkConnectionLost, resumeData: Data? = nil) {
        state.withLock { _ = $0.live.removeValue(forKey: taskID) }
        events?.failed(
            sessionID: identifier,
            taskID: taskID,
            label: label,
            status: status,
            domain: domain,
            code: code,
            resumeData: resumeData
        )
    }
}

private final class FakeDownloadTransport: LocalModelDownloadTransport, @unchecked Sendable {
    private let sessions = Mutex<[String: FakeDownloadSession]>([:])

    func session(
        identifier: String,
        allowsCellular: Bool,
        discretionary: Bool,
        events: any LocalModelDownloadEvents
    ) -> any LocalModelDownloadSession {
        sessions.withLock { map in
            if let existing = map[identifier] { return existing }
            let created = FakeDownloadSession(identifier: identifier, events: events)
            map[identifier] = created
            return created
        }
    }

    func fakeSession(_ identifier: String) -> FakeDownloadSession? {
        sessions.withLock { $0[identifier] }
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

        try await manager.startDownload(modelID: "ternary-bonsai-2-4b", allowsCellular: false, waitForWiFi: false)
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
            diskAvailableProvider: { _ in 20_000_000_000 }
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

    @Test("UnkernelEngine memory cap scaling stages cleanly and applies on restart")
    func unkernelEngineMemoryCapScalingAndRestart() async throws {
        let runtime = PreviewUnkernelRuntime()
        let bridge = try UnkernelNinePBridge()
        let engine = UnkernelEngine(
            runtime: runtime,
            nineP: bridge,
            profile: .full,
            memoryCapMB: 512,
            autoRegisterLifecycle: false
        )

        let booted = try await engine.boot(profile: .full)
        #expect(booted.memoryCapMB == 512)
        #expect(await runtime.lastBootOptions?.memoryMiB == 512)

        // Updating preferred cap while running does not falsely overwrite the live booted VM cap.
        await engine.setPreferredMemoryCapMB(768)
        let runningSnap = await engine.currentSnapshot()
        #expect(runningSnap.memoryCapMB == 512)

        // Restart applies the staged memory cap cleanly.
        let restarted = try await engine.restart(profile: .full, memoryCapMB: 768)
        #expect(restarted.memoryCapMB == 768)
        #expect(await runtime.lastBootOptions?.memoryMiB == 768)
    }
}
