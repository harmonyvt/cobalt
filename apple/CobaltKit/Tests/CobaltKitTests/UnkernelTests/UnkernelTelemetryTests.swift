import CryptoKit
import Foundation
import Network
import Synchronization
import Testing
@testable import CobaltKit

actor UnkernelTelemetryTestLock {
    static let shared = UnkernelTelemetryTestLock()
    private var locked = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func acquire() async {
        if !locked {
            locked = true
            return
        }
        await withCheckedContinuation { cont in
            waiters.append(cont)
        }
    }

    func release() {
        if let next = waiters.first {
            waiters.removeFirst()
            next.resume()
        } else {
            locked = false
        }
    }
}

struct UnkernelTelemetryLockTrait: SuiteTrait, TestScoping {
    var isRecursive: Bool { false }

    func provideScope(
        for test: Test,
        testCase: Test.Case?,
        performing function: @Sendable () async throws -> Void
    ) async throws {
        await UnkernelTelemetryTestLock.shared.acquire()
        do {
            try await function()
            await UnkernelTelemetryTestLock.shared.release()
        } catch {
            await UnkernelTelemetryTestLock.shared.release()
            throw error
        }
    }
}

@Suite(.serialized, UnkernelTelemetryLockTrait())
struct UnkernelTelemetryTests {
    // MARK: - Capture Harness

    private struct CapturedEvent: Sendable {
        let name: String
        let values: [String: TelemetryValue]

        func string(_ key: String) -> String? {
            if case let .string(v) = values[key] { return v }
            return nil
        }

        func int(_ key: String) -> Int? {
            if case let .int(v) = values[key] { return v }
            return nil
        }

        func double(_ key: String) -> Double? {
            if case let .double(v) = values[key] { return v }
            return nil
        }

        func bool(_ key: String) -> Bool? {
            if case let .bool(v) = values[key] { return v }
            return nil
        }

        var allStringValues: [String] {
            values.values.compactMap { val in
                if case let .string(s) = val { return s }
                return nil
            }
        }
    }

    private final class EventRecorder: Sendable {
        private let events = Mutex<[CapturedEvent]>([])

        func install() {
            UnkernelTelemetry.emit = { [weak self] name, values in
                self?.events.withLock { $0.append(CapturedEvent(name: name, values: values)) }
            }
        }

        func uninstall() {
            UnkernelTelemetry.emit = nil
        }

        func snapshot() -> [CapturedEvent] {
            events.withLock { $0 }
        }

        func clear() {
            events.withLock { $0.removeAll() }
        }

        func waitFor(
            timeoutMs: Int = 2000,
            matching predicate: @Sendable ([CapturedEvent]) -> Bool
        ) async -> [CapturedEvent] {
            let deadline = ContinuousClock.now + .milliseconds(timeoutMs)
            while ContinuousClock.now < deadline {
                let current = snapshot()
                if predicate(current) { return current }
                try? await Task.sleep(for: .milliseconds(10))
            }
            return snapshot()
        }
    }

    // MARK: - 1. Core UnkernelTelemetry Sanitization & No-Op Guard

    @Test func captureNoOpClipsRedactsAndMapsDeterministicErrorCodes() {
        UnkernelTelemetry.emit = nil
        // Zero-work no-op when emit == nil
        UnkernelTelemetry.capture("unkernel_test", ["k": .string("v")])

        let recorder = EventRecorder()
        recorder.install()
        defer { recorder.uninstall() }

        let longText = String(repeating: "a", count: 200)
        UnkernelTelemetry.capture("unkernel_test", [
            "long": .string(longText),
            "bearer": .string("Authorization: Bearer secret-jwt-token-999 ok"),
            "apikey": .string("header Api-Key sk_live_secret_12345 trailing"),
            "count": .int(7),
            "ratio": .double(1.5),
            "flag": .bool(true),
        ])

        let events = recorder.snapshot().filter { $0.name == "unkernel_test" }
        #expect(events.count == 1)
        let ev = events[0]
        #expect(ev.name == "unkernel_test")
        #expect(ev.string("long")?.count == UnkernelTelemetry.maxStringLength)
        #expect(ev.string("bearer")?.contains("secret-jwt-token-999") == false)
        #expect(ev.string("bearer")?.contains("Bearer [redacted]") == true)
        #expect(ev.string("apikey")?.contains("sk_live_secret_12345") == false)
        #expect(ev.string("apikey")?.contains("Api-Key [redacted]") == true)
        #expect(ev.int("count") == 7)
        #expect(ev.double("ratio") == 1.5)
        #expect(ev.bool("flag") == true)

        // Deterministic, PII-free error codes (never embeds paths or URLs)
        #expect(UnkernelTelemetry.errorCode(UnkernelError.imageNotInstalled(name: "/secret/path.erofs")) == "image_not_installed")
        #expect(UnkernelTelemetry.errorCode(UnkernelError.pathTraversal("/Users/alice/private")) == "path_traversal")
        #expect(UnkernelTelemetry.errorCode(UnkernelACPError.processExited(exitCode: 137, stderr: "secret stderr")) == "acp_exit_137")
        #expect(UnkernelTelemetry.errorCode(UnkernelLLMError.contextLengthExceeded(tokenCount: 5000, contextSize: 4096, message: "secret prompt")) == "llm_context_length_exceeded")
        #expect(UnkernelTelemetry.errorCode(URLError(.timedOut)) == "url_timed_out")
        #expect(UnkernelTelemetry.errorCode(URLError(.notConnectedToInternet)) == "url_not_connected")
        #expect(UnkernelTelemetry.errorCode(CancellationError()) == "cancelled")
    }

