import CryptoKit
import Foundation
import Network

// MARK: - HTTP Range Parsing (RFC 9110)

public enum ByteRangeResult: Sendable, Equatable {
    case full
    case partial(start: UInt64, end: UInt64) // inclusive bounds
    case unsatisfiable
}

public enum HTTPRangeParser {
    /// Parses single-range RFC 9110 `Range: bytes=...` headers.
    public static func parse(_ headerValue: String?, fileSize: UInt64) -> ByteRangeResult {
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
        // Reject multi-range for block device simplicity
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

public enum WebSocketOpcode: UInt8, Sendable, Equatable {
    case continuation = 0x0
    case text = 0x1
    case binary = 0x2
    case close = 0x8
    case ping = 0x9
    case pong = 0xA
}

public struct WebSocketFrame: Sendable, Equatable {
    public let fin: Bool
    public let opcode: WebSocketOpcode
    public let payload: Data

    public init(fin: Bool = true, opcode: WebSocketOpcode, payload: Data) {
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

    /// Computes RFC 6455 `Sec-WebSocket-Accept` using CryptoKit Insecure.SHA1.
    public static func acceptKey(for clientKey: String) -> String {
        let magic = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
        let digest = Insecure.SHA1.hash(data: Data((clientKey + magic).utf8))
        return Data(digest).base64EncodedString()
    }
}

public struct WebSocketFrameParser: Sendable {
    private static let maxFrameBytes = 16 * 1024 * 1024
    private var buffer = Data()
    private var fragmentedOpcode: WebSocketOpcode?
    private var fragmentedPayload = Data()

    public init() {}

    public mutating func append(_ chunk: Data) {
        buffer.append(chunk)
    }

    public mutating func nextMessage() -> Result<WebSocketFrame?, WebSocketProtocolError> {
        while true {
            guard buffer.count >= 2 else { return .success(nil) }
            let base = buffer.startIndex
            let b0 = buffer[base]
            let b1 = buffer[base + 1]
            let fin = (b0 & 0x80) != 0
            guard let opcode = WebSocketOpcode(rawValue: b0 & 0x0F) else {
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
                return .success(WebSocketFrame(fin: true, opcode: opcode, payload: payload))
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
                    return .success(WebSocketFrame(fin: true, opcode: activeOpcode, payload: complete))
                }
                continue
            }

            if fin {
                return .success(WebSocketFrame(fin: true, opcode: opcode, payload: payload))
            } else {
                fragmentedOpcode = opcode
                fragmentedPayload = payload
            }
        }
    }
}

public enum WebSocketProtocolError: Error, Sendable {
    case invalidOpcode
    case frameTooLarge
    case unexpectedContinuation
}

// MARK: - LoopbackServer

public struct BlockImageInfo: Sendable, Equatable, Identifiable {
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

public enum LoopbackServerError: Error, LocalizedError, Sendable {
    case alreadyRunning
    case listenerFailed(String)
    case missingPort

    public var errorDescription: String? {
        switch self {
        case .alreadyRunning: return "LoopbackServer is already running."
        case let .listenerFailed(msg): return "LoopbackServer failed to start: \(msg)"
        case .missingPort: return "LoopbackServer did not bind an ephemeral port."
        }
    }
}

/// Strictly 127.0.0.1:0 HTTP/1.1 + RFC 6455 WebSocket loopback host for Unkernel.
/// Serves COOP/COEP/CORP headers on EVERY response, RFC 9110 Range block images,
/// Wisp v1 TCP proxy at `/wisp`, streaming 9P disk endpoints at `/io/*`, and control channel `/ctrl`.
public actor LoopbackServer {
    public nonisolated let token: String
    public let resourcesRoot: URL
    public let nineP: NinePBridge

    private let listenerQueue = DispatchQueue(label: "com.capybaraharmony.unkernelspike.loopback", qos: .userInitiated)
    private var listener: NWListener?
    private var boundPort: UInt16 = 0
    private var connections: [UUID: ClientConnection] = [:]
    private var blockImages: [String: BlockImageInfo] = [:]
    private var onControlMessage: (@Sendable (String) -> Void)?
    private var onWispMetrics: (@Sendable (WispMetrics) -> Void)?

    public init(
        resourcesRoot: URL,
        nineP: NinePBridge,
        token: String? = nil,
        onControlMessage: (@Sendable (String) -> Void)? = nil,
        onWispMetrics: (@Sendable (WispMetrics) -> Void)? = nil
    ) {
        self.resourcesRoot = resourcesRoot.resolvingSymlinksInPath().standardizedFileURL
        self.nineP = nineP
        self.token = token ?? Self.generateBearerToken()
        self.onControlMessage = onControlMessage
        self.onWispMetrics = onWispMetrics
    }

    public static func generateBearerToken() -> String {
        let key = SymmetricKey(size: .bits256)
        return key.withUnsafeBytes { bytes in
            bytes.map { String(format: "%02x", $0) }.joined()
        }
    }

    /// Starts `NWListener` bound strictly to `127.0.0.1:0` and returns the ephemeral port.
    public func start() async throws -> UInt16 {
        guard listener == nil else {
            throw LoopbackServerError.alreadyRunning
        }

        discoverDefaultBlockImages()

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
                        gate.resume(throwing: LoopbackServerError.missingPort)
                    }
                case let .failed(error):
                    gate.resume(throwing: LoopbackServerError.listenerFailed(error.localizedDescription))
                    Task { await self?.stop() }
                case .cancelled:
                    gate.resume(throwing: LoopbackServerError.listenerFailed("Cancelled before ready"))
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

        let active = connections.values
        connections.removeAll()
        for conn in active {
            conn.close()
        }
    }

    public func setCallbacks(
        onControlMessage: (@Sendable (String) -> Void)?,
        onWispMetrics: (@Sendable (WispMetrics) -> Void)?
    ) {
        self.onControlMessage = onControlMessage
        self.onWispMetrics = onWispMetrics
    }

    public func port() -> UInt16 {
        boundPort
    }

    /// URL that loads `harness.html` under `/t/<token>/` so relative ES module imports
    /// (`./harness.js`, `./vendor/web.mjs`, `./vendor/_chunks/core.mjs`, `./vendor/unkernel.wasm`)
    /// are all authenticated without relying on cookies.
    public func harnessURL(imageName: String = "alpine.erofs") -> URL? {
        guard boundPort > 0 else { return nil }
        var comps = URLComponents()
        comps.scheme = "http"
        comps.host = "127.0.0.1"
        comps.port = Int(boundPort)
        comps.path = "/t/\(token)/harness.html"
        comps.queryItems = [
            URLQueryItem(name: "t", value: token),
            URLQueryItem(name: "image", value: imageName),
        ]
        return comps.url
    }

    public func registerBlockImage(name: String, url: URL, isBundled: Bool = false) throws -> BlockImageInfo {
        let safeName = sanitizeBlockName(name)
        let resolved = url.resolvingSymlinksInPath().standardizedFileURL
        let attrs = try FileManager.default.attributesOfItem(atPath: resolved.path)
        let size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
        let info = BlockImageInfo(name: safeName, url: resolved, size: size, isBundled: isBundled)
        blockImages[safeName] = info
        return info
    }

    public func listBlockImages() -> [BlockImageInfo] {
        blockImages.values.sorted { lhs, rhs in
            if lhs.isBundled != rhs.isBundled { return lhs.isBundled }
            return lhs.name < rhs.name
        }
    }

    public func blockImage(named name: String) -> BlockImageInfo? {
        blockImages[sanitizeBlockName(name)]
    }

    private func discoverDefaultBlockImages() {
        let vendorDir = resourcesRoot.appendingPathComponent("vendor", isDirectory: true)
        let alpineURL = vendorDir.appendingPathComponent("alpine.erofs")
        if FileManager.default.fileExists(atPath: alpineURL.path) {
            _ = try? registerBlockImage(name: "alpine.erofs", url: alpineURL, isBundled: true)
        }
        // Optional custom EROFS override via environment variable (e.g. alpine-cobalt.erofs)
        if let customPath = ProcessInfo.processInfo.environment["UNKERNEL_CUSTOM_EROFS"],
           !customPath.isEmpty,
           FileManager.default.fileExists(atPath: customPath)
        {
            let customURL = URL(fileURLWithPath: customPath)
            _ = try? registerBlockImage(name: customURL.lastPathComponent, url: customURL, isBundled: false)
        }
    }

    private func sanitizeBlockName(_ name: String) -> String {
        let base = URL(fileURLWithPath: name).lastPathComponent
        return base.replacingOccurrences(of: "/", with: "_")
    }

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
    }

    fileprivate func deliverControlMessage(_ text: String) {
        onControlMessage?(text)
    }

    fileprivate func deliverWispMetrics(_ metrics: WispMetrics) {
        onWispMetrics?(metrics)
    }

    // MARK: - Authentication

    nonisolated func isAuthorized(path: String, queryItems: [String: String], headers: [String: String]) -> (authorized: Bool, strippedPath: String, echoedSubprotocol: String?) {
        let tokenPrefix = "/t/\(token)/"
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

        // 2. Streaming 9P disk endpoints: /io/*
        if path.hasPrefix("/io/") {
            return await handleNinePRequest(method: request.method, path: path, query: request.query, headers: request.headers, body: request.body)
        }

        // 3. Static bundled resources (harness.html, harness.js, vendor/web.mjs, vendor/_chunks/core.mjs, vendor/unkernel.wasm)
        if request.method == "GET" || request.method == "HEAD" {
            return handleStaticRequest(method: request.method, path: path, headers: request.headers)
        }

        return HTTPResponse.json(status: 405, body: ["error": "method not allowed"])
    }

    private func handleBlockRequest(method: String, name: String, headers: [String: String]) -> HTTPResponse {
        guard method == "GET" || method == "HEAD" else {
            return HTTPResponse.json(status: 405, body: ["error": "method not allowed"])
        }
        guard let image = blockImages[sanitizeBlockName(name)] else {
            return HTTPResponse.json(status: 404, body: ["error": "block image not found", "name": name])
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

        let rangeResult = HTTPRangeParser.parse(headers["range"], fileSize: fileSize)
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

        let rangeResult = HTTPRangeParser.parse(headers["range"], fileSize: fileSize)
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

    private func handleNinePRequest(
        method: String,
        path: String,
        query: [String: String],
        headers: [String: String],
        body: Data
    ) async -> HTTPResponse {
        do {
            switch (method, path) {
            case ("POST", "/io/stat"):
                let req = try JSONDecoder().decode(PathBody.self, from: body)
                let st = try await nineP.stat(virtualPath: req.path)
                return HTTPResponse.encodable(status: 200, value: st)

            case ("POST", "/io/readdir"):
                let req = try JSONDecoder().decode(PathBody.self, from: body)
                let listing = try await nineP.readdir(virtualPath: req.path)
                return HTTPResponse.encodable(status: 200, value: listing)

            case ("POST", "/io/mkdir"):
                let req = try JSONDecoder().decode(ModePathBody.self, from: body)
                try await nineP.mkdir(virtualPath: req.path, mode: req.mode ?? 0o755)
                return HTTPResponse.json(status: 200, body: ["ok": "true"])

            case ("POST", "/io/create"):
                let req = try JSONDecoder().decode(ModePathBody.self, from: body)
                let st = try await nineP.createFile(virtualPath: req.path, mode: req.mode ?? 0o644)
                return HTTPResponse.encodable(status: 201, value: st)

            case ("POST", "/io/truncate"):
                let req = try JSONDecoder().decode(TruncateBody.self, from: body)
                let st = try await nineP.truncate(virtualPath: req.path, size: req.size)
                return HTTPResponse.encodable(status: 200, value: st)

            case ("POST", "/io/setattr"):
                let req = try JSONDecoder().decode(SetAttrBody.self, from: body)
                try await nineP.setAttributes(
                    virtualPath: req.path,
                    mode: req.mode,
                    size: req.size,
                    mtimeMs: req.mtimeMs
                )
                return HTTPResponse.json(status: 200, body: ["ok": "true"])

            case ("POST", "/io/rename"):
                let req = try JSONDecoder().decode(RenameBody.self, from: body)
                try await nineP.rename(from: req.from, to: req.to)
                return HTTPResponse.json(status: 200, body: ["ok": "true"])

            case ("POST", "/io/sha256"):
                let req = try JSONDecoder().decode(PathBody.self, from: body)
                let digest = try await nineP.sha256(virtualPath: req.path)
                return HTTPResponse.encodable(status: 200, value: digest)

            case ("DELETE", "/io/file"), ("DELETE", "/io"):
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
                try await nineP.remove(virtualPath: targetPath, isDir: isDir)
                return HTTPResponse.json(status: 200, body: ["ok": "true"])

            case ("GET", "/io/file"):
                guard let targetPath = query["path"] else {
                    return HTTPResponse.json(status: 400, body: ["code": "EINVAL", "error": "missing path"])
                }
                let st = try await nineP.stat(virtualPath: targetPath)
                let fileSize = UInt64(max(0, st.size))
                let range = HTTPRangeParser.parse(headers["range"], fileSize: fileSize)
                switch range {
                case .full:
                    let slice = try await nineP.readSlice(virtualPath: targetPath, offset: 0, length: nil)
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
                    let slice = try await nineP.readSlice(virtualPath: targetPath, offset: start, length: len)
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

            case ("PUT", "/io/file"):
                guard let targetPath = query["path"] else {
                    return HTTPResponse.json(status: 400, body: ["code": "EINVAL", "error": "missing path"])
                }
                let offset = UInt64(query["offset"] ?? "0") ?? 0
                let truncate = (query["truncate"] == "1" || query["truncate"] == "true")
                let result = try await nineP.writeSlice(
                    virtualPath: targetPath,
                    offset: offset,
                    data: body,
                    truncate: truncate
                )
                return HTTPResponse.encodable(status: 200, value: result)

            default:
                return HTTPResponse.json(status: 404, body: ["code": "ENOENT", "error": "unknown /io endpoint"])
            }
        } catch let error as NinePError {
            return HTTPResponse.json(status: error.httpStatus, body: ["code": error.posixCode, "error": error.message])
        } catch {
            return HTTPResponse.json(status: 500, body: ["code": "EIO", "error": error.localizedDescription])
        }
    }

    private static func mimeType(for ext: String) -> String {
        switch ext {
        case "html", "htm": return "text/html; charset=utf-8"
        case "js", "mjs": return "text/javascript; charset=utf-8"
        case "wasm": return "application/wasm"
        case "json": return "application/json; charset=utf-8"
        case "css": return "text/css; charset=utf-8"
        case "svg": return "image/svg+xml"
        default: return "application/octet-stream"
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

fileprivate struct HTTPRequest: Sendable {
    let method: String
    let path: String
    let query: [String: String]
    let headers: [String: String]
    let body: Data
    let keepAlive: Bool
}

fileprivate enum HTTPResponseBody: Sendable {
    case empty
    case data(Data)
    case fileSlice(url: URL, offset: UInt64, length: UInt64)
}

fileprivate struct HTTPResponse: Sendable {
    let status: Int
    let reason: String
    let headers: [(String, String)]
    let body: HTTPResponseBody

    /// Required cross-origin isolation headers on EVERY response so WebKit enables
    /// `window.isSecureContext`, `window.crossOriginIsolated`, JSPI, and full Wasm JIT!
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
        case 101: return "Switching Protocols"
        case 200: return "OK"
        case 201: return "Created"
        case 206: return "Partial Content"
        case 400: return "Bad Request"
        case 403: return "Forbidden"
        case 404: return "Not Found"
        case 405: return "Method Not Allowed"
        case 409: return "Conflict"
        case 416: return "Range Not Satisfiable"
        default: return "Internal Server Error"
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

private final class NWWebSocketBinarySender: WispBinarySender, @unchecked Sendable {
    private let connection: NWConnection

    init(connection: NWConnection) {
        self.connection = connection
    }

    func sendBinary(_ data: Data) {
        let frame = WebSocketFrame(fin: true, opcode: .binary, payload: data).encodeServerFrame()
        connection.send(content: frame, completion: .idempotent)
    }
}

/// Manages a single accepted TCP connection on `127.0.0.1`, handling HTTP/1.1 keep-alive
/// and seamlessly upgrading `/wisp` or `/ctrl` to RFC 6455 WebSocket on the same port.
private final class ClientConnection: @unchecked Sendable {
    private enum Mode {
        case http
        case webSocketWisp(WispSession)
        case webSocketControl
    }

    private let id: UUID
    private let connection: NWConnection
    private let queue: DispatchQueue
    private weak var server: LoopbackServer?
    private var receiveBuffer = Data()
    private var mode: Mode = .http
    private var wsParser = WebSocketFrameParser()
    private var isHandlingHTTP = false
    private var sent100ContinueForCurrentHeader = false
    private var closed = false

    private static let headerDelimiter = Data([0x0D, 0x0A, 0x0D, 0x0A])
    private static let maxRequestBodyBytes = 32 * 1024 * 1024

    init(id: UUID, connection: NWConnection, queue: DispatchQueue, server: LoopbackServer) {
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
            closeOnQueue()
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
                case .webSocketWisp, .webSocketControl:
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
                return // Wait for remaining chunks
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
                return // Wait for remaining body bytes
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

        guard cleanPath == "/wisp" || cleanPath == "/ctrl" else {
            sendHTTPResponseOnQueue(HTTPResponse.json(status: 404, body: ["error": "unknown websocket endpoint"]), keepAlive: false)
            return
        }

        let accept = WebSocketFrame.acceptKey(for: wsKey)
        var handshake = "HTTP/1.1 101 Switching Protocols\r\n"
        handshake += "Upgrade: websocket\r\n"
        handshake += "Connection: Upgrade\r\n"
        handshake += "Sec-WebSocket-Accept: \(accept)\r\n"
        if let proto = auth.echoedSubprotocol {
            handshake += "Sec-WebSocket-Protocol: \(proto)\r\n"
        }
        handshake += "\r\n"

        let leftover = receiveBuffer
        receiveBuffer = Data()

        if cleanPath == "/wisp" {
            let sender = NWWebSocketBinarySender(connection: connection)
            let wisp = WispSession(sender: sender) { [weak server] metrics in
                Task { await server?.deliverWispMetrics(metrics) }
            }
            mode = .webSocketWisp(wisp)
            connection.send(content: Data(handshake.utf8), completion: .contentProcessed { [weak self] error in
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
        } else {
            mode = .webSocketControl
            connection.send(content: Data(handshake.utf8), completion: .contentProcessed { [weak self] error in
                guard let self, error == nil else {
                    self?.closeOnQueue()
                    return
                }
                if !leftover.isEmpty {
                    self.queue.async {
                        self.handleWebSocketChunkOnQueue(leftover)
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
                    let pong = WebSocketFrame(fin: true, opcode: .pong, payload: frame.payload).encodeServerFrame()
                    connection.send(content: pong, completion: .idempotent)
                case .pong:
                    break
                case .close:
                    let closeReply = WebSocketFrame(fin: true, opcode: .close, payload: Data()).encodeServerFrame()
                    connection.send(content: closeReply, completion: .contentProcessed { [weak self] _ in
                        self?.closeOnQueue()
                    })
                    return
                case .binary:
                    if case let .webSocketWisp(wisp) = mode {
                        let payload = frame.payload
                        Task { await wisp.handleClientFrame(payload) }
                    }
                case .text:
                    if case .webSocketControl = mode,
                       let text = String(data: frame.payload, encoding: .utf8)
                    {
                        let serverRef = server
                        Task { await serverRef?.deliverControlMessage(text) }
                    }
                case .continuation:
                    break
                }
            }
        }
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
                // Consume trailing CRLF (or optional trailers ending with CRLF)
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
