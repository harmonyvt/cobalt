import Foundation
import Testing
@testable import CobaltKit

@Suite struct UnkernelMcpServerIntegrationTests {
    private struct TestHarness {
        let baseDir: URL
        let runtime: PreviewUnkernelRuntime
        let bridge: UnkernelNinePBridge
        let engine: UnkernelEngine
        let tokenStore: UnkernelMcpTokenStore
        let server: UnkernelMcpServer
        let endpointURL: URL
        let healthURL: URL
        let token: String
        let session: URLSession

        func teardown() async {
            session.invalidateAndCancel()
            await server.stop()
            try? FileManager.default.removeItem(at: baseDir)
        }

        func postMCP(
            _ body: Data,
            bearer: String?,
            userAgent: String = "ClaudeCode-Test/1.0"
        ) async throws -> (data: Data, response: HTTPURLResponse) {
            var req = URLRequest(url: endpointURL)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue(userAgent, forHTTPHeaderField: "User-Agent")
            if let bearer {
                req.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
            }
            req.httpBody = body
            let (data, resp) = try await session.data(for: req)
            let http = try #require(resp as? HTTPURLResponse)
            return (data, http)
        }

        func rpcCall(
            id: Int64 = 1,
            method: String,
            params: UnkernelMcpJSONValue? = nil,
            bearer: String? = nil,
            userAgent: String = "ClaudeCode-Test/1.0"
        ) async throws -> (rpc: UnkernelMcpRPCResponse, http: HTTPURLResponse) {
            let rpcReq = UnkernelMcpRPCRequest(id: .int(id), method: method, params: params)
            let data = try JSONEncoder().encode(rpcReq)
            let (respData, http) = try await postMCP(data, bearer: bearer ?? token, userAgent: userAgent)
            let rpcResp = try JSONDecoder().decode(UnkernelMcpRPCResponse.self, from: respData)
            return (rpcResp, http)
        }

        func callTool(
            id: Int64 = 1,
            name: String,
            arguments: [String: UnkernelMcpJSONValue] = [:]
        ) async throws -> (rpc: UnkernelMcpRPCResponse, http: HTTPURLResponse) {
            try await rpcCall(
                id: id,
                method: "tools/call",
                params: .object([
                    "name": .string(name),
                    "arguments": .object(arguments),
                ])
            )
        }
    }

    private func makeHarness(
        runtime: PreviewUnkernelRuntime = PreviewUnkernelRuntime(),
        advertiseBonjour: Bool = false
    ) async throws -> TestHarness {
        let baseDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("unkernel-mcp-test-\(UUID().uuidString)", isDirectory: true)
        let ioDir = baseDir.appendingPathComponent("io", isDirectory: true)
        let libDir = baseDir.appendingPathComponent("library", isDirectory: true)
        let bridge = try UnkernelNinePBridge(ioRootURL: ioDir, libraryRootURL: libDir)
        let engine = UnkernelEngine(
            runtime: runtime,
            nineP: bridge,
            autoRegisterLifecycle: false
        )
        let tokenStore = UnkernelMcpTokenStore.inMemory()
        let server = UnkernelMcpServer(
            engine: engine,
            tokenStore: tokenStore,
            deviceId: "test-macbook",
            deviceName: "Harmony MacBook"
        )

        // Use ephemeral port (0) so parallel tests never collide on 9417.
        let status = try await server.start(
            bindMode: .loopback,
            preferredPort: 0,
            advertiseBonjour: advertiseBonjour
        )
        let endpointURL = try #require(status.endpointURL)
        let healthURL = URL(string: "http://127.0.0.1:\(status.port)/health")!
        let token = try await tokenStore.currentToken()
        let session = URLSession(configuration: .ephemeral)

        return TestHarness(
            baseDir: baseDir,
            runtime: runtime,
            bridge: bridge,
            engine: engine,
            tokenStore: tokenStore,
            server: server,
            endpointURL: endpointURL,
            healthURL: healthURL,
            token: token,
            session: session
        )
    }

