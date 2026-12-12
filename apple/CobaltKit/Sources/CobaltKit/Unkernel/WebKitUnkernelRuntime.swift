#if canImport(WebKit)
import Foundation

/// Production `UnkernelRuntime` backed by ONE off-screen `WKWebView` (`WebKitUnkernelHost`) and
/// `UnkernelLoopbackServer`'s `WS /ctrl` JSON-RPC channel.
///
/// All JSON encoding/decoding, RPC correlation, and loopback I/O run inside this actor off the main thread.
@available(iOS 27, macOS 27, *)
public actor WebKitUnkernelRuntime: UnkernelRuntime {
    public nonisolated let events: AsyncStream<UnkernelRuntimeEvent>
    public nonisolated let loopbackServer: UnkernelLoopbackServer?

    private let server: UnkernelLoopbackServer
    private let continuation: AsyncStream<UnkernelRuntimeEvent>.Continuation
    private var host: WebKitUnkernelHost?

    private var harnessReady = false
    private var isShuttingDown = false
    private var inFlightHarnessTask: Task<Void, Error>?
    private var latestWispMetrics = UnkernelWispMetrics()
    private var readyWaiters: [UUID: CheckedContinuation<Void, Error>] = [:]
    private var pendingRPCs: [String: CheckedContinuation<Data, Error>] = [:]
    private var nextRequestID: UInt64 = 0
    private var currentProfile: UnkernelProfile = .full
    private var currentImageName: String?

    public init(
        resourcesRoot: URL = UnkernelRuntimeFactory.defaultResourcesRoot(),
        nineP: UnkernelNinePBridge,
        blockSearchDirectories: [URL] = [],
        allowLanEgress: Bool = false
    ) {
        let srv = UnkernelLoopbackServer(
            resourcesRoot: resourcesRoot,
            nineP: nineP,
            blockSearchDirectories: blockSearchDirectories,
            allowLanEgress: allowLanEgress
        )
        self.server = srv
        self.loopbackServer = srv
        (events, continuation) = AsyncStream.makeStream(bufferingPolicy: .unbounded)
    }

    public init(server: UnkernelLoopbackServer) {
        self.server = server
        self.loopbackServer = server
        (events, continuation) = AsyncStream.makeStream(bufferingPolicy: .unbounded)
    }

    public func loopbackPort() async -> UInt16? {
        let p = await server.port()
        return p > 0 ? p : nil
    }

    // MARK: - UnkernelRuntime

    public func checkSupport() async throws -> UnkernelSupportReport {
        MainThreadGuard.assertOffMain()
        try await ensureHarnessReady(profile: currentProfile, imageName: currentImageName)
        let wire: CheckSupportWire = try await callRPC(method: "checkSupport", params: EmptyParams(), timeoutSeconds: 15)
        return UnkernelSupportReport(
            supported: wire.supported ?? wire.ok ?? false,
            isSecureContext: wire.isSecureContext ?? false,
            crossOriginIsolated: wire.crossOriginIsolated ?? false,
            jspi: wire.jspi ?? wire.jspiOk ?? false,
            wasm: wire.wasm ?? false,
            sharedArrayBuffer: wire.sharedArrayBuffer ?? wire.sab ?? false,
            bigInt: wire.bigInt ?? wire.bigint ?? false,
            problems: wire.problems ?? []
        )
    }

    public func boot(_ options: UnkernelBootOptions) async throws -> UnkernelBootResult {
        MainThreadGuard.assertOffMain()
        currentProfile = options.profile
        currentImageName = options.imageName
        await server.setAllowLanEgress(options.allowLanEgress)
        try await ensureHarnessReady(profile: options.profile, imageName: options.imageName)

        let params = BootParams(
            profile: options.profile.rawValue,
            imageName: options.imageName,
            cpus: options.cpus,
            memoryMiB: options.memoryMiB,
            allowLanEgress: options.allowLanEgress,
            env: options.env
        )
        let wire: BootResultWire = try await callRPC(method: "boot", params: params, timeoutSeconds: 60)
        return UnkernelBootResult(
            rootfsVersion: wire.rootfsVersion,
            kernelVersion: wire.kernelVersion ?? wire.kernel ?? wire.uname,
            cpus: wire.cpus ?? options.cpus,
            memoryMiB: wire.memoryMiB ?? wire.ramMB ?? wire.ramMb ?? options.memoryMiB,
            bootMs: wire.bootMs ?? 0,
            services: wire.services ?? .empty
        )
    }

    public func exec(
        command: String,
        cwd: String?,
        env: [String: String]?,
        timeoutMs: Int?
    ) async throws -> UnkernelExecResult {
        MainThreadGuard.assertOffMain()
        let timeoutS = timeoutMs.map { max(1.0, Double($0) / 1000.0) }
        let params = ExecParams(cmd: command, command: command, cwd: cwd, env: env, timeoutMs: timeoutMs, timeoutS: timeoutS)
        let timeoutSec = max(30.0, Double(timeoutMs ?? 60_000) / 1000.0 + 10.0)
        let wire: ExecResultWire = try await callRPC(method: "exec", params: params, timeoutSeconds: timeoutSec)
        let resolvedExitCode = wire.exitCode ?? wire.code ?? 0
        let resolvedElapsedMs: Int
        if let elapsedMs = wire.elapsedMs {
            resolvedElapsedMs = elapsedMs
        } else if let ms = wire.ms, ms.isFinite {
            resolvedElapsedMs = max(0, Int(ms.rounded()))
        } else {
            resolvedElapsedMs = 0
        }
        return UnkernelExecResult(
            exitCode: resolvedExitCode,
            stdout: wire.stdout ?? "",
            stderr: wire.stderr ?? "",
            elapsedMs: resolvedElapsedMs,
            timedOut: wire.timedOut ?? false,
            truncated: wire.truncated ?? false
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
        MainThreadGuard.assertOffMain()
        let generatedID = "pty-\(UUID().uuidString.prefix(8).lowercased())"
        let params = PTYOpenParams(
            sessionId: generatedID,
            name: name,
            shell: shell,
            cwd: cwd,
            cols: cols,
            rows: rows,
            env: env,
            origin: origin.rawValue
        )
        let wire: PTYOpenResultWire = try await callRPC(method: "ptyOpen", params: params, timeoutSeconds: 15)
        return UnkernelPTYInfo(
            id: wire.sessionId ?? wire.id ?? generatedID,
            name: wire.name ?? name,
            shell: wire.shell ?? shell,
            cwd: wire.cwd ?? cwd,
            cols: wire.cols ?? cols,
            rows: wire.rows ?? rows,
            origin: origin,
            exited: false,
            exitCode: nil
        )
    }

    public func ptyWrite(sessionId: String, data: Data) async throws {
        MainThreadGuard.assertOffMain()
        let params = PTYWriteParams(
            sessionId: sessionId,
            dataBase64: data.base64EncodedString()
        )
        let _: EmptyResult = try await callRPC(method: "ptyWrite", params: params, timeoutSeconds: 10)
    }

    public func ptyResize(sessionId: String, cols: Int, rows: Int) async throws {
        MainThreadGuard.assertOffMain()
        let params = PTYResizeParams(sessionId: sessionId, cols: cols, rows: rows)
        let _: EmptyResult = try await callRPC(method: "ptyResize", params: params, timeoutSeconds: 10)
    }

    public func ptyClose(sessionId: String) async throws {
        MainThreadGuard.assertOffMain()
        let params = PTYCloseParams(sessionId: sessionId)
        let _: EmptyResult = try await callRPC(method: "ptyClose", params: params, timeoutSeconds: 10)
    }

    public func acpOpen(
        sessionId: String,
        cmd: String,
        args: [String],
        cwd: String,
        env: [String: String]?
    ) async throws -> UnkernelACPSessionInfo {
        MainThreadGuard.assertOffMain()
        let params = ACPOpenParams(sessionId: sessionId, cmd: cmd, args: args, cwd: cwd, env: env)
        let wire: ACPOpenResultWire = try await callRPC(method: "acpOpen", params: params, timeoutSeconds: 20)
        return UnkernelACPSessionInfo(
            sessionId: wire.sessionId ?? sessionId,
            pid: wire.pid
        )
    }

    public func acpSend(sessionId: String, line: String) async throws {
        MainThreadGuard.assertOffMain()
        let params = ACPSendParams(sessionId: sessionId, line: line)
        let _: EmptyResult = try await callRPC(method: "acpSend", params: params, timeoutSeconds: 15)
    }

    public func acpClose(sessionId: String) async throws {
        MainThreadGuard.assertOffMain()
        let params = ACPCloseParams(sessionId: sessionId)
        let _: EmptyResult = try await callRPC(method: "acpClose", params: params, timeoutSeconds: 10)
    }

    public func guestFetch(
        port: UInt16,
        method: String,
        path: String,
        headers: [String: String],
        body: Data?,
        timeoutMs: Int?
    ) async throws -> UnkernelGuestHTTPResponse {
        MainThreadGuard.assertOffMain()
        let params = GuestFetchParams(
            port: port,
            method: method,
            path: path,
            headers: headers,
            bodyBase64: body?.base64EncodedString(),
            timeoutMs: timeoutMs
        )
        let timeoutSec = max(15.0, Double(timeoutMs ?? 30_000) / 1000.0 + 5.0)
        let wire: GuestFetchResultWire = try await callRPC(method: "guestFetch", params: params, timeoutSeconds: timeoutSec)
        let decodedBody: Data
        if let b64 = wire.bodyBase64, let raw = Data(base64Encoded: b64) {
            decodedBody = raw
        } else if let text = wire.body {
            decodedBody = Data(text.utf8)
        } else {
            decodedBody = Data()
        }
        return UnkernelGuestHTTPResponse(
            status: wire.status,
            headers: wire.headers ?? [:],
            body: decodedBody,
            elapsedMs: wire.elapsedMs ?? 0
        )
    }

    public func stats() async throws -> (jit: UnkernelJITStats, ramMB: Int, services: UnkernelServiceStatus) {
        MainThreadGuard.assertOffMain()
        let wire: StatsResultWire = try await callRPC(method: "stats", params: EmptyParams(), timeoutSeconds: 10)
        return (
            jit: (wire.jit ?? wire.jitStats)?.toJITStats() ?? .empty,
            ramMB: wire.ramMB ?? wire.ramMb ?? wire.memoryMiB ?? 0,
            services: wire.services ?? .empty
        )
    }

    public func smokeTest(imageName: String?, iterations: Int) async throws -> UnkernelSmokeReport {
        MainThreadGuard.assertOffMain()
        try await ensureHarnessReady(profile: currentProfile, imageName: imageName ?? currentImageName)
        let params = SmokeTestParams(imageName: imageName, iterations: iterations)
        let wire: SmokeReportWire = try await callRPC(method: "smokeTest", params: params, timeoutSeconds: 180)
        return wire.toSmokeReport()
    }

    public func shutdown() async {
        await shutdown(graceful: true)
    }

    public func shutdown(graceful: Bool) async {
        isShuttingDown = true
        defer { isShuttingDown = false }

        inFlightHarnessTask?.cancel()
        inFlightHarnessTask = nil

        if graceful, harnessReady, await server.hasControlConnection() {
            let _: EmptyResult? = try? await callRPC(method: "shutdown", params: EmptyParams(), timeoutSeconds: 2)
        }
        harnessReady = false
        failAllWaiters(with: UnkernelError.cancelled)

        if let host {
            await MainActor.run {
                host.destroy()
            }
            self.host = nil
        }
        await server.stop()
    }

    // MARK: - Harness Bootstrapping

    private func ensureHarnessReady(profile: UnkernelProfile, imageName: String?) async throws {
        if harnessReady, await server.hasControlConnection() {
            if let host {
                await MainActor.run {
                    host.ensureAttached()
                }
            }
            return
        }

        if let existing = inFlightHarnessTask {
            try await existing.value
            return
        }

        let task = Task {
            try await self.ensureHarnessReadyImpl(profile: profile, imageName: imageName)
        }
        inFlightHarnessTask = task
        defer {
            if inFlightHarnessTask == task {
                inFlightHarnessTask = nil
            }
        }
        try await task.value
    }

    private func ensureHarnessReadyImpl(profile: UnkernelProfile, imageName: String?) async throws {
        if !(await server.isRunning()) {
            await server.setCallbacks(
                onControlMessage: { [weak self] text in
                    Task { await self?.handleControlMessage(text) }
                },
                onControlStateChange: { [weak self] connected in
                    Task { await self?.handleControlConnectionState(connected) }
                },
                onWispMetrics: { [weak self] metrics in
                    Task { await self?.handleWispMetrics(metrics) }
                }
            )
            _ = try await server.start()
        }

        if harnessReady, await server.hasControlConnection() {
            if let host {
                await MainActor.run {
                    host.ensureAttached()
                }
            }
            return
        }

        guard let url = await server.harnessURL(profile: profile, imageName: imageName) else {
            throw UnkernelError.serverFailed("Could not build loopback harness URL")
        }

        let hostRef: WebKitUnkernelHost
        if let existing = host {
            hostRef = existing
        } else {
            let created = await MainActor.run {
                WebKitUnkernelHost(
                    onNavigationError: { [weak self] message in
                        Task { await self?.handleNavigationError(message) }
                    },
                    onWebContentTerminated: { [weak self] reason in
                        Task { await self?.handleWebContentTerminated(reason) }
                    }
                )
            }
            self.host = created
            hostRef = created
        }

        await MainActor.run {
            hostRef.load(url: url)
        }

        try await waitForHarnessReady(timeoutSeconds: 20)
    }

    private func handleWispMetrics(_ metrics: UnkernelWispMetrics) {
        latestWispMetrics = metrics
    }

    private func waitForHarnessReady(timeoutSeconds: Double) async throws {
        if harnessReady { return }
        let waiterID = UUID()
        let timeoutTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(timeoutSeconds))
            await self?.timeoutReadyWaiter(id: waiterID)
        }
        defer { timeoutTask.cancel() }

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                if self.harnessReady {
                    cont.resume()
                } else {
                    self.readyWaiters[waiterID] = cont
                }
            }
        } onCancel: {
            Task { [weak self] in
                await self?.cancelReadyWaiter(id: waiterID)
            }
        }
    }

    private func timeoutReadyWaiter(id: UUID) {
        guard let cont = readyWaiters.removeValue(forKey: id) else { return }
        cont.resume(throwing: UnkernelError.timeout("Waiting for harness.html ready event"))
    }

    private func cancelReadyWaiter(id: UUID) {
        guard let cont = readyWaiters.removeValue(forKey: id) else { return }
        cont.resume(throwing: UnkernelError.cancelled)
    }

    private func handleControlConnectionState(_ connected: Bool) {
        if !connected {
            let wasReady = harnessReady
            harnessReady = false
            failPendingRPCs(with: UnkernelError.rpcError(code: "DISCONNECTED", message: "Control WebSocket disconnected"))
            if !isShuttingDown, wasReady {
                Telemetry.log(.warn, .app, "unkernel control websocket disconnected", data: [
                    "profile": .string(currentProfile.rawValue),
                ])
                UnkernelTelemetry.capture("unkernel_vm", [
                    "stage": .string("ctrl_disconnected"),
                    "profile": .string(currentProfile.rawValue),
                    "ok": .bool(false),
                    "error_code": .string("ctrl_disconnected"),
                ])
            }
        }
    }

    private func handleNavigationError(_ message: String) {
        harnessReady = false
        failAllWaiters(with: UnkernelError.bootFailed("WKWebView navigation failed: \(message)"))
        if !isShuttingDown {
            Telemetry.log(.warn, .app, "unkernel harness navigation failed", data: [
                "profile": .string(currentProfile.rawValue),
            ])
            UnkernelTelemetry.capture("unkernel_vm", [
                "stage": .string("navigation_failed"),
                "profile": .string(currentProfile.rawValue),
                "ok": .bool(false),
                "error_code": .string("navigation_failed"),
            ])
        }
    }

    private func handleWebContentTerminated(_ reason: String) {
        harnessReady = false
        failAllWaiters(with: UnkernelError.webContentTerminated(reason))
        continuation.yield(.webContentTerminated(reason: reason))
    }

    // MARK: - JSON-RPC over `WS /ctrl`

    private func callRPC<Params: Encodable, ResultType: Decodable>(
        method: String,
        params: Params,
        timeoutSeconds: Double
    ) async throws -> ResultType {
        nextRequestID += 1
        let id = "rpc-\(nextRequestID)"
        let envelope = RPCRequestEnvelope(id: id, method: method, params: params)
        let encoded = try JSONEncoder().encode(envelope)
        guard let jsonText = String(data: encoded, encoding: .utf8) else {
            throw UnkernelError.invalidResponse("Failed to UTF-8 encode RPC request")
        }

        let responseData: Data = try await {
            let timeoutTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(timeoutSeconds))
                await self?.timeoutRPC(id: id, method: method)
            }
            defer { timeoutTask.cancel() }

            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Data, Error>) in
                    self.pendingRPCs[id] = cont
                    Task { [weak self] in
                        guard let self else { return }
                        do {
                            try await self.server.sendControlText(jsonText)
                        } catch {
                            await self.failRPC(id: id, error: error)
                        }
                    }
                }
            } onCancel: {
                Task { [weak self] in
                    await self?.failRPC(id: id, error: UnkernelError.cancelled)
                }
            }
        }()

        if ResultType.self == EmptyResult.self, responseData.isEmpty {
            return EmptyResult() as! ResultType
        }
        do {
            return try JSONDecoder().decode(ResultType.self, from: responseData)
        } catch {
            throw UnkernelError.invalidResponse("Failed to decode \(method) response: \(error.localizedDescription)")
        }
    }

    private func timeoutRPC(id: String, method: String) {
        guard let cont = pendingRPCs.removeValue(forKey: id) else { return }
        cont.resume(throwing: UnkernelError.timeout(method))
    }

    private func failRPC(id: String, error: Error) {
        guard let cont = pendingRPCs.removeValue(forKey: id) else { return }
        cont.resume(throwing: error)
    }

    private func failPendingRPCs(with error: Error) {
        let pending = pendingRPCs
        pendingRPCs.removeAll()
        for (_, cont) in pending {
            cont.resume(throwing: error)
        }
    }

    private func failAllWaiters(with error: Error) {
        let waiters = readyWaiters
        readyWaiters.removeAll()
        for (_, cont) in waiters {
            cont.resume(throwing: error)
        }
        failPendingRPCs(with: error)
    }

    /// Processes JSON-RPC responses and events received from `harness.html` over `WS /ctrl`.
    private func handleControlMessage(_ text: String) {
        guard let rawData = text.data(using: .utf8),
              let jsonObject = try? JSONSerialization.jsonObject(with: rawData) as? [String: Any]
        else {
            return
        }

        // 1. Event envelope: `{ event: "ready" | "ptyData" | "ptyExit" | "stats", ... }`
        if let eventName = jsonObject["event"] as? String {
            handleEvent(eventName, payload: jsonObject, rawData: rawData)
            return
        }

        // 2. RPC Response envelope: `{ id, ok, result?, error?: { code, message } }`
        let idString: String?
        if let s = jsonObject["id"] as? String {
            idString = s
        } else if let n = jsonObject["id"] as? NSNumber {
            idString = n.stringValue
        } else {
            idString = nil
        }

        guard let id = idString, let cont = pendingRPCs.removeValue(forKey: id) else {
            return
        }

        let ok = (jsonObject["ok"] as? Bool) ?? false
        if ok {
            if let resultObj = jsonObject["result"], !(resultObj is NSNull) {
                if let resultData = try? JSONSerialization.data(withJSONObject: resultObj) {
                    cont.resume(returning: resultData)
                } else {
                    cont.resume(returning: Data("{}".utf8))
                }
            } else {
                cont.resume(returning: Data("{}".utf8))
            }
        } else {
            let errDict = jsonObject["error"] as? [String: Any]
            let code = (errDict?["code"] as? String) ?? "ERR_RUNTIME"
            let msg = (errDict?["message"] as? String) ?? "Unknown runtime error"
            cont.resume(throwing: UnkernelError.rpcError(code: code, message: msg))
        }
    }

    private func handleEvent(_ name: String, payload: [String: Any], rawData: Data) {
        switch name {
        case "ready":
            harnessReady = true
            let waiters = readyWaiters
            readyWaiters.removeAll()
            for (_, cont) in waiters {
                cont.resume()
            }
            continuation.yield(.ready)

        case "ptyData":
            guard let sessionId = (payload["sessionId"] as? String) ?? (payload["id"] as? String) else { return }
            let chunk: Data
            if let b64 = payload["dataBase64"] as? String, let decoded = Data(base64Encoded: b64) {
                chunk = decoded
            } else if let encoding = payload["encoding"] as? String,
                      encoding == "base64",
                      let b64 = payload["data"] as? String,
                      let decoded = Data(base64Encoded: b64)
            {
                chunk = decoded
            } else if let text = payload["data"] as? String {
                chunk = Data(text.utf8)
            } else {
                return
            }
            continuation.yield(.ptyData(sessionId: sessionId, data: chunk))

        case "ptyExit":
            guard let sessionId = (payload["sessionId"] as? String) ?? (payload["id"] as? String) else { return }
            let code = (payload["exitCode"] as? Int) ?? (payload["code"] as? Int) ?? 0
            continuation.yield(.ptyExit(sessionId: sessionId, exitCode: Int32(code)))

        case "acpMessage":
            guard let sessionId = (payload["sessionId"] as? String) ?? (payload["id"] as? String),
                  let line = payload["line"] as? String
            else { return }
            continuation.yield(.acpMessage(sessionId: sessionId, line: line))

        case "acpStderr":
            guard let sessionId = (payload["sessionId"] as? String) ?? (payload["id"] as? String),
                  let line = payload["line"] as? String
            else { return }
            continuation.yield(.acpStderr(sessionId: sessionId, line: line))

        case "acpExit":
            guard let sessionId = (payload["sessionId"] as? String) ?? (payload["id"] as? String) else { return }
            let code = (payload["exitCode"] as? Int) ?? (payload["code"] as? Int) ?? 0
            continuation.yield(.acpExit(sessionId: sessionId, exitCode: Int32(code)))

        case "stats":
            if let wire = try? JSONDecoder().decode(StatsEventWire.self, from: rawData) {
                continuation.yield(.stats(
                    jit: (wire.jit ?? wire.jitStats)?.toJITStats() ?? .empty,
                    ramMB: wire.ramMB ?? wire.ramMb ?? wire.memoryMiB ?? 0,
                    services: wire.services
                ))
            }

        case "vmExit":
            let codeInt = (payload["code"] as? Int) ?? (payload["exitCode"] as? Int)
            let code: Int32? = codeInt.map { Int32($0) }
            let reason = (payload["reason"] as? String) ?? "exited"
            continuation.yield(.vmExit(code: code, reason: reason))

        default:
            break
        }
    }
}

