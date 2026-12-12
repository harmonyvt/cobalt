import Foundation

// Capystore TV Link Protocol v2 — minimal, zero-dependency HTTP/1.1 framing for local-network Apple TV control
// (`_capystore-tv._tcp`).
//
// Cost & Efficiency Design:
// - LAN-first (`_capystore-tv._tcp`): $0 cloud cost and <10 ms RTT for all Watch, Wallpaper, and Mode controls.
// - Event-driven presence: Apple TV bumps a compact `rev=<n>` key in its Bonjour TXT record on every state mutation.
// - Conditional status reads: `GET /status` sets `ETag: "rev-<n>"` and accepts `If-None-Match`, returning a 0-byte
//   `304 Not Modified` when unchanged so steady-state sync is virtually free.
// - Idempotent handoff & live control: `POST /handoff` (1-4 streams + 5 layouts + granular volumes) and `POST /control`
//   (Watch controls, 12-layout Wallpaper controls, and Mode switching) return the authoritative updated status inline.
// - Ultra-cheap cloud fallback: `/tv/handoff` stores a single 10-minute TTL record in the user's existing Durable Object
//   with zero D1 writes, zero idle alarms, and zero persistent cloud WebSockets.

public enum TVHandoffHTTP {
    public static let maxHeaderBytes = 4_096
    public static let maxBodyBytes = 16_384

    public struct Request: Sendable, Equatable {
        public var method: String
        public var path: String
        public var headers: [String: String]
        public var body: Data

        public init(method: String, path: String, headers: [String: String] = [:], body: Data = Data()) {
            self.method = method
            self.path = path
            self.headers = headers
            self.body = body
        }
    }

    public struct Response: Sendable, Equatable {
        public var statusCode: Int
        public var reason: String
        public var headers: [String: String]
        public var body: Data

        public init(statusCode: Int, reason: String? = nil, headers: [String: String] = [:], body: Data = Data()) {
            self.statusCode = statusCode
            self.reason = reason ?? Self.defaultReason(for: statusCode)
            self.headers = headers
            self.body = body
        }

        private static func defaultReason(for code: Int) -> String {
            switch code {
            case 200: return "OK"
            case 304: return "Not Modified"
            case 400: return "Bad Request"
            case 404: return "Not Found"
            case 405: return "Method Not Allowed"
            case 413: return "Payload Too Large"
            case 503: return "Service Unavailable"
            default: return "Error"
            }
        }
    }

    public enum ParseResult<T: Sendable & Equatable>: Sendable, Equatable {
        case incomplete
        case complete(T)
        case invalid(String)
    }

    private static let headerDelimiter = Data([0x0D, 0x0A, 0x0D, 0x0A]) // \r\n\r\n

    // MARK: - Encoding

    public static func encodeRequest(_ req: Request) -> Data {
        var lines = ["\(req.method) \(req.path) HTTP/1.1"]
        var merged = req.headers
        if merged["Host"] == nil { merged["Host"] = "capystore-tv.local" }
        if merged["Connection"] == nil { merged["Connection"] = "close" }
        if !req.body.isEmpty {
            if merged["Content-Type"] == nil { merged["Content-Type"] = "application/json" }
            merged["Content-Length"] = String(req.body.count)
        } else {
            merged["Content-Length"] = "0"
        }
        for key in merged.keys.sorted() {
            if let val = merged[key] {
                lines.append("\(key): \(val)")
            }
        }
        var out = Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
        out.append(req.body)
        return out
    }

    public static func encodeResponse(_ res: Response) -> Data {
        var lines = ["HTTP/1.1 \(res.statusCode) \(res.reason)"]
        var merged = res.headers
        if merged["Content-Type"] == nil { merged["Content-Type"] = "application/json; charset=utf-8" }
        merged["Content-Length"] = String(res.body.count)
        merged["Connection"] = "close"
        for key in merged.keys.sorted() {
            if let val = merged[key] {
                lines.append("\(key): \(val)")
            }
        }
        var out = Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
        out.append(res.body)
        return out
    }

    public static func jsonResponse(statusCode: Int, headers: [String: String] = [:], body: Data) -> Data {
        encodeResponse(Response(statusCode: statusCode, headers: headers, body: body))
    }

    public static func notModifiedResponse(etag: String) -> Data {
        encodeResponse(Response(statusCode: 304, headers: ["ETag": etag], body: Data()))
    }

