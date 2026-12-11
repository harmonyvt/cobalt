import Foundation
import Network
import Synchronization
import Testing
@testable import CobaltKit

@Suite(.serialized, UnkernelTelemetryLockTrait())
struct UnkernelLLMAndACPTelemetryTests {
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
        private let observerID = Mutex<UUID?>(nil)

        func install() {
            let id = UnkernelTelemetry.addTestObserver { [weak self] name, values in
                self?.events.withLock { $0.append(CapturedEvent(name: name, values: values)) }
            }
            observerID.withLock { $0 = id }
        }

        func uninstall() {
            if let id = observerID.withLock({ slot -> UUID? in
                defer { slot = nil }
                return slot
            }) {
                UnkernelTelemetry.removeTestObserver(id)
            }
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

    private actor ScriptedAppleBackend: UnkernelAppleModelBackend {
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

    // MARK: - 1. Telemetry #1: Startup emit == nil -> wire emit -> replay cached Apple status once

    @Test func startupStatusNotLatchedWhileEmitNilAndReplaysOnceWhenEnabled() async throws {
        let savedEmit = UnkernelTelemetry.emit
        UnkernelTelemetry.emit = nil
        defer { UnkernelTelemetry.emit = savedEmit }

        #expect(UnkernelTelemetry.isEnabled == false)

        let appleStatus = UnkernelAppleModelStatus(
            available: true,
            reason: nil,
            variantName: "AFM 3 Core Advanced",
            contextSize: 12288,
            supportsToolCalling: true,
            supportsVision: true
        )
        let backend = ScriptedAppleBackend(status: appleStatus, events: [])
        let server = UnkernelLLMServer(appleBackend: backend)

        // Start while emit == nil: resolves Apple status without latching `lastTelemetryAppleStatus`
        _ = try await server.start()
        defer { Task { await server.stop() } }

        // Wire telemetry sink now
        let recorder = EventRecorder()
        recorder.install()
        defer { recorder.uninstall() }
        UnkernelTelemetry.emit = { _, _ in }

        #expect(UnkernelTelemetry.isEnabled == true)
        #expect(recorder.snapshot().filter { $0.name == "unkernel_llm_status" && $0.int("context_size") == 12288 }.isEmpty)

        // First replay emits `unkernel_llm_status` once
        await server.emitCachedAppleStatusTelemetryIfNeeded()
        let afterFirst = recorder.snapshot().filter { $0.name == "unkernel_llm_status" && $0.int("context_size") == 12288 }
        #expect(afterFirst.count == 1)
        let first = try #require(afterFirst.first)
        #expect(first.string("backend") == "apple_foundation_models")
        #expect(first.bool("available") == true)
        #expect(first.int("context_size") == 12288)
        #expect(first.string("apple_model_tier") == "apple-on-device-advanced")

        // Second replay is a no-op (latched now)
        await server.emitCachedAppleStatusTelemetryIfNeeded()
        let afterSecond = recorder.snapshot().filter { $0.name == "unkernel_llm_status" && $0.int("context_size") == 12288 }
        #expect(afterSecond.count == 1)
    }

    // MARK: - 2. Telemetry #5: Apple rich request metrics & Mac LAN omits bogus hardcoded fields

    @Test func llmRequestTelemetryForwardsRichAppleFieldsAndOmitsHardcodedLANFields() async throws {
        let recorder = EventRecorder()
        recorder.install()
        defer { recorder.uninstall() }

        let appleStatus = UnkernelAppleModelStatus(
            available: true,
            reason: nil,
            variantName: "AFM 3 Core Advanced",
            contextSize: 12288,
            supportsToolCalling: true,
            supportsVision: true
        )
        let backend = ScriptedAppleBackend(
            status: appleStatus,
            events: [
                .contextTrimmed(3),
                .prepMetrics(prepMs: 42, toolsDropped: 2),
                .contentDelta("SECRET_ASSISTANT_TEXT"),
                .toolCallDelta(index: 0, id: "call_deadbeef_0", name: "shell", argumentsDelta: "{\"command\":\"ls\"}"),
                .usageStats(promptTokens: 512, cachedPromptTokens: 128, completionTokens: 64),
                .usage(OpenAIUsage(promptTokens: 512, completionTokens: 64, totalTokens: 576)),
                .finish(reason: "tool_calls"),
            ]
        )

        // Tiny mock LAN upstream server
        let lanQueue = DispatchQueue(label: "com.capybaraharmony.cobalt.test.llm-rich-telemetry-lan")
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
                    let body = "{\"id\":\"cmpl-lan\",\"object\":\"chat.completion\",\"choices\":[{\"index\":0,\"message\":{\"role\":\"assistant\",\"content\":\"LAN_REPLY\"},\"finish_reason\":\"stop\"}]}"
                    let resp = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
                    conn.send(content: Data(resp.utf8), completion: .contentProcessed { _ in conn.cancel() })
                }
            }
            lanListener.start(queue: lanQueue)
        }
        defer { lanListener.cancel() }

