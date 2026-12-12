import Foundation

/// Asynchronous runtime events pushed up from the underlying VM host (live WebKit or preview double).
public enum UnkernelRuntimeEvent: Sendable, Equatable {
    case ready
    case ptyData(sessionId: String, data: Data)
    case ptyExit(sessionId: String, exitCode: Int32)
    case acpMessage(sessionId: String, line: String)
    case acpStderr(sessionId: String, line: String)
    case acpExit(sessionId: String, exitCode: Int32)
    case stats(jit: UnkernelJITStats, ramMB: Int, services: UnkernelServiceStatus?)
    case webContentTerminated(reason: String)
    case vmExit(code: Int32?, reason: String)
}

/// Rule 6 wrapper protocol isolating the WebKit + loopback JS bridge from `UnkernelEngine`, UI previews, and unit tests.
public protocol UnkernelRuntime: Sendable {
    /// Stream of runtime events (`ready`, `ptyData`, `ptyExit`, `acpMessage`, `acpStderr`, `acpExit`, `stats`, `webContentTerminated`).
    var events: AsyncStream<UnkernelRuntimeEvent> { get }

    /// Underlying loopback server when backed by a live local HTTP/WS bridge (`nil` for zero-WebView previews).
    var loopbackServer: UnkernelLoopbackServer? { get }

    /// True when booting requires a real `.erofs` rootfs image file on disk before launching WebKit.
    var requiresInstalledRootfsImage: Bool { get }

    /// Current bound `127.0.0.1` loopback port, if active.
    func loopbackPort() async -> UInt16?

    /// Probes WebKit/JSPI capability flags.
    func checkSupport() async throws -> UnkernelSupportReport

    /// Boots the guest Linux VM with the requested options.
    func boot(_ options: UnkernelBootOptions) async throws -> UnkernelBootResult

    /// Executes a non-interactive shell command inside the guest.
    func exec(
        command: String,
        cwd: String?,
        env: [String: String]?,
        timeoutMs: Int?
    ) async throws -> UnkernelExecResult

    /// Opens an interactive PTY session inside the guest.
    func ptyOpen(
        name: String,
        shell: String,
        cwd: String,
        cols: Int,
        rows: Int,
        env: [String: String]?,
        origin: UnkernelCaller
    ) async throws -> UnkernelPTYInfo

    /// Writes raw bytes to an open PTY session.
    func ptyWrite(sessionId: String, data: Data) async throws

    /// Resizes an open PTY session.
    func ptyResize(sessionId: String, cols: Int, rows: Int) async throws

    /// Closes an open PTY session.
    func ptyClose(sessionId: String) async throws

    /// Opens a non-PTY ACP stdio pipe process inside the guest (defaults to `/usr/local/bin/fx acp`).
    func acpOpen(
        sessionId: String,
        cmd: String,
        args: [String],
        cwd: String,
        env: [String: String]?
    ) async throws -> UnkernelACPSessionInfo

    /// Writes a single NDJSON line to an open ACP process's stdin.
    func acpSend(sessionId: String, line: String) async throws

    /// Closes an open ACP process cleanly.
    func acpClose(sessionId: String) async throws

    /// Sends an HTTP request to a guest-local TCP service port.
    func guestFetch(
        port: UInt16,
        method: String,
        path: String,
        headers: [String: String],
        body: Data?,
        timeoutMs: Int?
    ) async throws -> UnkernelGuestHTTPResponse

    /// Fetches current JIT, RAM, and guest service telemetry.
    func stats() async throws -> (jit: UnkernelJITStats, ramMB: Int, services: UnkernelServiceStatus)

    /// Runs the on-device self-test / smoke suite.
    func smokeTest(imageName: String?, iterations: Int) async throws -> UnkernelSmokeReport

    /// Shuts down the guest VM and releases its host WebContent process / memory.
    func shutdown() async

    /// Shuts down the guest VM; when `graceful == false`, tears down immediately without waiting on guest RPC.
    func shutdown(graceful: Bool) async
}

public extension UnkernelRuntime {
    var requiresInstalledRootfsImage: Bool {
        loopbackServer != nil
    }

    func shutdown(graceful: Bool) async {
        await shutdown()
    }
}

// MARK: - Preview & Test Double (Zero WebView, Deterministic)