// MARK: - Private JSON-RPC Wire Types

private struct RPCRequestEnvelope<Params: Encodable>: Encodable {
    let id: String
    let method: String
    let params: Params
}

private struct EmptyParams: Encodable {}
private struct EmptyResult: Decodable {}

private struct CheckSupportWire: Decodable {
    let supported: Bool?
    let ok: Bool?
    let isSecureContext: Bool?
    let crossOriginIsolated: Bool?
    let jspi: Bool?
    let jspiOk: Bool?
    let wasm: Bool?
    let sharedArrayBuffer: Bool?
    let sab: Bool?
    let bigInt: Bool?
    let bigint: Bool?
    let problems: [String]?
}

private struct BootParams: Encodable {
    let profile: String
    let imageName: String
    let cpus: Int
    let memoryMiB: Int
    let allowLanEgress: Bool
    let env: [String: String]
}

private struct BootResultWire: Decodable {
    let rootfsVersion: String?
    let kernelVersion: String?
    let kernel: String?
    let uname: String?
    let cpus: Int?
    let memoryMiB: Int?
    let ramMB: Int?
    let ramMb: Int?
    let bootMs: Double?
    let services: UnkernelServiceStatus?
}

private struct ExecParams: Encodable {
    let cmd: String
    let command: String
    let cwd: String?
    let env: [String: String]?
    let timeoutMs: Int?
    let timeoutS: Double?
}

