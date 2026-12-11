import CryptoKit
import Foundation
import Network

// MARK: - HTTP Range Parsing (RFC 9110)

public enum UnkernelByteRangeResult: Sendable, Equatable {
    case full
    case partial(start: UInt64, end: UInt64) // inclusive bounds
    case unsatisfiable
}

public enum UnkernelHTTPRangeParser {
    /// Parses single-range RFC 9110 `Range: bytes=...` headers.
    public static func parse(_ headerValue: String?, fileSize: UInt64) -> UnkernelByteRangeResult {
        guard let raw = headerValue?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return .full
        }
        guard raw.lowercased().hasPrefix("bytes=") else {
            return .unsatisfiable
        }
        guard fileSize > 0 else {
            return .unsatisfiable
        }
        let spec = String(raw.dropFirst(6)).trimmingCharacters(in: .whitespaces)
        if spec.contains(",") { return .unsatisfiable }
        let parts = spec.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2 else { return .unsatisfiable }

        let startStr = parts[0].trimmingCharacters(in: .whitespaces)
        let endStr = parts[1].trimmingCharacters(in: .whitespaces)

        if startStr.isEmpty {
            // Suffix byte range: bytes=-N
            guard let suffixLen = UInt64(endStr), suffixLen > 0 else { return .unsatisfiable }
            let start = suffixLen >= fileSize ? 0 : (fileSize - suffixLen)
            return .partial(start: start, end: fileSize - 1)
        }

        guard let start = UInt64(startStr), start < fileSize else {
            return .unsatisfiable
        }

        if endStr.isEmpty {
            return .partial(start: start, end: fileSize - 1)
        }

        guard let requestedEnd = UInt64(endStr), requestedEnd >= start else {
            return .unsatisfiable
        }
        let clampedEnd = min(requestedEnd, fileSize - 1)
        return .partial(start: start, end: clampedEnd)
    }
}

// MARK: - RFC 6455 WebSocket Frame Codec

public enum UnkernelWebSocketOpcode: UInt8, Sendable, Equatable {
    case continuation = 0x0
    case text = 0x1
    case binary = 0x2
    case close = 0x8
    case ping = 0x9
    case pong = 0xA
}

public struct UnkernelWebSocketFrame: Sendable, Equatable {
    public let fin: Bool
    public let opcode: UnkernelWebSocketOpcode
    public let payload: Data

    public init(fin: Bool = true, opcode: UnkernelWebSocketOpcode, payload: Data) {
        self.fin = fin
        self.opcode = opcode
        self.payload = payload
    }

    /// Encodes an unmasked server-to-client RFC 6455 WebSocket frame.
    public func encodeServerFrame() -> Data {
        let len = payload.count
        var header = Data(capacity: 10 + len)
        header.append((fin ? 0x80 : 0x00) | (opcode.rawValue & 0x0F))
        if len <= 125 {
            header.append(UInt8(len))
        } else if len <= 65535 {
            header.append(126)
            header.append(UInt8((len >> 8) & 0xFF))
            header.append(UInt8(len & 0xFF))
        } else {
            header.append(127)
            let len64 = UInt64(len)
            for shift in stride(from: 56, through: 0, by: -8) {
                header.append(UInt8((len64 >> shift) & 0xFF))
            }
        }
        header.append(payload)
        return header
    }

    /// Encodes a masked client-to-server RFC 6455 WebSocket frame (useful for tests and client tooling).
    public func encodeClientFrame(maskKey: (UInt8, UInt8, UInt8, UInt8) = (0x37, 0xFA, 0x21, 0x3D)) -> Data {
        let len = payload.count
        var out = Data(capacity: 14 + len)
        out.append((fin ? 0x80 : 0x00) | (opcode.rawValue & 0x0F))
        if len <= 125 {
            out.append(0x80 | UInt8(len))
        } else if len <= 65535 {
            out.append(0x80 | 126)
            out.append(UInt8((len >> 8) & 0xFF))
            out.append(UInt8(len & 0xFF))
        } else {
            out.append(0x80 | 127)
            let len64 = UInt64(len)
            for shift in stride(from: 56, through: 0, by: -8) {
                out.append(UInt8((len64 >> shift) & 0xFF))
            }
        }
        let mask = [maskKey.0, maskKey.1, maskKey.2, maskKey.3]
        out.append(contentsOf: mask)
        if len > 0 {
            var masked = Data(count: len)
            masked.withUnsafeMutableBytes { dst in
                payload.withUnsafeBytes { src in
                    for i in 0..<len {
                        dst[i] = src[i] ^ mask[i & 3]
                    }
                }
            }
            out.append(masked)
        }
        return out
    }

    /// Computes RFC 6455 `Sec-WebSocket-Accept` using CryptoKit `Insecure.SHA1`.
    public static func acceptKey(for clientKey: String) -> String {
        let magic = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
        let digest = Insecure.SHA1.hash(data: Data((clientKey + magic).utf8))
        return Data(digest).base64EncodedString()
    }
}

public enum UnkernelWebSocketProtocolError: Error, Sendable, Equatable {
    case invalidOpcode
    case frameTooLarge
    case unexpectedContinuation
}

public struct UnkernelWebSocketFrameParser: Sendable {
    private static let maxFrameBytes = 16 * 1024 * 1024
    private var buffer = Data()
    private var fragmentedOpcode: UnkernelWebSocketOpcode?
    private var fragmentedPayload = Data()

    public init() {}

    public mutating func append(_ chunk: Data) {
        buffer.append(chunk)
    }

    public mutating func nextMessage() -> Result<UnkernelWebSocketFrame?, UnkernelWebSocketProtocolError> {
        while true {
            guard buffer.count >= 2 else { return .success(nil) }
            let base = buffer.startIndex
            let b0 = buffer[base]
            let b1 = buffer[base + 1]
            let fin = (b0 & 0x80) != 0
            guard let opcode = UnkernelWebSocketOpcode(rawValue: b0 & 0x0F) else {
                return .failure(.invalidOpcode)
            }
            let masked = (b1 & 0x80) != 0
            var length = UInt64(b1 & 0x7F)
            var offset = 2

            if length == 126 {
                guard buffer.count >= offset + 2 else { return .success(nil) }
                length = (UInt64(buffer[base + offset]) << 8) | UInt64(buffer[base + offset + 1])
                offset += 2
            } else if length == 127 {
                guard buffer.count >= offset + 8 else { return .success(nil) }
                length = 0
                for i in 0..<8 {
                    length = (length << 8) | UInt64(buffer[base + offset + i])
                }
                offset += 8
            }

            guard length <= UInt64(Self.maxFrameBytes) else {
                return .failure(.frameTooLarge)
            }

            let maskLen = masked ? 4 : 0
            let totalLen = offset + maskLen + Int(length)
            guard buffer.count >= totalLen else { return .success(nil) }

            var payload: Data
            if masked {
                let m0 = buffer[base + offset]
                let m1 = buffer[base + offset + 1]
                let m2 = buffer[base + offset + 2]
                let m3 = buffer[base + offset + 3]
                let mask = [m0, m1, m2, m3]
                let payloadStart = base + offset + 4
                let count = Int(length)
                var unmasked = Data(count: count)
                unmasked.withUnsafeMutableBytes { dst in
                    buffer.withUnsafeBytes { src in
                        let srcOffset = payloadStart - buffer.startIndex
                        for i in 0..<count {
                            dst[i] = src[srcOffset + i] ^ mask[i & 3]
                        }
                    }
                }
                payload = unmasked
            } else {
                let payloadStart = base + offset
                payload = buffer.subdata(in: payloadStart..<(payloadStart + Int(length)))
            }

            buffer.removeSubrange(base..<(base + totalLen))

            // Control frames may be interleaved inside fragmented data messages.
            if opcode == .close || opcode == .ping || opcode == .pong {
                return .success(UnkernelWebSocketFrame(fin: true, opcode: opcode, payload: payload))
            }

            if opcode == .continuation {
                guard let activeOpcode = fragmentedOpcode else {
                    return .failure(.unexpectedContinuation)
                }
                guard fragmentedPayload.count + payload.count <= Self.maxFrameBytes else {
                    return .failure(.frameTooLarge)
                }
                fragmentedPayload.append(payload)
                if fin {
                    let complete = fragmentedPayload
                    fragmentedPayload = Data()
                    fragmentedOpcode = nil
                    return .success(UnkernelWebSocketFrame(fin: true, opcode: activeOpcode, payload: complete))
                }
                continue
            }

            if fin {
                return .success(UnkernelWebSocketFrame(fin: true, opcode: opcode, payload: payload))
            } else {
                fragmentedOpcode = opcode
                fragmentedPayload = payload
            }
        }
    }
}

// MARK: - Block Images & PTY Client Messages

public struct UnkernelBlockImageInfo: Sendable, Equatable, Identifiable {
    public var id: String { name }
    public let name: String
    public let url: URL
    public let size: UInt64
    public let isBundled: Bool