/// Deterministic, zero-WebView `UnkernelRuntime` implementation for SwiftUI previews and `swift test`.
public actor PreviewUnkernelRuntime: UnkernelRuntime {
    public typealias ExecHandler = @Sendable (String, String?, [String: String]?, Int?) async throws -> UnkernelExecResult
    public typealias GuestFetchHandler = @Sendable (UInt16, String, String, [String: String], Data?) async throws -> UnkernelGuestHTTPResponse
    public typealias ACPSendHandler = @Sendable (String, String) async throws -> Void

    private struct PreviewACPSession {
        var pid: Int
        var acpSessionId: String
        var pendingPromptRequestID: AnySendableJSONID?
        var pendingPermissionRequestID: String?
        var pendingToolCallID: String?
        var promptSeq: Int = 0
    }

    private enum AnySendableJSONID: Sendable, Equatable {
        case int(Int)
        case string(String)

        var jsonObject: Any {
            switch self {
            case let .int(v): v
            case let .string(v): v
            }
        }

        var stringKey: String {
            switch self {
            case let .int(v): String(v)
            case let .string(v): v
            }
        }

        static func parse(_ raw: Any?) -> AnySendableJSONID? {
            if let s = raw as? String { return .string(s) }
            if let n = raw as? NSNumber {
                if CFGetTypeID(n) == CFBooleanGetTypeID() { return nil }
                return .int(n.intValue)
            }
            return nil
        }
    }

    public nonisolated let events: AsyncStream<UnkernelRuntimeEvent>
    public nonisolated let loopbackServer: UnkernelLoopbackServer?
    public nonisolated let requiresInstalledRootfsImage: Bool

    private let continuation: AsyncStream<UnkernelRuntimeEvent>.Continuation
    private var supported: Bool
    private var simulatedLoopbackPort: UInt16?
    private var simulatedBootMs: Double
    private var simulatedRamMB: Int
    private var simulatedJIT: UnkernelJITStats
    private var simulatedServices: UnkernelServiceStatus
    private var rootfsVersion: String
    private var kernelVersion: String
    private var echoPTYInput: Bool

    private var execHandler: ExecHandler?
    private var guestFetchHandler: GuestFetchHandler?
    private var acpSendHandler: ACPSendHandler?
    private var bootDelay: Duration?

    private var booted = false
    private let ptyInstancePrefix = String(UUID().uuidString.prefix(6).lowercased())
    private var nextPTYSeq = 0
    private var nextACPSeq = 0
    private var ptys: [String: UnkernelPTYInfo] = [:]
    private var acpSessions: [String: PreviewACPSession] = [:]

    // Inspection counters for unit tests
    public private(set) var checkSupportCount = 0
    public private(set) var bootCount = 0
    public private(set) var lastBootOptions: UnkernelBootOptions?
    public private(set) var shutdownCount = 0
    public private(set) var lastShutdownGraceful: Bool?
    public private(set) var execCommands: [String] = []
    public private(set) var ptyWrites: [(sessionId: String, data: Data)] = []
    public private(set) var ptyResizes: [(sessionId: String, cols: Int, rows: Int)] = []
    public private(set) var closedPTYIDs: [String] = []
    public private(set) var acpOpenCalls: [(sessionId: String, cmd: String, args: [String], cwd: String)] = []
    public private(set) var acpOpenEnvs: [String: [String: String]?] = [:]
    public private(set) var acpSentLines: [(sessionId: String, line: String)] = []
    public private(set) var closedACPIDs: [String] = []

    public init(
        supported: Bool = true,
        loopbackPort: UInt16? = 49152,
        loopbackServer: UnkernelLoopbackServer? = nil,
        requiresInstalledRootfsImage: Bool? = nil,
        bootMs: Double = 120,
        ramMB: Int = 184,
        jitStats: UnkernelJITStats = UnkernelJITStats(
            enabled: true,
            compiled: 412,
            live: 128,
            maxLive: 196,
            freed: 284,
            collected: 260,
            retained: 24,
            gcNudges: 2,
            failed: 0,
            refused: 0
        ),
        services: UnkernelServiceStatus = UnkernelServiceStatus(
            helperReady: true,
            helperPort: 8787,
            runningServices: ["helper", "ytdlp", "ffmpeg"],
            servicePorts: ["helper": 8787]
        ),
        rootfsVersion: String = "alpine-cobalt-2026.12",
        kernelVersion: String = "Linux 7.3.0-unkernel aarch64",
        echoPTYInput: Bool = true,
        execHandler: ExecHandler? = nil,
        guestFetchHandler: GuestFetchHandler? = nil
    ) {
        self.supported = supported
        self.simulatedLoopbackPort = loopbackPort
        self.loopbackServer = loopbackServer
        self.requiresInstalledRootfsImage = requiresInstalledRootfsImage ?? (loopbackServer != nil)
        self.simulatedBootMs = bootMs
        self.simulatedRamMB = ramMB
        self.simulatedJIT = jitStats
        self.simulatedServices = services
        self.rootfsVersion = rootfsVersion
        self.kernelVersion = kernelVersion
        self.echoPTYInput = echoPTYInput
        self.execHandler = execHandler
        self.guestFetchHandler = guestFetchHandler
        (events, continuation) = AsyncStream.makeStream(bufferingPolicy: .unbounded)
    }

    public func isBooted() -> Bool { booted }

    public func setExecHandler(_ handler: ExecHandler?) {
        self.execHandler = handler
    }

    public func setGuestFetchHandler(_ handler: GuestFetchHandler?) {
        self.guestFetchHandler = handler
    }

    public func setACPSendHandler(_ handler: ACPSendHandler?) {
        self.acpSendHandler = handler
    }

    public func setBootDelay(_ delay: Duration?) {
        self.bootDelay = delay
    }

    public func loopbackPort() async -> UInt16? {
        if let loopbackServer {
            let p = await loopbackServer.port()
            return p > 0 ? p : nil
        }
        return booted ? simulatedLoopbackPort : nil
    }

    public func checkSupport() async throws -> UnkernelSupportReport {
        checkSupportCount += 1
        return UnkernelSupportReport(
            supported: supported,
            isSecureContext: supported,
            crossOriginIsolated: supported,
            jspi: supported,
            wasm: true,
            sharedArrayBuffer: supported,
            bigInt: true,
            problems: supported ? [] : ["Preview runtime configured as unsupported"]
        )
    }

    public func boot(_ options: UnkernelBootOptions) async throws -> UnkernelBootResult {
        guard supported else {
            throw UnkernelError.unsupported("Preview runtime configured as unsupported")
        }
        if let bootDelay {
            try await Task.sleep(for: bootDelay)
        }
        bootCount += 1
        lastBootOptions = options
        booted = true
        continuation.yield(.ready)
        let result = UnkernelBootResult(
            rootfsVersion: rootfsVersion,
            kernelVersion: kernelVersion,
            cpus: options.cpus,
            memoryMiB: min(options.memoryMiB, max(64, simulatedRamMB)),
            bootMs: simulatedBootMs,
            services: simulatedServices
        )
        continuation.yield(.stats(jit: simulatedJIT, ramMB: simulatedRamMB, services: simulatedServices))
        return result
    }

    public func exec(
        command: String,
        cwd: String?,
        env: [String: String]?,
        timeoutMs: Int?
    ) async throws -> UnkernelExecResult {
        guard booted else { throw UnkernelError.notBooted }
        execCommands.append(command)
        if let execHandler {
            return try await execHandler(command, cwd, env, timeoutMs)
        }
        return UnkernelExecResult(
            exitCode: 0,
            stdout: "preview: \(command)\n",
            stderr: "",
            elapsedMs: 4
        )
    }

    public func ptyOpen(
        name: String,
        shell: String,
        cwd: String,
        cols: Int,
        rows: Int,
        env: [String: String]?,
        origin: UnkernelCaller
    ) async throws -> UnkernelPTYInfo {
        _ = env
        guard booted else { throw UnkernelError.notBooted }
        nextPTYSeq += 1
        let id = "pty-\(ptyInstancePrefix)-\(nextPTYSeq)"
        let info = UnkernelPTYInfo(
            id: id,
            name: name,
            shell: shell,
            cwd: cwd,
            cols: cols,
            rows: rows,
            origin: origin,
            exited: false,
            exitCode: nil
        )
        ptys[id] = info
        let banner = Data("\(name):\(cwd)$ ".utf8)
        continuation.yield(.ptyData(sessionId: id, data: banner))
        return info
    }

    public func ptyWrite(sessionId: String, data: Data) async throws {
        guard booted else { throw UnkernelError.notBooted }
        guard ptys[sessionId] != nil else { throw UnkernelError.ptyNotFound(sessionId) }
        ptyWrites.append((sessionId: sessionId, data: data))
        if echoPTYInput, !data.isEmpty {
            continuation.yield(.ptyData(sessionId: sessionId, data: data))
        }
    }

    public func ptyResize(sessionId: String, cols: Int, rows: Int) async throws {
        guard booted else { throw UnkernelError.notBooted }
        guard var info = ptys[sessionId] else { throw UnkernelError.ptyNotFound(sessionId) }
        info.cols = cols
        info.rows = rows
        ptys[sessionId] = info
        ptyResizes.append((sessionId: sessionId, cols: cols, rows: rows))
    }

    public func ptyClose(sessionId: String) async throws {
        guard ptys.removeValue(forKey: sessionId) != nil else {
            throw UnkernelError.ptyNotFound(sessionId)
        }
        closedPTYIDs.append(sessionId)
        continuation.yield(.ptyExit(sessionId: sessionId, exitCode: 0))
    }

    public func acpOpen(
        sessionId: String,
        cmd: String,
        args: [String],
        cwd: String,
        env: [String: String]?
    ) async throws -> UnkernelACPSessionInfo {
        guard booted else { throw UnkernelError.notBooted }
        nextACPSeq += 1
        let pid = 4200 + nextACPSeq
        let acpSessionId = "acp-preview-\(nextACPSeq)"
        acpSessions[sessionId] = PreviewACPSession(pid: pid, acpSessionId: acpSessionId)
        acpOpenCalls.append((sessionId: sessionId, cmd: cmd, args: args, cwd: cwd))
        acpOpenEnvs[sessionId] = env
        return UnkernelACPSessionInfo(sessionId: sessionId, pid: pid)
    }

    public func acpSend(sessionId: String, line: String) async throws {
        guard booted else { throw UnkernelError.notBooted }
        guard acpSessions[sessionId] != nil else {
            throw UnkernelError.rpcError(code: "ENOENT", message: "Unknown ACP session: \(sessionId)")
        }
        acpSentLines.append((sessionId: sessionId, line: line))
        if let acpSendHandler {
            try await acpSendHandler(sessionId, line)
            return
        }
        handlePreviewACPFrame(sessionId: sessionId, line: line)
    }

    public func acpClose(sessionId: String) async throws {
        if acpSessions.removeValue(forKey: sessionId) != nil {
            closedACPIDs.append(sessionId)
            continuation.yield(.acpExit(sessionId: sessionId, exitCode: 0))
        }
    }

    private func handlePreviewACPFrame(sessionId: String, line: String) {
        guard var session = acpSessions[sessionId],
              let data = line.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return
        }

        let id = AnySendableJSONID.parse(json["id"])
        if let method = json["method"] as? String {
            switch method {
            case "initialize":
                guard let id else { return }
                emitPreviewACPJSON(sessionId: sessionId, [
                    "jsonrpc": "2.0",
                    "id": id.jsonObject,
                    "result": [
                        "protocolVersion": 1,
                        "agentInfo": [
                            "name": "fx",
                            "version": "0.0.20-preview",
                        ],
                        "agentCapabilities": [
                            "loadSession": false,
                        ],
                    ],
                ])

            case "session/new":
                guard let id else { return }
                nextACPSeq += 1
                session.acpSessionId = "acp-preview-\(nextACPSeq)"
                acpSessions[sessionId] = session
                emitPreviewACPJSON(sessionId: sessionId, [
                    "jsonrpc": "2.0",
                    "id": id.jsonObject,
                    "result": [
                        "sessionId": session.acpSessionId,
                    ],
                ])
                emitPreviewACPJSON(sessionId: sessionId, [
                    "jsonrpc": "2.0",
                    "method": "session/update",
                    "params": [
                        "sessionId": session.acpSessionId,
                        "update": [
                            "sessionUpdate": "available_commands_update",
                            "availableCommands": [
                                ["name": "/ffmpeg", "description": "Transcode or render media"],
                                ["name": "/probe", "description": "Inspect media streams"],
                                ["name": "/yt-dlp", "description": "Download media to /mnt/io"],
                            ],
                        ],
                    ],
                ])

            case "session/prompt":
                guard let id else { return }
                session.promptSeq += 1
                let toolCallId = "tc-preview-\(session.promptSeq)"
                let permId = "perm-preview-\(session.promptSeq)"
                session.pendingPromptRequestID = id
                session.pendingPermissionRequestID = permId
                session.pendingToolCallID = toolCallId
                acpSessions[sessionId] = session

                let acpSid = session.acpSessionId
                let renderCommand = "ffmpeg -y -i /mnt/library/source.mp4 -vf scale=1080:1920 /mnt/io/reel_l14.mp4"

                emitPreviewACPJSON(sessionId: sessionId, [
                    "jsonrpc": "2.0",
                    "method": "session/update",
                    "params": [
                        "sessionId": acpSid,
                        "update": [
                            "sessionUpdate": "plan",
                            "entries": [
                                ["id": "plan-1", "content": "Inspect source clip in /mnt/library", "status": "completed"],
                                ["id": "plan-2", "content": "Render vertical reel to /mnt/io/reel_l14.mp4", "status": "in_progress"],
                                ["id": "plan-3", "content": "Summarize output for library save", "status": "pending"],
                            ],
                        ],
                    ],
                ])
                emitPreviewACPJSON(sessionId: sessionId, [
                    "jsonrpc": "2.0",
                    "method": "session/update",
                    "params": [
                        "sessionId": acpSid,
                        "update": [
                            "sessionUpdate": "agent_thought_chunk",
                            "content": ["type": "text", "text": "Preparing ffmpeg command to render /mnt/io/reel_l14.mp4."],
                        ],
                    ],
                ])
                emitPreviewACPJSON(sessionId: sessionId, [
                    "jsonrpc": "2.0",
                    "method": "session/update",
                    "params": [
                        "sessionId": acpSid,
                        "update": [
                            "sessionUpdate": "tool_call",
                            "toolCallId": toolCallId,
                            "title": "Render vertical reel",
                            "kind": "execute",
                            "status": "pending",
                            "rawInput": ["command": renderCommand],
                        ],
                    ],
                ])
                emitPreviewACPJSON(sessionId: sessionId, [
                    "jsonrpc": "2.0",
                    "id": permId,
                    "method": "session/request_permission",
                    "params": [
                        "sessionId": acpSid,
                        "toolCall": [
                            "toolCallId": toolCallId,
                            "title": "Render vertical reel",
                            "kind": "execute",
                            "rawInput": ["command": renderCommand],
                        ],
                        "options": [
                            ["optionId": "allow_once", "name": "Allow once", "kind": "allow_once"],
                            ["optionId": "allow_always", "name": "Always allow", "kind": "allow_always"],
                            ["optionId": "reject_once", "name": "Reject", "kind": "reject_once"],
                        ],
                    ],
                ])

            case "session/cancel":
                guard let promptId = session.pendingPromptRequestID else { return }
                let acpSid = session.acpSessionId
                if let tcId = session.pendingToolCallID {
                    emitPreviewACPJSON(sessionId: sessionId, [
                        "jsonrpc": "2.0",
                        "method": "session/update",
                        "params": [
                            "sessionId": acpSid,
                            "update": [
                                "sessionUpdate": "tool_call_update",
                                "toolCallId": tcId,
                                "status": "failed",
                                "rawOutput": "Cancelled",
                            ],
                        ],
                    ])
                }
                session.pendingPromptRequestID = nil
                session.pendingPermissionRequestID = nil
                session.pendingToolCallID = nil
                acpSessions[sessionId] = session
                emitPreviewACPJSON(sessionId: sessionId, [
                    "jsonrpc": "2.0",
                    "id": promptId.jsonObject,
                    "result": ["stopReason": "cancelled"],
                ])

            default:
                if let id {
                    emitPreviewACPJSON(sessionId: sessionId, [
                        "jsonrpc": "2.0",
                        "id": id.jsonObject,
                        "error": ["code": -32601, "message": "Method not found: \(method)"],
                    ])
                }
            }
            return
        }

        // Client response to agent->client `session/request_permission`
        if let id,
           let expectedPermID = session.pendingPermissionRequestID,
           id.stringKey == expectedPermID,
           let promptId = session.pendingPromptRequestID
        {
            let acpSid = session.acpSessionId
            let tcId = session.pendingToolCallID ?? "tc-preview-1"
            let result = json["result"] as? [String: Any]
            let outcomeObj = result?["outcome"] as? [String: Any]
            let outcomeKind = (outcomeObj?["outcome"] as? String) ?? "cancelled"
            let optionId = (outcomeObj?["optionId"] as? String) ?? ""
            let approved = outcomeKind == "selected" && !optionId.lowercased().hasPrefix("reject")

            session.pendingPermissionRequestID = nil
            session.pendingPromptRequestID = nil
            session.pendingToolCallID = nil
            acpSessions[sessionId] = session

            if approved {
                emitPreviewACPJSON(sessionId: sessionId, [
                    "jsonrpc": "2.0",
                    "method": "session/update",
                    "params": [
                        "sessionId": acpSid,
                        "update": [
                            "sessionUpdate": "tool_call_update",
                            "toolCallId": tcId,
                            "status": "in_progress",
                            "content": [
                                [
                                    "type": "content",
                                    "content": ["type": "text", "text": "frame=240 fps=60 size=4096kB time=00:00:08.00"],
                                ],
                            ],
                        ],
                    ],
                ])
                emitPreviewACPJSON(sessionId: sessionId, [
                    "jsonrpc": "2.0",
                    "method": "session/update",
                    "params": [
                        "sessionId": acpSid,
                        "update": [
                            "sessionUpdate": "tool_call_update",
                            "toolCallId": tcId,
                            "status": "completed",
                            "rawOutput": "Rendered /mnt/io/reel_l14.mp4 (4.1 MB, 1080x1920, 8.0s)",
                        ],
                    ],
                ])
                emitPreviewACPJSON(sessionId: sessionId, [
                    "jsonrpc": "2.0",
                    "method": "session/update",
                    "params": [
                        "sessionId": acpSid,
                        "update": [
                            "sessionUpdate": "agent_message_chunk",
                            "content": ["type": "text", "text": "Rendered your clip to "],
                        ],
                    ],
                ])
                emitPreviewACPJSON(sessionId: sessionId, [
                    "jsonrpc": "2.0",
                    "method": "session/update",
                    "params": [
                        "sessionId": acpSid,
                        "update": [
                            "sessionUpdate": "agent_message_chunk",
                            "content": ["type": "text", "text": "/mnt/io/reel_l14.mp4 (1080x1920, H.264). Ready to save to library."],
                        ],
                    ],
                ])
                emitPreviewACPJSON(sessionId: sessionId, [
                    "jsonrpc": "2.0",
                    "id": promptId.jsonObject,
                    "result": ["stopReason": "end_turn"],
                ])
            } else {
                emitPreviewACPJSON(sessionId: sessionId, [
                    "jsonrpc": "2.0",
                    "method": "session/update",
                    "params": [
                        "sessionId": acpSid,
                        "update": [
                            "sessionUpdate": "tool_call_update",
                            "toolCallId": tcId,
                            "status": "failed",
                            "rawOutput": "Permission rejected by user",
                        ],
                    ],
                ])
                emitPreviewACPJSON(sessionId: sessionId, [
                    "jsonrpc": "2.0",
                    "method": "session/update",
                    "params": [
                        "sessionId": acpSid,
                        "update": [
                            "sessionUpdate": "agent_message_chunk",
                            "content": ["type": "text", "text": "Cancelled the render command as requested."],
                        ],
                    ],
                ])
                emitPreviewACPJSON(sessionId: sessionId, [
                    "jsonrpc": "2.0",
                    "id": promptId.jsonObject,
                    "result": ["stopReason": "cancelled"],
                ])
            }
        }
    }

    private func emitPreviewACPJSON(sessionId: String, _ object: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: object),
              let line = String(data: data, encoding: .utf8)
        else { return }
        continuation.yield(.acpMessage(sessionId: sessionId, line: line))
    }

    public func guestFetch(
        port: UInt16,
        method: String,
        path: String,
        headers: [String: String],
        body: Data?,
        timeoutMs: Int?
    ) async throws -> UnkernelGuestHTTPResponse {
        _ = timeoutMs
        guard booted else { throw UnkernelError.notBooted }
        if let guestFetchHandler {
            return try await guestFetchHandler(port, method, path, headers, body)
        }
        let payload = Data("{\"ok\":true,\"port\":\(port),\"path\":\"\(path)\"}".utf8)
        return UnkernelGuestHTTPResponse(
            status: 200,
            headers: ["content-type": "application/json"],
            body: payload,
            elapsedMs: 3
        )
    }

    public func stats() async throws -> (jit: UnkernelJITStats, ramMB: Int, services: UnkernelServiceStatus) {
        guard booted else {
            return (.empty, 0, .empty)
        }
        return (simulatedJIT, simulatedRamMB, simulatedServices)
    }

    public func smokeTest(imageName: String?, iterations: Int) async throws -> UnkernelSmokeReport {
        _ = (imageName, iterations)
        guard supported else {
            throw UnkernelError.unsupported("Preview runtime configured as unsupported")
        }
        return UnkernelSmokeReport(
            ok: true,
            isSecureContext: true,
            crossOriginIsolated: true,
            jspiOk: true,
            bootMs: simulatedBootMs,
            memoryMiB: simulatedRamMB,
            uname: kernelVersion,
            jitMips: 1850,
            wispOk: true,
            ninePOk: true,
            gcOk: true,
            jitStats: simulatedJIT,
            checks: [
                UnkernelSmokeCheck(id: "context", title: "Context & JSPI", ok: true, headline: "OK", detail: "Preview"),
                UnkernelSmokeCheck(id: "boot", title: "Linux Boot", ok: true, headline: "120 ms", detail: kernelVersion),
                UnkernelSmokeCheck(id: "jit", title: "WebKit JIT", ok: true, headline: "1850 MIPS", detail: "JIT enabled"),
                UnkernelSmokeCheck(id: "wisp", title: "Wisp Egress", ok: true, headline: "TLS OK", detail: "Private IPs blocked"),
                UnkernelSmokeCheck(id: "ninep", title: "9P Disk", ok: true, headline: "SHA-256 MATCH", detail: "/mnt/io verified"),
                UnkernelSmokeCheck(id: "gc", title: "JIT GC", ok: true, headline: "retained=24", detail: "No termination"),
            ]
        )
    }

    public func shutdown() async {
        shutdownCount += 1
        booted = false
        ptys.removeAll()
        acpSessions.removeAll()
    }

    public func shutdown(graceful: Bool) async {
        lastShutdownGraceful = graceful
        await shutdown()
    }

    // MARK: - Test Simulation Helpers

    public func simulatePTYOutput(sessionId: String, data: Data) {
        continuation.yield(.ptyData(sessionId: sessionId, data: data))
    }

    public func simulatePTYExit(sessionId: String, exitCode: Int32) {
        if var info = ptys[sessionId] {
            info.exited = true
            info.exitCode = exitCode
            ptys[sessionId] = info
        }
        continuation.yield(.ptyExit(sessionId: sessionId, exitCode: exitCode))
    }

    public func simulateACPMessage(sessionId: String, line: String) {
        continuation.yield(.acpMessage(sessionId: sessionId, line: line))
    }

    public func simulateACPStderr(sessionId: String, line: String) {
        continuation.yield(.acpStderr(sessionId: sessionId, line: line))
    }

    public func simulateACPExit(sessionId: String, exitCode: Int32) {
        acpSessions.removeValue(forKey: sessionId)
        continuation.yield(.acpExit(sessionId: sessionId, exitCode: exitCode))
    }

    public func simulateStats(jit: UnkernelJITStats, ramMB: Int, services: UnkernelServiceStatus? = nil) {
        simulatedJIT = jit
        simulatedRamMB = ramMB
        if let services { simulatedServices = services }
        continuation.yield(.stats(jit: jit, ramMB: ramMB, services: services))
    }

    public func simulateWebContentTerminated(reason: String = "Simulated Jetsam OOM") {
        booted = false
        ptys.removeAll()
        acpSessions.removeAll()
        continuation.yield(.webContentTerminated(reason: reason))
    }

    public func simulateVMExit(code: Int32?, reason: String = "Simulated VM exit") {
        booted = false
        ptys.removeAll()
        acpSessions.removeAll()
        continuation.yield(.vmExit(code: code, reason: reason))
    }
}