    @Test func enforcesBearerAuthHealthCheckAndTokenRotation() async throws {
        let h = try await makeHarness()
        defer { Task { await h.teardown() } }

        // 1. GET /health is unauthenticated and leaks no secrets
        let (healthData, healthResp) = try await h.session.data(from: h.healthURL)
        let healthHTTP = try #require(healthResp as? HTTPURLResponse)
        #expect(healthHTTP.statusCode == 200)
        let healthText = String(decoding: healthData, as: UTF8.self)
        #expect(healthText.contains("\"ok\":true"))
        #expect(healthText.contains("\"mcp\":\"capystore-kernel\""))
        #expect(!healthText.contains(h.token))

        let pingData = try JSONEncoder().encode(UnkernelMcpRPCRequest(id: .int(1), method: "ping"))

        // 2. Missing Bearer -> 401
        let (_, noAuthHTTP) = try await h.postMCP(pingData, bearer: nil)
        #expect(noAuthHTTP.statusCode == 401)
        #expect(noAuthHTTP.value(forHTTPHeaderField: "WWW-Authenticate")?.contains("Bearer") == true)

        // 3. Wrong Bearer -> 401
        let (_, wrongAuthHTTP) = try await h.postMCP(pingData, bearer: "wrong-token-value")
        #expect(wrongAuthHTTP.statusCode == 401)

        // 4. Valid Bearer -> 200
        let (pingRPC, okHTTP) = try await h.rpcCall(id: 1, method: "ping")
        #expect(okHTTP.statusCode == 200)
        #expect(pingRPC.error == nil)
        #expect(pingRPC.result == .object([:]))

        // 5. Rotating token immediately rejects old token and accepts new token
        let newToken = try await h.server.rotateToken()
        #expect(newToken != h.token)

        let (_, oldTokenHTTP) = try await h.postMCP(pingData, bearer: h.token)
        #expect(oldTokenHTTP.statusCode == 401)

        let (rotatedRPC, newTokenHTTP) = try await h.rpcCall(id: 2, method: "ping", bearer: newToken)
        #expect(newTokenHTTP.statusCode == 200)
        #expect(rotatedRPC.error == nil)

        // 6. DELETE /mcp requires auth and returns 204
        var delUnauth = URLRequest(url: h.endpointURL)
        delUnauth.httpMethod = "DELETE"
        let (_, delUnauthResp) = try await h.session.data(for: delUnauth)
        #expect((delUnauthResp as? HTTPURLResponse)?.statusCode == 401)

        var delAuth = URLRequest(url: h.endpointURL)
        delAuth.httpMethod = "DELETE"
        delAuth.setValue("Bearer \(newToken)", forHTTPHeaderField: "Authorization")
        let (_, delAuthResp) = try await h.session.data(for: delAuth)
        #expect((delAuthResp as? HTTPURLResponse)?.statusCode == 204)
    }