    public init(name: String, url: URL, size: UInt64, isBundled: Bool) {
        self.name = name
        self.url = url
        self.size = size
        self.isBundled = isBundled
    }
}

/// Incoming client message received over `WS /pty/<sessionId>` (e.g. from `TerminalXtermView`).
public enum UnkernelPTYClientMessage: Sendable, Equatable {
    case input(Data)
    case resize(cols: Int, rows: Int)
    case signal(UnkernelPTYSignal)
}

public enum UnkernelLoopbackServerError: Error, LocalizedError, Sendable, Equatable {
    case alreadyRunning
    case listenerFailed(String)
    case missingPort
    case controlChannelNotConnected

    public var errorDescription: String? {
        switch self {
        case .alreadyRunning: "UnkernelLoopbackServer is already running."
        case let .listenerFailed(msg): "UnkernelLoopbackServer failed to start: \(msg)"
        case .missingPort: "UnkernelLoopbackServer did not bind an ephemeral port."
        case .controlChannelNotConnected: "Unkernel control WebSocket (/ctrl) is not connected."
        }
    }
}

/// Injectable off-main DNS resolver for `GET /dns` (defaults to `UnkernelEgressIPFilter.resolveAllowedAddresses`).
public typealias UnkernelDNSResolver = @Sendable (
    _ hostname: String,
    _ port: UInt16,
    _ allowLanEgress: Bool
) throws -> [UnkernelResolvedEgressAddress]

// MARK: - UnkernelLoopbackServer