private struct ExecResultWire: Decodable {
    let exitCode: Int32?
    let code: Int32?
    let stdout: String?
    let stderr: String?
    let elapsedMs: Int?
    let ms: Double?
    let timedOut: Bool?
    let truncated: Bool?
}

private struct PTYOpenParams: Encodable {
    let sessionId: String
    let name: String
    let shell: String
    let cwd: String
    let cols: Int
    let rows: Int
    let env: [String: String]?
    let origin: String
}

private struct PTYOpenResultWire: Decodable {
    let id: String?
    let sessionId: String?
    let name: String?
    let shell: String?
    let cwd: String?
    let cols: Int?
    let rows: Int?
}

private struct PTYWriteParams: Encodable {
    let sessionId: String
    let dataBase64: String
}

private struct PTYResizeParams: Encodable {
    let sessionId: String
    let cols: Int
    let rows: Int
}

private struct PTYCloseParams: Encodable {
    let sessionId: String
}

private struct ACPOpenParams: Encodable {
    let sessionId: String
    let cmd: String
    let args: [String]
    let cwd: String
    let env: [String: String]?
}

private struct ACPOpenResultWire: Decodable {
    let sessionId: String?
    let pid: Int?
}

private struct ACPSendParams: Encodable {
    let sessionId: String
    let line: String
}