    @Test func handshakeToolListResourcesAndBatchSupport() async throws {
        let h = try await makeHarness()
        defer { Task { await h.teardown() } }

        // 1. initialize
        let (initRPC, initHTTP) = try await h.rpcCall(
            id: 1,
            method: "initialize",
            params: .object(["protocolVersion": .string("2025-06-18")])
        )
        #expect(initHTTP.statusCode == 200)
        #expect(initRPC.error == nil)
        #expect(initRPC.result?["protocolVersion"]?.stringValue == "2025-06-18")
        #expect(initRPC.result?["serverInfo"]?["name"]?.stringValue == "capystore-kernel")
        #expect(initRPC.result?["serverInfo"]?["version"]?.stringValue == "1.0.0")
        #expect(initRPC.result?["capabilities"]?["tools"]?.objectValue != nil)
        #expect(initRPC.result?["capabilities"]?["resources"]?.objectValue != nil)
        #expect(initRPC.result?["instructions"]?.stringValue?.isEmpty == false)

        // 2. notifications/initialized -> 202 Accepted with empty body
        let notifData = try JSONEncoder().encode(UnkernelMcpRPCRequest(id: nil, method: "notifications/initialized"))
        let (notifRespData, notifHTTP) = try await h.postMCP(notifData, bearer: h.token)
        #expect(notifHTTP.statusCode == 202)
        #expect(notifRespData.isEmpty)

        // 3. tools/list returns all 12 tools
        let (toolsRPC, _) = try await h.rpcCall(id: 2, method: "tools/list")
        let tools = try #require(toolsRPC.result?["tools"]?.arrayValue)
        #expect(tools.count == 12)
        let toolNames = tools.compactMap { $0["name"]?.stringValue }
        #expect(toolNames.contains("kernel_status"))
        #expect(toolNames.contains("kernel_exec"))
        #expect(toolNames.contains("kernel_media_fetch"))
        #expect(toolNames.contains("kernel_smokeTest"))

        // 4. resources/list & resources/templates/list & resources/read kernel://status
        let (resListRPC, _) = try await h.rpcCall(id: 3, method: "resources/list")
        let resources = try #require(resListRPC.result?["resources"]?.arrayValue)
        #expect(resources.contains(where: { $0["uri"]?.stringValue == "kernel://status" }))

        let (tplRPC, _) = try await h.rpcCall(id: 4, method: "resources/templates/list")
        let templates = try #require(tplRPC.result?["resourceTemplates"]?.arrayValue)
        let uris = templates.compactMap { $0["uriTemplate"]?.stringValue }
        #expect(uris.contains("kernel://pty/{session_id}/scrollback"))
        #expect(uris.contains("kernel://files/{path}"))

        let (statusReadRPC, _) = try await h.rpcCall(
            id: 5,
            method: "resources/read",
            params: .object(["uri": .string("kernel://status")])
        )
        let contents = try #require(statusReadRPC.result?["contents"]?.arrayValue)
        #expect(contents.first?["mimeType"]?.stringValue == "application/json")
        #expect(contents.first?["text"]?.stringValue?.contains("test-macbook") == true)

        // 5. Batch JSON-RPC request
        let batchPayload = try JSONEncoder().encode([
            UnkernelMcpRPCRequest(id: .int(10), method: "ping"),
            UnkernelMcpRPCRequest(id: nil, method: "notifications/initialized"),
            UnkernelMcpRPCRequest(id: .int(11), method: "tools/list"),
        ])
        let (batchData, batchHTTP) = try await h.postMCP(batchPayload, bearer: h.token)
        #expect(batchHTTP.statusCode == 200)
        let batchResponses = try JSONDecoder().decode([UnkernelMcpRPCResponse].self, from: batchData)
        #expect(batchResponses.count == 2)
        #expect(batchResponses[0].id == .int(10))
        #expect(batchResponses[1].id == .int(11))

        // Status reflects requests served & client attachment count
        let status = await h.server.currentStatus()
        #expect(status.running)
        #expect(status.requestsServed >= 6)
        #expect(status.lastClientUserAgent == "ClaudeCode-Test/1.0")
        #expect(await h.engine.currentSnapshot().mcpAttachedCount >= 1)
    }