/// Strictly `127.0.0.1:0` HTTP/1.1 + RFC 6455 WebSocket loopback host for Unkernel.
///
/// Serves:
/// - `COOP: same-origin`, `COEP: require-corp`, `CORP: same-origin` on EVERY response
/// - Per-launch 256-bit random bearer auth (`/t/<token>/`, `?t=`, `X-Unkernel-Token`, `Sec-WebSocket-Protocol`)
/// - `GET`/`HEAD /block/<name>`: RFC 9110 `Range` streaming block images via `FileHandle`
/// - `GET /dns?host=<name>`: Host-side DNS-first IPv4 resolution (gives guest real public IPs for `fx web_fetch`)
/// - `WS /wisp`: Wisp v1 TCP multiplexer with DNS-first egress filter
/// - `/io/io/*` (RW workspace), `/io/library/*` (RO OfflineStore files), and `/io/*` (legacy RW alias)
/// - `WS /ctrl`: Bidirectional JSON-RPC + event channel between Swift and `harness.html`
/// - `WS /pty/<sessionId>`: Live PTY WebSocket with immediate 64 KiB `UnkernelPTYBuffer` replay on connect
public actor UnkernelLoopbackServer {
    public nonisolated let token: String
    public let resourcesRoot: URL
    public let nineP: UnkernelNinePBridge

    private let listenerQueue = DispatchQueue(label: "com.capybaraharmony.cobalt.unkernel.loopback", qos: .userInitiated)
    private let dnsQueue = DispatchQueue(label: "com.capybaraharmony.cobalt.unkernel.loopback.dns", qos: .userInitiated, attributes: .concurrent)
    private let dnsResolver: UnkernelDNSResolver
    private var listener: NWListener?
    private var boundPort: UInt16 = 0
    private var allowLanEgress: Bool
    private var llmProxyPort: UInt16?
    private var blockSearchDirectories: [URL]
    private var blockImages: [String: UnkernelBlockImageInfo] = [:]

    private var connections: [UUID: ClientConnection] = [:]
    private var controlConnectionIDs: Set<UUID> = []
    private var wispSessions: [UUID: UnkernelWispSession] = [:]
    private var ptySubscribers: [String: Set<UUID>] = [:]
    private var ptyBuffers: [String: UnkernelPTYBuffer] = [:]

    private var onControlMessage: (@Sendable (String) -> Void)?
    private var onControlStateChange: (@Sendable (Bool) -> Void)?
    private var onWispMetrics: (@Sendable (UnkernelWispMetrics) -> Void)?
    private var onPTYClientMessage: (@Sendable (String, UnkernelPTYClientMessage) -> Void)?

    // Session telemetry counters (reset on VM boot, read on teardown)
    private var completedWispMetrics = UnkernelWispMetrics()
    private var activeWispMetricsBySession: [UUID: UnkernelWispMetrics] = [:]
    private var unexpectedNinePErrors = 0
    private var lastNinePErrorLogAt: ContinuousClock.Instant?

    public init(
        resourcesRoot: URL,
        nineP: UnkernelNinePBridge,
        blockSearchDirectories: [URL] = [],
        allowLanEgress: Bool = false,
        llmProxyPort: UInt16? = nil,
        token: String? = nil,
        dnsResolver: @escaping UnkernelDNSResolver = { hostname, port, allowLanEgress in
            try UnkernelEgressIPFilter.resolveAllowedAddresses(
                hostname: hostname,
                port: port,
                allowLanEgress: allowLanEgress
            )
        },
        onControlMessage: (@Sendable (String) -> Void)? = nil,
        onControlStateChange: (@Sendable (Bool) -> Void)? = nil,
        onWispMetrics: (@Sendable (UnkernelWispMetrics) -> Void)? = nil,
        onPTYClientMessage: (@Sendable (String, UnkernelPTYClientMessage) -> Void)? = nil
    ) {
        let canonicalResources = resourcesRoot.resolvingSymlinksInPath().standardizedFileURL
        self.resourcesRoot = canonicalResources
        self.nineP = nineP
        self.allowLanEgress = allowLanEgress
        self.llmProxyPort = (llmProxyPort ?? 0) > 0 ? llmProxyPort : nil
        self.token = token ?? Self.generateBearerToken()
        self.dnsResolver = dnsResolver
        self.onControlMessage = onControlMessage
        self.onControlStateChange = onControlStateChange
        self.onWispMetrics = onWispMetrics
        self.onPTYClientMessage = onPTYClientMessage

        var defaultSearch: [URL] = []
        if !RunningTests.now {
            let unkernelDir = AppGroup.directory("Unkernel")
            defaultSearch.append(unkernelDir)
            defaultSearch.append(unkernelDir.appendingPathComponent("images", isDirectory: true))
            if let devDist = Self.devRootfsDistDirectoryURL() {
                defaultSearch.append(devDist)
            }
        }
        defaultSearch.append(canonicalResources.appendingPathComponent("vendor", isDirectory: true))
        defaultSearch.append(canonicalResources)
        defaultSearch.append(contentsOf: blockSearchDirectories)
        self.blockSearchDirectories = defaultSearch.map { $0.resolvingSymlinksInPath().standardizedFileURL }
    }

    /// Resolves `<repo>/deploy/unkernel/dist` for macOS debug runs without touching the filesystem on init.
    public static func devRootfsDistDirectoryURL() -> URL? {
        #if os(macOS) && DEBUG
        // .../apple/CobaltKit/Sources/CobaltKit/Unkernel/UnkernelLoopbackServer.swift -> 6 parents up = repo root
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<6 {
            url.deleteLastPathComponent()
        }
        return url.appendingPathComponent("deploy/unkernel/dist", isDirectory: true)
        #else
        return nil
        #endif
    }

    public static func generateBearerToken() -> String {
        let key = SymmetricKey(size: .bits256)
        return key.withUnsafeBytes { bytes in
            bytes.map { String(format: "%02x", $0) }.joined()
        }
    }

    // MARK: - Lifecycle

    /// Starts `NWListener` bound strictly to `127.0.0.1:0` and returns the ephemeral port.
    public func start() async throws -> UInt16 {
        MainThreadGuard.assertOffMain()
        if listener != nil, boundPort > 0 {
            return boundPort
        }
        guard listener == nil else {
            throw UnkernelLoopbackServerError.alreadyRunning
        }

        discoverBlockImages()

        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let params = NWParameters(tls: nil, tcp: tcp)
        params.allowLocalEndpointReuse = true
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)

        let nwListener = try NWListener(using: params)
        self.listener = nwListener

        let port: UInt16 = try await withCheckedThrowingContinuation { continuation in
            let gate = StartContinuationGate(continuation)

            nwListener.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    if let assignedPort = nwListener.port?.rawValue, assignedPort > 0 {
                        gate.resume(returning: assignedPort)
                    } else {
                        gate.resume(throwing: UnkernelLoopbackServerError.missingPort)
                    }
                case let .failed(error):
                    gate.resume(throwing: UnkernelLoopbackServerError.listenerFailed(error.localizedDescription))
                    Task { await self?.stop() }
                case .cancelled:
                    gate.resume(throwing: UnkernelLoopbackServerError.listenerFailed("Cancelled before ready"))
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

        self.boundPort = port
        return port
    }

    public func stop() {
        listener?.stateUpdateHandler = nil
        listener?.newConnectionHandler = nil
        listener?.cancel()
        listener = nil
        boundPort = 0

        let hadControl = !controlConnectionIDs.isEmpty
        controlConnectionIDs.removeAll()
        ptySubscribers.removeAll()

        let activeWisp = wispSessions
        wispSessions.removeAll()
        for (id, session) in activeWisp {
            foldWispSessionMetrics(id)
            Task { await session.shutdown() }
        }

        let active = connections.values
        connections.removeAll()
        for conn in active {
            conn.close()
        }

        if hadControl {
            onControlStateChange?(false)
        }
    }

    /// Returns cumulative Wisp proxy metrics recorded during the current VM session.
    public func latestWispMetrics() -> UnkernelWispMetrics {
        var total = completedWispMetrics
        for sessionMetrics in activeWispMetricsBySession.values {
            total.activeStreams += sessionMetrics.activeStreams
            total.totalConnections += sessionMetrics.totalConnections
            total.blockedConnections += sessionMetrics.blockedConnections
            total.failedConnections += sessionMetrics.failedConnections
            total.bytesSentToRemote += sessionMetrics.bytesSentToRemote
            total.bytesReceivedFromRemote += sessionMetrics.bytesReceivedFromRemote
        }
        return total
    }

    /// Returns the number of unexpected 9P failures (`httpStatus >= 500`, `EACCES`, `EROFS`) in the current VM session.
    public func unexpectedNinePErrorCount() -> Int {
        unexpectedNinePErrors
    }

    /// Resets per-VM-session Wisp and 9P telemetry counters (called on VM boot).
    public func resetSessionTelemetryCounters() {
        completedWispMetrics = UnkernelWispMetrics()
        activeWispMetricsBySession.removeAll()
        unexpectedNinePErrors = 0
        lastNinePErrorLogAt = nil
    }

    private func foldWispSessionMetrics(_ id: UUID) {
        guard let sessionMetrics = activeWispMetricsBySession.removeValue(forKey: id) else { return }
        completedWispMetrics.totalConnections += sessionMetrics.totalConnections
        completedWispMetrics.blockedConnections += sessionMetrics.blockedConnections
        completedWispMetrics.failedConnections += sessionMetrics.failedConnections
        completedWispMetrics.bytesSentToRemote += sessionMetrics.bytesSentToRemote
        completedWispMetrics.bytesReceivedFromRemote += sessionMetrics.bytesReceivedFromRemote
    }

    private func recordUnexpectedNinePError(posixCode: String, httpStatus: Int) {
        unexpectedNinePErrors += 1
        let now = ContinuousClock.now
        if let last = lastNinePErrorLogAt, now - last < .seconds(5) {
            return
        }
        lastNinePErrorLogAt = now
        Telemetry.log(.warn, .app, "unkernel 9p unexpected error", data: [
            "posix_code": .string(posixCode),
            "status": .int(httpStatus),
            "count": .int(unexpectedNinePErrors),
        ])
    }

    public func port() -> UInt16 {
        boundPort
    }

    public func isRunning() -> Bool {
        listener != nil && boundPort > 0
    }

    // MARK: - Configuration & Callbacks

    public func setCallbacks(
        onControlMessage: (@Sendable (String) -> Void)? = nil,
        onControlStateChange: (@Sendable (Bool) -> Void)? = nil,
        onWispMetrics: (@Sendable (UnkernelWispMetrics) -> Void)? = nil,
        onPTYClientMessage: (@Sendable (String, UnkernelPTYClientMessage) -> Void)? = nil
    ) {
        if let onControlMessage { self.onControlMessage = onControlMessage }
        if let onControlStateChange { self.onControlStateChange = onControlStateChange }
        if let onWispMetrics { self.onWispMetrics = onWispMetrics }
        if let onPTYClientMessage { self.onPTYClientMessage = onPTYClientMessage }
    }

    public func setPTYClientMessageHandler(_ handler: (@Sendable (String, UnkernelPTYClientMessage) -> Void)?) {
        self.onPTYClientMessage = handler
    }

    public func setAllowLanEgress(_ allow: Bool) {
        self.allowLanEgress = allow
        for session in wispSessions.values {
            Task { await session.setAllowLanEgress(allow) }
        }
    }

    public func setLLMProxyPort(_ port: UInt16?) {
        let normalized = (port ?? 0) > 0 ? port : nil
        self.llmProxyPort = normalized
        for session in wispSessions.values {
            Task { await session.setLLMProxyPort(normalized) }
        }
    }

    public func currentLLMProxyPort() -> UInt16? {
        llmProxyPort
    }

    public func addBlockSearchDirectory(_ directory: URL) {
        let canonical = directory.resolvingSymlinksInPath().standardizedFileURL
        if !blockSearchDirectories.contains(canonical) {
            blockSearchDirectories.insert(canonical, at: 0)
        }
    }

    // MARK: - URL Builders

    /// URL that loads `harness.html` under `/t/<token>/` so relative ES module imports
    /// are authenticated without relying on cookies.
    public func harnessURL(profile: UnkernelProfile = .full, imageName: String? = nil) -> URL? {
        guard boundPort > 0 else { return nil }
        var comps = URLComponents()
        comps.scheme = "http"
        comps.host = "127.0.0.1"
        comps.port = Int(boundPort)
        comps.path = "/t/\(token)/harness.html"
        var items = [
            URLQueryItem(name: "t", value: token),
            URLQueryItem(name: "profile", value: profile.rawValue),
        ]
        if let imageName, !imageName.isEmpty {
            items.append(URLQueryItem(name: "image", value: imageName))
        }
        comps.queryItems = items
        return comps.url
    }

    /// Dedicated WebSocket URL for `TerminalXtermView` to attach to a PTY session.
    public func ptyWebSocketURL(sessionId: String) -> URL? {
        guard boundPort > 0 else { return nil }
        let safeID = sessionId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? sessionId
        var comps = URLComponents()
        comps.scheme = "ws"
        comps.host = "127.0.0.1"
        comps.port = Int(boundPort)
        comps.path = "/t/\(token)/pty/\(safeID)"
        comps.queryItems = [URLQueryItem(name: "t", value: token)]
        return comps.url
    }

    /// URL that loads `terminal.html` under `/t/<token>/` for `TerminalXtermView`.
    public func terminalURL(sessionId: String, fontSize: Int = 13) -> URL? {
        guard boundPort > 0 else { return nil }
        let clampedFont = max(10, min(18, fontSize))
        var comps = URLComponents()
        comps.scheme = "http"
        comps.host = "127.0.0.1"
        comps.port = Int(boundPort)
        comps.path = "/t/\(token)/terminal.html"
        comps.queryItems = [
            URLQueryItem(name: "sessionId", value: sessionId),
            URLQueryItem(name: "t", value: token),
            URLQueryItem(name: "fontSize", value: String(clampedFont)),
        ]
        return comps.url
    }

    // MARK: - Control Channel (`WS /ctrl`)

    public func hasControlConnection() -> Bool {
        !controlConnectionIDs.isEmpty
    }

    /// Sends a JSON-RPC text message to the connected `harness.html` control WebSocket(s).
    public func sendControlText(_ text: String) throws {
        guard !controlConnectionIDs.isEmpty else {
            throw UnkernelLoopbackServerError.controlChannelNotConnected
        }
        let payload = Data(text.utf8)
        for connID in controlConnectionIDs {
            connections[connID]?.sendWebSocketText(payload)
        }
    }

    // MARK: - PTY Channel (`WS /pty/<sessionId>`)

    /// Registers a session's 64 KiB circular buffer so newly connected `/pty/<sessionId>` clients
    /// immediately receive full scrollback replay.
    public func registerPTYBuffer(sessionId: String, buffer: UnkernelPTYBuffer) {
        ptyBuffers[sessionId] = buffer
    }

    public func unregisterPTYBuffer(sessionId: String) {
        ptyBuffers.removeValue(forKey: sessionId)
        if let subs = ptySubscribers.removeValue(forKey: sessionId) {
            for id in subs {
                connections[id]?.closeWebSocketNormal()
            }
        }
    }

    /// Fans out live PTY stdout bytes to all currently attached `WS /pty/<sessionId>` clients.
    public func broadcastPTYOutput(sessionId: String, data: Data) {
        guard !data.isEmpty, let subs = ptySubscribers[sessionId], !subs.isEmpty else { return }
        for connID in subs {
            connections[connID]?.sendWebSocketBinary(data)
        }
    }

    /// Notifies attached `WS /pty/<sessionId>` clients that the shell exited.
    public func broadcastPTYExit(sessionId: String, exitCode: Int32) {
        guard let subs = ptySubscribers[sessionId], !subs.isEmpty else { return }
        let json = "{\"t\":\"exit\",\"code\":\(exitCode)}"
        let payload = Data(json.utf8)
        for connID in subs {
            connections[connID]?.sendWebSocketText(payload)
        }
    }

    // MARK: - Block Images

    public func registerBlockImage(name: String, url: URL, isBundled: Bool = false) throws -> UnkernelBlockImageInfo {
        MainThreadGuard.assertOffMain()
        guard let safeName = sanitizeBlockName(name) else {
            throw UnkernelError.pathTraversal(name)
        }
        let resolved = url.resolvingSymlinksInPath().standardizedFileURL
        let attrs = try FileManager.default.attributesOfItem(atPath: resolved.path)
        let size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
        let info = UnkernelBlockImageInfo(name: safeName, url: resolved, size: size, isBundled: isBundled)
        blockImages[safeName] = info
        return info
    }

    public func listBlockImages() -> [UnkernelBlockImageInfo] {
        blockImages.values.sorted { lhs, rhs in
            if lhs.isBundled != rhs.isBundled { return lhs.isBundled }
            return lhs.name < rhs.name
        }
    }

    /// Re-scans all configured block image directories off main and returns the updated list.
    public func refreshBlockImages() -> [UnkernelBlockImageInfo] {
        MainThreadGuard.assertOffMain()
        discoverBlockImages()
        return listBlockImages()
    }

    public func blockImage(named name: String) -> UnkernelBlockImageInfo? {
        guard let safeName = sanitizeBlockName(name) else { return nil }
        if let registered = blockImages[safeName] {
            return registered
        }
        return locateBlockImageInSearchPaths(safeName)
    }

    private func discoverBlockImages() {
        let fm = FileManager.default
        for dir in blockSearchDirectories {
            guard let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else {
                continue
            }
            let isBundled = dir.path.hasPrefix(resourcesRoot.path)
            for item in items where item.pathExtension.lowercased() == "erofs" {
                let name = item.lastPathComponent
                if blockImages[name] == nil {
                    _ = try? registerBlockImage(name: name, url: item, isBundled: isBundled)
                }
            }
        }
        if let customPath = ProcessInfo.processInfo.environment["UNKERNEL_CUSTOM_EROFS"],
           !customPath.isEmpty,
           fm.fileExists(atPath: customPath)
        {
            let customURL = URL(fileURLWithPath: customPath)
            _ = try? registerBlockImage(name: customURL.lastPathComponent, url: customURL, isBundled: false)
        }
    }

    private func locateBlockImageInSearchPaths(_ safeName: String) -> UnkernelBlockImageInfo? {
        let fm = FileManager.default
        for dir in blockSearchDirectories {
            let candidate = dir.appendingPathComponent(safeName).resolvingSymlinksInPath().standardizedFileURL
            let dirPrefix = dir.path.hasSuffix("/") ? dir.path : (dir.path + "/")
            guard candidate.path.hasPrefix(dirPrefix) else { continue }
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: candidate.path, isDirectory: &isDir), !isDir.boolValue,
               let attrs = try? fm.attributesOfItem(atPath: candidate.path),
               let size = (attrs[.size] as? NSNumber)?.uint64Value
            {
                let info = UnkernelBlockImageInfo(
                    name: safeName,
                    url: candidate,
                    size: size,
                    isBundled: dir.path.hasPrefix(resourcesRoot.path)
                )
                blockImages[safeName] = info
                return info
            }
        }
        return nil
    }

    private func sanitizeBlockName(_ name: String) -> String? {
        guard !name.isEmpty,
              !name.contains("/"),
              !name.contains("\\"),
              !name.contains("\0"),
              !name.contains(".."),
              name != "."
        else {
            return nil
        }
        return name
    }

    // MARK: - Connection Management

    private func accept(_ nwConnection: NWConnection) {
        let id = UUID()
        let conn = ClientConnection(
            id: id,
            connection: nwConnection,
            queue: listenerQueue,
            server: self
        )
        connections[id] = conn
        conn.start()
    }

    fileprivate func removeConnection(_ id: UUID) {
        connections.removeValue(forKey: id)
        if let wisp = wispSessions.removeValue(forKey: id) {
            foldWispSessionMetrics(id)
            Task { await wisp.shutdown() }
        }
        if controlConnectionIDs.remove(id) != nil, controlConnectionIDs.isEmpty {
            onControlStateChange?(false)
        }
        for sessionId in Array(ptySubscribers.keys) {
            ptySubscribers[sessionId]?.remove(id)
            if ptySubscribers[sessionId]?.isEmpty == true {
                ptySubscribers.removeValue(forKey: sessionId)
            }
        }
    }

    fileprivate func registerControlConnection(_ id: UUID) {
        let wasEmpty = controlConnectionIDs.isEmpty
        controlConnectionIDs.insert(id)
        if wasEmpty {
            onControlStateChange?(true)
        }
    }

    fileprivate func registerWispSession(_ id: UUID, sender: any UnkernelWispBinarySender) -> UnkernelWispSession {
        let session = UnkernelWispSession(
            sender: sender,
            allowLanEgress: allowLanEgress,
            llmProxyPort: llmProxyPort
        ) { [weak self] metrics in
            Task { await self?.deliverWispMetrics(sessionID: id, metrics) }
        }
        wispSessions[id] = session
        return session
    }

    fileprivate func registerPTYSubscriber(_ id: UUID, sessionId: String) -> Data? {
        ptySubscribers[sessionId, default: []].insert(id)
        guard let buffer = ptyBuffers[sessionId] else { return nil }
        let snap = buffer.snapshot()
        return snap.data.isEmpty ? nil : snap.data
    }

    fileprivate func deliverControlMessage(_ text: String) {
        onControlMessage?(text)
    }

    fileprivate func deliverWispMetrics(sessionID: UUID, _ metrics: UnkernelWispMetrics) {
        if wispSessions[sessionID] != nil {
            activeWispMetricsBySession[sessionID] = metrics
        }
        onWispMetrics?(metrics)
    }

    fileprivate func deliverPTYClientMessage(sessionId: String, message: UnkernelPTYClientMessage) {
        onPTYClientMessage?(sessionId, message)
    }

    // MARK: - Authentication

    public nonisolated func isAuthorized(
        path: String,
        queryItems: [String: String],
        headers: [String: String]
    ) -> (authorized: Bool, strippedPath: String, echoedSubprotocol: String?) {
        let tokenPrefix = "/t/\(token)/"
        if path.hasPrefix("/t/") {
            let afterT = path.dropFirst(3)
            if let slash = afterT.firstIndex(of: "/") {
                let supplied = String(afterT[..<slash])
                if constantTimeEqual(supplied, token) {
                    let remainder = "/" + String(afterT[afterT.index(after: slash)...])
                    return (true, remainder, matchedWebSocketSubprotocol(headers))
                }
            }
        }
        if path.hasPrefix(tokenPrefix) {
            let remainder = "/" + String(path.dropFirst(tokenPrefix.count))
            return (true, remainder, matchedWebSocketSubprotocol(headers))
        }
        if let qToken = queryItems["t"], constantTimeEqual(qToken, token) {
            return (true, path, matchedWebSocketSubprotocol(headers))
        }
        if let hToken = headers["x-unkernel-token"], constantTimeEqual(hToken, token) {
            return (true, path, matchedWebSocketSubprotocol(headers))
        }
        if let proto = matchedWebSocketSubprotocol(headers) {
            return (true, path, proto)
        }
        return (false, path, nil)
    }

    private nonisolated func matchedWebSocketSubprotocol(_ headers: [String: String]) -> String? {
        guard let raw = headers["sec-websocket-protocol"] else { return nil }
        let expected = "unkernel.\(token)"
        for part in raw.split(separator: ",") {
            let trimmed = part.trimmingCharacters(in: .whitespaces)
            if constantTimeEqual(trimmed, expected) {
                return trimmed
            }
        }
        return nil
    }

    private nonisolated func constantTimeEqual(_ a: String, _ b: String) -> Bool {
        let ab = Array(a.utf8)
        let bb = Array(b.utf8)
        guard ab.count == bb.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<ab.count {
            diff |= ab[i] ^ bb[i]
        }
        return diff == 0
    }

    // MARK: - HTTP Request Routing

    fileprivate func handleHTTPRequest(_ request: HTTPRequest) async -> HTTPResponse {
        let auth = isAuthorized(path: request.path, queryItems: request.query, headers: request.headers)
        guard auth.authorized else {
            return HTTPResponse.json(status: 403, body: ["error": "forbidden"])
        }

        let path = auth.strippedPath

        // 1. Block device endpoint: GET/HEAD /block/<name>
        if path.hasPrefix("/block/") {
            let name = String(path.dropFirst("/block/".count))
            return handleBlockRequest(method: request.method, name: name, headers: request.headers)
        }

        // 2. Host-side DNS lookup endpoint: GET /dns?host=<hostname>
        if path == "/dns" {
            return await handleDNSRequest(method: request.method, query: request.query)
        }

        // 3. Streaming 9P disk endpoints: /io/io/* (RW), /io/library/* (RO), legacy /io/* (RW)
        if path.hasPrefix("/io/") || path == "/io" {
            return await handleNinePRequest(
                method: request.method,
                path: path,
                query: request.query,
                headers: request.headers,
                body: request.body
            )
        }

        // 4. Static bundled resources (harness.html, harness.js, vendor/*, etc.)
        if request.method == "GET" || request.method == "HEAD" {
            return handleStaticRequest(method: request.method, path: path, headers: request.headers)
        }

        return HTTPResponse.json(status: 405, body: ["error": "method not allowed"])
    }

    private struct DNSLookupResponse: Encodable, Sendable {
        let ips: [String]
        let synthetic: Bool
    }

    private func handleDNSRequest(method: String, query: [String: String]) async -> HTTPResponse {
        guard method == "GET" else {
            return HTTPResponse.json(status: 405, body: ["error": "method not allowed"])
        }
        var rawHost = (query["host"] ?? query["name"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if rawHost.count > 1, rawHost.hasSuffix(".") {
            rawHost.removeLast()
        }
        guard !rawHost.isEmpty, rawHost.count <= 255 else {
            return HTTPResponse.json(status: 400, body: ["error": "invalid_host", "code": "EINVAL"])
        }

        let lower = rawHost.lowercased()
        // Keep the isolated LLM virtual host on Wisp's synthetic IP map so Wisp CONNECT carries
        // the hostname `cobalt-llm.internal` for host-side port interception.
        if lower == UnkernelWispSession.llmProxyHostname
            || lower.hasSuffix(".\(UnkernelWispSession.llmProxyHostname)")
        {
            return HTTPResponse.encodable(status: 200, value: DNSLookupResponse(ips: [], synthetic: true))
        }

        let host = rawHost
        let lanAllowed = allowLanEgress
        let resolver = dnsResolver
        let queue = dnsQueue
        let resolution: Result<[UnkernelResolvedEgressAddress], UnkernelEgressResolutionError> = await withCheckedContinuation { continuation in
            queue.async {
                do {
                    let addrs = try resolver(host, 443, lanAllowed)
                    continuation.resume(returning: .success(addrs))
                } catch let error as UnkernelEgressResolutionError {
                    continuation.resume(returning: .failure(error))
                } catch {
                    continuation.resume(returning: .failure(.dnsFailed(host)))
                }
            }
        }

        switch resolution {
        case let .success(addresses):
            let maxRecords = 8
            var seen: Set<String> = []
            var directIPv4: [String] = []
            var embeddedIPv4: [String] = []

            for addr in addresses {
                switch addr {
                case .ipv4:
                    let str = addr.stringValue
                    if seen.insert(str).inserted {
                        directIPv4.append(str)
                    }
                case .ipv6:
                    if let v4 = addr.ipv4StringValue, seen.insert(v4).inserted {
                        embeddedIPv4.append(v4)
                    }
                }
            }

            let chosen = Array((directIPv4.isEmpty ? embeddedIPv4 : directIPv4).prefix(maxRecords))
            if chosen.isEmpty {
                // Native IPv6-only host (no A or NAT64/v4-mapped record): fall back to Wisp synthetic mapping
                // so Wisp CONNECT carries the hostname and the host connects over IPv6.
                return HTTPResponse.encodable(status: 200, value: DNSLookupResponse(ips: [], synthetic: true))
            }
            return HTTPResponse.encodable(status: 200, value: DNSLookupResponse(ips: chosen, synthetic: false))

        case let .failure(error):
            switch error {
            case .blockedPrivateIP:
                return HTTPResponse.json(status: 403, body: ["error": "blocked", "code": "EBLOCKED"])
            case .invalidHost:
                return HTTPResponse.json(status: 400, body: ["error": "invalid_host", "code": "EINVAL"])
            case .dnsFailed:
                return HTTPResponse.json(status: 404, body: ["error": "dns_failed", "code": "ENOTFOUND"])
            }
        }
    }

    private func handleBlockRequest(method: String, name: String, headers: [String: String]) -> HTTPResponse {
        guard method == "GET" || method == "HEAD" else {
            return HTTPResponse.json(status: 405, body: ["error": "method not allowed"])
        }
        guard let safeName = sanitizeBlockName(name) else {
            return HTTPResponse.json(status: 403, body: ["error": "invalid block name"])
        }
        guard let image = blockImage(named: safeName) else {
            return HTTPResponse.json(status: 404, body: ["error": "block image not found", "name": safeName])
        }

        let fm = FileManager.default
        guard let attrs = try? fm.attributesOfItem(atPath: image.url.path),
              let fileSize = (attrs[.size] as? NSNumber)?.uint64Value
        else {
            return HTTPResponse.json(status: 500, body: ["error": "cannot stat block image"])
        }
        let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let etag = "\"\(fileSize)-\(Int64(mtime))\""

        var extraHeaders: [(String, String)] = [
            ("Content-Type", "application/octet-stream"),
            ("Accept-Ranges", "bytes"),
            ("ETag", etag),
            ("Cache-Control", "no-store"),
        ]

        if method == "HEAD" {
            extraHeaders.append(("Content-Length", "\(fileSize)"))
            return HTTPResponse(status: 200, reason: "OK", headers: extraHeaders, body: .empty)
        }

        let rangeResult = UnkernelHTTPRangeParser.parse(headers["range"], fileSize: fileSize)
        switch rangeResult {
        case .unsatisfiable:
            extraHeaders.append(("Content-Range", "bytes */\(fileSize)"))
            return HTTPResponse(status: 416, reason: "Range Not Satisfiable", headers: extraHeaders, body: .empty)

        case .full:
            extraHeaders.append(("Content-Length", "\(fileSize)"))
            return HTTPResponse(
                status: 200,
                reason: "OK",
                headers: extraHeaders,
                body: .fileSlice(url: image.url, offset: 0, length: fileSize)
            )

        case let .partial(start, end):
            let length = end - start + 1
            extraHeaders.append(("Content-Range", "bytes \(start)-\(end)/\(fileSize)"))
            extraHeaders.append(("Content-Length", "\(length)"))
            return HTTPResponse(
                status: 206,
                reason: "Partial Content",
                headers: extraHeaders,
                body: .fileSlice(url: image.url, offset: start, length: length)
            )
        }
    }

    private func handleStaticRequest(method: String, path: String, headers: [String: String]) -> HTTPResponse {
        let cleanRel = path == "/" ? "harness.html" : String(path.dropFirst())
        if cleanRel.contains("..") || cleanRel.contains("\0") || cleanRel.contains("\\") {
            return HTTPResponse.json(status: 403, body: ["error": "invalid path"])
        }

        let candidate = resourcesRoot.appendingPathComponent(cleanRel).resolvingSymlinksInPath().standardizedFileURL
        let rootPrefix = resourcesRoot.path.hasSuffix("/") ? resourcesRoot.path : (resourcesRoot.path + "/")
        guard candidate.path.hasPrefix(rootPrefix) else {
            return HTTPResponse.json(status: 403, body: ["error": "path escapes resources"])
        }

        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: candidate.path, isDirectory: &isDir), !isDir.boolValue else {
            return HTTPResponse.json(status: 404, body: ["error": "not found", "path": path])
        }

        guard let attrs = try? FileManager.default.attributesOfItem(atPath: candidate.path),
              let fileSize = (attrs[.size] as? NSNumber)?.uint64Value
        else {
            return HTTPResponse.json(status: 500, body: ["error": "stat failed"])
        }

        let mime = Self.mimeType(for: candidate.pathExtension.lowercased())
        var extraHeaders: [(String, String)] = [
            ("Content-Type", mime),
            ("Accept-Ranges", "bytes"),
            ("Cache-Control", "no-cache"),
        ]

        if method == "HEAD" {
            extraHeaders.append(("Content-Length", "\(fileSize)"))
            return HTTPResponse(status: 200, reason: "OK", headers: extraHeaders, body: .empty)
        }

        let rangeResult = UnkernelHTTPRangeParser.parse(headers["range"], fileSize: fileSize)
        switch rangeResult {
        case .unsatisfiable:
            extraHeaders.append(("Content-Range", "bytes */\(fileSize)"))
            return HTTPResponse(status: 416, reason: "Range Not Satisfiable", headers: extraHeaders, body: .empty)
        case .full:
            extraHeaders.append(("Content-Length", "\(fileSize)"))
            return HTTPResponse(
                status: 200,
                reason: "OK",
                headers: extraHeaders,
                body: .fileSlice(url: candidate, offset: 0, length: fileSize)
            )
        case let .partial(start, end):
            let length = end - start + 1
            extraHeaders.append(("Content-Range", "bytes \(start)-\(end)/\(fileSize)"))
            extraHeaders.append(("Content-Length", "\(length)"))
            return HTTPResponse(
                status: 206,
                reason: "Partial Content",
                headers: extraHeaders,
                body: .fileSlice(url: candidate, offset: start, length: length)
            )
        }
    }

    private func resolveMountAndAction(from path: String) -> (mount: UnkernelMount, action: String) {
        if path.hasPrefix("/io/io/") {
            return (.io, String(path.dropFirst("/io/io".count)))
        }
        if path == "/io/io" {
            return (.io, "")
        }
        if path.hasPrefix("/io/library/") {
            return (.library, String(path.dropFirst("/io/library".count)))
        }
        if path == "/io/library" {
            return (.library, "")
        }
        if path.hasPrefix("/io/") {
            return (.io, String(path.dropFirst("/io".count)))
        }
        return (.io, "")
    }

    private func handleNinePRequest(
        method: String,
        path: String,
        query: [String: String],
        headers: [String: String],
        body: Data
    ) async -> HTTPResponse {
        let (mount, action) = resolveMountAndAction(from: path)

        do {
            switch (method, action) {
            case ("POST", "/stat"):
                let req = try JSONDecoder().decode(PathBody.self, from: body)
                let st = try await nineP.stat(mount: mount, virtualPath: req.path)
                return HTTPResponse.encodable(status: 200, value: st)

            case ("POST", "/readdir"):
                let req = try JSONDecoder().decode(PathBody.self, from: body)
                let listing = try await nineP.readdir(mount: mount, virtualPath: req.path)
                return HTTPResponse.encodable(status: 200, value: listing)

            case ("POST", "/mkdir"):
                let req = try JSONDecoder().decode(ModePathBody.self, from: body)
                try await nineP.mkdir(mount: mount, virtualPath: req.path, mode: req.mode ?? 0o755)
                return HTTPResponse.json(status: 200, body: ["ok": "true"])

            case ("POST", "/create"):
                let req = try JSONDecoder().decode(ModePathBody.self, from: body)
                let st = try await nineP.createFile(mount: mount, virtualPath: req.path, mode: req.mode ?? 0o644)
                return HTTPResponse.encodable(status: 201, value: st)

            case ("POST", "/truncate"):
                let req = try JSONDecoder().decode(TruncateBody.self, from: body)
                let st = try await nineP.truncate(mount: mount, virtualPath: req.path, size: req.size)
                return HTTPResponse.encodable(status: 200, value: st)

            case ("POST", "/setattr"):
                let req = try JSONDecoder().decode(SetAttrBody.self, from: body)
                try await nineP.setAttributes(
                    mount: mount,
                    virtualPath: req.path,
                    mode: req.mode,
                    size: req.size,
                    mtimeMs: req.mtimeMs
                )
                return HTTPResponse.json(status: 200, body: ["ok": "true"])

            case ("POST", "/rename"):
                let req = try JSONDecoder().decode(RenameBody.self, from: body)
                try await nineP.rename(mount: mount, from: req.from, to: req.to)
                return HTTPResponse.json(status: 200, body: ["ok": "true"])

            case ("POST", "/link"):
                let req = try JSONDecoder().decode(RenameBody.self, from: body)
                try await nineP.link(mount: mount, from: req.from, to: req.to)
                return HTTPResponse.json(status: 200, body: ["ok": "true"])

            case ("POST", "/sha256"):
                let req = try JSONDecoder().decode(PathBody.self, from: body)
                let digest = try await nineP.sha256(mount: mount, virtualPath: req.path)
                return HTTPResponse.encodable(status: 200, value: digest)

            case ("DELETE", "/file"), ("DELETE", ""):
                let targetPath: String
                let isDir: Bool
                if let qPath = query["path"] {
                    targetPath = qPath
                    isDir = (query["dir"] == "1" || query["dir"] == "true")
                } else {
                    let req = try JSONDecoder().decode(DeleteBody.self, from: body)
                    targetPath = req.path
                    isDir = req.dir ?? false
                }
                try await nineP.remove(mount: mount, virtualPath: targetPath, isDir: isDir)
                return HTTPResponse.json(status: 200, body: ["ok": "true"])

            case ("GET", "/file"):
                guard let targetPath = query["path"] else {
                    return HTTPResponse.json(status: 400, body: ["code": "EINVAL", "error": "missing path"])
                }
                let st = try await nineP.stat(mount: mount, virtualPath: targetPath)
                let fileSize = UInt64(max(0, st.size))
                let range = UnkernelHTTPRangeParser.parse(headers["range"], fileSize: fileSize)
                switch range {
                case .full:
                    let slice = try await nineP.readSlice(mount: mount, virtualPath: targetPath, offset: 0, length: nil)
                    return HTTPResponse(
                        status: 200,
                        reason: "OK",
                        headers: [
                            ("Content-Type", "application/octet-stream"),
                            ("Accept-Ranges", "bytes"),
                            ("Cache-Control", "no-store"),
                            ("Content-Length", "\(slice.data.count)"),
                        ],
                        body: .data(slice.data)
                    )
                case let .partial(start, end):
                    let len = Int(end - start + 1)
                    let slice = try await nineP.readSlice(mount: mount, virtualPath: targetPath, offset: start, length: len)
                    let actualEnd = slice.data.isEmpty ? start : (start + UInt64(slice.data.count) - 1)
                    return HTTPResponse(
                        status: 206,
                        reason: "Partial Content",
                        headers: [
                            ("Content-Type", "application/octet-stream"),
                            ("Accept-Ranges", "bytes"),
                            ("Cache-Control", "no-store"),
                            ("Content-Range", "bytes \(start)-\(actualEnd)/\(fileSize)"),
                            ("Content-Length", "\(slice.data.count)"),
                        ],
                        body: .data(slice.data)
                    )
                case .unsatisfiable:
                    if fileSize == 0 {
                        return HTTPResponse(
                            status: 200,
                            reason: "OK",
                            headers: [
                                ("Content-Type", "application/octet-stream"),
                                ("Cache-Control", "no-store"),
                                ("Content-Length", "0"),
                            ],
                            body: .empty
                        )
                    }
                    return HTTPResponse(
                        status: 416,
                        reason: "Range Not Satisfiable",
                        headers: [
                            ("Content-Range", "bytes */\(fileSize)"),
                            ("Cache-Control", "no-store"),
                        ],
                        body: .empty
                    )
                }

            case ("PUT", "/file"):
                guard let targetPath = query["path"] else {
                    return HTTPResponse.json(status: 400, body: ["code": "EINVAL", "error": "missing path"])
                }
                let offset = UInt64(query["offset"] ?? "0") ?? 0
                let truncate = (query["truncate"] == "1" || query["truncate"] == "true")
                let result = try await nineP.writeSlice(
                    mount: mount,
                    virtualPath: targetPath,
                    offset: offset,
                    data: body,
                    truncate: truncate
                )
                return HTTPResponse.encodable(status: 200, value: result)

            default:
                return HTTPResponse.json(status: 404, body: ["code": "ENOENT", "error": "unknown /io endpoint"])
            }
        } catch let error as UnkernelNinePError {
            if error.isUnexpectedFailure {
                recordUnexpectedNinePError(posixCode: error.posixCode, httpStatus: error.httpStatus)
            }
            return HTTPResponse.json(status: error.httpStatus, body: ["code": error.posixCode, "error": error.message])
        } catch {
            recordUnexpectedNinePError(posixCode: "EIO", httpStatus: 500)
            return HTTPResponse.json(status: 500, body: ["code": "EIO", "error": error.localizedDescription])
        }
    }

    private static func mimeType(for ext: String) -> String {
        switch ext {
        case "html", "htm": "text/html; charset=utf-8"
        case "js", "mjs": "text/javascript; charset=utf-8"
        case "wasm": "application/wasm"
        case "json": "application/json; charset=utf-8"
        case "css": "text/css; charset=utf-8"
        case "svg": "image/svg+xml"
        case "woff2": "font/woff2"
        case "ttf": "font/ttf"
        default: "application/octet-stream"
        }
    }
}

