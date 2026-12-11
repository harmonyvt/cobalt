import Darwin
import Foundation
import Network
import Synchronization

// MARK: - Public Status & Configuration Types

/// Network bind mode for `UnkernelMcpServer`.
public enum UnkernelMcpBindMode: String, Sendable, Equatable, Codable, CaseIterable {
    /// Strict loopback (`127.0.0.1:<port>`): reachable only on this device.
    case loopback
    /// Opt-in LAN (`0.0.0.0:<port>`): reachable over local Wi-Fi / Tailscale / USB with mandatory Bearer auth.
    case lan
}

/// Immutable, equality-gated server status snapshot observed by `McpSettingsSection` and `TerminalScreen`.
public struct UnkernelMcpServerStatus: Sendable, Equatable {
    public var running: Bool
    public var port: UInt16
    public var bindMode: UnkernelMcpBindMode
    public var bonjourAdvertising: Bool
    public var endpointURL: URL?
    public var requestsServed: Int
    public var lastClientUserAgent: String?

    public static let stopped = UnkernelMcpServerStatus()

    public init(
        running: Bool = false,
        port: UInt16 = 0,
        bindMode: UnkernelMcpBindMode = .loopback,
        bonjourAdvertising: Bool = false,
        endpointURL: URL? = nil,
        requestsServed: Int = 0,
        lastClientUserAgent: String? = nil
    ) {
        self.running = running
        self.port = port
        self.bindMode = bindMode
        self.bonjourAdvertising = bonjourAdvertising
        self.endpointURL = endpointURL
        self.requestsServed = requestsServed
        self.lastClientUserAgent = lastClientUserAgent
    }
}

public enum UnkernelMcpServerError: Error, LocalizedError, Sendable, Equatable {
    case listenerFailed(String)
    case missingPort
    case notRunning

    public var errorDescription: String? {
        switch self {
        case let .listenerFailed(msg): "UnkernelMcpServer failed to start: \(msg)"
        case .missingPort: "UnkernelMcpServer did not bind a TCP port."
        case .notRunning: "UnkernelMcpServer is not currently running."
        }
    }
}

// MARK: - UnkernelMcpServer