// MARK: - Unsupported OS Fallback

/// Graceful runtime returned on OS releases without WebKit JSPI support (iOS 26 / macOS 26).
public actor UnsupportedUnkernelRuntime: UnkernelRuntime {
    public nonisolated let events: AsyncStream<UnkernelRuntimeEvent>
    public nonisolated let loopbackServer: UnkernelLoopbackServer? = nil
    private let continuation: AsyncStream<UnkernelRuntimeEvent>.Continuation
    private let reason: String

    public init(reason: String = "Requires iOS 27 or macOS 27 with WebKit JSPI.") {
        self.reason = reason
        (events, continuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
    }

    public func loopbackPort() async -> UInt16? { nil }

    public func checkSupport() async throws -> UnkernelSupportReport {
        UnkernelSupportReport(
            supported: false,
            isSecureContext: false,
            crossOriginIsolated: false,
            jspi: false,
            wasm: true,
            sharedArrayBuffer: false,
            bigInt: true,
            problems: [reason]
        )
    }

    public func boot(_ options: UnkernelBootOptions) async throws -> UnkernelBootResult {
        _ = options
        throw UnkernelError.unsupported(reason)
    }

    public func exec(command: String, cwd: String?, env: [String: String]?, timeoutMs: Int?) async throws -> UnkernelExecResult {
        _ = (command, cwd, env, timeoutMs)
        throw UnkernelError.unsupported(reason)
    }

    public func ptyOpen(name: String, shell: String, cwd: String, cols: Int, rows: Int, env: [String: String]?, origin: UnkernelCaller) async throws -> UnkernelPTYInfo {
        _ = (name, shell, cwd, cols, rows, env, origin)
        throw UnkernelError.unsupported(reason)
    }

    public func ptyWrite(sessionId: String, data: Data) async throws {
        _ = (sessionId, data)
        throw UnkernelError.unsupported(reason)
    }

    public func ptyResize(sessionId: String, cols: Int, rows: Int) async throws {
        _ = (sessionId, cols, rows)
        throw UnkernelError.unsupported(reason)
    }

    public func ptyClose(sessionId: String) async throws {
        _ = sessionId
        throw UnkernelError.unsupported(reason)
    }

    public func acpOpen(sessionId: String, cmd: String, args: [String], cwd: String, env: [String: String]?) async throws -> UnkernelACPSessionInfo {
        _ = (sessionId, cmd, args, cwd, env)
        throw UnkernelError.unsupported(reason)
    }

    public func acpSend(sessionId: String, line: String) async throws {
        _ = (sessionId, line)
        throw UnkernelError.unsupported(reason)
    }

    public func acpClose(sessionId: String) async throws {
        _ = sessionId
        throw UnkernelError.unsupported(reason)
    }

    public func guestFetch(port: UInt16, method: String, path: String, headers: [String: String], body: Data?, timeoutMs: Int?) async throws -> UnkernelGuestHTTPResponse {
        _ = (port, method, path, headers, body, timeoutMs)
        throw UnkernelError.unsupported(reason)
    }

    public func stats() async throws -> (jit: UnkernelJITStats, ramMB: Int, services: UnkernelServiceStatus) {
        (.empty, 0, .empty)
    }

    public func smokeTest(imageName: String?, iterations: Int) async throws -> UnkernelSmokeReport {
        _ = (imageName, iterations)
        throw UnkernelError.unsupported(reason)
    }

    public func shutdown() async {
        continuation.finish()
    }
}

/// Factory creating the live `WebKitUnkernelRuntime` on iOS 27 / macOS 27+ and falling back gracefully on OS 26.
public enum UnkernelRuntimeFactory {
    /// Resolves the bundled `UnkernelWebAssets` folder automatically (falling back to `Unkernel` or `fallback`).
    public static func defaultResourcesRoot(
        bundle: Bundle = .main,
        fallback: URL? = nil
    ) -> URL {
        if let webAssets = bundle.url(forResource: "UnkernelWebAssets", withExtension: nil) {
            return webAssets
        }
        if let legacy = bundle.url(forResource: "Unkernel", withExtension: nil) {
            return legacy
        }
        if let fallback {
            return fallback
        }
        return bundle.resourceURL?.appendingPathComponent("UnkernelWebAssets", isDirectory: true)
            ?? AppGroup.directory("Unkernel")
    }

    public static func makeDefault(
        resourcesRoot: URL? = nil,
        nineP: UnkernelNinePBridge,
        blockSearchDirectories: [URL] = [],
        allowLanEgress: Bool = false
    ) -> any UnkernelRuntime {
        let resolvedRoot = resourcesRoot ?? defaultResourcesRoot()
        #if canImport(WebKit)
        if #available(iOS 27, macOS 27, *) {
            return WebKitUnkernelRuntime(
                resourcesRoot: resolvedRoot,
                nineP: nineP,
                blockSearchDirectories: blockSearchDirectories,
                allowLanEgress: allowLanEgress
            )
        }
        #endif
        _ = (resolvedRoot, nineP, blockSearchDirectories, allowLanEgress)
        return UnsupportedUnkernelRuntime()
    }
}