// MARK: - Internal Request / Response / Connection Handling

private struct PathBody: Decodable { let path: String }
private struct ModePathBody: Decodable { let path: String; let mode: Int? }
private struct TruncateBody: Decodable { let path: String; let size: UInt64 }
private struct SetAttrBody: Decodable { let path: String; let mode: Int?; let size: UInt64?; let mtimeMs: Double? }
private struct RenameBody: Decodable { let from: String; let to: String }
private struct DeleteBody: Decodable { let path: String; let dir: Bool? }

private struct PTYClientControlEnvelope: Decodable {
    let t: String
    let cols: Int?
    let rows: Int?
    let sig: String?
    let signal: String?
    let data: String?
}

private final class StartContinuationGate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<UInt16, Error>?

    init(_ continuation: CheckedContinuation<UInt16, Error>) {
        self.continuation = continuation
    }

    func resume(returning port: UInt16) {
        lock.lock()
        let cont = continuation
        continuation = nil
        lock.unlock()
        cont?.resume(returning: port)
    }

    func resume(throwing error: Error) {
        lock.lock()
        let cont = continuation
        continuation = nil
        lock.unlock()
        cont?.resume(throwing: error)
    }
}

private struct HTTPRequest: Sendable {
    let method: String
    let path: String
    let query: [String: String]
    let headers: [String: String]
    let body: Data
    let keepAlive: Bool
}