/// In-process Swift MCP Streamable HTTP server exposing the on-device `UnkernelEngine`
/// over loopback (`127.0.0.1`) or opt-in LAN (`0.0.0.0`) with zero cloud relay hop.
///
/// Security invariants:
/// - Constant-time `Authorization: Bearer <token>` check on every endpoint except minimal `GET /health`.
/// - Optional Bonjour `_capystore-mcp._tcp` advertisement publishes only `v=1` and `name=<deviceName>`,
///   NEVER the bearer token.
/// - Respects `engine.currentSnapshot().mcpPaused` (JSON-RPC error `-32001`).
public actor UnkernelMcpServer {
    public static let defaultPort: UInt16 = 9417
    public static let bonjourServiceType = "_capystore-mcp._tcp"
    private static let clientIdleWindow: TimeInterval = 300 // 5 minutes

    public let engine: UnkernelEngine
    public let tokenStore: UnkernelMcpTokenStore
    public let dispatcher: UnkernelMcpDispatcher

    private let listenerQueue = DispatchQueue(label: "com.capybaraharmony.cobalt.unkernel.mcp", qos: .userInitiated)
    private let now: @Sendable () -> Date

    private var listener: NWListener?
    private var status: UnkernelMcpServerStatus = .stopped
    private var lastPublishedStatus: UnkernelMcpServerStatus?
    private var statusContinuations: [UUID: AsyncStream<UnkernelMcpServerStatus>.Continuation] = [:]
    private var connections: [UUID: McpClientConnection] = [:]
    private var activeClients: [String: Date] = [:]
    private var pruneTask: Task<Void, Never>?

    public init(
        engine: UnkernelEngine,
        tokenStore: UnkernelMcpTokenStore = UnkernelMcpTokenStore(),
        deviceId: String = "local-device",
        deviceName: String? = nil,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.engine = engine
        self.tokenStore = tokenStore
        self.now = now
        self.dispatcher = UnkernelMcpDispatcher(
            engine: engine,
            deviceId: deviceId,
            deviceName: deviceName,
            now: now
        )
    }

    deinit {
        pruneTask?.cancel()
        listener?.stateUpdateHandler = nil
        listener?.newConnectionHandler = nil
        listener?.cancel()
        for conn in connections.values {
            conn.close()
        }
    }

    // MARK: - Status Streams

    public func currentStatus() -> UnkernelMcpServerStatus {
        status
    }

    /// Equality-gated stream of immutable `UnkernelMcpServerStatus` updates (`bufferingNewest(1)`).
    public func statusStream() -> AsyncStream<UnkernelMcpServerStatus> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<UnkernelMcpServerStatus>.makeStream(bufferingPolicy: .bufferingNewest(1))
        statusContinuations[id] = continuation
        continuation.yield(status)
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeStatusSubscriber(id) }
        }
        return stream
    }

    // MARK: - Lifecycle

    /// Starts the local MCP HTTP server.
    /// - Parameters:
    ///   - bindMode: `.loopback` (`127.0.0.1`) or opt-in `.lan` (`0.0.0.0`).
    ///   - preferredPort: Preferred TCP port (defaults to `9417` with automatic ephemeral fallback if busy; pass `nil` or `0` for ephemeral).
    ///   - advertiseBonjour: When `true`, advertises `_capystore-mcp._tcp` with `v=1` and `name=<deviceName>` (never the token).
    @discardableResult
    public func start(
        bindMode: UnkernelMcpBindMode = .loopback,
        preferredPort: UInt16? = UnkernelMcpServer.defaultPort,
        advertiseBonjour: Bool = false
    ) async throws -> UnkernelMcpServerStatus {
        MainThreadGuard.assertOffMain()

        if status.running,
           status.bindMode == bindMode,
           status.bonjourAdvertising == advertiseBonjour,
           (preferredPort == nil || preferredPort == 0 || status.port == preferredPort)
        {
            return status
        }

        if listener != nil {
            await stop()
        }

        // Ensure a bearer token is persisted before accepting connections.
        _ = try await tokenStore.currentToken()

        let requestedPort: UInt16? = (preferredPort == 0) ? nil : preferredPort
        let bound: (listener: NWListener, port: UInt16)
        if let requestedPort {
            do {
                bound = try await bindListener(
                    bindMode: bindMode,
                    port: requestedPort,
                    advertiseBonjour: advertiseBonjour
                )
            } catch {
                // Automatic ephemeral fallback when the preferred port is occupied.
                bound = try await bindListener(
                    bindMode: bindMode,
                    port: nil,
                    advertiseBonjour: advertiseBonjour
                )
            }
        } else {
            bound = try await bindListener(
                bindMode: bindMode,
                port: nil,
                advertiseBonjour: advertiseBonjour
            )
        }

        self.listener = bound.listener

        let host: String
        switch bindMode {
        case .loopback:
            host = "127.0.0.1"
        case .lan:
            host = Self.localLanIPv4Address() ?? "127.0.0.1"
        }

        status.running = true
        status.port = bound.port
        status.bindMode = bindMode
        status.bonjourAdvertising = advertiseBonjour
        status.endpointURL = URL(string: "http://\(host):\(bound.port)/mcp")
        publishStatus()
        startPruneLoopIfNeeded()

        UnkernelTelemetry.capture("unkernel_mcp", [
            "event": .string("server_started"),
            "transport": .string("local_http"),
            "bind_mode": .string(bindMode.rawValue),
            "bonjour_enabled": .bool(advertiseBonjour),
        ])

        return status
    }

    /// Stops the server, drops active connections, and clears the attached MCP client count on `UnkernelEngine`.
    public func stop() async {
        let wasRunning = status.running
        pruneTask?.cancel()
        pruneTask = nil

        listener?.stateUpdateHandler = nil
        listener?.newConnectionHandler = nil
        listener?.cancel()
        listener = nil

        let activeConns = connections.values
        connections.removeAll()
        for conn in activeConns {
            conn.close()
        }

        activeClients.removeAll()
        await engine.setLocalMCPAttachedCount(0)

        status.running = false
        status.port = 0
        status.bonjourAdvertising = false
        status.endpointURL = nil
        publishStatus()

        if wasRunning {
            UnkernelTelemetry.capture("unkernel_mcp", [
                "event": .string("server_stopped"),
                "transport": .string("local_http"),
            ])
        }
    }

    /// Rotates the Keychain bearer token immediately; prior tokens are rejected with `401` on the next request.
    @discardableResult
    public func rotateToken() async throws -> String {
        MainThreadGuard.assertOffMain()
        let token = try await tokenStore.rotateToken()
        UnkernelTelemetry.capture("unkernel_mcp", [
            "event": .string("token_rotated"),
            "transport": .string("local_http"),
        ])
        return token
    }

    /// Returns copy-ready CLI & JSON client snippets pointing at the server's active endpoint URL.
    public func clientSnippets(
        serverName: String = UnkernelMcpTokenStore.defaultServerName
    ) async throws -> UnkernelMcpClientSnippets {
        MainThreadGuard.assertOffMain()
        let url: URL
        if let activeURL = status.endpointURL {
            url = activeURL
        } else {
            let port = status.port > 0 ? status.port : Self.defaultPort
            let host = status.bindMode == .lan ? (Self.localLanIPv4Address() ?? "127.0.0.1") : "127.0.0.1"
            url = URL(string: "http://\(host):\(port)/mcp")!
        }
        return try await tokenStore.clientSnippets(endpointURL: url, serverName: serverName)
    }

    // MARK: - Bonjour TXT Record (Secret-Free)

    /// Builds the Bonjour `NWTXTRecord` for `_capystore-mcp._tcp`.
    /// Intentionally publishes ONLY protocol version (`v=1`) and device name (`name=<deviceName>`),
    /// never the bearer token or any credential.
    public nonisolated static func makeBonjourTXTRecord(deviceName: String) -> NWTXTRecord {
        var record = NWTXTRecord()
        record["v"] = "1"
        let trimmed = deviceName.trimmingCharacters(in: .whitespacesAndNewlines)
        record["name"] = trimmed.isEmpty ? "Cobalt Device" : String(trimmed.prefix(63))
        return record
    }

    // MARK: - Listener Setup

    private func bindListener(
        bindMode: UnkernelMcpBindMode,
        port: UInt16?,
        advertiseBonjour: Bool
    ) async throws -> (listener: NWListener, port: UInt16) {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let params = NWParameters(tls: nil, tcp: tcp)
        params.allowLocalEndpointReuse = true

        let nwPort: NWEndpoint.Port
        if let port, let exact = NWEndpoint.Port(rawValue: port) {
            nwPort = exact
        } else {
            nwPort = .any
        }

        let nwListener: NWListener
        switch bindMode {
        case .loopback:
            params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: nwPort)
            nwListener = try NWListener(using: params)
        case .lan:
            if nwPort == .any {
                nwListener = try NWListener(using: params)
            } else {
                nwListener = try NWListener(using: params, on: nwPort)
            }
        }

        if advertiseBonjour {
            let txt = Self.makeBonjourTXTRecord(deviceName: dispatcher.deviceName)
            nwListener.service = NWListener.Service(
                name: dispatcher.deviceName,
                type: Self.bonjourServiceType,
                domain: nil,
                txtRecord: txt
            )
        }

        let boundPort: UInt16 = try await withCheckedThrowingContinuation { continuation in
            let gate = McpStartContinuationGate(continuation)

            nwListener.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    if let assigned = nwListener.port?.rawValue, assigned > 0 {
                        gate.resume(returning: assigned)
                    } else {
                        gate.resume(throwing: UnkernelMcpServerError.missingPort)
                    }
                case let .failed(error):
                    gate.resume(throwing: UnkernelMcpServerError.listenerFailed(error.localizedDescription))
                    Task { await self?.handleListenerFailure(nwListener) }
                case .cancelled:
                    gate.resume(throwing: UnkernelMcpServerError.listenerFailed("Listener cancelled before ready"))
                default:
                    break
                }
            }

            nwListener.newConnectionHandler = { [weak self] nwConn in
                Task { [weak self] in
                    await self?.accept(nwConn)
                }
            }

            nwListener.start(queue: listenerQueue)
        }

        return (nwListener, boundPort)
    }

    private func handleListenerFailure(_ failedListener: NWListener) async {
        guard listener === failedListener else { return }
        await stop()
    }

    // MARK: - Connection Management

    private func accept(_ nwConnection: NWConnection) {
        let id = UUID()
        let remoteDesc = String(describing: nwConnection.endpoint)
        let conn = McpClientConnection(
            id: id,
            remoteDescription: remoteDesc,
            connection: nwConnection,
            queue: listenerQueue,
            server: self
        )
        connections[id] = conn
        conn.start()
    }

    fileprivate func removeConnection(_ id: UUID) {
        connections.removeValue(forKey: id)
    }

    // MARK: - HTTP Request Routing

    fileprivate func handleHTTPRequest(_ request: McpHTTPRequest) async -> McpHTTPResponse {
        MainThreadGuard.assertOffMain()

        let normalizedPath: String
        if request.path.count > 1, request.path.hasSuffix("/") {
            normalizedPath = String(request.path.dropLast())
        } else {
            normalizedPath = request.path
        }

        // Unauthenticated minimal health probe — never leaks secrets or device paths.
        if request.method == "GET", normalizedPath == "/health" {
            let body = Data("{\"ok\":true,\"mcp\":\"capystore-kernel\"}".utf8)
            return McpHTTPResponse.json(status: 200, data: body)
        }

        // Constant-time Bearer token check on EVERY other request.
        let authorized = await tokenStore.verify(authorizationHeader: request.headers["authorization"])
        guard authorized else {
            let body = Data("{\"error\":\"unauthorized\"}".utf8)
            return McpHTTPResponse.json(
                status: 401,
                data: body,
                extraHeaders: [("WWW-Authenticate", "Bearer realm=\"capystore-kernel\"")]
            )
        }

        guard normalizedPath == "/mcp" else {
            return McpHTTPResponse.json(status: 404, data: Data("{\"error\":\"not_found\"}".utf8))
        }

        let userAgent = request.headers["user-agent"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let clientKey = (userAgent?.isEmpty == false ? userAgent! : request.remoteDescription)

        switch request.method {
        case "DELETE":
            activeClients.removeValue(forKey: clientKey)
            await syncAttachedClientCount()
            return McpHTTPResponse.empty(status: 204)

        case "POST":
            return await handleMcpPost(request, clientKey: clientKey, userAgent: userAgent)

        default:
            return McpHTTPResponse.json(
                status: 405,
                data: Data("{\"error\":\"method_not_allowed\"}".utf8),
                extraHeaders: [("Allow", "POST, DELETE")]
            )
        }
    }

    private func handleMcpPost(
        _ request: McpHTTPRequest,
        clientKey: String,
        userAgent: String?
    ) async -> McpHTTPResponse {
        await recordClientRequest(clientKey: clientKey, userAgent: userAgent)

        let protocolHeader = UnkernelMcpProtocol.negotiateProtocolVersion(
            request.headers["mcp-protocol-version"]
        )
        let extraHeaders = [("MCP-Protocol-Version", protocolHeader)]

        guard !request.body.isEmpty else {
            return rpcErrorHTTPResponse(
                status: 400,
                id: .null,
                code: UnkernelMcpRPCError.parseErrorCode,
                message: "Empty JSON-RPC request body",
                extraHeaders: extraHeaders
            )
        }

        let parsedValue: UnkernelMcpJSONValue
        do {
            parsedValue = try JSONDecoder().decode(UnkernelMcpJSONValue.self, from: request.body)
        } catch {
            return rpcErrorHTTPResponse(
                status: 400,
                id: .null,
                code: UnkernelMcpRPCError.parseErrorCode,
                message: "Parse error: invalid JSON",
                extraHeaders: extraHeaders
            )
        }

        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        switch parsedValue {
        case .object:
            guard let rpcRequest = try? decoder.decode(UnkernelMcpRPCRequest.self, from: request.body) else {
                return rpcErrorHTTPResponse(
                    status: 400,
                    id: .null,
                    code: UnkernelMcpRPCError.invalidRequestCode,
                    message: "Invalid JSON-RPC 2.0 request object",
                    extraHeaders: extraHeaders
                )
            }
            guard let rpcResponse = await dispatcher.handle(rpcRequest) else {
                return McpHTTPResponse.empty(status: 202, extraHeaders: extraHeaders)
            }
            guard let payload = try? encoder.encode(rpcResponse) else {
                return rpcErrorHTTPResponse(
                    status: 500,
                    id: rpcResponse.id,
                    code: UnkernelMcpRPCError.internalErrorCode,
                    message: "Failed to encode JSON-RPC response",
                    extraHeaders: extraHeaders
                )
            }
            return McpHTTPResponse.json(status: 200, data: payload, extraHeaders: extraHeaders)

        case let .array(items):
            guard !items.isEmpty else {
                return rpcErrorHTTPResponse(
                    status: 400,
                    id: .null,
                    code: UnkernelMcpRPCError.invalidRequestCode,
                    message: "Invalid Request: empty JSON-RPC batch",
                    extraHeaders: extraHeaders
                )
            }

            let capped = Array(items.prefix(UnkernelMcpProtocol.maxBatchSize))
            var responses: [UnkernelMcpRPCResponse] = []
            responses.reserveCapacity(capped.count)

            for item in capped {
                guard let itemData = try? encoder.encode(item),
                      let rpcRequest = try? decoder.decode(UnkernelMcpRPCRequest.self, from: itemData)
                else {
                    responses.append(UnkernelMcpRPCResponse(
                        id: .null,
                        error: UnkernelMcpRPCError(
                            code: UnkernelMcpRPCError.invalidRequestCode,
                            message: "Invalid JSON-RPC 2.0 request in batch"
                        )
                    ))
                    continue
                }
                if let resp = await dispatcher.handle(rpcRequest) {
                    responses.append(resp)
                }
            }

            if responses.isEmpty {
                return McpHTTPResponse.empty(status: 202, extraHeaders: extraHeaders)
            }
            guard let payload = try? encoder.encode(responses) else {
                return rpcErrorHTTPResponse(
                    status: 500,
                    id: .null,
                    code: UnkernelMcpRPCError.internalErrorCode,
                    message: "Failed to encode JSON-RPC batch response",
                    extraHeaders: extraHeaders
                )
            }
            return McpHTTPResponse.json(status: 200, data: payload, extraHeaders: extraHeaders)

        default:
            return rpcErrorHTTPResponse(
                status: 400,
                id: .null,
                code: UnkernelMcpRPCError.invalidRequestCode,
                message: "Invalid Request: expected JSON object or batch array",
                extraHeaders: extraHeaders
            )
        }
    }

    private func rpcErrorHTTPResponse(
        status httpStatus: Int,
        id: UnkernelMcpRequestID,
        code: Int,
        message: String,
        extraHeaders: [(String, String)]
    ) -> McpHTTPResponse {
        let resp = UnkernelMcpRPCResponse(
            id: id,
            error: UnkernelMcpRPCError(code: code, message: message)
        )
        let data = (try? JSONEncoder().encode(resp)) ?? Data("{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32603,\"message\":\"internal error\"}}".utf8)
        return McpHTTPResponse.json(status: httpStatus, data: data, extraHeaders: extraHeaders)
    }

    // MARK: - Client Attachment & Status Publishing

    private func recordClientRequest(clientKey: String, userAgent: String?) async {
        activeClients[clientKey] = now()
        pruneExpiredClients()
        status.requestsServed += 1
        if let userAgent, !userAgent.isEmpty {
            status.lastClientUserAgent = userAgent
        }
        publishStatus()
        await syncAttachedClientCount()
    }

    private func pruneExpiredClients() {
        let cutoff = now().addingTimeInterval(-Self.clientIdleWindow)
        activeClients = activeClients.filter { $0.value >= cutoff }
    }

    private func syncAttachedClientCount() async {
        pruneExpiredClients()
        await engine.setLocalMCPAttachedCount(activeClients.count)
    }

    private func startPruneLoopIfNeeded() {
        pruneTask?.cancel()
        pruneTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .seconds(30))
                } catch {
                    return
                }
                await self?.syncAttachedClientCount()
            }
        }
    }

    private func publishStatus() {
        guard lastPublishedStatus != status else { return }
        lastPublishedStatus = status
        for cont in statusContinuations.values {
            cont.yield(status)
        }
    }

    private func removeStatusSubscriber(_ id: UUID) {
        statusContinuations.removeValue(forKey: id)
    }

    // MARK: - Local LAN IPv4 Discovery

    private nonisolated static func localLanIPv4Address() -> String? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }

        var preferred: String?
        var fallback: String?

        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let current = cursor {
            defer { cursor = current.pointee.ifa_next }
            let flags = Int32(current.pointee.ifa_flags)
            guard (flags & IFF_UP) != 0, (flags & IFF_LOOPBACK) == 0 else { continue }
            guard let addr = current.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) else { continue }

            var hostBuffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let result = getnameinfo(
                addr,
                socklen_t(addr.pointee.sa_len),
                &hostBuffer,
                socklen_t(hostBuffer.count),
                nil,
                0,
                NI_NUMERICHOST
            )
            guard result == 0 else { continue }
            let ipLen = hostBuffer.firstIndex(of: 0) ?? hostBuffer.count
            let ip = String(decoding: hostBuffer[..<ipLen].map { UInt8(bitPattern: $0) }, as: UTF8.self)
            guard !ip.isEmpty, !ip.hasPrefix("169.254.") else { continue }

            let name = String(cString: current.pointee.ifa_name)
            if name == "en0" {
                preferred = ip
                break
            } else if fallback == nil {
                fallback = ip
            }
        }
        return preferred ?? fallback
    }
}

