import Foundation
import Testing
@testable import CobaltKit

@Suite struct UnkernelACPClientTests {
    private func makeHarness(
        idleTimeout: Duration = .seconds(60)
    ) throws -> (
        engine: UnkernelEngine,
        runtime: PreviewUnkernelRuntime,
        client: UnkernelACPClient,
        baseDir: URL
    ) {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("unkernel-acp-test-\(UUID().uuidString)", isDirectory: true)
        let ioDir = base.appendingPathComponent("io", isDirectory: true)
        let libDir = base.appendingPathComponent("library", isDirectory: true)
        let bridge = try UnkernelNinePBridge(ioRootURL: ioDir, libraryRootURL: libDir)
        let runtime = PreviewUnkernelRuntime()
        let engine = UnkernelEngine(
            runtime: runtime,
            nineP: bridge,
            idleTimeout: idleTimeout,
            autoRegisterLifecycle: false
        )
        let client = UnkernelACPClient(
            engine: engine,
            requestTimeoutSeconds: 5,
            promptTimeoutSeconds: 10
        )
        return (engine, runtime, client, base)
    }

    private func encodeJSON(_ object: [String: Any]) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: object)
        return String(decoding: data, as: UTF8.self)
    }

    private func decodeJSON(_ line: String) throws -> [String: Any] {
        let data = Data(line.utf8)
        let obj = try JSONSerialization.jsonObject(with: data)
        return try #require(obj as? [String: Any])
    }

    // MARK: - 1. Handshake & Streaming Variants (Custom Scripted Wire)

    @Test func handshakeAndStreamingSessionUpdatesHandleFlatAndNestedShapes() async throws {
        let (engine, runtime, client, base) = try makeHarness()
        defer { try? FileManager.default.removeItem(at: base) }

        await runtime.setACPSendHandler { [weak runtime] sessionId, line in
            guard let runtime,
                  let data = line.data(using: .utf8),
                  let req = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let method = req["method"] as? String
            else { return }

            func send(_ obj: [String: Any]) async {
                guard let d = try? JSONSerialization.data(withJSONObject: obj),
                      let s = String(data: d, encoding: .utf8)
                else { return }
                await runtime.simulateACPMessage(sessionId: sessionId, line: s)
            }

            switch method {
            case "initialize":
                await send([
                    "jsonrpc": "2.0",
                    "id": req["id"] as Any,
                    "result": [
                        "protocolVersion": 1,
                        "agentInfo": ["name": "fx-test", "version": "0.0.20"],
                    ],
                ])

            case "session/new":
                await send([
                    "jsonrpc": "2.0",
                    "id": req["id"] as Any,
                    "result": ["sessionId": "sess-custom-1"],
                ])
                await send([
                    "jsonrpc": "2.0",
                    "method": "session/update",
                    "params": [
                        "sessionId": "sess-custom-1",
                        "update": [
                            "sessionUpdate": "available_commands_update",
                            "availableCommands": ["/ffmpeg", "/probe"],
                        ],
                    ],
                ])

            case "session/prompt":
                // Plan update
                await send([
                    "jsonrpc": "2.0",
                    "method": "session/update",
                    "params": [
                        "sessionId": "sess-custom-1",
                        "update": [
                            "sessionUpdate": "plan",
                            "entries": [
                                ["id": "p1", "content": "Probe input", "status": "completed"],
                                ["id": "p2", "content": "Transcode clip", "status": "in_progress"],
                            ],
                        ],
                    ],
                ])
                // Thought chunk (flat content.text)
                await send([
                    "jsonrpc": "2.0",
                    "method": "session/update",
                    "params": [
                        "sessionId": "sess-custom-1",
                        "update": [
                            "sessionUpdate": "agent_thought_chunk",
                            "content": ["type": "text", "text": "Checking codec metadata. "],
                        ],
                    ],
                ])
                // Tool call (rawInput as JSON object)
                await send([
                    "jsonrpc": "2.0",
                    "method": "session/update",
                    "params": [
                        "sessionId": "sess-custom-1",
                        "update": [
                            "sessionUpdate": "tool_call",
                            "toolCallId": "tc-1",
                            "title": "Transcode to MP4",
                            "kind": "execute",
                            "status": "pending",
                            "rawInput": ["command": "ffmpeg -i /mnt/library/in.mov /mnt/io/out_clip.mp4"],
                        ],
                    ],
                ])
                // Tool call update (nested content array + in_progress)
                await send([
                    "jsonrpc": "2.0",
                    "method": "session/update",
                    "params": [
                        "sessionId": "sess-custom-1",
                        "update": [
                            "sessionUpdate": "tool_call_update",
                            "toolCallId": "tc-1",
                            "status": "in_progress",
                            "content": [
                                [
                                    "type": "content",
                                    "content": ["type": "text", "text": "encoding frame 120"],
                                ],
                            ],
                        ],
                    ],
                ])
                // Tool call completion (rawOutput as object + locations)
                await send([
                    "jsonrpc": "2.0",
                    "method": "session/update",
                    "params": [
                        "sessionId": "sess-custom-1",
                        "update": [
                            "sessionUpdate": "tool_call_update",
                            "toolCallId": "tc-1",
                            "status": "completed",
                            "elapsedMs": 420,
                            "rawOutput": ["stdout": "wrote /mnt/io/out_clip.mp4 and /mnt/io/thumb.webp"],
                            "locations": [["path": "/mnt/io/out_clip.mp4"]],
                        ],
                    ],
                ])
                // Assistant message chunk (nested array shape)
                await send([
                    "jsonrpc": "2.0",
                    "method": "session/update",
                    "params": [
                        "sessionId": "sess-custom-1",
                        "update": [
                            "sessionUpdate": "agent_message_chunk",
                            "content": [
                                ["type": "text", "text": "Done! Saved to /mnt/io/out_clip.mp4."],
                            ],
                        ],
                    ],
                ])
                // Notice update
                await send([
                    "jsonrpc": "2.0",
                    "method": "session/update",
                    "params": [
                        "sessionId": "sess-custom-1",
                        "update": [
                            "sessionUpdate": "notice",
                            "text": "Using local hardware-friendly preset.",
                        ],
                    ],
                ])
                // Prompt completion
                await send([
                    "jsonrpc": "2.0",
                    "id": req["id"] as Any,
                    "result": ["stopReason": "end_turn"],
                ])

            default:
                break
            }
        }

        let connected = try await client.connect(cwd: "/mnt/io")
        #expect(connected.state == .ready)
        #expect(connected.agentName == "fx-test")
        #expect(connected.agentVersion == "0.0.20")
        #expect(connected.acpSessionId == "sess-custom-1")
        #expect(!connected.isActive)

        let afterPrompt = try await client.sendPrompt("Transcode my clip")
        #expect(afterPrompt.state == .ready)
        #expect(afterPrompt.availableCommands == ["/ffmpeg", "/probe"])

        let userMsg = try #require(afterPrompt.messages.first(where: { $0.role == .user }))
        #expect(userMsg.text == "Transcode my clip")

        let assistantMsg = try #require(afterPrompt.messages.first(where: { $0.role == .assistant }))
        #expect(!assistantMsg.isStreaming)
        #expect(assistantMsg.thought.contains("Checking codec metadata."))
        #expect(assistantMsg.text == "Done! Saved to /mnt/io/out_clip.mp4.")
        #expect(assistantMsg.plan.count == 2)
        #expect(assistantMsg.plan[0].status == .completed)
        #expect(assistantMsg.plan[1].status == .inProgress)
        #expect(assistantMsg.artifactPaths == ["/mnt/io/out_clip.mp4", "/mnt/io/thumb.webp"])

        let toolCall = try #require(assistantMsg.toolCalls.first)
        #expect(toolCall.id == "tc-1")
        #expect(toolCall.title == "Transcode to MP4")
        #expect(toolCall.kind == "execute")
        #expect(toolCall.status == .completed)
        #expect(toolCall.command == "ffmpeg -i /mnt/library/in.mov /mnt/io/out_clip.mp4")
        #expect(toolCall.output.contains("encoding frame 120"))
        #expect(toolCall.output.contains("wrote /mnt/io/out_clip.mp4"))
        #expect(toolCall.elapsedMs == 420)
        #expect(toolCall.artifactPaths == ["/mnt/io/out_clip.mp4", "/mnt/io/thumb.webp"])

        let notice = try #require(afterPrompt.messages.first(where: { $0.role == .notice }))
        #expect(notice.text == "Using local hardware-friendly preset.")

        // Completed tool call must be mirrored into UnkernelEngine activity feed with caller == .chat
        let activities = await engine.currentActivities()
        let mirrored = try #require(activities.first(where: { $0.tool == "acp:execute" }))
        #expect(mirrored.caller == .chat)
        #expect(mirrored.command == "ffmpeg -i /mnt/library/in.mov /mnt/io/out_clip.mp4")
        #expect(mirrored.exitCode == 0)
        #expect(mirrored.elapsedMs == 420)
        #expect(!mirrored.running)

        await client.disconnect()
    }

    // MARK: - 2. Permission Approve & Reject Wire Frames (Numeric & String IDs)

    @Test func permissionApproveAndRejectEmitExactJSONRPCReplyFrames() async throws {
        let (_, runtime, client, base) = try makeHarness()
        defer { try? FileManager.default.removeItem(at: base) }

        actor PromptGate {
            var activePromptID: Int?
            func setPromptID(_ id: Int?) { activePromptID = id }
            func takePromptID() -> Int? {
                let v = activePromptID
                activePromptID = nil
                return v
            }
        }
        let gate = PromptGate()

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
                    await send(["jsonrpc": "2.0", "id": msg["id"] as Any, "result": ["sessionId": "perm-sess"]])
                case "session/prompt":
                    let pid = (msg["id"] as? NSNumber)?.intValue ?? 0
                    await gate.setPromptID(pid)
                    let isSecond = pid > 3
                    // First prompt uses numeric request ID (77); second uses string request ID ("perm-str-2")
                    let reqID: Any = isSecond ? "perm-str-2" : 77
                    await send([
                        "jsonrpc": "2.0",
                        "id": reqID,
                        "method": "session/request_permission",
                        "params": [
                            "sessionId": "perm-sess",
                            "toolCall": [
                                "toolCallId": isSecond ? "tc-reject" : "tc-approve",
                                "title": isSecond ? "Delete temp file" : "Run ffmpeg",
                                "kind": "execute",
                                "rawInput": ["command": isSecond ? "rm /mnt/io/tmp.mp4" : "ffmpeg -version"],
                            ],
                            "options": [
                                ["optionId": "allow_once", "name": "Allow once", "kind": "allow_once"],
                                ["optionId": "reject_once", "name": "Reject", "kind": "reject_once"],
                            ],
                        ],
                    ])
                default:
                    break
                }
            } else if msg["result"] != nil, let pid = await gate.takePromptID() {
                await send([
                    "jsonrpc": "2.0",
                    "id": pid,
                    "result": ["stopReason": "end_turn"],
                ])
            }
        }

        _ = try await client.connect()

        // Turn 1: Approve numeric permission request id 77
        let turn1 = Task { try await client.sendPrompt("First command") }
        for _ in 0..<100 {
            if await client.currentSnapshot().state == .waitingPermission { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let waiting1 = await client.currentSnapshot()
        #expect(waiting1.state == .waitingPermission)
        #expect(waiting1.isActive)
        #expect(waiting1.pendingPermission?.id == "77")
        #expect(waiting1.pendingPermission?.toolCallId == "tc-approve")
        #expect(waiting1.pendingPermission?.command == "ffmpeg -version")

        await client.approvePermission(optionId: "allow_once")
        _ = try await turn1.value

        // Turn 2: Reject string permission request id "perm-str-2"
        let turn2 = Task { try await client.sendPrompt("Second command") }
        for _ in 0..<100 {
            if await client.currentSnapshot().state == .waitingPermission { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let waiting2 = await client.currentSnapshot()
        #expect(waiting2.pendingPermission?.id == "perm-str-2")
        await client.rejectPermission()
        _ = try await turn2.value

        // Inspect raw outgoing JSON-RPC frames captured by PreviewUnkernelRuntime
        let sent = await runtime.acpSentLines.map(\.line)
        let parsedFrames = try sent.map { try decodeJSON($0) }

        let approveReply = try #require(parsedFrames.first(where: { ($0["id"] as? NSNumber)?.intValue == 77 && $0["method"] == nil }))
        let approveOutcome = try #require((approveReply["result"] as? [String: Any])?["outcome"] as? [String: Any])
        #expect(approveOutcome["outcome"] as? String == "selected")
        #expect(approveOutcome["optionId"] as? String == "allow_once")

        let rejectReply = try #require(parsedFrames.first(where: { ($0["id"] as? String) == "perm-str-2" && $0["method"] == nil }))
        let rejectOutcome = try #require((rejectReply["result"] as? [String: Any])?["outcome"] as? [String: Any])
        #expect(rejectOutcome["outcome"] as? String == "cancelled")

        await client.disconnect()
    }

    // MARK: - 3. PreviewUnkernelRuntime Built-in Full Flow (Approve + Reject + Cancel)

    @Test func previewRuntimeFullFlowStreamsToolCallPermissionAndReelArtifact() async throws {
        let (engine, _, client, base) = try makeHarness()
        defer { try? FileManager.default.removeItem(at: base) }

        let ready = try await client.connect()
        #expect(ready.state == .ready)
        #expect(ready.agentName == "fx")
        #expect(ready.agentVersion == "0.0.20-preview")
        #expect(ready.acpSessionId?.hasPrefix("acp-preview-") == true)

        let promptTask = Task {
            try await client.sendPrompt("Render a 1080x1920 reel from source.mp4")
        }

        // Wait for PreviewUnkernelRuntime to pause on session/request_permission
        for _ in 0..<100 {
            if await client.currentSnapshot().state == .waitingPermission { break }
            try await Task.sleep(for: .milliseconds(10))
        }

        let paused = await client.currentSnapshot()
        #expect(paused.state == .waitingPermission)
        #expect(paused.isActive)
        let perm = try #require(paused.pendingPermission)
        #expect(perm.title == "Render vertical reel")
        #expect(perm.command?.contains("/mnt/io/reel_l14.mp4") == true)
        #expect(perm.options.map(\.id).contains("allow_once"))

        await client.approvePermission(optionId: "allow_once")
        let finished = try await promptTask.value

        #expect(finished.state == .ready)
        #expect(!finished.isActive)
        #expect(finished.pendingPermission == nil)

        let assistant = try #require(finished.messages.last(where: { $0.role == .assistant }))
        #expect(!assistant.isStreaming)
        #expect(assistant.text.contains("/mnt/io/reel_l14.mp4"))
        #expect(assistant.artifactPaths == ["/mnt/io/reel_l14.mp4"])
        #expect(assistant.plan.count == 3)
        #expect(assistant.toolCalls.first?.status == .completed)
        #expect(assistant.toolCalls.first?.artifactPaths == ["/mnt/io/reel_l14.mp4"])

        // Verify activity mirroring on PreviewUnkernelRuntime flow too
        let activities = await engine.currentActivities()
        let hasMirrored = activities.contains { $0.caller == .chat && $0.tool == "acp:execute" && $0.exitCode == 0 }
        #expect(hasMirrored)

        await client.disconnect()
    }

    @Test func cancelPromptSendsNotificationAndResolvesCleanly() async throws {
        let (_, runtime, client, base) = try makeHarness()
        defer { try? FileManager.default.removeItem(at: base) }

        _ = try await client.connect()
        let promptTask = Task { try await client.sendPrompt("Long render") }

        for _ in 0..<100 {
            if await client.currentSnapshot().state == .waitingPermission { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await client.currentSnapshot().state == .waitingPermission)

        await client.cancelPrompt()
        let afterCancel = try await promptTask.value
        #expect(afterCancel.state == .ready)
        #expect(afterCancel.pendingPermission == nil)

        // Confirm `session/cancel` was sent as a notification (no `id`)
        let sent = await runtime.acpSentLines.map(\.line)
        let cancelFrame = try #require(
            sent.compactMap { try? decodeJSON($0) }.first(where: { ($0["method"] as? String) == "session/cancel" })
        )
        #expect(cancelFrame["id"] == nil)
        let params = try #require(cancelFrame["params"] as? [String: Any])
        #expect((params["sessionId"] as? String)?.isEmpty == false)

        await client.disconnect()
    }

    // MARK: - 4. Media Artifact Extraction

    @Test func artifactExtractorDedupesSupportsMediaExtensionsAndRejectsTraversal() {
        let text = """
        Saved video to "/mnt/io/reel_l14.mp4", preview (/mnt/io/sub/frame-01.WEBP),
        duplicate /mnt/io/reel_l14.mp4, audio /mnt/io/mix.m4a,
        ignored text /mnt/io/notes.txt and traversal /mnt/io/../secret.mp4.
        """
        let extracted = UnkernelACPArtifactExtractor.extract(from: text)
        #expect(extracted == [
            "/mnt/io/reel_l14.mp4",
            "/mnt/io/sub/frame-01.WEBP",
            "/mnt/io/mix.m4a",
        ])
    }

    // MARK: - 5. Idle Auto-Sleep Guard While ACP Session Is Active

    @Test func engineDoesNotIdleSleepWhileACPSessionIsOpen() async throws {
        let (engine, runtime, client, base) = try makeHarness(idleTimeout: .milliseconds(80))
        defer { try? FileManager.default.removeItem(at: base) }

        _ = try await client.connect()
        #expect(await engine.activeACPSessionCount() == 1)

        // Sleep past idleTimeout: VM must stay running while ACP session is open.
        try await Task.sleep(for: .milliseconds(150))
        #expect(await engine.currentSnapshot().state == .running)
        #expect(await runtime.shutdownCount == 0)

        // Disconnecting closes the ACP pipe and allows idle auto-sleep to proceed.
        await client.disconnect()
        #expect(await engine.activeACPSessionCount() == 0)

        for _ in 0..<40 {
            if await engine.currentSnapshot().state == .suspended { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(await engine.currentSnapshot().state == .suspended)
        #expect(await runtime.shutdownCount == 1)
    }

    // MARK: - 6. Reset Session & Crash Handling

    @Test func resetSessionClearsHistoryAndOpensFreshACPSession() async throws {
        let (_, _, client, base) = try makeHarness()
        defer { try? FileManager.default.removeItem(at: base) }

        let first = try await client.connect()
        let firstID = try #require(first.acpSessionId)

        let promptTask = Task { try await client.sendPrompt("Render reel") }
        for _ in 0..<100 {
            if await client.currentSnapshot().state == .waitingPermission { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        await client.approvePermission(optionId: "allow_once")
        _ = try await promptTask.value
        #expect(await client.currentSnapshot().messages.count >= 2)

        let reset = try await client.resetSession()
        #expect(reset.state == .ready)
        #expect(reset.messages.isEmpty)
        #expect(reset.acpSessionId != nil)
        #expect(reset.acpSessionId != firstID)

        await client.disconnect()
    }

    @Test func unexpectedProcessExitTransitionsToErroredWithStderrContext() async throws {
        let (_, runtime, client, base) = try makeHarness()
        defer { try? FileManager.default.removeItem(at: base) }

        _ = try await client.connect()
        let pipeID = try #require(await runtime.acpOpenCalls.first?.sessionId)

        await runtime.simulateACPStderr(sessionId: pipeID, line: "fatal: missing fx provider key")
        await runtime.simulateACPExit(sessionId: pipeID, exitCode: 1)

        for _ in 0..<50 {
            if await client.currentSnapshot().state == .errored { break }
            try await Task.sleep(for: .milliseconds(10))
        }

        let snap = await client.currentSnapshot()
        #expect(snap.state == .errored)
        #expect(!snap.isActive)
        #expect(snap.lastError?.contains("missing fx provider key") == true)
    }

    @Test func unresponsiveProcessAfterCancelForceCancelsRecyclesPipeAndTransitionsToClosed() async throws {
        let (engine, runtime, client, base) = try makeHarness()
        defer { try? FileManager.default.removeItem(at: base) }

        await client.setCancelForceTimeoutForTesting(0.15)

        await runtime.setACPSendHandler { [weak runtime] sessionId, line in
            guard let runtime,
                  let data = line.data(using: .utf8),
                  let req = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let method = req["method"] as? String
            else { return }

            func send(_ obj: [String: Any]) async {
                guard let d = try? JSONSerialization.data(withJSONObject: obj),
                      let s = String(data: d, encoding: .utf8)
                else { return }
                await runtime.simulateACPMessage(sessionId: sessionId, line: s)
            }

            switch method {
            case "initialize":
                await send(["jsonrpc": "2.0", "id": req["id"] as Any, "result": ["protocolVersion": 1, "agentInfo": ["name": "fx", "version": "0.0.20"]]])
            case "session/new":
                await send(["jsonrpc": "2.0", "id": req["id"] as Any, "result": ["sessionId": "wedged-sess"]])
            case "session/prompt", "session/cancel":
                // Intentionally ignore both to simulate wedged guest process
                break
            default:
                break
            }
        }

        _ = try await client.connect()
        #expect(await engine.activeACPSessionCount() == 1)

        let promptTask = Task { try await client.sendPrompt("Hang forever") }
        for _ in 0..<100 {
            if await client.currentSnapshot().state == .streaming { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await client.currentSnapshot().state == .streaming)

        await client.cancelPrompt()

        do {
            _ = try await promptTask.value
            Issue.record("Expected UnkernelACPError.cancelled from force-cancel")
        } catch let err as UnkernelACPError {
            #expect(err == .cancelled)
        }

        // Wait briefly for closeACP call after synchronous continuation resume
        for _ in 0..<50 {
            if await engine.activeACPSessionCount() == 0 { break }
            try await Task.sleep(for: .milliseconds(10))
        }

        let closedSnap = await client.currentSnapshot()
        #expect(closedSnap.state == .closed)
        #expect(closedSnap.acpSessionId == nil)
        #expect(await engine.activeACPSessionCount() == 0)
    }

    @Test func firstActivityWatchdogFiresOnSilentHangAndRecyclesPipe() async throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("unkernel-acp-watchdog-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let bridge = try UnkernelNinePBridge(
            ioRootURL: base.appendingPathComponent("io", isDirectory: true),
            libraryRootURL: base.appendingPathComponent("library", isDirectory: true)
        )
        let runtime = PreviewUnkernelRuntime()
        let engine = UnkernelEngine(runtime: runtime, nineP: bridge, autoRegisterLifecycle: false)
        let client = UnkernelACPClient(
            engine: engine,
            requestTimeoutSeconds: 5,
            promptTimeoutSeconds: 10,
            firstActivityTimeoutSeconds: 0.2
        )

        await runtime.setACPSendHandler { [weak runtime] sessionId, line in
            guard let runtime,
                  let data = line.data(using: .utf8),
                  let req = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let method = req["method"] as? String
            else { return }

            func send(_ obj: [String: Any]) async {
                guard let d = try? JSONSerialization.data(withJSONObject: obj),
                      let s = String(data: d, encoding: .utf8)
                else { return }
                await runtime.simulateACPMessage(sessionId: sessionId, line: s)
            }

            switch method {
            case "initialize":
                await send(["jsonrpc": "2.0", "id": req["id"] as Any, "result": ["protocolVersion": 1, "agentInfo": ["name": "fx", "version": "0.0.20"]]])
            case "session/new":
                await send(["jsonrpc": "2.0", "id": req["id"] as Any, "result": ["sessionId": "silent-sess"]])
            case "session/prompt":
                // Stay silent forever -> watchdog should trip at ~0.2s
                break
            default:
                break
            }
        }

        _ = try await client.connect()
        #expect(await engine.activeACPSessionCount() == 1)

        do {
            _ = try await client.sendPrompt("Silent hang test")
            Issue.record("Expected first-activity timeout")
        } catch let err as UnkernelACPError {
            #expect(err == .timeout("session/prompt (no initial activity)"))
        }

        for _ in 0..<50 {
            if await engine.activeACPSessionCount() == 0 { break }
            try await Task.sleep(for: .milliseconds(10))
        }

        #expect(await engine.activeACPSessionCount() == 0)
        let snap = await client.currentSnapshot()
        #expect(snap.state == .errored)
        #expect(snap.acpSessionId == nil)
    }

    @Test func firstActivityWatchdogCancelsCleanlyWhenToolCallArrives() async throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("unkernel-acp-watchdog-ok-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let bridge = try UnkernelNinePBridge(
            ioRootURL: base.appendingPathComponent("io", isDirectory: true),
            libraryRootURL: base.appendingPathComponent("library", isDirectory: true)
        )
        let runtime = PreviewUnkernelRuntime()
        let engine = UnkernelEngine(runtime: runtime, nineP: bridge, autoRegisterLifecycle: false)
        let client = UnkernelACPClient(
            engine: engine,
            requestTimeoutSeconds: 5,
            promptTimeoutSeconds: 10,
            firstActivityTimeoutSeconds: 0.2
        )

        await runtime.setACPSendHandler { [weak runtime] sessionId, line in
            guard let runtime,
                  let data = line.data(using: .utf8),
                  let req = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let method = req["method"] as? String
            else { return }

            func send(_ obj: [String: Any]) async {
                guard let d = try? JSONSerialization.data(withJSONObject: obj),
                      let s = String(data: d, encoding: .utf8)
                else { return }
                await runtime.simulateACPMessage(sessionId: sessionId, line: s)
            }

            switch method {
            case "initialize":
                await send(["jsonrpc": "2.0", "id": req["id"] as Any, "result": ["protocolVersion": 1, "agentInfo": ["name": "fx", "version": "0.0.20"]]])
            case "session/new":
                await send(["jsonrpc": "2.0", "id": req["id"] as Any, "result": ["sessionId": "active-sess"]])
            case "session/prompt":
                let promptID = req["id"] as Any
                Task {
                    try? await Task.sleep(for: .milliseconds(40))
                    // Emit tool_call BEFORE 0.2s watchdog expires
                    await send([
                        "jsonrpc": "2.0",
                        "method": "session/update",
                        "params": [
                            "sessionId": "active-sess",
                            "update": [
                                "sessionUpdate": "tool_call",
                                "toolCallId": "tc-watchdog",
                                "title": "Long running build",
                                "kind": "execute",
                                "status": "in_progress",
                            ],
                        ],
                    ])
                    // Sleep LONGER than firstActivityTimeoutSeconds (0.2s) before completing
                    try? await Task.sleep(for: .milliseconds(320))
                    await send([
                        "jsonrpc": "2.0",
                        "method": "session/update",
                        "params": [
                            "sessionId": "active-sess",
                            "update": [
                                "sessionUpdate": "agent_message_chunk",
                                "content": ["type": "text", "text": "Finished build."],
                            ],
                        ],
                    ])
                    await send([
                        "jsonrpc": "2.0",
                        "id": promptID,
                        "result": ["stopReason": "end_turn"],
                    ])
                }
            default:
                break
            }
        }

        _ = try await client.connect()
        let finished = try await client.sendPrompt("Run long build")
        #expect(finished.state == .ready)
        #expect(finished.messages.last?.text == "Finished build.")
        await client.disconnect()
    }

    // MARK: - 7. MainActor UnkernelACPStore & UnkernelStore.shouldKeepScreenAwake

    @MainActor
    @Test func storeObservesSnapshotsEqualityGatedAndDrivesScreenAwake() async throws {
        let store = UnkernelStore.preview()
        store.startObserving()
        defer { store.stopObserving() }

        #expect(!store.shouldKeepScreenAwake)
        #expect(store.acp.snapshot.state == .idle)

        let connected = try await store.acp.connect()
        #expect(connected.state == .ready)
        #expect(store.acp.snapshot.state == .ready)
        #expect(!store.shouldKeepScreenAwake)

        let promptTask = Task { try await store.acp.sendPrompt("Build vertical reel") }

        for _ in 0..<100 {
            if store.acp.snapshot.state == .waitingPermission { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(store.acp.snapshot.state == .waitingPermission)
        #expect(store.acp.snapshot.isActive)
        #expect(store.shouldKeepScreenAwake)

        await store.acp.approvePermission(optionId: "allow_once")
        let done = try await promptTask.value
        #expect(done.state == .ready)
        #expect(store.acp.snapshot.state == .ready)
        #expect(store.acp.snapshot.messages.last?.artifactPaths == ["/mnt/io/reel_l14.mp4"])
        #expect(!store.shouldKeepScreenAwake)

        await store.acp.disconnect()
        #expect(store.acp.snapshot.state == .closed)
        #expect(!store.shouldKeepScreenAwake)
    }
}