    public static func etag(forRevision revision: Int) -> String {
        "\"rev-\(max(0, revision))\""
    }

    public static func errorResponse(statusCode: Int, message: String) -> Data {
        struct ErrBody: Encodable { let ok = false; let error: String }
        let data = (try? JSONEncoder().encode(ErrBody(error: message))) ?? Data("{\"ok\":false}".utf8)
        return jsonResponse(statusCode: statusCode, body: data)
    }

    // MARK: - Parsing

    public static func parseRequest(_ buffer: Data) -> ParseResult<Request> {
        guard let split = buffer.range(of: headerDelimiter) else {
            return buffer.count > maxHeaderBytes ? .invalid("headers too large") : .incomplete
        }
        let headerByteCount = buffer.distance(from: buffer.startIndex, to: split.lowerBound)
        if headerByteCount > maxHeaderBytes {
            return .invalid("headers too large")
        }
        guard let headerString = String(data: buffer[buffer.startIndex..<split.lowerBound], encoding: .utf8) else {
            return .invalid("non-utf8 headers")
        }
        let lines = headerString.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else {
            return .invalid("missing request line")
        }
        let parts = requestLine.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
        guard parts.count >= 2 else {
            return .invalid("malformed request line")
        }
        let method = String(parts[0]).uppercased()
        let rawTarget = String(parts[1])
        let path = rawTarget.split(separator: "?", maxSplits: 1).first.map(String.init) ?? rawTarget

        var headers: [String: String] = [:]
        for line in lines.dropFirst() where !line.isEmpty {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[key] = val
        }

        let contentLength: Int
        if let rawLen = headers["content-length"] {
            guard let parsed = Int(rawLen), parsed >= 0 else {
                return .invalid("invalid content-length")
            }
            contentLength = parsed
        } else {
            contentLength = 0
        }
        if contentLength > maxBodyBytes {
            return .invalid("body exceeds max size")
        }

        let bodyStart = split.upperBound
        let available = buffer.distance(from: bodyStart, to: buffer.endIndex)
        guard available >= contentLength else {
            return .incomplete
        }
        let bodyEnd = buffer.index(bodyStart, offsetBy: contentLength)
        let body = Data(buffer[bodyStart..<bodyEnd])
        return .complete(Request(method: method, path: path, headers: headers, body: body))
    }

    public static func parseResponse(_ buffer: Data, connectionClosed: Bool = false) -> ParseResult<Response> {
        guard let split = buffer.range(of: headerDelimiter) else {
            if buffer.count > maxHeaderBytes { return .invalid("headers too large") }
            return connectionClosed ? .invalid("truncated response") : .incomplete
        }
        let headerByteCount = buffer.distance(from: buffer.startIndex, to: split.lowerBound)
        if headerByteCount > maxHeaderBytes {
            return .invalid("headers too large")
        }
        guard let headerString = String(data: buffer[buffer.startIndex..<split.lowerBound], encoding: .utf8) else {
            return .invalid("non-utf8 headers")
        }
        let lines = headerString.components(separatedBy: "\r\n")
        guard let statusLine = lines.first else {
            return .invalid("missing status line")
        }
        let parts = statusLine.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
        guard parts.count >= 2, let statusCode = Int(parts[1]) else {
            return .invalid("malformed status line")
        }
        let reason = parts.count >= 3 ? String(parts[2]) : ""

        var headers: [String: String] = [:]
        for line in lines.dropFirst() where !line.isEmpty {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[key] = val
        }

        let bodyStart = split.upperBound
        let available = buffer.distance(from: bodyStart, to: buffer.endIndex)
        if let rawLen = headers["content-length"], let expected = Int(rawLen), expected >= 0 {
            if expected > maxBodyBytes { return .invalid("response body too large") }
            guard available >= expected else {
                return connectionClosed ? .invalid("truncated body") : .incomplete
            }
            let bodyEnd = buffer.index(bodyStart, offsetBy: expected)
            return .complete(Response(statusCode: statusCode, reason: reason, headers: headers, body: Data(buffer[bodyStart..<bodyEnd])))
        }

        if connectionClosed {
            if available > maxBodyBytes { return .invalid("response body too large") }
            return .complete(Response(statusCode: statusCode, reason: reason, headers: headers, body: Data(buffer[bodyStart..<buffer.endIndex])))
        }
        return .incomplete
    }
}