private enum HTTPResponseBody: Sendable {
    case empty
    case data(Data)
    case fileSlice(url: URL, offset: UInt64, length: UInt64)
}

private struct HTTPResponse: Sendable {
    let status: Int
    let reason: String
    let headers: [(String, String)]
    let body: HTTPResponseBody

    /// Required cross-origin isolation headers on EVERY response so WebKit enables
    /// `window.isSecureContext`, `window.crossOriginIsolated`, JSPI, and full Wasm JIT.
    static let isolationHeaders: [(String, String)] = [
        ("Cross-Origin-Opener-Policy", "same-origin"),
        ("Cross-Origin-Embedder-Policy", "require-corp"),
        ("Cross-Origin-Resource-Policy", "same-origin"),
    ]

    static func json(status: Int, body: [String: String]) -> HTTPResponse {
        let data = (try? JSONSerialization.data(withJSONObject: body)) ?? Data("{}".utf8)
        return HTTPResponse(
            status: status,
            reason: reasonPhrase(for: status),
            headers: [
                ("Content-Type", "application/json; charset=utf-8"),
                ("Cache-Control", "no-store"),
                ("Content-Length", "\(data.count)"),
            ],
            body: .data(data)
        )
    }

    static func encodable<T: Encodable>(status: Int, value: T) -> HTTPResponse {
        let data = (try? JSONEncoder().encode(value)) ?? Data("{}".utf8)
        return HTTPResponse(
            status: status,
            reason: reasonPhrase(for: status),
            headers: [
                ("Content-Type", "application/json; charset=utf-8"),
                ("Cache-Control", "no-store"),
                ("Content-Length", "\(data.count)"),
            ],
            body: .data(data)
        )
    }