    // MARK: - 2. UnkernelEngine VM & PTY Lifecycle Events

    @Test func engineEmitsVMLifecycleAndPTYEvents() async throws {
        let recorder = EventRecorder()
        recorder.install()
        defer { recorder.uninstall() }

        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("unkernel-telemetry-engine-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let bridge = try UnkernelNinePBridge(
            ioRootURL: base.appendingPathComponent("io", isDirectory: true),
            libraryRootURL: base.appendingPathComponent("library", isDirectory: true)
        )

        // 2a. Missing image -> image_missing
        let missingRuntime = PreviewUnkernelRuntime(requiresInstalledRootfsImage: true)
        let missingEngine = UnkernelEngine(
            runtime: missingRuntime,
            nineP: bridge,
            profile: .full,
            imageSearchDirectories: [base.appendingPathComponent("empty-images", isDirectory: true)],
            autoRegisterLifecycle: false
        )
        do {
            _ = try await missingEngine.boot()
            Issue.record("Expected imageNotInstalled error")
        } catch let err as UnkernelError {
            if case .imageNotInstalled = err {} else {
                Issue.record("Unexpected error: \(err)")
            }
        }

        let afterMissing = recorder.snapshot().filter { $0.name == "unkernel_vm" }
        #expect(afterMissing.contains { $0.string("stage") == "image_missing" && $0.bool("ok") == false && $0.string("error_code") == "image_not_installed" })

        recorder.clear()

        // 2b. Normal boot -> smoke_test -> PTY open/close -> shutdown
        let runtime = PreviewUnkernelRuntime(
            services: UnkernelServiceStatus(helperReady: true, helperPort: 9100, runningServices: ["helper", "cobalt"])
        )
        let engine = UnkernelEngine(
            runtime: runtime,
            nineP: bridge,
            profile: .workbench,
            autoRegisterLifecycle: false
        )

        _ = try await engine.boot(profile: .workbench, allowLanEgress: true)
        let smoke = try await engine.runSmokeTest(iterations: 1)
        #expect(smoke.ok)

        let pty = try await engine.openPTY(name: "test-sh", origin: .user)
        try await engine.closePTY(sessionId: pty.id)

        let ptyDuringShutdown = try await engine.openPTY(name: "shutdown-sh", origin: .user)
        await engine.shutdown()

        let events = recorder.snapshot()
        let vmEvents = events.filter { $0.name == "unkernel_vm" }
        let ptyEvents = events.filter { $0.name == "unkernel_pty" }

        let bootEvent = try #require(vmEvents.first {
            $0.string("stage") == "boot_ok" && $0.string("profile") == "workbench" && $0.bool("allow_lan_egress") == true
        })
        #expect(bootEvent.bool("ok") == true)
        #expect((bootEvent.int("boot_ms") ?? -1) >= 0)
        #expect(bootEvent.int("guest_boot_ms") == 120)
        #expect(bootEvent.bool("cold") == true)
        #expect(bootEvent.string("prior_state") == "cold")
        #expect((bootEvent.int("os_available_mb") ?? 0) > 0)

        let smokeEvent = try #require(vmEvents.first {
            $0.string("stage") == "smoke_test" && $0.string("profile") == "workbench"
        })
        #expect(smokeEvent.bool("ok") == true)
        #expect((smokeEvent.int("smoke_total") ?? 0) > 0)

        let shutdownEvent = try #require(vmEvents.first {
            $0.string("stage") == "shutdown" && $0.string("profile") == "workbench"
        })
        #expect((shutdownEvent.int("os_available_mb") ?? 0) > 0)

        let opened = try #require(ptyEvents.first {
            $0.string("stage") == "opened" && $0.string("pty_id") == pty.id && $0.string("caller") == "user"
        })
        #expect(opened.string("caller") == "user")
        #expect(opened.int("active_ptys") == 1)
        #expect((opened.int("open_ms") ?? -1) >= 0)

        let closed = try #require(ptyEvents.first {
            $0.string("stage") == "closed" && $0.string("pty_id") == pty.id && $0.string("close_reason") == "user_close"
        })
        #expect(closed.int("active_ptys") == 0)
        #expect((closed.double("duration_s") ?? -1) >= 0)
        #expect((closed.int("ms") ?? -1) >= 0)

        let shutdownClosed = try #require(ptyEvents.first {
            $0.string("stage") == "closed" && $0.string("pty_id") == ptyDuringShutdown.id && $0.string("close_reason") == "vm_shutdown"
        })
        #expect(shutdownClosed.int("exit_code") == nil)
        #expect((shutdownClosed.double("duration_s") ?? -1) >= 0)
        #expect((shutdownClosed.int("ms") ?? -1) >= 0)
    }

    @Test func execEmitsFailureOnlyOnTimeoutOrThrownErrorNeverOnNonZeroExit() async throws {
        let recorder = EventRecorder()
        recorder.install()
        defer { recorder.uninstall() }

        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("unkernel-telemetry-exec-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let bridge = try UnkernelNinePBridge(
            ioRootURL: base.appendingPathComponent("io", isDirectory: true),
            libraryRootURL: base.appendingPathComponent("library", isDirectory: true)
        )
        let runtime = PreviewUnkernelRuntime(execHandler: { cmd, _, _, _ in
            if cmd.contains("nonzero") {
                return UnkernelExecResult(exitCode: 1, stdout: "", stderr: "not found", elapsedMs: 3)
            }
            if cmd.contains("timeout") {
                return UnkernelExecResult(exitCode: 124, stdout: "", stderr: "", elapsedMs: 50, timedOut: true)
            }
            throw UnkernelError.rpcError(code: "DISCONNECTED", message: "dropped")
        })
        let engine = UnkernelEngine(runtime: runtime, nineP: bridge, autoRegisterLifecycle: false)
        _ = try await engine.boot()
        recorder.clear()

        // 1. Routine non-zero exit code -> NO exec_failed telemetry
        let nonZero = try await engine.exec("SECRET_CMD_nonzero", caller: .user, tool: "shell")
        #expect(nonZero.exitCode == 1)
        #expect(recorder.snapshot().filter { $0.string("stage") == "exec_failed" }.isEmpty)

        // 2. Timeout -> emits exec_failed without leaking command
        let timedOut = try await engine.exec("SECRET_CMD_timeout", caller: .localMCP, tool: "kernel_exec")
        #expect(timedOut.timedOut)
        let timeoutEv = try #require(recorder.snapshot().first {
            $0.name == "unkernel_vm" && $0.string("stage") == "exec_failed" && $0.string("error_code") == "timeout"
        })
        #expect(timeoutEv.bool("ok") == false)
        #expect(timeoutEv.string("caller") == "mcp:local")
        #expect(timeoutEv.allStringValues.allSatisfy { !$0.contains("SECRET_CMD") })

        // 3. Thrown error -> emits exec_failed without leaking command
        recorder.clear()
        do {
            _ = try await engine.exec("SECRET_CMD_throw", caller: .chat, tool: "exec")
            Issue.record("Expected thrown error")
        } catch {}
        let errEv = try #require(recorder.snapshot().first {
            $0.name == "unkernel_vm" && $0.string("stage") == "exec_failed"
        })
        #expect(errEv.bool("ok") == false)
        #expect(errEv.allStringValues.allSatisfy { !$0.contains("SECRET_CMD") })
    }

    // MARK: - 3. UnkernelRootfsDownloader Headers & Download Telemetry

    private final class TelemetryMockDownloadTransport: UnkernelDownloadTransport, Sendable {
        private let state: Mutex<(
            manifestData: Data,
            assetPayload: Data,
            assetStatus: Int,
            requests: [URLRequest]
        )>

        init(manifestData: Data, assetPayload: Data, assetStatus: Int = 200) {
            self.state = Mutex((manifestData, assetPayload, assetStatus, []))
        }

        var recordedRequests: [URLRequest] {
            state.withLock { $0.requests }
        }

        func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            let manifestData = state.withLock { s -> Data in
                s.requests.append(request)
                return s.manifestData
            }
            let resp = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            return (manifestData, resp)
        }

        func stream(for request: URLRequest) async throws -> UnkernelDownloadStreamResponse {
            let (payload, status) = state.withLock { s -> (Data, Int) in
                s.requests.append(request)
                return (s.assetPayload, s.assetStatus)
            }
            let stream = AsyncThrowingStream<Data, Error> { cont in
                if !payload.isEmpty {
                    cont.yield(payload)
                }
                cont.finish()
            }
            return UnkernelDownloadStreamResponse(
                statusCode: status,
                headers: ["content-length": "\(payload.count)"],
                body: stream
            )
        }
    }

    @Test func rootfsDownloaderAttachesAnalyticsHeadersAndEmitsDownloadedAndFailedEvents() async throws {
        let recorder = EventRecorder()
        recorder.install()
        defer { recorder.uninstall() }

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("unkernel-telemetry-dl-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let apiBase = URL(string: "https://api.example.test")!
        let sessionUUID = UUID().uuidString.lowercased()
        let installUUID = UUID().uuidString.lowercased()
        let stubHeaders: @Sendable () -> [(String, String)] = {
            [
                (AnalyticsContext.clientHeader, AnalyticsContext.client),
                (AnalyticsContext.installHeader, installUUID),
                (AnalyticsContext.sessionHeader, sessionUUID),
            ]
        }
        let payload = Data("erofs-sample-payload-bytes-0123456789".utf8)
        let sha = SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
        let manifestJSON = """
        {"version":"2026.12.2","images":[{"name":"alpine-cobalt.erofs","profile":"full","bytes":\(payload.count),"sha256":"\(sha)","url":"/unkernel/assets/alpine-cobalt.erofs"}]}
        """

        let transport = TelemetryMockDownloadTransport(manifestData: Data(manifestJSON.utf8), assetPayload: payload)
        let downloader = UnkernelRootfsDownloader(transport: transport, analyticsHeaders: stubHeaders)

        let manifest = try await downloader.fetchManifest(apiBaseURL: apiBase, apiKey: "sk-secret-key")
        let image = try #require(manifest.images.first)

        _ = try await downloader.downloadImage(image, apiBaseURL: apiBase, apiKey: "sk-secret-key", destinationDir: dir) { _ in }

        // Verify AnalyticsContext headers on BOTH manifest and asset requests
        let requests = transport.recordedRequests
        #expect(requests.count == 2)
        for req in requests {
            #expect(req.value(forHTTPHeaderField: AnalyticsContext.clientHeader) == AnalyticsContext.client)
            #expect(req.value(forHTTPHeaderField: AnalyticsContext.installHeader) == installUUID)
            #expect(req.value(forHTTPHeaderField: AnalyticsContext.sessionHeader) == sessionUUID)
        }

        let dlEvents = recorder.snapshot().filter { $0.name == "unkernel_rootfs_download" }
        let okEvent = try #require(dlEvents.first {
            $0.string("outcome") == "downloaded" && $0.int("bytes") == payload.count
        })
        #expect(okEvent.bool("ok") == true)
        #expect(okEvent.int("bytes_transferred") == payload.count)
        #expect(okEvent.string("profile") == "full")
        #expect(okEvent.bool("resumed") == false)
        #expect(okEvent.bool("sha_verified") == true)
        #expect(okEvent.string("error_code") == nil)

        // Failed download (HTTP 503) — bytesTransferred == 0 omits mbps and sets ok = false
        recorder.clear()
        let failTransport = TelemetryMockDownloadTransport(manifestData: Data(), assetPayload: Data(), assetStatus: 503)
        let failDownloader = UnkernelRootfsDownloader(transport: failTransport)
        do {
            _ = try await failDownloader.downloadImage(image, apiBaseURL: apiBase, apiKey: "sk-secret-key", destinationDir: dir) { _ in }
            Issue.record("Expected HTTP 503 failure")
        } catch {}

        let failEvent = try #require(recorder.snapshot().first {
            $0.name == "unkernel_rootfs_download" && $0.string("outcome") == "failed" && $0.string("error_code") == "http_503"
        })
        #expect(failEvent.bool("ok") == false)
        #expect(failEvent.int("bytes_transferred") == 0)
        #expect(failEvent.double("mbps") == nil)
        #expect(failEvent.bool("sha_verified") == false)
        #expect(failEvent.allStringValues.allSatisfy { !$0.contains("sk-secret-key") && !$0.contains("api.example.test") })
    }

    // MARK: - 4. HybridCobaltClient Compute Route Telemetry (No URL Leaks)

    @Test func hybridCobaltClientEmitsComputeRoutesWithoutLeakingURLs() async throws {
        let recorder = EventRecorder()
        recorder.install()
        defer { recorder.uninstall() }

        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("unkernel-telemetry-hybrid-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let bridge = try UnkernelNinePBridge(
            ioRootURL: base.appendingPathComponent("io", isDirectory: true),
            libraryRootURL: base.appendingPathComponent("library", isDirectory: true)
        )

        let secretURL = URL(string: "https://secret-private-site.example.org/watch?v=SUPER_SECRET_ID_98765")!
        let remote = PreviewClient(scenario: .happy)

        // 4a. Cloud direct
        let runtimeLocal = PreviewUnkernelRuntime(
            services: UnkernelServiceStatus(helperReady: true, helperPort: 9100, runningServices: ["cobalt", "helper"]),
            guestFetchHandler: { port, method, path, _, _ in
                if port == HybridCobaltClient.cobaltPort && method == "POST" && path == "/" {
                    let body = Data("{\"status\":\"redirect\",\"url\":\"https://cdn.example.net/v.mp4\",\"filename\":\"clip.mp4\"}".utf8)
                    return UnkernelGuestHTTPResponse(status: 200, headers: ["content-type": "application/json"], body: body)
                }
                return UnkernelGuestHTTPResponse(status: 404, body: Data())
            }
        )
        let engineLocal = UnkernelEngine(runtime: runtimeLocal, nineP: bridge, autoRegisterLifecycle: false)
        let modeSlot = Mutex<ComputeEngineMode>(.cloud)
        let hybrid = HybridCobaltClient(remote: remote, engine: engineLocal, modeProvider: { modeSlot.withLock { $0 } })

        _ = try await hybrid.resolve(secretURL)

        // 4b. Local residential
        modeSlot.withLock { $0 = .hybrid }
        _ = try await hybrid.resolve(secretURL)

        // 4c. Cloud fallback (unsupported engine)
        let unsupportedRuntime = PreviewUnkernelRuntime(supported: false)
        let unsupportedEngine = UnkernelEngine(runtime: unsupportedRuntime, nineP: bridge, autoRegisterLifecycle: false)
        _ = try? await unsupportedEngine.checkSupport()
        let fallbackHybrid = HybridCobaltClient(remote: remote, engine: unsupportedEngine, modeProvider: { .hybrid })
        _ = try await fallbackHybrid.resolve(secretURL)

        let routeEvents = recorder.snapshot().filter { $0.name == "unkernel_compute_route" && $0.string("op") == "resolve" }
        #expect(routeEvents.contains {
            $0.string("mode") == "cloud" && $0.string("route") == "cloud_direct" && $0.string("service") == "cloud" && $0.bool("ok") == true
        })
        #expect(routeEvents.contains {
            $0.string("mode") == "hybrid" && $0.string("route") == "local_residential" && $0.string("service") == "cobalt" && $0.bool("ok") == true
        })
        #expect(routeEvents.contains {
            $0.string("mode") == "hybrid" && $0.string("route") == "cloud_fallback" && $0.string("service") == "cloud" && $0.string("fallback_reason") == "unsupported" && $0.bool("ok") == true
        })

        for ev in routeEvents {
            for str in ev.allStringValues {
                #expect(!str.contains("SUPER_SECRET_ID_98765"))
                #expect(!str.contains("secret-private-site"))
                #expect(!str.contains("https://"))
            }
        }
    }

    // MARK: - 5. UnkernelACPClient `fx` Chat Telemetry (Zero Prompt/Reply/Command Leaks)

    @Test func acpClientEmitsBoundaryEventsWithZeroContentLeaks() async throws {
        let recorder = EventRecorder()
        recorder.install()
        defer { recorder.uninstall() }

        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("unkernel-telemetry-acp-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let bridge = try UnkernelNinePBridge(
            ioRootURL: base.appendingPathComponent("io", isDirectory: true),
            libraryRootURL: base.appendingPathComponent("library", isDirectory: true)
        )
        let runtime = PreviewUnkernelRuntime()
        let engine = UnkernelEngine(runtime: runtime, nineP: bridge, autoRegisterLifecycle: false)
        let client = UnkernelACPClient(engine: engine, requestTimeoutSeconds: 5, promptTimeoutSeconds: 10)
        await client.setLLMPreset(.macLan)

        _ = try await client.connect()

        // Turn 1: Prompt with permission approval and completion
        let secretPrompt = "PRIVATE_USER_PROMPT_DO_NOT_LOG_42"
        let promptTask = Task { try await client.sendPrompt(secretPrompt) }
        for _ in 0..<100 {
            if await client.currentSnapshot().state == .waitingPermission { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let pending = try #require(await client.currentSnapshot().pendingPermission)
        let allowOpt = try #require(pending.options.first)
        await client.approvePermission(optionId: allowOpt.id)
        _ = try await promptTask.value

        // Turn 2: Cancelled turn
        let cancelTask = Task { try await client.sendPrompt("ANOTHER_PRIVATE_PROMPT_99") }
        for _ in 0..<100 {
            if await client.currentSnapshot().state == .waitingPermission { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        await client.cancelPrompt()
        _ = try await cancelTask.value

        await client.disconnect()

        let fxEvents = recorder.snapshot().filter {
            $0.name == "unkernel_fx_chat" && $0.string("llm_preset") == "mac_lan"
        }
        #expect(fxEvents.contains { $0.string("event") == "session_started" && $0.bool("ok") == true })
        #expect(fxEvents.contains { $0.string("event") == "permission_prompted" && ($0.int("options_count") ?? 0) >= 2 })
        #expect(fxEvents.contains { $0.string("event") == "permission_decided" && $0.string("decision") == "approved" })

        let completed = try #require(fxEvents.first { $0.string("event") == "turn_completed" })
        #expect(completed.bool("ok") == true)
        #expect(completed.string("llm_preset") == "mac_lan")
        #expect((completed.int("tool_calls") ?? 0) >= 1)
        #expect((completed.int("plan_steps") ?? 0) >= 1)
        #expect((completed.int("artifacts_count") ?? 0) >= 1)

        let cancelled = try #require(fxEvents.first { $0.string("event") == "turn_cancelled" })
        #expect(cancelled.bool("ok") == false)
        #expect(cancelled.string("error_code") == "cancelled")

        // Verify zero prompt text, reply text, or shell commands leaked into any event
        for ev in fxEvents {
            for str in ev.allStringValues {
                #expect(!str.contains("PRIVATE_USER_PROMPT"))
                #expect(!str.contains("ANOTHER_PRIVATE_PROMPT"))
                #expect(!str.contains("ffmpeg"))
                #expect(!str.contains("/mnt/io"))
            }
        }
    }

    // MARK: - 6. UnkernelLLMServer Apple & Mac LAN Telemetry (Zero Prompt/URL Leaks)

    private actor StubAppleLLMBackend: UnkernelAppleModelBackend {
        let modelStatus: UnkernelAppleModelStatus
        let events: [OpenAIStreamEvent]

        init(status: UnkernelAppleModelStatus, events: [OpenAIStreamEvent]) {
            self.modelStatus = status
            self.events = events
        }

        func status() async -> UnkernelAppleModelStatus { modelStatus }

        nonisolated func streamCompletion(_ request: OpenAIChatCompletionRequest) -> AsyncThrowingStream<OpenAIStreamEvent, Error> {
            let scripted = events
            return AsyncThrowingStream { cont in
                for ev in scripted {
                    cont.yield(ev)
                }
                cont.finish()
            }
        }
    }

    @Test func llmServerEmitsStatusAndRequestTelemetryWithoutLeakingPromptsOrLANURLs() async throws {
        let recorder = EventRecorder()
        recorder.install()
        defer { recorder.uninstall() }

        let appleStatus = UnkernelAppleModelStatus(
            available: true,
            reason: nil,
            variantName: "AFM 3 Core Advanced",
            contextSize: 8192,
            supportsToolCalling: true,
            supportsVision: true
        )
        let backend = StubAppleLLMBackend(
            status: appleStatus,
            events: [
                .contextTrimmed(2),
                .contentDelta("SECRET_ASSISTANT_REPLY_XYZ"),
                .toolCallDelta(index: 0, id: "call_0", name: "bash", argumentsDelta: "{\"cmd\":\"secret\"}"),
                .finish(reason: "tool_calls"),
            ]
        )

        // Start a tiny mock LAN upstream server on 127.0.0.1
        let lanQueue = DispatchQueue(label: "com.capybaraharmony.cobalt.test.llm-telemetry-lan")
        let lanParams = NWParameters.tcp
        lanParams.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let lanListener = try NWListener(using: lanParams)
        let lanPort: UInt16 = try await withCheckedThrowingContinuation { cont in
            let resumed = Mutex<Bool>(false)
            lanListener.stateUpdateHandler = { state in
                if case .ready = state, let p = lanListener.port?.rawValue {
                    if resumed.withLock({ let was = $0; $0 = true; return !was }) {
                        cont.resume(returning: p)
                    }
                }
            }
            lanListener.newConnectionHandler = { conn in
                conn.start(queue: lanQueue)
                conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { _, _, _, _ in
                    let body = "{\"id\":\"cmpl-lan\",\"object\":\"chat.completion\",\"choices\":[{\"index\":0,\"message\":{\"role\":\"assistant\",\"content\":\"LAN_SECRET_REPLY\"},\"finish_reason\":\"stop\"}]}"
                    let resp = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
                    conn.send(content: Data(resp.utf8), completion: .contentProcessed { _ in conn.cancel() })
                }
            }
            lanListener.start(queue: lanQueue)
        }
        defer { lanListener.cancel() }

        let lanURL = URL(string: "http://127.0.0.1:\(lanPort)/v1")!
        let server = UnkernelLLMServer(appleBackend: backend, lanBaseURL: lanURL, lanModelName: "qwen3-coder:30b")
        let port = try await server.start()
        defer { Task { await server.stop() } }

        // 6a. Apple FoundationModels SSE request
        var appleReq = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/apple/v1/chat/completions")!)
        appleReq.httpMethod = "POST"
        appleReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        appleReq.httpBody = Data("""
        {"model":"apple-on-device-advanced","stream":true,"messages":[{"role":"user","content":"TOP_SECRET_APPLE_PROMPT"}],"tools":[{"type":"function","function":{"name":"bash"}}]}
        """.utf8)
        let (_, appleResp) = try await URLSession.shared.data(for: appleReq)
        #expect((appleResp as? HTTPURLResponse)?.statusCode == 200)

        // 6b. Mac LAN pass-through request
        var lanReq = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/lan/v1/chat/completions")!)
        lanReq.httpMethod = "POST"
        lanReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        lanReq.httpBody = Data("""
        {"model":"qwen3-coder:30b","stream":false,"messages":[{"role":"user","content":"TOP_SECRET_LAN_PROMPT"}]}
        """.utf8)
        let (_, lanResp) = try await URLSession.shared.data(for: lanReq)
        #expect((lanResp as? HTTPURLResponse)?.statusCode == 200)

        let events = await recorder.waitFor { list in
            list.contains { $0.name == "unkernel_llm_request" && $0.string("backend") == "apple_foundation_models" && $0.bool("context_trimmed") == true && $0.int("context_size") == 8192 }
                && list.contains { $0.name == "unkernel_llm_request" && $0.string("backend") == "mac_lan" && $0.bool("stream") == false }
        }

        let statusEvent = try #require(events.first {
            $0.name == "unkernel_llm_status" && $0.bool("available") == true && $0.int("context_size") == 8192
        })
        #expect(statusEvent.string("backend") == "apple_foundation_models")
        #expect(statusEvent.string("apple_model_tier") == "apple-on-device-advanced")

        let reqEvents = events.filter { $0.name == "unkernel_llm_request" }
        let appleEv = try #require(reqEvents.first {
            $0.string("backend") == "apple_foundation_models" && $0.bool("context_trimmed") == true && $0.int("context_size") == 8192
        })
        #expect(appleEv.bool("stream") == true)
        #expect(appleEv.bool("ok") == true)
        #expect(appleEv.int("status") == 200)
        #expect(appleEv.int("tools_count") == 1)
        #expect(appleEv.int("tool_calls_returned") == 1)
        #expect(appleEv.int("messages_count") == 1)
        #expect(appleEv.int("context_size") == 8192)
        #expect(appleEv.string("apple_model_tier") == "apple-on-device-advanced")
        #expect((appleEv.int("ttft_ms") ?? -1) >= 0)

        let lanEv = try #require(reqEvents.first {
            $0.string("backend") == "mac_lan" && $0.bool("stream") == false && $0.int("messages_count") == 1
        })
        #expect(lanEv.bool("ok") == true)
        #expect(lanEv.int("status") == 200)

        // Zero prompt, reply, or LAN URL leaks
        for ev in reqEvents {
            for str in ev.allStringValues {
                #expect(!str.contains("TOP_SECRET"))
                #expect(!str.contains("SECRET_ASSISTANT"))
                #expect(!str.contains("LAN_SECRET"))
                #expect(!str.contains("127.0.0.1"))
                #expect(!str.contains("\(lanPort)"))
            }
        }
    }

    // MARK: - 7. UnkernelMcpServer & UnkernelMcpDispatcher Telemetry (Zero Path/Token Leaks)

    @Test func mcpServerAndDispatcherEmitLifecycleToolAndResourceEventsWithoutLeaks() async throws {
        let recorder = EventRecorder()
        recorder.install()
        defer { recorder.uninstall() }

        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("unkernel-telemetry-mcp-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let bridge = try UnkernelNinePBridge(
            ioRootURL: base.appendingPathComponent("io", isDirectory: true),
            libraryRootURL: base.appendingPathComponent("library", isDirectory: true)
        )
        let runtime = PreviewUnkernelRuntime()
        let engine = UnkernelEngine(runtime: runtime, nineP: bridge, autoRegisterLifecycle: false)
        _ = try await engine.writeFile(path: "/super_secret_notes.txt", data: Data("classified".utf8))

        let token = "mcp-secret-bearer-token-abc123"
        let server = UnkernelMcpServer(
            engine: engine,
            tokenStore: .inMemory(initialToken: token),
            deviceId: "test-dev",
            deviceName: "Test Device"
        )
        _ = try await server.start(bindMode: .loopback, preferredPort: 0, advertiseBonjour: false)

        // Tool call (kernel_status)
        let toolReq = UnkernelMcpRPCRequest(
            id: .int(1),
            method: "tools/call",
            params: .object(["name": .string("kernel_status"), "arguments": .object([:])])
        )
        _ = await server.dispatcher.handle(toolReq)

        // Resource read (kernel://files/mnt/io/super_secret_notes.txt)
        let resReq = UnkernelMcpRPCRequest(
            id: .int(2),
            method: "resources/read",
            params: .object(["uri": .string("kernel://files/mnt/io/super_secret_notes.txt")])
        )
        _ = await server.dispatcher.handle(resReq)

        // Pause change + token rotate + stop
        await engine.setMCPPaused(true)
        _ = try await server.rotateToken()
        await server.stop()

        let mcpEvents = recorder.snapshot().filter { $0.name == "unkernel_mcp" }
        #expect(mcpEvents.contains { $0.string("event") == "server_started" && $0.string("bind_mode") == "loopback" && $0.bool("bonjour_enabled") == false })
        #expect(mcpEvents.contains { $0.string("event") == "tool_call" && $0.string("tool") == "kernel_status" && $0.bool("ok") == true })
        #expect(mcpEvents.contains { $0.string("event") == "resource_read" && $0.string("resource_kind") == "files" && $0.bool("ok") == true })
        #expect(mcpEvents.contains { $0.string("event") == "paused_changed" && $0.bool("paused") == true })
        #expect(mcpEvents.contains { $0.string("event") == "token_rotated" })
        #expect(mcpEvents.contains { $0.string("event") == "server_stopped" })

        for ev in mcpEvents {
            let expectedTransport = ev.string("event") == "paused_changed" ? "all" : "local_http"
            #expect(ev.string("transport") == expectedTransport)
            for str in ev.allStringValues {
                #expect(!str.contains("super_secret_notes"))
                #expect(!str.contains(token))
                #expect(!str.contains("kernel://"))
            }
        }
    }

    // MARK: - 8. KernelRelayClient Headers & Relay Events

    private actor ScriptedRelaySocket: KernelRelaySocket {
        private var inbound: [Result<String, Error>]
        private var waiters: [CheckedContinuation<String, Error>] = []
        private(set) var sent: [String] = []

        init(inbound: [Result<String, Error>] = []) {
            self.inbound = inbound
        }

        func push(_ frame: Result<String, Error>) {
            if !waiters.isEmpty {
                let waiter = waiters.removeFirst()
                waiter.resume(with: frame)
            } else {
                inbound.append(frame)
            }
        }

        func send(text: String) async throws {
            sent.append(text)
        }

        func receive() async throws -> String {
            if !inbound.isEmpty {
                let next = inbound.removeFirst()
                return try next.get()
            }
            return try await withCheckedThrowingContinuation { cont in
                waiters.append(cont)
            }
        }

        func close(code: Int, reason: String?) async {
            let pending = waiters
            waiters.removeAll()
            for w in pending {
                w.resume(throwing: KernelRelaySocketError.closed(code: code, reason: reason))
            }
        }
    }

    private actor ScriptedRelayFactory: KernelRelaySocketFactory {
        enum Outcome: Sendable {
            case socket(ScriptedRelaySocket)
            case fail(Error)
        }

        private var outcomes: [Outcome]
        private(set) var capturedRequests: [URLRequest] = []

        init(outcomes: [Outcome]) {
            self.outcomes = outcomes
        }

        func connect(request: URLRequest) async throws -> any KernelRelaySocket {
            capturedRequests.append(request)
            guard !outcomes.isEmpty else {
                throw KernelRelaySocketError.closed(code: 1006, reason: "no more sockets")
            }
            switch outcomes.removeFirst() {
            case let .socket(sock):
                return sock
            case let .fail(err):
                throw err
            }
        }
    }

    @Test func relayClientAttachesAnalyticsHeadersAndEmitsRelayEvents() async throws {
        let recorder = EventRecorder()
        recorder.install()
        defer { recorder.uninstall() }

        let sessionUUID = UUID().uuidString.lowercased()
        let installUUID = UUID().uuidString.lowercased()
        let stubHeaders: @Sendable () -> [(String, String)] = {
            [
                (AnalyticsContext.clientHeader, AnalyticsContext.client),
                (AnalyticsContext.installHeader, installUUID),
                (AnalyticsContext.sessionHeader, sessionUUID),
            ]
        }

        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("unkernel-telemetry-relay-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let bridge = try UnkernelNinePBridge(
            ioRootURL: base.appendingPathComponent("io", isDirectory: true),
            libraryRootURL: base.appendingPathComponent("library", isDirectory: true)
        )
        let runtime = PreviewUnkernelRuntime()
        let engine = UnkernelEngine(runtime: runtime, nineP: bridge, autoRegisterLifecycle: false)

        // 8a. Connected + RPC call + Disconnected
        let socket = ScriptedRelaySocket(inbound: [
            .success("{\"t\":\"req\",\"id\":\"req-1\",\"op\":\"kernel.status\",\"args\":{}}"),
        ])
        let factory = ScriptedRelayFactory(outcomes: [.socket(socket)])
        let relay = KernelRelayClient(
            engine: engine,
            socketFactory: factory,
            pingInterval: .seconds(60),
            statusDebounceInterval: .milliseconds(20),
            backoffDelays: [.milliseconds(20)],
            autoRegisterLifecycle: false,
            analyticsHeaders: stubHeaders
        )

        await relay.connect(
            apiBaseURL: URL(string: "https://api.example.test")!,
            bearerToken: "sk-relay-secret-token",
            deviceId: "dev-1",
            deviceName: "Harmony iPhone",
            allowRemoteBox: true
        )

        for _ in 0..<200 {
            let hasReq = !(await factory.capturedRequests.isEmpty)
            let snap = recorder.snapshot()
            if hasReq,
               snap.contains(where: { $0.name == "unkernel_relay" && $0.string("event") == "rpc_call" && $0.string("op") == "kernel.status" })
            {
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        let afterRPC = recorder.snapshot()

        // Verify AnalyticsContext headers on WebSocket upgrade request
        let upgradeReq = try #require(await factory.capturedRequests.first)
        #expect(upgradeReq.value(forHTTPHeaderField: AnalyticsContext.clientHeader) == AnalyticsContext.client)
        #expect(upgradeReq.value(forHTTPHeaderField: AnalyticsContext.installHeader) == installUUID)
        #expect(upgradeReq.value(forHTTPHeaderField: AnalyticsContext.sessionHeader) == sessionUUID)

        #expect(afterRPC.contains { $0.name == "unkernel_relay" && $0.string("event") == "connected" && $0.bool("allow_remote_box") == true && $0.int("reconnect_attempt") == 0 })
        #expect(afterRPC.contains { $0.name == "unkernel_relay" && $0.string("event") == "rpc_call" && $0.string("op") == "kernel.status" && $0.bool("ok") == true })

        await relay.disconnect()
        let afterDisconnect = recorder.snapshot().filter { $0.name == "unkernel_relay" }
        #expect(afterDisconnect.contains { $0.string("event") == "disconnected" && $0.string("error_code") == "client_disconnect" })

        // 8b. Auth failure (HTTP 401)
        recorder.clear()
        let authFactory = ScriptedRelayFactory(outcomes: [
            .fail(KernelRelaySocketError.unauthorized(statusCode: 401, message: "Unauthorized")),
        ])
        let authRelay = KernelRelayClient(
            engine: engine,
            socketFactory: authFactory,
            autoRegisterLifecycle: false
        )
        await authRelay.connect(
            apiBaseURL: URL(string: "https://api.example.test")!,
            bearerToken: "bad-token",
            deviceId: "dev-1",
            deviceName: "Harmony iPhone"
        )
        let afterAuth = await recorder.waitFor { list in
            list.contains { $0.name == "unkernel_relay" && $0.string("event") == "auth_failed" }
        }
        #expect(afterAuth.contains { $0.name == "unkernel_relay" && $0.string("event") == "auth_failed" && $0.int("status") == 401 })
        await authRelay.disconnect()
    }
}