// MARK: - Internal HTTP/1.1 Framing & Connection Handler

private final class McpStartContinuationGate: Sendable {
    private let continuation: Mutex<CheckedContinuation<UInt16, Error>?>

    init(_ continuation: CheckedContinuation<UInt16, Error>) {
        self.continuation = Mutex(continuation)
    }

    func resume(returning value: UInt16) {
        let cont = continuation.withLock { box -> CheckedContinuation<UInt16, Error>? in
            let current = box
            box = nil
            return current
        }
        cont?.resume(returning: value)
    }

    func resume(throwing error: Error) {
        let cont = continuation.withLock { box -> CheckedContinuation<UInt16, Error>? in
            let current = box
            box = nil
            return current
        }
        cont?.resume(throwing: error)
    }
}

private struct McpHTTPRequest: Sendable {
    let method: String
    let path: String
    let headers: [String: String]
    let body: Data
    let keepAlive: Bool
    let remoteDescription: String
}

private struct McpHTTPResponse: Sendable {
    let status: Int
    let headers: [(String, String)]
    let body: Data

    static func json(
        status: Int,
        data: Data,
        extraHeaders: [(String, String)] = []
    ) -> McpHTTPResponse {
        var hdrs: [(String, String)] = [
            ("Content-Type", "application/json; charset=utf-8"),
            ("Cache-Control", "no-store"),
        ]
        hdrs.append(contentsOf: extraHeaders)
        return McpHTTPResponse(status: status, headers: hdrs, body: data)
    }