    static func reasonPhrase(for status: Int) -> String {
        switch status {
        case 101: "Switching Protocols"
        case 200: "OK"
        case 201: "Created"
        case 206: "Partial Content"
        case 400: "Bad Request"
        case 403: "Forbidden"
        case 404: "Not Found"
        case 405: "Method Not Allowed"
        case 409: "Conflict"
        case 416: "Range Not Satisfiable"
        default: "Internal Server Error"
        }
    }

    func serializeHead(keepAlive: Bool) -> Data {
        var text = "HTTP/1.1 \(status) \(reason)\r\n"
        for (k, v) in Self.isolationHeaders {
            text += "\(k): \(v)\r\n"
        }
        var hasContentLength = false
        for (k, v) in headers {
            if k.lowercased() == "content-length" { hasContentLength = true }
            text += "\(k): \(v)\r\n"
        }
        if !hasContentLength {
            switch body {
            case .empty:
                text += "Content-Length: 0\r\n"
            case let .data(data):
                text += "Content-Length: \(data.count)\r\n"
            case let .fileSlice(_, _, length):
                text += "Content-Length: \(length)\r\n"
            }
        }
        text += "Connection: \(keepAlive ? "keep-alive" : "close")\r\n\r\n"
        return Data(text.utf8)
    }
}