    @Test func endToEndStatusBootExecAndPTYFlowOverLoopback() async throws {
        let h = try await makeHarness()
        defer { Task { await h.teardown() } }

        // 1. kernel_status before boot
        let (statusBefore, _) = try await h.callTool(id: 1, name: "kernel_status")
        let structuredBefore = try #require(statusBefore.result?["structuredContent"])
        #expect(structuredBefore["connected"]?.boolValue == true)
        let devBefore = try #require(structuredBefore["devices"]?.arrayValue?.first)
        #expect(devBefore["device_id"]?.stringValue == "test-macbook")
        #expect(devBefore["vm_state"]?.stringValue == "cold")

        // 2. kernel_boot
        let (bootRPC, _) = try await h.callTool(
            id: 2,
            name: "kernel_boot",
            arguments: ["profile": .string("workbench")]
        )
        let bootOut = try #require(bootRPC.result?["structuredContent"])
        #expect(bootOut["ok"]?.boolValue == true)
        #expect(bootOut["vm_state"]?.stringValue == "running")
        #expect(bootOut["rootfs_profile"]?.stringValue == "workbench")

        // 3. kernel_exec
        let (execRPC, _) = try await h.callTool(
            id: 3,
            name: "kernel_exec",
            arguments: [
                "cmd": .string("uname -a"),
                "cwd": .string("/mnt/io"),
                "timeout_s": .int(10),
            ]
        )
        let execOut = try #require(execRPC.result?["structuredContent"])
        #expect(execOut["code"]?.intValue == 0)
        #expect(execOut["stdout"]?.stringValue == "preview: uname -a\n")
        #expect(execOut["timed_out"]?.boolValue == false)
        #expect(execOut["ram_mb"]?.intValue != nil)

        // 4. kernel_pty_open -> verifies origin == .localMCP
        let (ptyOpenRPC, _) = try await h.callTool(
            id: 4,
            name: "kernel_pty_open",
            arguments: [
                "name": .string("agent-shell"),
                "cols": .int(100),
                "rows": .int(30),
            ]
        )
        let openOut = try #require(ptyOpenRPC.result?["structuredContent"])
        let sessionId = try #require(openOut["session_id"]?.stringValue)
        #expect(openOut["name"]?.stringValue == "agent-shell")
        #expect(openOut["cols"]?.intValue == 100)
        #expect(openOut["rows"]?.intValue == 30)

        let ptyInfo = try #require(await h.engine.currentSnapshot().activePTYs.first(where: { $0.id == sessionId }))
        #expect(ptyInfo.origin == .localMCP)

        // Wait for initial banner via kernel_pty_read(wait_ms:)
        let (bannerReadRPC, _) = try await h.callTool(
            id: 5,
            name: "kernel_pty_read",
            arguments: [
                "session_id": .string(sessionId),
                "since_seq": .int(0),
                "wait_ms": .int(500),
            ]
        )
        let bannerOut = try #require(bannerReadRPC.result?["structuredContent"])
        let seqAfterBanner = try #require(bannerOut["seq"]?.int64Value)
        #expect(bannerOut["text"]?.stringValue?.contains("agent-shell") == true)

        // 5. kernel_pty_write -> echo into PTY buffer -> kernel_pty_read(since_seq:)
        let (writeRPC, _) = try await h.callTool(
            id: 6,
            name: "kernel_pty_write",
            arguments: [
                "session_id": .string(sessionId),
                "data": .string("echo hello-mcp"),
                "enter": .bool(true),
            ]
        )
        #expect(writeRPC.result?["structuredContent"]?["ok"]?.boolValue == true)

        let (afterWriteRPC, _) = try await h.callTool(
            id: 7,
            name: "kernel_pty_read",
            arguments: [
                "session_id": .string(sessionId),
                "since_seq": .int(seqAfterBanner),
                "wait_ms": .int(500),
                "strip_ansi": .bool(true),
            ]
        )
        let afterWriteOut = try #require(afterWriteRPC.result?["structuredContent"])
        #expect(afterWriteOut["text"]?.stringValue?.contains("echo hello-mcp") == true)
        #expect((afterWriteOut["seq"]?.int64Value ?? 0) > seqAfterBanner)

        // 6. resources/read kernel://pty/{session_id}/scrollback
        let (scrollbackRPC, _) = try await h.rpcCall(
            id: 8,
            method: "resources/read",
            params: .object(["uri": .string("kernel://pty/\(sessionId)/scrollback")])
        )
        let scrollText = scrollbackRPC.result?["contents"]?.arrayValue?.first?["text"]?.stringValue ?? ""
        #expect(scrollText.contains("echo hello-mcp"))

        // 7. kernel_pty_close
        let (closeRPC, _) = try await h.callTool(
            id: 9,
            name: "kernel_pty_close",
            arguments: ["session_id": .string(sessionId)]
        )
        #expect(closeRPC.result?["structuredContent"]?["closed"]?.boolValue == true)
        #expect(await h.engine.currentSnapshot().activePTYs.isEmpty)

        // 8. Activity events recorded with caller == .localMCP
        let activities = await h.engine.currentActivities()
        let mcpToolsRecorded = Set(activities.filter { $0.caller == .localMCP }.map(\.tool))
        #expect(mcpToolsRecorded.contains("kernel_boot"))
        #expect(mcpToolsRecorded.contains("kernel_exec"))
        #expect(mcpToolsRecorded.contains("pty_open"))
        #expect(mcpToolsRecorded.contains("kernel_pty_write"))
        #expect(mcpToolsRecorded.contains("kernel_pty_close"))
    }