    static func empty(
        status: Int,
        extraHeaders: [(String, String)] = []
    ) -> McpHTTPResponse {
        var hdrs: [(String, String)] = [
            ("Cache-Control", "no-store"),
        ]
        hdrs.append(contentsOf: extraHeaders)
        return McpHTTPResponse(status: status, headers: hdrs, body: Data())
    }

    func serialize(keepAlive: Bool) -> Data {
        var text = "HTTP/1.1 \(status) \(Self.reasonPhrase(for: status))\r\n"
        for (k, v) in headers {
            text += "\(k): \(v)\r\n"
        }
        if status != 204 {
            text += "Content-Length: \(body.count)\r\n"
        }
        text += "Connection: \(keepAlive ? "keep-alive" : "close")\r\n\r\n"
        var out = Data(text.utf8)
        if !body.isEmpty && status != 204 {
            out.append(body)
        }
        return out
    }

    private static func reasonPhrase(for status: Int) -> String {
        switch status {
        case 200: "OK"
        case 202: "Accepted"
        case 204: "No Content"
        case 400: "Bad Request"
        case 401: "Unauthorized"
        case 404: "Not Found"
        case 405: "Method Not Allowed"
        case 413: "Payload Too Large"
        default: "Internal Server Error"
        }
    }
}