        let lanURL = try #require(URL(string: "http://127.0.0.1:\(lanPort)/v1"))
        let server = UnkernelLLMServer(appleBackend: backend, lanBaseURL: lanURL, lanModelName: "qwen3-coder:30b")
        let port = try await server.start()
        defer { Task { await server.stop() } }

        // 2a. Apple SSE request (also verify arbitrary request model is NOT leaked into `model`, only Apple tier)
        var sseReq = URLRequest(url: try #require(URL(string: "http://127.0.0.1:\(port)/apple/v1/chat/completions")))
        sseReq.httpMethod = "POST"
        sseReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        sseReq.httpBody = Data("""
        {"model":"custom-secret-model-name","stream":true,"messages":[{"role":"user","content":"TOP_SECRET_PROMPT"}],"tools":[{"type":"function","function":{"name":"shell"}}]}
        """.utf8)
        let (_, sseResp) = try await URLSession.shared.data(for: sseReq)
        #expect((sseResp as? HTTPURLResponse)?.statusCode == 200)

        // 2b. Apple non-streaming JSON request
        var jsonReq = URLRequest(url: try #require(URL(string: "http://127.0.0.1:\(port)/apple/v1/chat/completions")))
        jsonReq.httpMethod = "POST"
        jsonReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        jsonReq.httpBody = Data("""
        {"model":"apple-on-device-advanced","stream":false,"messages":[{"role":"user","content":"TOP_SECRET_JSON_PROMPT"}],"tools":[{"type":"function","function":{"name":"shell"}}]}
        """.utf8)
        let (_, jsonResp) = try await URLSession.shared.data(for: jsonReq)
        #expect((jsonResp as? HTTPURLResponse)?.statusCode == 200)

        // 2c. Mac LAN request (distinctive messages_count == 2)
        var lanReq = URLRequest(url: try #require(URL(string: "http://127.0.0.1:\(port)/lan/v1/chat/completions")))
        lanReq.httpMethod = "POST"
        lanReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        lanReq.httpBody = Data("""
        {"model":"qwen3-coder:30b","stream":false,"messages":[{"role":"system","content":"sys"},{"role":"user","content":"LAN_SECRET_PROMPT"}]}
        """.utf8)
        let (_, lanResp) = try await URLSession.shared.data(for: lanReq)
        #expect((lanResp as? HTTPURLResponse)?.statusCode == 200)

        let events = await recorder.waitFor { list in
            list.contains { $0.name == "unkernel_llm_request" && $0.string("backend") == "apple_foundation_models" && $0.bool("stream") == true && $0.int("prep_ms") == 42 }
                && list.contains { $0.name == "unkernel_llm_request" && $0.string("backend") == "apple_foundation_models" && $0.bool("stream") == false && $0.int("prep_ms") == 42 }
                && list.contains { $0.name == "unkernel_llm_request" && $0.string("backend") == "mac_lan" && $0.int("messages_count") == 2 }
        }

        let appleSSE = try #require(events.first {
            $0.name == "unkernel_llm_request"
                && $0.string("backend") == "apple_foundation_models"
                && $0.bool("stream") == true
                && $0.int("prep_ms") == 42
        })
        #expect(appleSSE.int("prompt_tokens") == 512)
        #expect(appleSSE.int("cached_prompt_tokens") == 128)
        #expect(appleSSE.int("completion_tokens") == 64)
        #expect(appleSSE.int("trimmed_entries") == 3)
        #expect(appleSSE.bool("context_trimmed") == true)
        #expect(appleSSE.int("tools_dropped") == 2)
        #expect(appleSSE.string("finish_reason") == "tool_calls")
        #expect(appleSSE.int("prep_ms") == 42)
        #expect(appleSSE.string("model") == "apple-on-device-advanced")
        #expect(appleSSE.string("apple_model_tier") == "apple-on-device-advanced")

        let appleJSON = try #require(events.first {
            $0.name == "unkernel_llm_request"
                && $0.string("backend") == "apple_foundation_models"
                && $0.bool("stream") == false
                && $0.int("prep_ms") == 42
        })
        #expect(appleJSON.int("prompt_tokens") == 512)
        #expect(appleJSON.int("cached_prompt_tokens") == 128)
        #expect(appleJSON.int("completion_tokens") == 64)
        #expect(appleJSON.int("trimmed_entries") == 3)
        #expect(appleJSON.int("tools_dropped") == 2)
        #expect(appleJSON.string("finish_reason") == "tool_calls")
        #expect(appleJSON.int("prep_ms") == 42)
        #expect(appleJSON.string("model") == "apple-on-device-advanced")

        let lanEv = try #require(events.first {
            $0.name == "unkernel_llm_request" && $0.string("backend") == "mac_lan" && $0.int("messages_count") == 2
        })
        #expect(lanEv.bool("ok") == true)
        #expect(lanEv.int("status") == 200)
        // Hardcoded bogus Apple-only fields MUST be omitted on `mac_lan`
        #expect(lanEv.values["tool_calls_returned"] == nil)
        #expect(lanEv.values["context_trimmed"] == nil)

        for ev in events where ev.name == "unkernel_llm_request" {
            for str in ev.allStringValues {
                #expect(!str.contains("TOP_SECRET"))
                #expect(!str.contains("SECRET_ASSISTANT"))
                #expect(!str.contains("custom-secret-model-name"))
                #expect(!str.contains("LAN_SECRET"))
                #expect(!str.contains("127.0.0.1"))
            }
        }
    }

    // MARK: - 3. Bug #2 Telemetry: Client Disconnect Mid-Stream Emits 499 + cancelled

    private actor BlockingStreamBackend: UnkernelAppleModelBackend {
        func status() async -> UnkernelAppleModelStatus {
            UnkernelAppleModelStatus(
                available: true,
                reason: nil,
                variantName: "AFM 3 Core Advanced",
                contextSize: 8192,
                supportsToolCalling: true,
                supportsVision: true
            )
        }

        nonisolated func streamCompletion(_ request: OpenAIChatCompletionRequest) -> AsyncThrowingStream<OpenAIStreamEvent, Error> {
            AsyncThrowingStream { cont in
                let task = Task {
                    cont.yield(.contentDelta("hello "))
                    while !Task.isCancelled {
                        try? await Task.sleep(for: .milliseconds(30))
                        if Task.isCancelled { break }
                        cont.yield(.contentDelta("more "))
                    }
                    cont.finish(throwing: CancellationError())
                }
                cont.onTermination = { _ in task.cancel() }
            }
        }
    }

    @Test func clientDisconnectMidStreamEmitsStatus499AndCancelledWithoutLastError() async throws {
        let recorder = EventRecorder()
        recorder.install()
        defer { recorder.uninstall() }

        let server = UnkernelLLMServer(appleBackend: BlockingStreamBackend())
        let port = try await server.start()
        defer { Task { await server.stop() } }

        let body = Data("{\"model\":\"apple-on-device-advanced\",\"stream\":true,\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}]}".utf8)
        var reqBytes = Data(
            ("POST /apple/v1/chat/completions HTTP/1.1\r\n" +
             "Host: 127.0.0.1:\(port)\r\n" +
             "Content-Type: application/json\r\n" +
             "Content-Length: \(body.count)\r\n\r\n").utf8
        )
        reqBytes.append(body)

        let queue = DispatchQueue(label: "com.capybaraharmony.cobalt.test.disconnect-telemetry")
        let conn = NWConnection(host: .ipv4(.loopback), port: try #require(NWEndpoint.Port(rawValue: port)), using: .tcp)
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let resumed = Mutex<Bool>(false)
            conn.stateUpdateHandler = { state in
                if case .ready = state, resumed.withLock({ let w = $0; $0 = true; return !w }) {
                    cont.resume(returning: ())
                } else if case let .failed(err) = state, resumed.withLock({ let w = $0; $0 = true; return !w }) {
                    cont.resume(throwing: err)
                }
            }
            conn.start(queue: queue)
        }

        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            conn.send(content: reqBytes, completion: .contentProcessed { err in
                if let err { cont.resume(throwing: err) } else { cont.resume(returning: ()) }
            })
        }

        _ = try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Data, Error>) in
            conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, _, err in
                if let err { cont.resume(throwing: err) } else { cont.resume(returning: data ?? Data()) }
            }
        }

        conn.forceCancel()

        let events = await recorder.waitFor { list in
            list.contains {
                $0.name == "unkernel_llm_request"
                    && $0.string("backend") == "apple_foundation_models"
                    && $0.int("status") == 499
            }
        }
        let disconnectEv = try #require(events.first {
            $0.name == "unkernel_llm_request" && $0.int("status") == 499
        })
        #expect(disconnectEv.bool("ok") == false)
        #expect(disconnectEv.string("error_code") == "cancelled")
        #expect(await server.currentStatus().lastError == nil)
    }

    // MARK: - 4. Telemetry #6 & Bug #10: ACP Turn Metrics & Non-Zero Exit Classification

    @Test func acpTurnEmitsFirstActivityStderrToolErrorsTurnIDAndClassifiesProcessExitAfterCancel() async throws {
        let recorder = EventRecorder()
        recorder.install()
        defer { recorder.uninstall() }

        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("unkernel-acp-rich-tel-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let bridge = try UnkernelNinePBridge(
            ioRootURL: base.appendingPathComponent("io", isDirectory: true),
            libraryRootURL: base.appendingPathComponent("library", isDirectory: true)
        )
        let runtime = PreviewUnkernelRuntime()
        let engine = UnkernelEngine(runtime: runtime, nineP: bridge, autoRegisterLifecycle: false)
        let client = UnkernelACPClient(engine: engine, requestTimeoutSeconds: 5, promptTimeoutSeconds: 10)
        await client.setLLMPreset(.appleLocal)

        actor TurnDriver {
            var turnNumber = 0
            var activePromptID: Int?
            func nextTurn(promptID: Int) -> Int {
                turnNumber += 1
                activePromptID = promptID
                return turnNumber
            }
            func takePromptID() -> Int? {
                defer { activePromptID = nil }
                return activePromptID
            }
        }
        let driver = TurnDriver()

        await runtime.setACPSendHandler { [weak runtime] sessionId, line in
            guard let runtime,
                  let data = line.data(using: .utf8),
                  let msg = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { return }

            func send(_ obj: [String: Any]) async {
                guard let d = try? JSONSerialization.data(withJSONObject: obj),
                      let s = String(data: d, encoding: .utf8)
                else { return }
                await runtime.simulateACPMessage(sessionId: sessionId, line: s)
            }

            if let method = msg["method"] as? String {
                switch method {
                case "initialize":
                    await send(["jsonrpc": "2.0", "id": msg["id"] as Any, "result": ["protocolVersion": 1, "agentInfo": ["name": "fx", "version": "0.0.20"]]])
                case "session/new":
                    await send(["jsonrpc": "2.0", "id": msg["id"] as Any, "result": ["sessionId": "tel-sess"]])
                case "session/prompt":
                    let pid = (msg["id"] as? NSNumber)?.intValue ?? 0
                    let turn = await driver.nextTurn(promptID: pid)
                    if turn == 1 {
                        // Emit 2 stderr lines, a failed tool call, and a permission prompt
                        await runtime.simulateACPStderr(sessionId: sessionId, line: "SECRET_STDERR_LINE_1")
                        await runtime.simulateACPStderr(sessionId: sessionId, line: "SECRET_STDERR_LINE_2")
                        await send([
                            "jsonrpc": "2.0",
                            "method": "session/update",
                            "params": [
                                "sessionId": "tel-sess",
                                "update": [
                                    "sessionUpdate": "tool_call",
                                    "toolCallId": "tc-err-1",
                                    "title": "Failing command",
                                    "kind": "execute",
                                    "status": "failed",
                                    "rawInput": ["command": "SECRET_CMD_FAIL"],
                                ],
                            ],
                        ])
                        await send([
                            "jsonrpc": "2.0",
                            "id": 99,
                            "method": "session/request_permission",
                            "params": [
                                "sessionId": "tel-sess",
                                "toolCall": ["toolCallId": "tc-perm", "title": "Approve step", "kind": "execute"],
                                "options": [
                                    ["optionId": "allow_once", "name": "Allow", "kind": "allow_once"],
                                    ["optionId": "reject_once", "name": "Reject", "kind": "reject_once"],
                                ],
                            ],
                        ])
                    } else if turn == 2 {
                        // Crash with exitCode -1 right after cancelPrompt()
                        break
                    } else if turn == 3 {
                        // Clean exitCode 0 right after cancelPrompt()
                        break
                    }
                default:
                    break
                }
            } else if msg["result"] != nil, let pid = await driver.takePromptID() {
                await send([
                    "jsonrpc": "2.0",
                    "method": "session/update",
                    "params": [
                        "sessionId": "tel-sess",
                        "update": [
                            "sessionUpdate": "agent_message_chunk",
                            "content": ["type": "text", "text": "SECRET_REPLY_TEXT"],
                        ],
                    ],
                ])
                await send(["jsonrpc": "2.0", "id": pid, "result": ["stopReason": "end_turn"]])
            }
        }

        // Turn 1: Completed with stderr, failed tool call, permission approve, and turn_id correlation
        _ = try await client.connect()
        let turn1 = Task { try await client.sendPrompt("SECRET_PROMPT_TURN_1") }
        for _ in 0..<100 {
            if await client.currentSnapshot().state == .waitingPermission { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        await client.approvePermission(optionId: "allow_once")
        _ = try await turn1.value

        // Turn 2: cancelPrompt() followed by non-zero processExited(-1) -> MUST emit turn_failed + acp_exit_-1
        let pipeID2 = try #require(await runtime.acpOpenCalls.last?.sessionId)
        let turn2 = Task { try await client.sendPrompt("SECRET_PROMPT_TURN_2") }
        for _ in 0..<100 {
            if await client.currentSnapshot().state == .streaming { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        await client.cancelPrompt()
        await runtime.simulateACPExit(sessionId: pipeID2, exitCode: -1)
        do {
            _ = try await turn2.value
            Issue.record("Expected processExited(-1) error")
        } catch let err as UnkernelACPError {
            if case .processExited(-1, _) = err {
                // Expected
            } else {
                Issue.record("Unexpected ACP error: \(err)")
            }
        }

        // Turn 3: Reconnect, cancelPrompt() followed by clean exitCode == 0 -> MUST emit turn_cancelled
        let turn3 = Task { try await client.sendPrompt("SECRET_PROMPT_TURN_3") }
        for _ in 0..<100 {
            if await client.currentSnapshot().state == .streaming { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let pipeID3 = try #require(await runtime.acpOpenCalls.last?.sessionId)
        await client.cancelPrompt()
        await runtime.simulateACPExit(sessionId: pipeID3, exitCode: 0)
        do {
            _ = try await turn3.value
            Issue.record("Expected processExited(0) error")
        } catch let err as UnkernelACPError {
            if case .processExited(0, _) = err {
                // Expected
            } else {
                Issue.record("Unexpected ACP error: \(err)")
            }
        }

        let fxEvents = recorder.snapshot().filter { $0.name == "unkernel_fx_chat" }

        let completed = try #require(fxEvents.first { $0.string("event") == "turn_completed" })
        let turn1ID = try #require(completed.string("turn_id"))
        #expect(turn1ID.count == 8)
        #expect((completed.int("first_activity_ms") ?? -1) >= 0)
        #expect((completed.int("ttft_ms") ?? -1) >= 0)
        #expect(completed.int("stderr_count") == 2)
        #expect(completed.int("tool_errors") == 1)

        // Permission events in turn 1 share the exact same turn_id
        let permPrompted = try #require(fxEvents.first { $0.string("event") == "permission_prompted" })
        let permDecided = try #require(fxEvents.first { $0.string("event") == "permission_decided" })
        #expect(permPrompted.string("turn_id") == turn1ID)
        #expect(permDecided.string("turn_id") == turn1ID)

        // Non-zero exit (-1) after cancelPrompt() -> turn_failed + acp_exit_-1
        let failed = try #require(fxEvents.first { $0.string("event") == "turn_failed" && $0.string("error_code") == "acp_exit_-1" })
        #expect(failed.bool("ok") == false)
        #expect(failed.int("exit_code") == -1)
        #expect(failed.string("turn_id")?.count == 8)

        // Clean exit (0) after cancelPrompt() -> turn_cancelled
        let cancelled = try #require(fxEvents.first { $0.string("event") == "turn_cancelled" && $0.int("exit_code") == 0 })
        #expect(cancelled.bool("ok") == false)
        #expect(cancelled.string("error_code") == "acp_exit_0")

        // Verify zero content leaks across all events
        for ev in fxEvents {
            for str in ev.allStringValues {
                #expect(!str.contains("SECRET_PROMPT"))
                #expect(!str.contains("SECRET_REPLY"))
                #expect(!str.contains("SECRET_STDERR"))
                #expect(!str.contains("SECRET_CMD"))
            }
        }
    }
}