    @Test func endToEndFilesystemToolsResourcesAndPathTraversalRejection() async throws {
        let h = try await makeHarness()
        defer { Task { await h.teardown() } }

        // Seed a read-only file in /mnt/library
        try Data("library-readonly-content".utf8)
            .write(to: h.bridge.libraryRootURL.appendingPathComponent("clip.txt"))

        // 1. kernel_fs_write inside /mnt/io
        let (writeRPC, _) = try await h.callTool(
            id: 1,
            name: "kernel_fs_write",
            arguments: [
                "path": .string("/mnt/io/notes/hello.txt"),
                "content": .string("hello world"),
                "mode": .string("0644"),
            ]
        )
        #expect(writeRPC.result?["isError"]?.boolValue != true)
        #expect(writeRPC.result?["structuredContent"]?["path"]?.stringValue == "/mnt/io/notes/hello.txt")
        #expect(writeRPC.result?["structuredContent"]?["bytes_written"]?.intValue == 11)

        // 2. Append via kernel_fs_write
        let (appendRPC, _) = try await h.callTool(
            id: 2,
            name: "kernel_fs_write",
            arguments: [
                "path": .string("/mnt/io/notes/hello.txt"),
                "content": .string("!"),
                "append": .bool(true),
            ]
        )
        #expect(appendRPC.result?["structuredContent"]?["bytes_written"]?.intValue == 1)

        // 3. kernel_fs_list inside /mnt/io/notes
        let (listRPC, _) = try await h.callTool(
            id: 3,
            name: "kernel_fs_list",
            arguments: ["path": .string("/mnt/io/notes")]
        )
        let entries = try #require(listRPC.result?["structuredContent"]?["entries"]?.arrayValue)
        #expect(entries.count == 1)
        #expect(entries[0]["name"]?.stringValue == "hello.txt")
        #expect(entries[0]["kind"]?.stringValue == "file")
        #expect(entries[0]["bytes"]?.intValue == 12)

        // 4. kernel_fs_read utf8 + base64
        let (readRPC, _) = try await h.callTool(
            id: 4,
            name: "kernel_fs_read",
            arguments: [
                "path": .string("/mnt/io/notes/hello.txt"),
                "offset": .int(0),
                "max_bytes": .int(1024),
                "encoding": .string("utf8"),
            ]
        )
        let readOut = try #require(readRPC.result?["structuredContent"])
        #expect(readOut["content"]?.stringValue == "hello world!")
        #expect(readOut["total_bytes"]?.intValue == 12)
        #expect(readOut["eof"]?.boolValue == true)

        let (b64ReadRPC, _) = try await h.callTool(
            id: 5,
            name: "kernel_fs_read",
            arguments: [
                "path": .string("/mnt/library/clip.txt"),
                "encoding": .string("base64"),
            ]
        )
        let decoded = Data(base64Encoded: b64ReadRPC.result?["structuredContent"]?["content"]?.stringValue ?? "")
        #expect(decoded.map { String(decoding: $0, as: UTF8.self) } == "library-readonly-content")

        // 5. resources/read kernel://files/mnt/io/notes/hello.txt
        let (resReadRPC, _) = try await h.rpcCall(
            id: 6,
            method: "resources/read",
            params: .object(["uri": .string("kernel://files/mnt/io/notes/hello.txt")])
        )
        #expect(resReadRPC.result?["contents"]?.arrayValue?.first?["text"]?.stringValue == "hello world!")

        // 6. Reject write to read-only /mnt/library
        let (roWriteRPC, _) = try await h.callTool(
            id: 7,
            name: "kernel_fs_write",
            arguments: [
                "path": .string("/mnt/library/hack.txt"),
                "content": .string("nope"),
            ]
        )
        #expect(roWriteRPC.result?["isError"]?.boolValue == true)

        // 7. Reject path traversal attempts
        let (traversalRPC, _) = try await h.callTool(
            id: 8,
            name: "kernel_fs_read",
            arguments: ["path": .string("/mnt/io/../etc/passwd")]
        )
        #expect(traversalRPC.result?["isError"]?.boolValue == true)

        let (outsideRPC, _) = try await h.callTool(
            id: 9,
            name: "kernel_fs_list",
            arguments: ["path": .string("/etc")]
        )
        #expect(outsideRPC.result?["isError"]?.boolValue == true)
    }