private final class NWWebSocketBinarySender: UnkernelWispBinarySender, @unchecked Sendable {
    private let connection: NWConnection

    init(connection: NWConnection) {
        self.connection = connection
    }

    func sendBinary(_ data: Data) {
        let frame = UnkernelWebSocketFrame(fin: true, opcode: .binary, payload: data).encodeServerFrame()
        connection.send(content: frame, completion: .idempotent)
    }
}

/// Manages a single accepted TCP connection on `127.0.0.1`, handling HTTP/1.1 keep-alive
/// and seamlessly upgrading `/wisp`, `/ctrl`, and `/pty/<sessionId>` to RFC 6455 WebSocket on the same port.
private final class ClientConnection: @unchecked Sendable {
    private enum Mode {
        case http
        case webSocketWisp(UnkernelWispSession)
        case webSocketControl
        case webSocketPTY(sessionId: String)
    }

    private let id: UUID
    private let connection: NWConnection
    private let queue: DispatchQueue
    private weak var server: UnkernelLoopbackServer?
    private var receiveBuffer = Data()
    private var mode: Mode = .http
    private var wsParser = UnkernelWebSocketFrameParser()
    private var isHandlingHTTP = false
    private var sent100ContinueForCurrentHeader = false
    private var closing = false
    private var closed = false

    private static let headerDelimiter = Data([0x0D, 0x0A, 0x0D, 0x0A])
    private static let maxRequestBodyBytes = 32 * 1024 * 1024