private struct ACPCloseParams: Encodable {
    let sessionId: String
}

private struct GuestFetchParams: Encodable {
    let port: UInt16
    let method: String
    let path: String
    let headers: [String: String]
    let bodyBase64: String?
    let timeoutMs: Int?
}

private struct GuestFetchResultWire: Decodable {
    let status: Int
    let headers: [String: String]?
    let body: String?
    let bodyBase64: String?
    let elapsedMs: Int?
}

private struct JITStatsWire: Decodable {
    let enabled: Bool?
    let compiled: Int?
    let live: Int?
    let maxLive: Int?
    let freed: Int?
    let collected: Int?
    let retained: Int?
    let gcNudges: Int?
    let failed: Int?
    let refused: Int?

    func toJITStats() -> UnkernelJITStats {
        UnkernelJITStats(
            enabled: enabled ?? false,
            compiled: compiled ?? 0,
            live: live ?? 0,
            maxLive: maxLive ?? 0,
            freed: freed ?? 0,
            collected: collected ?? 0,
            retained: retained ?? 0,
            gcNudges: gcNudges ?? 0,
            failed: failed ?? 0,
            refused: refused ?? 0
        )
    }
}

private struct StatsResultWire: Decodable {
    let jit: JITStatsWire?
    let jitStats: JITStatsWire?
    let ramMB: Int?
    let ramMb: Int?
    let memoryMiB: Int?
    let services: UnkernelServiceStatus?
}