    @Test func mediaFetchAndSmokeTestAndAliasWorkEndToEnd() async throws {
        let runtime = PreviewUnkernelRuntime(
            execHandler: { cmd, _, _, _ in
                if cmd.contains("ffprobe") {
                    let probeJSON = """
                        {"format":{"duration":"12.5"},"streams":[{"codec_type":"video","width":1920,"height":1080}]}
                        """
                    return UnkernelExecResult(exitCode: 0, stdout: probeJSON, stderr: "", elapsedMs: 5)
                }
                return UnkernelExecResult(exitCode: 0, stdout: "ok\n", stderr: "", elapsedMs: 2)
            },
            guestFetchHandler: { port, method, path, _, _ in
                #expect(port == 8787)
                #expect(method == "POST")
                #expect(path == "/media/fetch")
                return UnkernelGuestHTTPResponse(
                    status: 200,
                    headers: ["content-type": "video/mp4"],
                    body: Data("FAKE-MP4-BYTES-0123456789".utf8),
                    elapsedMs: 18
                )
            }
        )
        let h = try await makeHarness(runtime: runtime)
        defer { Task { await h.teardown() } }

        // 1. kernel_media_fetch saves to /mnt/io, probes via ffprobe, and returns structured metadata
        let (fetchRPC, _) = try await h.callTool(
            id: 1,
            name: "kernel_media_fetch",
            arguments: [
                "url": .string("https://example.com/clip.mp4"),
                "engine": .string("auto"),
                "output_name": .string("fetched.mp4"),
            ]
        )
        #expect(fetchRPC.result?["isError"]?.boolValue != true)
        let fetchOut = try #require(fetchRPC.result?["structuredContent"])
        #expect(fetchOut["engine_used"]?.stringValue == "cobalt")
        #expect(fetchOut["path"]?.stringValue == "/mnt/io/fetched.mp4")
        #expect(fetchOut["bytes"]?.intValue == 25)
        #expect(fetchOut["duration_s"]?.doubleValue == 12.5)
        #expect(fetchOut["width"]?.intValue == 1920)
        #expect(fetchOut["height"]?.intValue == 1080)

        // Verify the downloaded bytes exist on disk inside /mnt/io
        let onDisk = try await h.engine.readFile(mount: .io, path: "/fetched.mp4")
        #expect(String(decoding: onDisk.data, as: UTF8.self) == "FAKE-MP4-BYTES-0123456789")

        // 2. kernel_smokeTest
        let (smokeRPC, _) = try await h.callTool(
            id: 2,
            name: "kernel_smokeTest",
            arguments: ["iterations": .int(3)]
        )
        let smokeOut = try #require(smokeRPC.result?["structuredContent"])
        #expect(smokeOut["pass"]?.boolValue == true)
        #expect(smokeOut["jspi_ok"]?.boolValue == true)
        #expect(smokeOut["secure_context"]?.boolValue == true)
        #expect(smokeOut["cross_origin_isolated"]?.boolValue == true)
        #expect(smokeOut["jit_mips"]?.doubleValue == 1850)
        #expect(smokeOut["wisp_tls_ok"]?.boolValue == true)
        #expect(smokeOut["pipe3_ok"]?.boolValue == true)
        #expect(smokeOut["jit_gc"]?.boolValue == true)
        #expect((smokeOut["peak_ram_mb"]?.intValue ?? 0) > 0)

        // 3. Alias kernel_smoke_test works identically
        let (aliasRPC, _) = try await h.callTool(
            id: 3,
            name: "kernel_smoke_test",
            arguments: ["iterations": .int(2)]
        )
        #expect(aliasRPC.error == nil)
        #expect(aliasRPC.result?["structuredContent"]?["pass"]?.boolValue == true)

        // Activity log includes both media fetch and smoke test as .localMCP
        let activities = await h.engine.currentActivities()
        let mcpTools = Set(activities.filter { $0.caller == .localMCP }.map(\.tool))
        #expect(mcpTools.contains("kernel_media_fetch"))
        #expect(mcpTools.contains("kernel_smokeTest"))
    }