    init(id: UUID, connection: NWConnection, queue: DispatchQueue, server: UnkernelLoopbackServer) {
        self.id = id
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
            guard !closing else { return }
            closeOnQueue()
        }
    }

    func closeWebSocketNormal() {
        queue.async { [self] in
            guard !closed, !closing else { return }
            closing = true
            let frame = UnkernelWebSocketFrame(
                fin: true,
                opcode: .close,
                payload: Data([0x03, 0xE8])
            ).encodeServerFrame()
            connection.send(content: frame, completion: .contentProcessed { [weak self] _ in
                self?.closeOnQueue()
            })
        }
    }

    func sendWebSocketText(_ payload: Data) {
        queue.async { [self] in
            guard !closed, !closing else { return }
            let frame = UnkernelWebSocketFrame(fin: true, opcode: .text, payload: payload).encodeServerFrame()
            connection.send(content: frame, completion: .idempotent)
        }
    }

    func sendWebSocketBinary(_ payload: Data) {
        queue.async { [self] in
            guard !closed, !closing else { return }
            let frame = UnkernelWebSocketFrame(fin: true, opcode: .binary, payload: payload).encodeServerFrame()
            connection.send(content: frame, completion: .idempotent)
        }
    }

    private func closeOnQueue() {
        guard !closed else { return }
        closed = true
        if case let .webSocketWisp(wisp) = mode {
            Task { await wisp.shutdown() }
        }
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
                switch self.mode {
                case .http:
                    self.receiveBuffer.append(data)
                    self.drainHTTPOnQueue()
                case .webSocketWisp, .webSocketControl, .webSocketPTY:
                    self.handleWebSocketChunkOnQueue(data)
                }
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
            if receiveBuffer.count > 64 * 1024 {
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
                if headers["expect"]?.lowercased() == "100-continue", !sent100ContinueForCurrentHeader {
                    sent100ContinueForCurrentHeader = true
                    connection.send(content: Data("HTTP/1.1 100 Continue\r\n\r\n".utf8), completion: .idempotent)
                }
                return
            }
            bodyData = decoded.body
            nextOffset = decoded.endIndex
        } else {
            let contentLength = Int(headers["content-length"] ?? "0") ?? 0
            guard contentLength >= 0 && contentLength <= Self.maxRequestBodyBytes else {
                closeOnQueue()
                return
            }

            let availableBody = receiveBuffer.distance(from: bodyStart, to: receiveBuffer.endIndex)
            if availableBody < contentLength {
                if headers["expect"]?.lowercased() == "100-continue", !sent100ContinueForCurrentHeader {
                    sent100ContinueForCurrentHeader = true
                    connection.send(content: Data("HTTP/1.1 100 Continue\r\n\r\n".utf8), completion: .idempotent)
                }
                return
            }

            bodyData = contentLength > 0
                ? receiveBuffer.subdata(in: bodyStart..<(bodyStart + contentLength))
                : Data()
            nextOffset = bodyStart + contentLength
        }

        sent100ContinueForCurrentHeader = false
        receiveBuffer.removeSubrange(receiveBuffer.startIndex..<nextOffset)

        let (path, query) = parseTarget(rawTarget)

        // Check for WebSocket Upgrade
        if headers["upgrade"]?.lowercased() == "websocket", let wsKey = headers["sec-websocket-key"] {
            handleWebSocketUpgradeOnQueue(path: path, query: query, headers: headers, wsKey: wsKey)
            return
        }

        let keepAlive = headers["connection"]?.lowercased() != "close"
        let request = HTTPRequest(
            method: method,
            path: path,
            query: query,
            headers: headers,
            body: bodyData,
            keepAlive: keepAlive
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
                self.sendHTTPResponseOnQueue(response, keepAlive: request.keepAlive)
            }
        }
    }

    private func handleWebSocketUpgradeOnQueue(
        path: String,
        query: [String: String],
        headers: [String: String],
        wsKey: String
    ) {
        guard let server else {
            closeOnQueue()
            return
        }
        let auth = server.isAuthorized(path: path, queryItems: query, headers: headers)
        guard auth.authorized else {
            sendHTTPResponseOnQueue(HTTPResponse.json(status: 403, body: ["error": "forbidden"]), keepAlive: false)
            return
        }

        let cleanPath = auth.strippedPath.hasSuffix("/") && auth.strippedPath.count > 1
            ? String(auth.strippedPath.dropLast())
            : auth.strippedPath

        let ptySessionId: String?
        if cleanPath.hasPrefix("/pty/") {
            let rawID = String(cleanPath.dropFirst("/pty/".count))
            ptySessionId = (!rawID.isEmpty && !rawID.contains("/")) ? rawID : nil
        } else {
            ptySessionId = nil
        }

        guard cleanPath == "/wisp" || cleanPath == "/ctrl" || ptySessionId != nil else {
            sendHTTPResponseOnQueue(HTTPResponse.json(status: 404, body: ["error": "unknown websocket endpoint"]), keepAlive: false)
            return
        }

        let accept = UnkernelWebSocketFrame.acceptKey(for: wsKey)
        var handshake = "HTTP/1.1 101 Switching Protocols\r\n"
        handshake += "Upgrade: websocket\r\n"
        handshake += "Connection: Upgrade\r\n"
        handshake += "Sec-WebSocket-Accept: \(accept)\r\n"
        if let proto = auth.echoedSubprotocol {
            handshake += "Sec-WebSocket-Protocol: \(proto)\r\n"
        }
        handshake += "\r\n"

        let handshakeData = Data(handshake.utf8)
        let leftover = receiveBuffer
        receiveBuffer = Data()
        let connID = id

        if cleanPath == "/wisp" {
            let sender = NWWebSocketBinarySender(connection: connection)
            Task { [weak self] in
                let wisp = await server.registerWispSession(connID, sender: sender)
                guard let self else {
                    await wisp.shutdown()
                    return
                }
                self.queue.async { [weak self] in
                    guard let self, !self.closed else {
                        Task { await wisp.shutdown() }
                        return
                    }
                    self.mode = .webSocketWisp(wisp)
                    self.connection.send(content: handshakeData, completion: .contentProcessed { [weak self] error in
                        guard let self, error == nil else {
                            self?.closeOnQueue()
                            return
                        }
                        Task { await wisp.start() }
                        if !leftover.isEmpty {
                            self.queue.async {
                                self.handleWebSocketChunkOnQueue(leftover)
                            }
                        }
                    })
                }
            }
        } else if cleanPath == "/ctrl" {
            mode = .webSocketControl
            connection.send(content: handshakeData, completion: .contentProcessed { [weak self] error in
                guard let self, error == nil else {
                    self?.closeOnQueue()
                    return
                }
                Task { await server.registerControlConnection(connID) }
                if !leftover.isEmpty {
                    self.queue.async {
                        self.handleWebSocketChunkOnQueue(leftover)
                    }
                }
            })
        } else if let sessionId = ptySessionId {
            mode = .webSocketPTY(sessionId: sessionId)
            connection.send(content: handshakeData, completion: .contentProcessed { [weak self] error in
                guard let self, error == nil else {
                    self?.closeOnQueue()
                    return
                }
                Task {
                    if let replay = await server.registerPTYSubscriber(connID, sessionId: sessionId), !replay.isEmpty {
                        self.sendWebSocketBinary(replay)
                    }
                    if !leftover.isEmpty {
                        self.queue.async {
                            self.handleWebSocketChunkOnQueue(leftover)
                        }
                    }
                }
            })
        }
    }

    private func handleWebSocketChunkOnQueue(_ chunk: Data) {
        wsParser.append(chunk)
        while !closed {
            switch wsParser.nextMessage() {
            case .failure:
                closeOnQueue()
                return
            case .success(nil):
                return
            case let .success(frame?):
                switch frame.opcode {
                case .ping:
                    let pong = UnkernelWebSocketFrame(fin: true, opcode: .pong, payload: frame.payload).encodeServerFrame()
                    connection.send(content: pong, completion: .idempotent)
                case .pong:
                    break
                case .close:
                    let closeReply = UnkernelWebSocketFrame(fin: true, opcode: .close, payload: Data()).encodeServerFrame()
                    connection.send(content: closeReply, completion: .contentProcessed { [weak self] _ in
                        self?.closeOnQueue()
                    })
                    return
                case .binary:
                    switch mode {
                    case let .webSocketWisp(wisp):
                        let payload = frame.payload
                        Task { await wisp.handleClientFrame(payload) }
                    case let .webSocketPTY(sessionId):
                        let payload = frame.payload
                        let serverRef = server
                        Task { await serverRef?.deliverPTYClientMessage(sessionId: sessionId, message: .input(payload)) }
                    default:
                        break
                    }
                case .text:
                    switch mode {
                    case .webSocketControl:
                        if let text = String(data: frame.payload, encoding: .utf8) {
                            let serverRef = server
                            Task { await serverRef?.deliverControlMessage(text) }
                        }
                    case let .webSocketPTY(sessionId):
                        let payload = frame.payload
                        let message = Self.decodePTYTextFrame(payload)
                        let serverRef = server
                        Task { await serverRef?.deliverPTYClientMessage(sessionId: sessionId, message: message) }
                    default:
                        break
                    }
                case .continuation:
                    break
                }
            }
        }
    }

    private static func decodePTYTextFrame(_ payload: Data) -> UnkernelPTYClientMessage {
        if let envelope = try? JSONDecoder().decode(PTYClientControlEnvelope.self, from: payload) {
            switch envelope.t {
            case "resize":
                if let cols = envelope.cols, let rows = envelope.rows, cols > 0, rows > 0 {
                    return .resize(cols: cols, rows: rows)
                }
            case "signal":
                if let sigStr = envelope.sig ?? envelope.signal,
                   let sig = UnkernelPTYSignal(rawValue: sigStr.uppercased())
                {
                    return .signal(sig)
                }
            case "in":
                if let text = envelope.data {
                    return .input(Data(text.utf8))
                }
            default:
                break
            }
        }
        return .input(payload)
    }

    private func sendHTTPResponseOnQueue(_ response: HTTPResponse, keepAlive: Bool) {
        let head = response.serializeHead(keepAlive: keepAlive)
        switch response.body {
        case .empty:
            connection.send(content: head, completion: .contentProcessed { [weak self] error in
                self?.finishHTTPResponseOnQueue(keepAlive: keepAlive, error: error)
            })

        case let .data(data):
            var combined = head
            combined.append(data)
            connection.send(content: combined, completion: .contentProcessed { [weak self] error in
                self?.finishHTTPResponseOnQueue(keepAlive: keepAlive, error: error)
            })

        case let .fileSlice(url, offset, length):
            connection.send(content: head, completion: .contentProcessed { [weak self] error in
                guard let self else { return }
                if let error {
                    self.finishHTTPResponseOnQueue(keepAlive: false, error: error)
                    return
                }
                self.streamFileSliceOnQueue(url: url, offset: offset, remaining: length, keepAlive: keepAlive)
            })
        }
    }

    private func streamFileSliceOnQueue(url: URL, offset: UInt64, remaining: UInt64, keepAlive: Bool) {
        guard !closed else { return }
        guard remaining > 0 else {
            finishHTTPResponseOnQueue(keepAlive: keepAlive, error: nil)
            return
        }
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            closeOnQueue()
            return
        }
        do {
            try handle.seek(toOffset: offset)
        } catch {
            try? handle.close()
            closeOnQueue()
            return
        }
        sendNextFileChunk(handle: handle, remaining: remaining, keepAlive: keepAlive)
    }

    private func sendNextFileChunk(handle: FileHandle, remaining: UInt64, keepAlive: Bool) {
        guard !closed else {
            try? handle.close()
            return
        }
        if remaining == 0 {
            try? handle.close()
            finishHTTPResponseOnQueue(keepAlive: keepAlive, error: nil)
            return
        }
        let chunkSize = Int(min(remaining, 256 * 1024))
        let data: Data
        do {
            data = try handle.read(upToCount: chunkSize) ?? Data()
        } catch {
            try? handle.close()
            closeOnQueue()
            return
        }
        guard !data.isEmpty else {
            try? handle.close()
            finishHTTPResponseOnQueue(keepAlive: keepAlive, error: nil)
            return
        }
        let nextRemaining = remaining - UInt64(data.count)
        connection.send(content: data, completion: .contentProcessed { [weak self] error in
            guard let self else {
                try? handle.close()
                return
            }
            if let error {
                try? handle.close()
                self.finishHTTPResponseOnQueue(keepAlive: false, error: error)
                return
            }
            self.sendNextFileChunk(handle: handle, remaining: nextRemaining, keepAlive: keepAlive)
        })
    }

    private func finishHTTPResponseOnQueue(keepAlive: Bool, error: NWError?) {
        isHandlingHTTP = false
        if error != nil || !keepAlive {
            closeOnQueue()
            return
        }
        if !receiveBuffer.isEmpty {
            drainHTTPOnQueue()
        }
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

    private func parseTarget(_ rawTarget: String) -> (path: String, query: [String: String]) {
        guard let qIndex = rawTarget.firstIndex(of: "?") else {
            return (rawTarget.removingPercentEncoding ?? rawTarget, [:])
        }
        let pathPart = String(rawTarget[..<qIndex])
        let queryPart = String(rawTarget[rawTarget.index(after: qIndex)...])
        var query: [String: String] = [:]
        for pair in queryPart.split(separator: "&") {
            let kv = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let key = String(kv[0]).removingPercentEncoding ?? String(kv[0])
            let val = kv.count > 1 ? (String(kv[1]).removingPercentEncoding ?? String(kv[1])) : ""
            query[key] = val
        }
        return (pathPart.removingPercentEncoding ?? pathPart, query)
    }
}
