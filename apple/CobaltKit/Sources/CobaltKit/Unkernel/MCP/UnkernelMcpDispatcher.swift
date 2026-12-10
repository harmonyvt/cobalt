import Foundation

/// Resolved host mount & virtual relative path inside `/mnt/io` or `/mnt/library`.
public struct UnkernelMcpJailedPath: Sendable, Equatable {
    public let mount: UnkernelMount
    public let relativePath: String
    public let canonicalGuestPath: String

    public init(mount: UnkernelMount, relativePath: String, canonicalGuestPath: String) {
        self.mount = mount
        self.relativePath = relativePath
        self.canonicalGuestPath = canonicalGuestPath
    }
}

/// Off-main actor dispatching MCP JSON-RPC 2.0 requests (12 `kernel_*` tools + 3 `kernel://` resources)
/// directly against `UnkernelEngine`, enforcing `mcpPaused` (`-32001`), path jailing, and `.localMCP`
/// activity telemetry.
public actor UnkernelMcpDispatcher {
    public let engine: UnkernelEngine
    public let deviceId: String
    public let deviceName: String

    private let connectedAtMs: Int64
    private let now: @Sendable () -> Date

    public init(
        engine: UnkernelEngine,
        deviceId: String = "local-device",
        deviceName: String? = nil,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.engine = engine
        self.deviceId = deviceId
        self.deviceName = deviceName ?? Self.defaultDeviceName()
        self.now = now
        self.connectedAtMs = Int64((now().timeIntervalSince1970 * 1000).rounded())
    }

    // MARK: - JSON-RPC Dispatch

    /// Handles one JSON-RPC 2.0 request. Returns `nil` for notifications (no response required).
    public func handle(_ request: UnkernelMcpRPCRequest) async -> UnkernelMcpRPCResponse? {
        MainThreadGuard.assertOffMain()

        guard request.jsonrpc == "2.0" else {
            guard let id = request.id else { return nil }
            return UnkernelMcpRPCResponse(
                id: id,
                error: UnkernelMcpRPCError(
                    code: UnkernelMcpRPCError.invalidRequestCode,
                    message: "Invalid JSON-RPC version: expected 2.0"
                )
            )
        }

        // Notifications never produce a response object.
        if request.isNotification || request.method.hasPrefix("notifications/") {
            return nil
        }

        guard let id = request.id else { return nil }

        switch request.method {
        case "initialize":
            let requestedVersion = request.params?["protocolVersion"]?.stringValue
            return UnkernelMcpRPCResponse(
                id: id,
                result: UnkernelMcpProtocol.initializeResult(requestedProtocolVersion: requestedVersion)
            )

        case "ping":
            return UnkernelMcpRPCResponse(id: id, result: .object([:]))

        case "tools/list":
            let tools = UnkernelMcpProtocol.toolDefinitions.map { $0.toJSONValue() }
            return UnkernelMcpRPCResponse(id: id, result: .object(["tools": .array(tools)]))

        case "tools/call":
            return await handleToolCall(id: id, params: request.params)

        case "resources/list":
            return await handleResourcesList(id: id)

        case "resources/templates/list":
            let templates = UnkernelMcpProtocol.resourceTemplates.map { $0.toJSONValue() }
            return UnkernelMcpRPCResponse(id: id, result: .object(["resourceTemplates": .array(templates)]))

        case "resources/read":
            return await handleResourceRead(id: id, params: request.params)

        case "prompts/list":
            return UnkernelMcpRPCResponse(id: id, result: .object(["prompts": .array([])]))

        default:
            return UnkernelMcpRPCResponse(
                id: id,
                error: UnkernelMcpRPCError(
                    code: UnkernelMcpRPCError.methodNotFoundCode,
                    message: "Method not found: \(request.method)"
                )
            )
        }
    }

    // MARK: - tools/call

    private static let allowlistedTelemetryTools: Set<String> = [
        "kernel_status", "kernel_boot", "kernel_exec",
        "kernel_pty_open", "kernel_pty_write", "kernel_pty_read", "kernel_pty_close",
        "kernel_fs_list", "kernel_fs_read", "kernel_fs_write",
        "kernel_media_fetch", "kernel_smokeTest", "kernel_smoke_test",
    ]

    private static func telemetryToolName(_ name: String?) -> String {
        guard let name, allowlistedTelemetryTools.contains(name) else {
            return "unknown"
        }
        return name
    }

    private func emitToolCallTelemetry(
        tool: String,
        ok: Bool,
        startedAt: ContinuousClock.Instant,
        attachedClients: Int,
        errorCode: String? = nil
    ) {
        var values: [String: TelemetryValue] = [
            "event": .string("tool_call"),
            "transport": .string("local_http"),
            "tool": .string(tool),
            "ok": .bool(ok),
            "ms": .int(UnkernelTelemetry.elapsedMs(since: startedAt)),
            "attached_clients": .int(attachedClients),
        ]
        if let errorCode {
            values["error_code"] = .string(errorCode)
        }
        UnkernelTelemetry.capture("unkernel_mcp", values)
    }

    private func handleToolCall(id: UnkernelMcpRequestID, params: UnkernelMcpJSONValue?) async -> UnkernelMcpRPCResponse {
        let startedAt = ContinuousClock.now
        let snap = await engine.currentSnapshot()
        let rawName = params?.objectValue?["name"]?.stringValue
        let safeTool = Self.telemetryToolName(rawName)

        if snap.mcpPaused {
            emitToolCallTelemetry(tool: safeTool, ok: false, startedAt: startedAt, attachedClients: snap.mcpAttachedCount, errorCode: "mcp_paused")
            return UnkernelMcpRPCResponse(id: id, error: .mcpPaused)
        }

        guard let paramsObj = params?.objectValue,
              let name = paramsObj["name"]?.stringValue,
              !name.isEmpty
        else {
            emitToolCallTelemetry(tool: "unknown", ok: false, startedAt: startedAt, attachedClients: snap.mcpAttachedCount, errorCode: "invalid_params")
            return UnkernelMcpRPCResponse(
                id: id,
                error: UnkernelMcpRPCError(
                    code: UnkernelMcpRPCError.invalidParamsCode,
                    message: "Missing required tool name"
                )
            )
        }

        let args: [String: UnkernelMcpJSONValue]
        if let rawArgs = paramsObj["arguments"] {
            if rawArgs.isNull {
                args = [:]
            } else if let obj = rawArgs.objectValue {
                args = obj
            } else {
                emitToolCallTelemetry(tool: safeTool, ok: false, startedAt: startedAt, attachedClients: snap.mcpAttachedCount, errorCode: "invalid_params")
                return UnkernelMcpRPCResponse(
                    id: id,
                    error: UnkernelMcpRPCError(
                        code: UnkernelMcpRPCError.invalidParamsCode,
                        message: "Tool arguments must be a JSON object"
                    )
                )
            }
        } else {
            args = [:]
        }

        do {
            let toolResult: UnkernelMcpToolCallResult
            switch name {
            case "kernel_status":
                toolResult = await runKernelStatus()
            case "kernel_boot":
                toolResult = try await runKernelBoot(args)
            case "kernel_exec":
                toolResult = try await runKernelExec(args)
            case "kernel_pty_open":
                toolResult = try await runKernelPTYOpen(args)
            case "kernel_pty_write":
                toolResult = try await runKernelPTYWrite(args)
            case "kernel_pty_read":
                toolResult = try await runKernelPTYRead(args)
            case "kernel_pty_close":
                toolResult = try await runKernelPTYClose(args)
            case "kernel_fs_list":
                toolResult = try await runKernelFSList(args)
            case "kernel_fs_read":
                toolResult = try await runKernelFSRead(args)
            case "kernel_fs_write":
                toolResult = try await runKernelFSWrite(args)
            case "kernel_media_fetch":
                toolResult = try await runKernelMediaFetch(args)
            case "kernel_smokeTest", "kernel_smoke_test":
                toolResult = try await runKernelSmokeTest(args)
            default:
                emitToolCallTelemetry(tool: "unknown", ok: false, startedAt: startedAt, attachedClients: snap.mcpAttachedCount, errorCode: "unknown_tool")
                return UnkernelMcpRPCResponse(
                    id: id,
                    error: UnkernelMcpRPCError(
                        code: UnkernelMcpRPCError.invalidParamsCode,
                        message: "Unknown tool: \(name)"
                    )
                )
            }
            let attachedNow = await engine.currentSnapshot().mcpAttachedCount
            emitToolCallTelemetry(
                tool: safeTool,
                ok: !toolResult.isError,
                startedAt: startedAt,
                attachedClients: attachedNow,
                errorCode: toolResult.isError ? "tool_error" : nil
            )
            return UnkernelMcpRPCResponse(id: id, result: toolResult.toJSONValue())
        } catch let error as UnkernelError where error == .mcpPaused {
            emitToolCallTelemetry(tool: safeTool, ok: false, startedAt: startedAt, attachedClients: snap.mcpAttachedCount, errorCode: "mcp_paused")
            return UnkernelMcpRPCResponse(id: id, error: .mcpPaused)
        } catch {
            emitToolCallTelemetry(tool: safeTool, ok: false, startedAt: startedAt, attachedClients: snap.mcpAttachedCount, errorCode: UnkernelTelemetry.errorCode(error))
            let errResult = UnkernelMcpToolCallResult.error("\(name): \(error.localizedDescription)")
            return UnkernelMcpRPCResponse(id: id, result: errResult.toJSONValue())
        }
    }

    // MARK: - 1. kernel_status

    private func runKernelStatus() async -> UnkernelMcpToolCallResult {
        let payload = await buildStatusJSON()
        return .success(payload)
    }

    private func buildStatusJSON() async -> UnkernelMcpJSONValue {
        let snap = await engine.currentSnapshot()
        let nowMs = Int64((now().timeIntervalSince1970 * 1000).rounded())
        let activePTYCount = snap.activePTYs.filter { !$0.exited }.count
        let capabilities = ["exec", "pty", "fs", "media_fetch", "smoke_test"]

        let deviceObj: UnkernelMcpJSONValue = .object([
            "device_id": .string(deviceId),
            "name": .string(deviceName),
            "platform": .string(Self.currentPlatform),
            "vm_state": .string(snap.state.rawValue),
            "rootfs_profile": .string(snap.profile.rawValue),
            "rootfs_ver": .string(snap.rootfsVersion ?? ""),
            "ram_mb": .from(snap.ramMB),
            "memory_cap_mb": .from(snap.memoryCapMB),
            "capabilities": .array(capabilities.map(UnkernelMcpJSONValue.string)),
            "allow_remote_box": .bool(false),
            "active_ptys": .from(activePTYCount),
            "services": .array(snap.services.runningServices.map(UnkernelMcpJSONValue.string)),
            "connected": .bool(true),
            "connected_at": .from(connectedAtMs),
            "last_seen_at": .from(nowMs),
        ])

        return .object([
            "connected": .bool(true),
            "devices": .array([deviceObj]),
        ])
    }

    // MARK: - 2. kernel_boot

    private func runKernelBoot(_ args: [String: UnkernelMcpJSONValue]) async throws -> UnkernelMcpToolCallResult {
        var chosenProfile: UnkernelProfile?
        if let profileStr = args["profile"]?.stringValue {
            guard let parsed = UnkernelProfile(rawValue: profileStr) else {
                return .error("kernel_boot: invalid profile '\(profileStr)' (expected 'full' or 'workbench')")
            }
            chosenProfile = parsed
        }
        if let memVal = args["memory_mb"]?.intValue, (memVal < 256 || memVal > 512) {
            return .error("kernel_boot: memory_mb must be between 256 and 512")
        }
        let restart = args["restart"]?.boolValue ?? false

        let startedAt = now()
        let startInstant = ContinuousClock.now
        let snap: UnkernelSnapshot
        if restart {
            snap = try await engine.restart(profile: chosenProfile)
        } else {
            snap = try await engine.boot(profile: chosenProfile)
        }
        let elapsed = ContinuousClock.now - startInstant
        let bootMs = Double(elapsed.components.seconds) * 1000.0
            + Double(elapsed.components.attoseconds) / 1e15

        await engine.recordActivity(UnkernelActivityEvent(
            caller: .localMCP,
            tool: "kernel_boot",
            command: "\(restart ? "restart" : "boot") profile=\(snap.profile.rawValue)",
            startedAt: startedAt,
            elapsedMs: max(0, Int(bootMs.rounded())),
            exitCode: 0,
            stdoutTail: "state=\(snap.state.rawValue) ram=\(snap.ramMB)MB",
            stderrTail: "",
            running: false
        ))

        return .success(.object([
            "ok": .bool(snap.state.isReady),
            "vm_state": .string(snap.state.rawValue),
            "rootfs_profile": .string(snap.profile.rawValue),
            "rootfs_ver": .string(snap.rootfsVersion ?? ""),
            "ram_mb": .from(snap.ramMB),
            "memory_cap_mb": .from(snap.memoryCapMB),
            "boot_ms": .from((bootMs * 10.0).rounded() / 10.0),
        ]))
    }

    // MARK: - 3. kernel_exec

    private func runKernelExec(_ args: [String: UnkernelMcpJSONValue]) async throws -> UnkernelMcpToolCallResult {
        guard let cmd = args["cmd"]?.stringValue, !cmd.isEmpty, cmd.count <= 8000 else {
            return .error("kernel_exec: 'cmd' must be a non-empty string (1..8000 chars)")
        }
        let cwd = args["cwd"]?.stringValue
        var env: [String: String]?
        if let envObj = args["env"]?.objectValue {
            var mapped: [String: String] = [:]
            for (k, v) in envObj {
                guard let str = v.stringValue else {
                    return .error("kernel_exec: env['\(k)'] must be a string")
                }
                mapped[k] = str
            }
            env = mapped
        }
        let timeoutS = args["timeout_s"]?.intValue ?? 60
        guard (1...120).contains(timeoutS) else {
            return .error("kernel_exec: timeout_s must be between 1 and 120")
        }
        let maxBytes = args["max_bytes"]?.intValue ?? 262_144
        guard (1024...262_144).contains(maxBytes) else {
            return .error("kernel_exec: max_bytes must be between 1024 and 262144")
        }

        // UnkernelEngine.exec records an UnkernelActivityEvent with caller: .localMCP and tool: "kernel_exec".
        let result = try await engine.exec(
            cmd,
            cwd: cwd,
            env: env,
            timeoutMs: timeoutS * 1000,
            caller: .localMCP,
            tool: "kernel_exec"
        )

        let (stdout, stdoutCut) = Self.clampUTF8(result.stdout, maxBytes: maxBytes)
        let (stderr, stderrCut) = Self.clampUTF8(result.stderr, maxBytes: maxBytes)
        let truncated = result.truncated || stdoutCut || stderrCut
        let snap = await engine.currentSnapshot()

        return .success(.object([
            "code": .from(result.exitCode),
            "stdout": .string(stdout),
            "stderr": .string(stderr),
            "timed_out": .bool(result.timedOut),
            "ms": .from(result.elapsedMs),
            "truncated": .bool(truncated),
            "ram_mb": snap.ramMB > 0 ? .from(snap.ramMB) : .null,
        ]))
    }

    // MARK: - 4. kernel_pty_open

    private func runKernelPTYOpen(_ args: [String: UnkernelMcpJSONValue]) async throws -> UnkernelMcpToolCallResult {
        let name = args["name"]?.stringValue
        let shell = args["shell"]?.stringValue ?? "/bin/sh"
        let cwd = args["cwd"]?.stringValue ?? "/mnt/io"
        let cols = args["cols"]?.intValue ?? 80
        let rows = args["rows"]?.intValue ?? 24

        guard (20...300).contains(cols) else {
            return .error("kernel_pty_open: cols must be between 20 and 300")
        }
        guard (5...120).contains(rows) else {
            return .error("kernel_pty_open: rows must be between 5 and 120")
        }

        // origin: .localMCP marks this PTY for Terminal UI highlighting and records a .localMCP activity event.
        let info = try await engine.openPTY(
            name: name,
            shell: shell,
            cwd: cwd,
            cols: cols,
            rows: rows,
            origin: .localMCP
        )

        return .success(.object([
            "session_id": .string(info.id),
            "name": .string(info.name),
            "cols": .from(info.cols),
            "rows": .from(info.rows),
        ]))
    }

    // MARK: - 5. kernel_pty_write

    private func runKernelPTYWrite(_ args: [String: UnkernelMcpJSONValue]) async throws -> UnkernelMcpToolCallResult {
        guard let sessionId = args["session_id"]?.stringValue, !sessionId.isEmpty else {
            return .error("kernel_pty_write: 'session_id' is required")
        }
        let dataText = args["data"]?.stringValue
        let enter = args["enter"]?.boolValue ?? false
        let signalRaw = args["signal"]?.stringValue

        let startedAt = now()
        var summaryParts: [String] = []

        if let signalRaw {
            guard let sig = UnkernelPTYSignal(rawValue: signalRaw.uppercased()) else {
                return .error("kernel_pty_write: invalid signal '\(signalRaw)' (expected SIGINT, SIGTERM, or EOF)")
            }
            try await engine.signalPTY(sessionId: sessionId, signal: sig)
            summaryParts.append("signal=\(sig.rawValue)")
        }

        if dataText != nil || enter {
            let payload = (dataText ?? "") + (enter ? "\n" : "")
            if !payload.isEmpty {
                try await engine.writePTY(sessionId: sessionId, text: payload)
                summaryParts.append("bytes=\(payload.utf8.count)")
            }
        }

        let currentSeq: UInt64
        if let read = try? await engine.readPTY(sessionId: sessionId, sinceSeq: UInt64.max) {
            currentSeq = read.nextSeq
        } else {
            currentSeq = 0
        }

        let cmdSummary = summaryParts.isEmpty ? "\(sessionId)" : "\(sessionId) (\(summaryParts.joined(separator: ", ")))"
        await engine.recordActivity(UnkernelActivityEvent(
            caller: .localMCP,
            tool: "kernel_pty_write",
            command: cmdSummary,
            startedAt: startedAt,
            elapsedMs: 0,
            exitCode: 0,
            stdoutTail: dataText.map { String($0.prefix(200)) } ?? "",
            stderrTail: "",
            running: false
        ))

        return .success(.object([
            "ok": .bool(true),
            "seq": .from(currentSeq),
        ]))
    }

    // MARK: - 6. kernel_pty_read

    private func runKernelPTYRead(_ args: [String: UnkernelMcpJSONValue]) async throws -> UnkernelMcpToolCallResult {
        guard let sessionId = args["session_id"]?.stringValue, !sessionId.isEmpty else {
            return .error("kernel_pty_read: 'session_id' is required")
        }
        let sinceSeqRaw = args["since_seq"]?.int64Value ?? 0
        guard sinceSeqRaw >= 0 else {
            return .error("kernel_pty_read: since_seq must be >= 0")
        }
        let sinceSeq = UInt64(sinceSeqRaw)

        let waitMs = args["wait_ms"]?.intValue ?? 0
        guard (0...5000).contains(waitMs) else {
            return .error("kernel_pty_read: wait_ms must be between 0 and 5000")
        }
        let stripAnsi = args["strip_ansi"]?.boolValue ?? true

        var read = try await engine.readPTY(sessionId: sessionId, sinceSeq: sinceSeq)
        if read.data.isEmpty && !read.exited && waitMs > 0 {
            let deadline = ContinuousClock.now + .milliseconds(waitMs)
            while read.data.isEmpty && !read.exited {
                let remaining = deadline - ContinuousClock.now
                if remaining <= .zero { break }
                let step = remaining < .milliseconds(25) ? remaining : .milliseconds(25)
                try await Task.sleep(for: step)
                if await engine.currentSnapshot().mcpPaused {
                    throw UnkernelError.mcpPaused
                }
                read = try await engine.readPTY(sessionId: sessionId, sinceSeq: sinceSeq)
            }
        }

        let outputText = stripAnsi ? read.strippedText : read.text
        return .success(.object([
            "seq": .from(read.nextSeq),
            "text": .string(outputText),
            "exited": .bool(read.exited),
            "exit_code": .optionalInt32(read.exitCode),
        ]))
    }

    // MARK: - 7. kernel_pty_close

    private func runKernelPTYClose(_ args: [String: UnkernelMcpJSONValue]) async throws -> UnkernelMcpToolCallResult {
        guard let sessionId = args["session_id"]?.stringValue, !sessionId.isEmpty else {
            return .error("kernel_pty_close: 'session_id' is required")
        }
        let startedAt = now()
        let priorExitCode = await engine.currentSnapshot().activePTYs
            .first(where: { $0.id == sessionId })?.exitCode

        try await engine.closePTY(sessionId: sessionId)

        await engine.recordActivity(UnkernelActivityEvent(
            caller: .localMCP,
            tool: "kernel_pty_close",
            command: sessionId,
            startedAt: startedAt,
            elapsedMs: 0,
            exitCode: priorExitCode ?? 0,
            stdoutTail: "Closed PTY \(sessionId)",
            stderrTail: "",
            running: false
        ))

        return .success(.object([
            "closed": .bool(true),
            "exit_code": .optionalInt32(priorExitCode),
        ]))
    }

    // MARK: - 8. kernel_fs_list

    private func runKernelFSList(_ args: [String: UnkernelMcpJSONValue]) async throws -> UnkernelMcpToolCallResult {
        let rawPath = args["path"]?.stringValue ?? "/mnt/io"
        let maxEntries = args["max_entries"]?.intValue ?? 200
        guard (1...500).contains(maxEntries) else {
            return .error("kernel_fs_list: max_entries must be between 1 and 500")
        }

        let jailed = try Self.resolveJailedPath(rawPath, allowReadOnly: true)
        let entries = try await engine.listFiles(mount: jailed.mount, path: jailed.relativePath)
        let limited = entries.prefix(maxEntries).map { entry -> UnkernelMcpJSONValue in
            let kind = entry.isDirectory ? "dir" : (entry.isSymlink ? "symlink" : "file")
            let mtimeMs = entry.modifiedAt.map { Int64(($0.timeIntervalSince1970 * 1000).rounded()) }
            let modeStr = String(format: "0%o", entry.mode)
            return .object([
                "name": .string(entry.name),
                "kind": .string(kind),
                "bytes": .from(entry.size),
                "mtime": .optionalInt64(mtimeMs),
                "mode": .string(modeStr),
            ])
        }

        return .success(.object([
            "path": .string(jailed.canonicalGuestPath),
            "entries": .array(Array(limited)),
        ]))
    }

    // MARK: - 9. kernel_fs_read

    private func runKernelFSRead(_ args: [String: UnkernelMcpJSONValue]) async throws -> UnkernelMcpToolCallResult {
        guard let rawPath = args["path"]?.stringValue, !rawPath.isEmpty else {
            return .error("kernel_fs_read: 'path' is required")
        }
        let offsetRaw = args["offset"]?.int64Value ?? 0
        guard offsetRaw >= 0 else {
            return .error("kernel_fs_read: offset must be >= 0")
        }
        let maxBytes = args["max_bytes"]?.intValue ?? 65_536
        guard (1...262_144).contains(maxBytes) else {
            return .error("kernel_fs_read: max_bytes must be between 1 and 262144")
        }
        let encoding = args["encoding"]?.stringValue ?? "utf8"
        guard encoding == "utf8" || encoding == "base64" else {
            return .error("kernel_fs_read: encoding must be 'utf8' or 'base64'")
        }

        let jailed = try Self.resolveJailedPath(rawPath, allowReadOnly: true)
        let result = try await engine.readFile(
            mount: jailed.mount,
            path: jailed.relativePath,
            offset: UInt64(offsetRaw),
            maxBytes: maxBytes
        )

        let content = encoding == "base64"
            ? result.data.base64EncodedString()
            : String(decoding: result.data, as: UTF8.self)

        return .success(.object([
            "path": .string(jailed.canonicalGuestPath),
            "bytes": .from(result.data.count),
            "total_bytes": .from(result.totalSize),
            "eof": .bool(result.eof),
            "content": .string(content),
        ]))
    }

    // MARK: - 10. kernel_fs_write

    private func runKernelFSWrite(_ args: [String: UnkernelMcpJSONValue]) async throws -> UnkernelMcpToolCallResult {
        guard let rawPath = args["path"]?.stringValue, !rawPath.isEmpty else {
            return .error("kernel_fs_write: 'path' is required")
        }
        guard let content = args["content"]?.stringValue else {
            return .error("kernel_fs_write: 'content' is required")
        }
        let encoding = args["encoding"]?.stringValue ?? "utf8"
        guard encoding == "utf8" || encoding == "base64" else {
            return .error("kernel_fs_write: encoding must be 'utf8' or 'base64'")
        }
        let append = args["append"]?.boolValue ?? false

        var parsedMode: Int?
        if let modeStr = args["mode"]?.stringValue {
            switch modeStr {
            case "0644": parsedMode = 0o644
            case "0755": parsedMode = 0o755
            default:
                return .error("kernel_fs_write: mode must be '0644' or '0755'")
            }
        }

        // Strictly jailed to /mnt/io RW.
        let jailed = try Self.resolveJailedPath(rawPath, allowReadOnly: false)

        let payload: Data
        if encoding == "base64" {
            guard let decoded = Data(base64Encoded: content) else {
                return .error("kernel_fs_write: invalid base64 content")
            }
            payload = decoded
        } else {
            payload = Data(content.utf8)
        }

        let startedAt = now()
        let writeResp = try await engine.writeFile(
            path: jailed.relativePath,
            data: payload,
            append: append,
            mode: parsedMode
        )

        await engine.recordActivity(UnkernelActivityEvent(
            caller: .localMCP,
            tool: "kernel_fs_write",
            command: jailed.canonicalGuestPath,
            startedAt: startedAt,
            elapsedMs: 0,
            exitCode: 0,
            stdoutTail: "Wrote \(writeResp.written) bytes (total \(writeResp.size) bytes)",
            stderrTail: "",
            running: false
        ))

        return .success(.object([
            "path": .string(jailed.canonicalGuestPath),
            "bytes_written": .from(writeResp.written),
        ]))
    }

    // MARK: - 11. kernel_media_fetch

    private func runKernelMediaFetch(_ args: [String: UnkernelMcpJSONValue]) async throws -> UnkernelMcpToolCallResult {
        guard let urlString = args["url"]?.stringValue,
              !urlString.isEmpty,
              urlString.count <= 2048,
              let parsedURL = URL(string: urlString),
              let scheme = parsedURL.scheme?.lowercased(),
              scheme == "http" || scheme == "https"
        else {
            return .error("kernel_media_fetch: 'url' must be a valid http(s) URL (1..2048 chars)")
        }

        let requestedEngine = args["engine"]?.stringValue ?? "auto"
        guard requestedEngine == "auto" || requestedEngine == "cobalt" || requestedEngine == "ytdlp" else {
            return .error("kernel_media_fetch: engine must be 'auto', 'cobalt', or 'ytdlp'")
        }

        let outputName: String
        if let rawName = args["output_name"]?.stringValue {
            guard Self.isSafeOutputFilename(rawName) else {
                return .error("kernel_media_fetch: invalid output_name '\(rawName)'")
            }
            outputName = rawName
        } else {
            let shortId = String(UUID().uuidString.prefix(8)).lowercased()
            outputName = "media-\(shortId).mp4"
        }

        let startedAt = now()
        let startInstant = ContinuousClock.now

        // 1. Ensure the requested service is running inside the VM.
        let serviceStatus: UnkernelServiceStatus
        var resolvedEngine = requestedEngine
        switch requestedEngine {
        case "ytdlp":
            _ = try await engine.ensureService(.ytdlp)
            if let helperStatus = try? await engine.ensureService(.helper) {
                serviceStatus = helperStatus
            } else {
                serviceStatus = await engine.currentSnapshot().services
            }
        case "cobalt":
            serviceStatus = try await engine.ensureService(.helper)
        default:
            if let helperStatus = try? await engine.ensureService(.helper) {
                serviceStatus = helperStatus
                resolvedEngine = "cobalt"
            } else {
                serviceStatus = try await engine.ensureService(.ytdlp)
                resolvedEngine = "ytdlp"
            }
        }

        let helperPort = serviceStatus.port(for: .helper) ?? serviceStatus.helperPort ?? 8787

        // 2. Ask the guest helper to fetch the media over the device's network.
        let requestPayload: UnkernelMcpJSONValue = .object([
            "url": .string(urlString),
            "engine": .string(requestedEngine),
            "output_name": .string(outputName),
            "output_dir": .string("/mnt/io"),
        ])
        let requestBody = try requestPayload.encodeToData()

        let response = try await engine.guestFetch(
            port: helperPort,
            method: "POST",
            path: "/media/fetch",
            headers: ["content-type": "application/json"],
            body: requestBody,
            timeoutMs: 120_000,
            caller: .localMCP
        )

        guard (200..<300).contains(response.status) else {
            let bodyPreview = response.bodyString.map { String($0.prefix(300)) } ?? "HTTP \(response.status)"
            return .error("kernel_media_fetch: guest fetch failed (\(response.status)): \(bodyPreview)")
        }

        // 3. Parse helper response or persist fetched bytes into /mnt/io.
        var relativePath = "/\(outputName)"
        var canonicalPath = "/mnt/io/\(outputName)"
        var ipKind: String? = "local"
        var durationS: Double?
        var width: Int?
        var height: Int?
        var postId: String?
        var publicUrl: String?
        var fileBytes: Int64 = 0

        let contentType = response.headers.first(where: { $0.key.lowercased() == "content-type" })?.value.lowercased() ?? ""
        if contentType.contains("json"),
           let parsed = try? JSONDecoder().decode(UnkernelMcpJSONValue.self, from: response.body),
           let obj = parsed.objectValue
        {
            if let used = obj["engine_used"]?.stringValue, !used.isEmpty {
                resolvedEngine = used
            }
            if let kind = obj["ip_kind"]?.stringValue {
                ipKind = kind
            }
            if let d = obj["duration_s"]?.doubleValue {
                durationS = d
            }
            if let w = obj["width"]?.intValue {
                width = w
            }
            if let h = obj["height"]?.intValue {
                height = h
            }
            if let pid = obj["post_id"]?.stringValue {
                postId = pid
            }
            if let purl = obj["public_url"]?.stringValue {
                publicUrl = purl
            }
            if let returnedPath = obj["path"]?.stringValue,
               let jailed = try? Self.resolveJailedPath(returnedPath, allowReadOnly: false),
               jailed.relativePath != "/"
            {
                relativePath = jailed.relativePath
                canonicalPath = jailed.canonicalGuestPath
            }
            if let b64 = obj["data_base64"]?.stringValue, let rawData = Data(base64Encoded: b64) {
                let written = try await engine.writeFile(path: relativePath, data: rawData)
                fileBytes = written.size
            } else if let existing = try? await engine.nineP.stat(mount: .io, virtualPath: relativePath),
                      existing.type == "file"
            {
                fileBytes = existing.size
            } else if let reportedBytes = obj["bytes"]?.int64Value, reportedBytes > 0 {
                // Ensure the file exists in /mnt/io even when the helper returned metadata-only JSON.
                let written = try await engine.writeFile(path: relativePath, data: response.body)
                fileBytes = max(written.size, reportedBytes)
            } else {
                let written = try await engine.writeFile(path: relativePath, data: response.body)
                fileBytes = written.size
            }
        } else {
            let written = try await engine.writeFile(path: relativePath, data: response.body)
            fileBytes = written.size
        }

        // 4. Probe media metadata via ffprobe when dimensions/duration were not provided by helper.
        if durationS == nil || width == nil || height == nil {
            if let probe = await probeMediaWithFFprobe(guestPath: canonicalPath) {
                if durationS == nil { durationS = probe.durationS }
                if width == nil { width = probe.width }
                if height == nil { height = probe.height }
            }
        }

        let elapsed = ContinuousClock.now - startInstant
        let elapsedMs = max(
            0,
            Int((Double(elapsed.components.seconds) * 1000.0 + Double(elapsed.components.attoseconds) / 1e15).rounded())
        )

        await engine.recordActivity(UnkernelActivityEvent(
            caller: .localMCP,
            tool: "kernel_media_fetch",
            command: "\(resolvedEngine) \(urlString)",
            startedAt: startedAt,
            elapsedMs: elapsedMs,
            exitCode: 0,
            stdoutTail: "Saved \(canonicalPath) (\(fileBytes) bytes)",
            stderrTail: "",
            running: false
        ))

        return .success(.object([
            "engine_used": .string(resolvedEngine),
            "ip_kind": .optionalString(ipKind),
            "path": .string(canonicalPath),
            "bytes": .from(fileBytes),
            "duration_s": .optionalDouble(durationS),
            "width": .optionalInt(width),
            "height": .optionalInt(height),
            "post_id": .optionalString(postId),
            "public_url": .optionalString(publicUrl),
        ]))
    }

    private func probeMediaWithFFprobe(guestPath: String) async -> (durationS: Double?, width: Int?, height: Int?)? {
        let quoted = Self.shellSingleQuote(guestPath)
        let cmd = "ffprobe -v quiet -print_format json -show_format -show_streams \(quoted)"
        guard let execRes = try? await engine.exec(
            cmd,
            timeoutMs: 15_000,
            caller: .localMCP,
            tool: "kernel_media_probe"
        ),
            execRes.exitCode == 0,
            let data = execRes.stdout.data(using: .utf8),
            let parsed = try? JSONDecoder().decode(UnkernelMcpJSONValue.self, from: data),
            let root = parsed.objectValue
        else {
            return nil
        }

        var durationS: Double?
        if let durStr = root["format"]?["duration"]?.stringValue, let parsedDur = Double(durStr), parsedDur.isFinite {
            durationS = parsedDur
        } else if let durNum = root["format"]?["duration"]?.doubleValue, durNum.isFinite {
            durationS = durNum
        }

        var width: Int?
        var height: Int?
        if let streams = root["streams"]?.arrayValue {
            for stream in streams {
                if let w = stream["width"]?.intValue, let h = stream["height"]?.intValue, w > 0, h > 0 {
                    width = w
                    height = h
                    break
                }
            }
        }
        return (durationS, width, height)
    }

    // MARK: - 12. kernel_smokeTest (+ alias kernel_smoke_test)

    private func runKernelSmokeTest(_ args: [String: UnkernelMcpJSONValue]) async throws -> UnkernelMcpToolCallResult {
        let iterations = args["iterations"]?.intValue ?? 5
        guard (1...5).contains(iterations) else {
            return .error("kernel_smokeTest: iterations must be between 1 and 5")
        }

        let startedAt = now()
        let startInstant = ContinuousClock.now
        let report = try await engine.runSmokeTest(iterations: iterations)
        let elapsed = ContinuousClock.now - startInstant
        let elapsedMs = max(
            0,
            Int((Double(elapsed.components.seconds) * 1000.0 + Double(elapsed.components.attoseconds) / 1e15).rounded())
        )

        let snap = await engine.currentSnapshot()
        let peakRamMB = report.memoryMiB ?? snap.ramMB
        let ceilingMB = snap.jetsamLimitMB ?? snap.memoryCapMB
        let jetsamMarginMB = max(0, ceilingMB - peakRamMB)

        await engine.recordActivity(UnkernelActivityEvent(
            caller: .localMCP,
            tool: "kernel_smokeTest",
            command: "smokeTest iterations=\(iterations)",
            startedAt: startedAt,
            elapsedMs: elapsedMs,
            exitCode: report.ok ? 0 : 1,
            stdoutTail: report.ok ? "PASS jit=\(Int(report.jitMips ?? 0))MIPS ram=\(peakRamMB)MB" : (report.error ?? "FAIL"),
            stderrTail: report.ok ? "" : (report.error ?? ""),
            running: false
        ))

        return .success(.object([
            "pass": .bool(report.ok),
            "jspi_ok": .bool(report.jspiOk),
            "secure_context": .bool(report.isSecureContext),
            "cross_origin_isolated": .bool(report.crossOriginIsolated),
            "jit_mips": .from(report.jitMips ?? 0),
            "wisp_tls_ok": .bool(report.wispOk ?? false),
            "pipe3_ok": .bool(report.ninePOk ?? false),
            "jit_gc": .bool(report.gcOk ?? false),
            "peak_ram_mb": .from(peakRamMB),
            "jetsam_margin_mb": .from(jetsamMarginMB),
        ]))
    }

    // MARK: - MCP Resources

    private func handleResourcesList(id: UnkernelMcpRequestID) async -> UnkernelMcpRPCResponse {
        var resources = UnkernelMcpProtocol.staticResources.map { $0.toJSONValue() }
        let snap = await engine.currentSnapshot()
        for pty in snap.activePTYs {
            let def = UnkernelMcpResourceDefinition(
                uri: "kernel://pty/\(pty.id)/scrollback",
                name: "pty-\(pty.name)-scrollback",
                description: "Scrollback buffer for PTY session \(pty.id) (\(pty.name)).",
                mimeType: "text/plain"
            )
            resources.append(def.toJSONValue())
        }
        return UnkernelMcpRPCResponse(id: id, result: .object(["resources": .array(resources)]))
    }

    private static func telemetryResourceKind(_ uri: String?) -> String {
        guard let uri else { return "unknown" }
        if uri == "kernel://status" { return "status" }
        if uri.hasPrefix("kernel://pty/"), uri.hasSuffix("/scrollback") { return "pty_scrollback" }
        if uri.hasPrefix("kernel://files/") { return "files" }
        return "unknown"
    }

    private func emitResourceReadTelemetry(
        kind: String,
        ok: Bool,
        startedAt: ContinuousClock.Instant,
        errorCode: String? = nil
    ) {
        var values: [String: TelemetryValue] = [
            "event": .string("resource_read"),
            "transport": .string("local_http"),
            "resource_kind": .string(kind),
            "ok": .bool(ok),
            "ms": .int(UnkernelTelemetry.elapsedMs(since: startedAt)),
        ]
        if let errorCode {
            values["error_code"] = .string(errorCode)
        }
        UnkernelTelemetry.capture("unkernel_mcp", values)
    }

    private func handleResourceRead(id: UnkernelMcpRequestID, params: UnkernelMcpJSONValue?) async -> UnkernelMcpRPCResponse {
        let startedAt = ContinuousClock.now
        let rawURI = params?["uri"]?.stringValue
        let kind = Self.telemetryResourceKind(rawURI)

        if await engine.currentSnapshot().mcpPaused {
            emitResourceReadTelemetry(kind: kind, ok: false, startedAt: startedAt, errorCode: "mcp_paused")
            return UnkernelMcpRPCResponse(id: id, error: .mcpPaused)
        }

        guard let uri = rawURI, !uri.isEmpty else {
            emitResourceReadTelemetry(kind: "unknown", ok: false, startedAt: startedAt, errorCode: "invalid_params")
            return UnkernelMcpRPCResponse(
                id: id,
                error: UnkernelMcpRPCError(
                    code: UnkernelMcpRPCError.invalidParamsCode,
                    message: "Missing required resource uri"
                )
            )
        }

        if uri == "kernel://status" {
            let statusJSON = await buildStatusJSON().encodeToString(sortedKeys: true)
            emitResourceReadTelemetry(kind: "status", ok: true, startedAt: startedAt)
            return UnkernelMcpRPCResponse(
                id: id,
                result: .object([
                    "contents": .array([
                        .object([
                            "uri": .string(uri),
                            "mimeType": .string("application/json"),
                            "text": .string(statusJSON),
                        ]),
                    ]),
                ])
            )
        }

        if uri.hasPrefix("kernel://pty/"), uri.hasSuffix("/scrollback") {
            let body = uri.dropFirst("kernel://pty/".count).dropLast("/scrollback".count)
            let sessionId = String(body)
            guard !sessionId.isEmpty, !sessionId.contains("/") else {
                emitResourceReadTelemetry(kind: "pty_scrollback", ok: false, startedAt: startedAt, errorCode: "invalid_params")
                return UnkernelMcpRPCResponse(
                    id: id,
                    error: UnkernelMcpRPCError(
                        code: UnkernelMcpRPCError.invalidParamsCode,
                        message: "Invalid PTY scrollback URI: \(uri)"
                    )
                )
            }
            do {
                let read = try await engine.readPTY(sessionId: sessionId, sinceSeq: 0)
                emitResourceReadTelemetry(kind: "pty_scrollback", ok: true, startedAt: startedAt)
                return UnkernelMcpRPCResponse(
                    id: id,
                    result: .object([
                        "contents": .array([
                            .object([
                                "uri": .string(uri),
                                "mimeType": .string("text/plain"),
                                "text": .string(read.strippedText),
                            ]),
                        ]),
                    ])
                )
            } catch {
                emitResourceReadTelemetry(kind: "pty_scrollback", ok: false, startedAt: startedAt, errorCode: UnkernelTelemetry.errorCode(error))
                return UnkernelMcpRPCResponse(
                    id: id,
                    error: UnkernelMcpRPCError(
                        code: UnkernelMcpRPCError.resourceNotFoundCode,
                        message: "Resource not found: \(uri)"
                    )
                )
            }
        }

        if uri.hasPrefix("kernel://files/") {
            let rawSuffix = String(uri.dropFirst("kernel://files/".count))
            guard let decoded = rawSuffix.removingPercentEncoding else {
                emitResourceReadTelemetry(kind: "files", ok: false, startedAt: startedAt, errorCode: "invalid_params")
                return UnkernelMcpRPCResponse(
                    id: id,
                    error: UnkernelMcpRPCError(
                        code: UnkernelMcpRPCError.invalidParamsCode,
                        message: "Invalid percent-encoding in URI: \(uri)"
                    )
                )
            }
            let normalizedCandidate = decoded.hasPrefix("/") ? decoded : "/\(decoded)"
            let jailed: UnkernelMcpJailedPath
            do {
                jailed = try Self.resolveJailedPath(normalizedCandidate, allowReadOnly: true)
            } catch {
                emitResourceReadTelemetry(kind: "files", ok: false, startedAt: startedAt, errorCode: UnkernelTelemetry.errorCode(error))
                return UnkernelMcpRPCResponse(
                    id: id,
                    error: UnkernelMcpRPCError(
                        code: UnkernelMcpRPCError.invalidParamsCode,
                        message: error.localizedDescription
                    )
                )
            }

            do {
                let st = try await engine.nineP.stat(mount: jailed.mount, virtualPath: jailed.relativePath)
                if st.type == "dir" {
                    let entries = try await engine.listFiles(mount: jailed.mount, path: jailed.relativePath)
                    let payload: UnkernelMcpJSONValue = .object([
                        "path": .string(jailed.canonicalGuestPath),
                        "entries": .array(entries.map { entry in
                            .object([
                                "name": .string(entry.name),
                                "kind": .string(entry.isDirectory ? "dir" : (entry.isSymlink ? "symlink" : "file")),
                                "bytes": .from(entry.size),
                            ])
                        }),
                    ])
                    emitResourceReadTelemetry(kind: "files", ok: true, startedAt: startedAt)
                    return UnkernelMcpRPCResponse(
                        id: id,
                        result: .object([
                            "contents": .array([
                                .object([
                                    "uri": .string(uri),
                                    "mimeType": .string("application/json"),
                                    "text": .string(payload.encodeToString(sortedKeys: true)),
                                ]),
                            ]),
                        ])
                    )
                }

                let read = try await engine.readFile(
                    mount: jailed.mount,
                    path: jailed.relativePath,
                    offset: 0,
                    maxBytes: 256 * 1024
                )
                emitResourceReadTelemetry(kind: "files", ok: true, startedAt: startedAt)
                if let text = String(data: read.data, encoding: .utf8), !text.contains("\0") {
                    return UnkernelMcpRPCResponse(
                        id: id,
                        result: .object([
                            "contents": .array([
                                .object([
                                    "uri": .string(uri),
                                    "mimeType": .string("text/plain"),
                                    "text": .string(text),
                                ]),
                            ]),
                        ])
                    )
                } else {
                    return UnkernelMcpRPCResponse(
                        id: id,
                        result: .object([
                            "contents": .array([
                                .object([
                                    "uri": .string(uri),
                                    "mimeType": .string("application/octet-stream"),
                                    "blob": .string(read.data.base64EncodedString()),
                                ]),
                            ]),
                        ])
                    )
                }
            } catch {
                emitResourceReadTelemetry(kind: "files", ok: false, startedAt: startedAt, errorCode: UnkernelTelemetry.errorCode(error))
                return UnkernelMcpRPCResponse(
                    id: id,
                    error: UnkernelMcpRPCError(
                        code: UnkernelMcpRPCError.resourceNotFoundCode,
                        message: "Resource not found: \(uri)"
                    )
                )
            }
        }

        emitResourceReadTelemetry(kind: "unknown", ok: false, startedAt: startedAt, errorCode: "resource_not_found")
        return UnkernelMcpRPCResponse(
            id: id,
            error: UnkernelMcpRPCError(
                code: UnkernelMcpRPCError.resourceNotFoundCode,
                message: "Unknown resource URI: \(uri)"
            )
        )
    }

    // MARK: - Path Jail & Helpers

    /// Strictly validates that `rawPath` lies inside `/mnt/io` (or `/workspace` alias) or `/mnt/library`.
    /// Rejects any `..`, `.`, null byte, backslash, or unjailed path.
    public nonisolated static func resolveJailedPath(
        _ rawPath: String,
        allowReadOnly: Bool
    ) throws -> UnkernelMcpJailedPath {
        guard !rawPath.isEmpty, !rawPath.contains("\0"), !rawPath.contains("\\") else {
            throw UnkernelError.pathTraversal(rawPath)
        }
        guard rawPath.hasPrefix("/") else {
            throw UnkernelError.pathTraversal(rawPath)
        }

        let rawSegments = rawPath.split(separator: "/", omittingEmptySubsequences: false)
        var segments: [String] = []
        for seg in rawSegments {
            if seg.isEmpty { continue }
            if seg == "." || seg == ".." {
                throw UnkernelError.pathTraversal(rawPath)
            }
            segments.append(String(seg))
        }

        let mount: UnkernelMount
        let rest: ArraySlice<String>

        if segments.count >= 2, segments[0] == "mnt", segments[1] == "io" {
            mount = .io
            rest = segments.dropFirst(2)
        } else if segments.count >= 1, segments[0] == "workspace" {
            mount = .io
            rest = segments.dropFirst(1)
        } else if segments.count >= 2, segments[0] == "mnt", segments[1] == "library" {
            mount = .library
            rest = segments.dropFirst(2)
        } else {
            throw UnkernelError.pathTraversal(rawPath)
        }

        if !allowReadOnly && mount.isReadOnly {
            throw UnkernelError.readOnlyMount(rawPath)
        }

        let relative = rest.isEmpty ? "/" : "/" + rest.joined(separator: "/")
        let canonical = rest.isEmpty ? mount.guestPath : "\(mount.guestPath)/\(rest.joined(separator: "/"))"
        return UnkernelMcpJailedPath(mount: mount, relativePath: relative, canonicalGuestPath: canonical)
    }

    private nonisolated static func isSafeOutputFilename(_ name: String) -> Bool {
        guard !name.isEmpty, name.count <= 200 else { return false }
        guard !name.contains("/"),
              !name.contains("\\"),
              !name.contains("\0"),
              name != ".",
              name != "..",
              !name.contains("..")
        else {
            return false
        }
        return true
    }

    private nonisolated static func clampUTF8(_ string: String, maxBytes: Int) -> (String, Bool) {
        let utf8 = Array(string.utf8)
        guard utf8.count > maxBytes else {
            return (string, false)
        }
        let prefix = Array(utf8.prefix(maxBytes))
        return (String(decoding: prefix, as: UTF8.self), true)
    }

    private nonisolated static func shellSingleQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private nonisolated static var currentPlatform: String {
        #if os(macOS)
        "macos"
        #elseif os(iOS)
        "ios"
        #else
        "apple"
        #endif
    }

    private nonisolated static func defaultDeviceName() -> String {
        #if os(macOS)
        return ProcessInfo.processInfo.hostName
        #else
        return "Cobalt Device"
        #endif
    }
}