    @Test func mcpPausedRejectsToolCallsAndResourceReadsWithMinus32001() async throws {
        let h = try await makeHarness()
        defer { Task { await h.teardown() } }

        await h.engine.setMCPPaused(true)

        let (toolRPC, toolHTTP) = try await h.callTool(id: 1, name: "kernel_status")
        #expect(toolHTTP.statusCode == 200)
        #expect(toolRPC.error?.code == -32001)
        #expect(toolRPC.error?.message == "MCP paused by user on device")

        let (execRPC, _) = try await h.callTool(
            id: 2,
            name: "kernel_exec",
            arguments: ["cmd": .string("ls")]
        )
        #expect(execRPC.error?.code == -32001)
        #expect(execRPC.error?.message == "MCP paused by user on device")

        let (resRPC, _) = try await h.rpcCall(
            id: 3,
            method: "resources/read",
            params: .object(["uri": .string("kernel://status")])
        )
        #expect(resRPC.error?.code == -32001)
        #expect(resRPC.error?.message == "MCP paused by user on device")

        // Unpausing immediately restores access
        await h.engine.setMCPPaused(false)
        let (resumedRPC, _) = try await h.callTool(id: 4, name: "kernel_status")
        #expect(resumedRPC.error == nil)
        #expect(resumedRPC.result?["structuredContent"]?["connected"]?.boolValue == true)

        // Stopping server resets attached count to 0
        await h.server.stop()
        #expect(await h.engine.currentSnapshot().mcpAttachedCount == 0)
        #expect(await h.server.currentStatus().running == false)
    }

    @Test func localMcpStopPreservesActiveRelayAttachedCount() async throws {
        let h = try await makeHarness()
        defer { Task { await h.teardown() } }

        // Simulate active cloud relay attachment alongside a local HTTP MCP client
        await h.engine.setRelayMCPAttached(true)
        #expect(await h.engine.currentSnapshot().mcpAttachedCount == 1)

        _ = try await h.callTool(id: 1, name: "kernel_status")
        #expect(await h.engine.currentSnapshot().mcpAttachedCount == 2)

        // Stopping local MCP server clears local count but preserves relay attachment
        await h.server.stop()
        #expect(await h.engine.currentSnapshot().mcpAttachedCount == 1)

        await h.engine.setRelayMCPAttached(false)
        #expect(await h.engine.currentSnapshot().mcpAttachedCount == 0)
    }
}