private struct StatsEventWire: Decodable {
    let jit: JITStatsWire?
    let jitStats: JITStatsWire?
    let ramMB: Int?
    let ramMb: Int?
    let memoryMiB: Int?
    let services: UnkernelServiceStatus?
}

private struct SmokeTestParams: Encodable {
    let imageName: String?
    let iterations: Int
}

private struct SmokeReportWire: Decodable {
    struct ContextWire: Decodable {
        let ok: Bool?
        let isSecureContext: Bool?
        let crossOriginIsolated: Bool?
        let jspiOk: Bool?
    }
    struct BootWire: Decodable {
        let ok: Bool?
        let bootMs: Double?
        let memoryMiB: Int?
        let uname: String?
    }
    struct JitWire: Decodable {
        let ok: Bool?
        let mips: Double?
    }
    struct WispWire: Decodable {
        let ok: Bool?
    }
    struct NinePWire: Decodable {
        let ok: Bool?
    }
    struct GcWire: Decodable {
        let ok: Bool?
        let jit: JITStatsWire?
    }

    let ok: Bool?
    let timestamp: String?
    let isSecureContext: Bool?
    let crossOriginIsolated: Bool?
    let jspiOk: Bool?
    let bootMs: Double?
    let memoryMiB: Int?
    let uname: String?
    let jitMips: Double?
    let wispOk: Bool?
    let ninePOk: Bool?
    let gcOk: Bool?
    let jitStats: JITStatsWire?
    let checks: [UnkernelSmokeCheck]?
    let context: ContextWire?
    let boot: BootWire?
    let jit: JitWire?
    let wisp: WispWire?
    let nineP: NinePWire?
    let gc: GcWire?
    let error: String?

    func toSmokeReport() -> UnkernelSmokeReport {
        UnkernelSmokeReport(
            ok: ok ?? false,
            timestamp: timestamp ?? ISO8601DateFormatter().string(from: Date()),
            isSecureContext: isSecureContext ?? context?.isSecureContext ?? false,
            crossOriginIsolated: crossOriginIsolated ?? context?.crossOriginIsolated ?? false,
            jspiOk: jspiOk ?? context?.jspiOk ?? false,
            bootMs: bootMs ?? boot?.bootMs,
            memoryMiB: memoryMiB ?? boot?.memoryMiB,
            uname: uname ?? boot?.uname,
            jitMips: jitMips ?? jit?.mips,
            wispOk: wispOk ?? wisp?.ok,
            ninePOk: ninePOk ?? nineP?.ok,
            gcOk: gcOk ?? gc?.ok,
            jitStats: (jitStats ?? gc?.jit)?.toJITStats(),
            checks: checks ?? [],
            error: error
        )
    }
}
#endif