private final class McpClientConnection: @unchecked Sendable {
    private static let headerDelimiter = Data([0x0D, 0x0A, 0x0D, 0x0A])
    private static let maxHeaderBytes = 32 * 1024
    private static let maxRequestBodyBytes = 4 * 1024 * 1024

    private let id: UUID
    private let remoteDescription: String
    private let connection: NWConnection
    private let queue: DispatchQueue
    private weak var server: UnkernelMcpServer?

    private var receiveBuffer = Data()
    private var isHandlingHTTP = false
    private var sent100Continue = false
    private var closed = false

    init(
        id: UUID,
        remoteDescription: String,
        connection: NWConnection,
        queue: DispatchQueue,
        server: UnkernelMcpServer
    ) {
        self.id = id
        self.remoteDescription = remoteDescription
        self.connection = connection
        self.queue = queue
        self.server = server
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled:
                self?.close()
            default:
                break
            }
        }
        connection.start(queue: queue)
        receiveNext()
    }

    func close() {
        queue.async { [self] in
            closeOnQueue()
        }
    }

    private func closeOnQueue() {
        guard !closed else { return }
        closed = true
        connection.stateUpdateHandler = nil
        connection.cancel()
        let idCopy = id
        let serverRef = server
        Task { await serverRef?.removeConnection(idCopy) }
    }

    private func receiveNext() {
        guard !closed else { return }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { [weak self] data, _, isComplete, error in
            guard let self, !self.closed else { return }
            if let data, !data.isEmpty {
                self.receiveBuffer.append(data)
                self.drainHTTPOnQueue()
            }
            if error != nil || isComplete {
                self.closeOnQueue()
                return
            }
            self.receiveNext()
        }
    }

    private func drainHTTPOnQueue() {
        guard !isHandlingHTTP, !closed else { return }
        guard let headerEnd = receiveBuffer.range(of: Self.headerDelimiter) else {
            if receiveBuffer.count > Self.maxHeaderBytes {
                closeOnQueue()
            }
            return
        }

        let headData = receiveBuffer.subdata(in: receiveBuffer.startIndex..<headerEnd.lowerBound)
        guard let headText = String(data: headData, encoding: .utf8) else {
            closeOnQueue()
            return
        }

        let lines = headText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else {
            closeOnQueue()
            return
        }
        let tokens = requestLine.split(separator: " ", maxSplits: 2)
        guard tokens.count >= 2 else {
            closeOnQueue()
            return
        }

        let method = String(tokens[0]).uppercased()
        let rawTarget = String(tokens[1])
        let pathOnly = rawTarget.split(separator: "?", maxSplits: 1).first.map(String.init) ?? rawTarget
        let decodedPath = pathOnly.removingPercentEncoding ?? pathOnly

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if let colon = line.firstIndex(of: ":") {
                let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                headers[key] = value
            }
        }

        let bodyStart = headerEnd.upperBound
        let bodyData: Data
        let nextOffset: Data.Index

        if headers["transfer-encoding"]?.lowercased().contains("chunked") == true {
            guard let decoded = decodeChunkedBody(from: receiveBuffer, startingAt: bodyStart) else {
                if headers["expect"]?.lowercased() == "100-continue", !sent100Continue {
                    sent100Continue = true
                    connection.send(content: Data("HTTP/1.1 100 Continue\r\n\r\n".utf8), completion: .idempotent)
                }
                return
            }
            bodyData = decoded.body
            nextOffset = decoded.endIndex
        } else {
            let contentLength = Int(headers["content-length"] ?? "0") ?? 0
            guard contentLength >= 0 else {
                closeOnQueue()
                return
            }
            if contentLength > Self.maxRequestBodyBytes {
                let tooLarge = McpHTTPResponse.json(status: 413, data: Data("{\"error\":\"payload_too_large\"}".utf8))
                sendResponseOnQueue(tooLarge, keepAlive: false)
                return
            }

            let available = receiveBuffer.distance(from: bodyStart, to: receiveBuffer.endIndex)
            if available < contentLength {
                if headers["expect"]?.lowercased() == "100-continue", !sent100Continue {
                    sent100Continue = true
                    connection.send(content: Data("HTTP/1.1 100 Continue\r\n\r\n".utf8), completion: .idempotent)
                }
                return
            }

            bodyData = contentLength > 0
                ? receiveBuffer.subdata(in: bodyStart..<(bodyStart + contentLength))
                : Data()
            nextOffset = bodyStart + contentLength
        }

        sent100Continue = false
        receiveBuffer.removeSubrange(receiveBuffer.startIndex..<nextOffset)

        let keepAlive = headers["connection"]?.lowercased() != "close"
        let request = McpHTTPRequest(
            method: method,
            path: decodedPath,
            headers: headers,
            body: bodyData,
            keepAlive: keepAlive,
            remoteDescription: remoteDescription
        )

        isHandlingHTTP = true
        guard let server else {
            closeOnQueue()
            return
        }

        Task {
            let response = await server.handleHTTPRequest(request)
            self.queue.async {
                guard !self.closed else { return }
                self.sendResponseOnQueue(response, keepAlive: request.keepAlive)
            }
        }
    }

    private func sendResponseOnQueue(_ response: McpHTTPResponse, keepAlive: Bool) {
        let raw = response.serialize(keepAlive: keepAlive)
        connection.send(content: raw, completion: .contentProcessed { [weak self] error in
            guard let self else { return }
            self.isHandlingHTTP = false
            if error != nil || !keepAlive {
                self.closeOnQueue()
                return
            }
            if !self.receiveBuffer.isEmpty {
                self.drainHTTPOnQueue()
            }
        })
    }

    private func decodeChunkedBody(from buffer: Data, startingAt start: Data.Index) -> (body: Data, endIndex: Data.Index)? {
        let crlf = Data([0x0D, 0x0A])
        var cursor = start
        var output = Data()

        while true {
            guard let lineEnd = buffer.range(of: crlf, in: cursor..<buffer.endIndex) else {
                return nil
            }
            let sizeLineData = buffer.subdata(in: cursor..<lineEnd.lowerBound)
            guard let sizeLine = String(data: sizeLineData, encoding: .utf8) else { return nil }
            let hexPart = sizeLine.split(separator: ";", maxSplits: 1).first.map(String.init)?.trimmingCharacters(in: .whitespaces) ?? ""
            guard let chunkLen = Int(hexPart, radix: 16), chunkLen >= 0 else { return nil }

            cursor = lineEnd.upperBound
            if chunkLen == 0 {
                guard buffer.distance(from: cursor, to: buffer.endIndex) >= 2 else { return nil }
                if buffer[cursor] == 0x0D && buffer[cursor + 1] == 0x0A {
                    return (output, cursor + 2)
                }
                guard let trailerEnd = buffer.range(of: Self.headerDelimiter, in: cursor..<buffer.endIndex) else {
                    return nil
                }
                return (output, trailerEnd.upperBound)
            }

            guard output.count + chunkLen <= Self.maxRequestBodyBytes else { return nil }
            guard buffer.distance(from: cursor, to: buffer.endIndex) >= chunkLen + 2 else {
                return nil
            }
            output.append(buffer.subdata(in: cursor..<(cursor + chunkLen)))
            cursor += chunkLen + 2
        }
    }
}
