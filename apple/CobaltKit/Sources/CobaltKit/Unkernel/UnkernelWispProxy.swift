import Darwin
import Foundation
import Network

// MARK: - Wisp v1 Wire Protocol

public enum UnkernelWispPacketType: UInt8, Sendable, Equatable {
    case connect = 0x01
    case data = 0x02
    case `continue` = 0x03
    case close = 0x04
}

public enum UnkernelWispStreamType: UInt8, Sendable, Equatable {
    case tcp = 0x01
    case udp = 0x02
}

public enum UnkernelWispCloseReason: UInt8, Sendable, Equatable {
    case unknown = 0x01
    case voluntary = 0x02
    case networkError = 0x03
    case invalidInfo = 0x41
    case hostUnreachable = 0x42
    case connectTimedOut = 0x43
    case connectionRefused = 0x44
    case transferTimedOut = 0x47
    case blockedByProxy = 0x48
    case throttled = 0x49
}

public enum UnkernelWispPacket: Sendable, Equatable {
    case connect(streamId: UInt32, streamType: UnkernelWispStreamType, port: UInt16, hostname: String)
    case data(streamId: UInt32, payload: Data)
    case `continue`(streamId: UInt32, bufferRemaining: UInt32)
    case close(streamId: UInt32, reason: UInt8)

    public static func decode(_ raw: Data) -> UnkernelWispPacket? {
        guard raw.count >= 5 else { return nil }
        let base = raw.startIndex
        guard let packetType = UnkernelWispPacketType(rawValue: raw[base]) else { return nil }
        let streamId = readUInt32LE(raw, at: base + 1)

        switch packetType {
        case .connect:
            guard raw.count >= 8 else { return nil }
            guard let streamType = UnkernelWispStreamType(rawValue: raw[base + 5]) else { return nil }
            let port = readUInt16LE(raw, at: base + 6)
            let hostData = raw.subdata(in: (base + 8)..<raw.endIndex)
            guard let hostname = String(data: hostData, encoding: .utf8), !hostname.isEmpty else {
                return nil
            }
            return .connect(streamId: streamId, streamType: streamType, port: port, hostname: hostname)

        case .data:
            let payload = raw.count > 5 ? raw.subdata(in: (base + 5)..<raw.endIndex) : Data()
            return .data(streamId: streamId, payload: payload)

        case .continue:
            guard raw.count >= 9 else { return nil }
            let remaining = readUInt32LE(raw, at: base + 5)
            return .continue(streamId: streamId, bufferRemaining: remaining)

        case .close:
            let reason = raw.count >= 6 ? raw[base + 5] : UnkernelWispCloseReason.unknown.rawValue
            return .close(streamId: streamId, reason: reason)
        }
    }

    public func encode() -> Data {
        switch self {
        case let .connect(streamId, streamType, port, hostname):
            let hostBytes = Data(hostname.utf8)
            var out = Data(capacity: 8 + hostBytes.count)
            out.append(UnkernelWispPacketType.connect.rawValue)
            appendUInt32LE(&out, streamId)
            out.append(streamType.rawValue)
            appendUInt16LE(&out, port)
            out.append(hostBytes)
            return out

        case let .data(streamId, payload):
            var out = Data(capacity: 5 + payload.count)
            out.append(UnkernelWispPacketType.data.rawValue)
            appendUInt32LE(&out, streamId)
            out.append(payload)
            return out

        case let .continue(streamId, bufferRemaining):
            var out = Data(capacity: 9)
            out.append(UnkernelWispPacketType.continue.rawValue)
            appendUInt32LE(&out, streamId)
            appendUInt32LE(&out, bufferRemaining)
            return out

        case let .close(streamId, reason):
            var out = Data(capacity: 6)
            out.append(UnkernelWispPacketType.close.rawValue)
            appendUInt32LE(&out, streamId)
            out.append(reason)
            return out
        }
    }

    private static func readUInt16LE(_ data: Data, at index: Data.Index) -> UInt16 {
        UInt16(data[index]) | (UInt16(data[index + 1]) << 8)
    }

    private static func readUInt32LE(_ data: Data, at index: Data.Index) -> UInt32 {
        UInt32(data[index])
            | (UInt32(data[index + 1]) << 8)
            | (UInt32(data[index + 2]) << 16)
            | (UInt32(data[index + 3]) << 24)
    }

    private func appendUInt16LE(_ data: inout Data, _ value: UInt16) {
        data.append(UInt8(value & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
    }

    private func appendUInt32LE(_ data: inout Data, _ value: UInt32) {
        data.append(UInt8(value & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8((value >> 16) & 0xFF))
        data.append(UInt8((value >> 24) & 0xFF))
    }
}

// MARK: - DNS-First Egress IP Filter (Anti-SSRF / Anti-LAN Probe / Anti-Rebinding)

public enum UnkernelResolvedEgressAddress: Sendable, Equatable {
    case ipv4(UInt8, UInt8, UInt8, UInt8)
    case ipv6([UInt8]) // always 16 bytes

    public var stringValue: String {
        switch self {
        case let .ipv4(a, b, c, d):
            return "\(a).\(b).\(c).\(d)"
        case let .ipv6(bytes):
            var addr = in6_addr()
            withUnsafeMutableBytes(of: &addr) { raw in
                for i in 0..<min(16, bytes.count) {
                    raw[i] = bytes[i]
                }
            }
            var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            inet_ntop(AF_INET6, &addr, &buffer, socklen_t(INET6_ADDRSTRLEN))
            let utf8Bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
            return String(decoding: utf8Bytes, as: UTF8.self)
        }
    }

    /// Returns the dotted-quad IPv4 string for direct IPv4, IPv4-mapped IPv6 (`::ffff:0:0/96`),
    /// or well-known NAT64 (`64:ff9b::/96`) addresses; returns `nil` for native IPv6.
    public var ipv4StringValue: String? {
        switch self {
        case let .ipv4(a, b, c, d):
            return "\(a).\(b).\(c).\(d)"
        case let .ipv6(bytes):
            guard bytes.count == 16 else { return nil }
            let isV4Mapped = bytes[0..<10].allSatisfy { $0 == 0 } && bytes[10] == 0xFF && bytes[11] == 0xFF
            let isNat64 = bytes[0] == 0x00 && bytes[1] == 0x64 && bytes[2] == 0xFF && bytes[3] == 0x9B
                && bytes[4..<12].allSatisfy { $0 == 0 }
            guard isV4Mapped || isNat64 else { return nil }
            return "\(bytes[12]).\(bytes[13]).\(bytes[14]).\(bytes[15])"
        }
    }

    public var nwHost: NWEndpoint.Host {
        switch self {
        case let .ipv4(a, b, c, d):
            if let v4 = IPv4Address(Data([a, b, c, d])) {
                return .ipv4(v4)
            }
            return NWEndpoint.Host(stringValue)
        case let .ipv6(bytes):
            if let v6 = IPv6Address(Data(bytes)) {
                return .ipv6(v6)
            }
            return NWEndpoint.Host(stringValue)
        }
    }
}

public enum UnkernelEgressResolutionError: Error, Sendable, Equatable {
    case invalidHost
    case blockedPrivateIP(String)
    case dnsFailed(String)
}

public enum UnkernelEgressIPFilter {
    /// Returns true for IPv4 loopback (`127.0.0.0/8`), which is ALWAYS blocked regardless of `allowLanEgress`.
    public static func isLoopbackIPv4(_ a: UInt8, _ b: UInt8, _ c: UInt8, _ d: UInt8) -> Bool {
        _ = (b, c, d)
        return a == 127
    }

    /// Returns true for IPv6 loopback (`::1`, `::ffff:127.0.0.0/104`, `64:ff9b::127.0.0.0/104`).
    public static func isLoopbackIPv6(_ bytes: [UInt8]) -> Bool {
        guard bytes.count == 16 else { return false }
        let first15Zero = bytes[0..<15].allSatisfy { $0 == 0 }
        if first15Zero && bytes[15] == 1 { return true }
        let isV4Mapped = bytes[0..<10].allSatisfy { $0 == 0 } && bytes[10] == 0xFF && bytes[11] == 0xFF
        if isV4Mapped {
            return isLoopbackIPv4(bytes[12], bytes[13], bytes[14], bytes[15])
        }
        let isNat64 = bytes[0] == 0x00 && bytes[1] == 0x64 && bytes[2] == 0xFF && bytes[3] == 0x9B
            && bytes[4..<12].allSatisfy { $0 == 0 }
        if isNat64 {
            return isLoopbackIPv4(bytes[12], bytes[13], bytes[14], bytes[15])
        }
        return false
    }

    /// Returns true for RFC1918 or RFC6598 (CGNAT/Tailscale) private LAN IPv4 ranges.
    public static func isLanPrivateIPv4(_ a: UInt8, _ b: UInt8, _ c: UInt8, _ d: UInt8) -> Bool {
        _ = (c, d)
        // 10.0.0.0/8 (RFC 1918)
        if a == 10 { return true }
        // 172.16.0.0/12 (RFC 1918)
        if a == 172 && (b >= 16 && b <= 31) { return true }
        // 192.168.0.0/16 (RFC 1918)
        if a == 192 && b == 168 { return true }
        // 100.64.0.0/10 (RFC 6598 CGNAT / Tailscale)
        if a == 100 && (b & 0xC0) == 64 { return true }
        return false
    }

    /// Returns true ONLY for globally routable public unicast IPv4 addresses.
    public static func isPublicIPv4(_ a: UInt8, _ b: UInt8, _ c: UInt8, _ d: UInt8) -> Bool {
        // 0.0.0.0/8 (unspecified / current network)
        if a == 0 { return false }
        // 10.0.0.0/8 (RFC 1918)
        if a == 10 { return false }
        // 100.64.0.0/10 (RFC 6598 CGNAT / Tailscale)
        if a == 100 && (b & 0xC0) == 64 { return false }
        // 127.0.0.0/8 (loopback)
        if a == 127 { return false }
        // 169.254.0.0/16 (link-local & cloud metadata 169.254.169.254)
        if a == 169 && b == 254 { return false }
        // 172.16.0.0/12 (RFC 1918)
        if a == 172 && (b >= 16 && b <= 31) { return false }
        // 192.0.0.0/24 (IETF protocol assignments)
        if a == 192 && b == 0 && c == 0 { return false }
        // 192.0.2.0/24 (TEST-NET-1)
        if a == 192 && b == 0 && c == 2 { return false }
        // 192.88.99.0/24 (6to4 relay anycast, deprecated)
        if a == 192 && b == 88 && c == 99 { return false }
        // 192.168.0.0/16 (RFC 1918)
        if a == 192 && b == 168 { return false }
        // 198.18.0.0/15 (benchmarking / Unkernel placeholder DNS range)
        if a == 198 && (b == 18 || b == 19) { return false }
        // 198.51.100.0/24 (TEST-NET-2)
        if a == 198 && b == 51 && c == 100 { return false }
        // 203.0.113.0/24 (TEST-NET-3)
        if a == 203 && b == 0 && c == 113 { return false }
        // 224.0.0.0/4 (multicast) and 240.0.0.0/4 (reserved + broadcast 255.255.255.255)
        if a >= 224 { return false }
        return true
    }

    /// Returns true ONLY for globally routable public unicast IPv6 addresses.
    public static func isPublicIPv6(_ bytes: [UInt8]) -> Bool {
        guard bytes.count == 16 else { return false }
        // :: (unspecified) and ::1 (loopback)
        let first15Zero = bytes[0..<15].allSatisfy { $0 == 0 }
        if first15Zero && (bytes[15] == 0 || bytes[15] == 1) {
            return false
        }
        // ::ffff:0:0/96 (IPv4-mapped IPv6) -> validate embedded IPv4
        let isV4Mapped = bytes[0..<10].allSatisfy { $0 == 0 } && bytes[10] == 0xFF && bytes[11] == 0xFF
        if isV4Mapped {
            return isPublicIPv4(bytes[12], bytes[13], bytes[14], bytes[15])
        }
        // 64:ff9b::/96 (NAT64 well-known prefix) -> validate embedded IPv4
        if bytes[0] == 0x00 && bytes[1] == 0x64 && bytes[2] == 0xFF && bytes[3] == 0x9B
            && bytes[4..<12].allSatisfy({ $0 == 0 })
        {
            return isPublicIPv4(bytes[12], bytes[13], bytes[14], bytes[15])
        }
        // 100::/64 (discard-only)
        if bytes[0] == 0x01 && bytes[1] == 0x00 && bytes[2..<8].allSatisfy({ $0 == 0 }) {
            return false
        }
        // 2001:db8::/32 (documentation)
        if bytes[0] == 0x20 && bytes[1] == 0x01 && bytes[2] == 0x0D && bytes[3] == 0xB8 {
            return false
        }
        // fc00::/7 (unique local addresses: fc00:: - fdff::)
        if (bytes[0] & 0xFE) == 0xFC { return false }
        // fe80::/10 (link-local) and fec0::/10 (site-local)
        if bytes[0] == 0xFE && (bytes[1] & 0xC0) == 0x80 { return false }
        if bytes[0] == 0xFE && (bytes[1] & 0xC0) == 0xC0 { return false }
        // ff00::/8 (multicast)
        if bytes[0] == 0xFF { return false }
        // Only allow Global Unicast (2000::/3)
        return (bytes[0] & 0xE0) == 0x20
    }

    /// Evaluates whether an IPv4 address is permitted under the active egress policy.
    /// Loopback (`127.0.0.0/8`), unspecified (`0.0.0.0/8`), link-local (`169.254.0.0/16`), and multicast/reserved
    /// are ALWAYS blocked, even when `allowLanEgress` is `true`.
    public static func isAllowedIPv4(_ a: UInt8, _ b: UInt8, _ c: UInt8, _ d: UInt8, allowLanEgress: Bool = false) -> Bool {
        if isPublicIPv4(a, b, c, d) { return true }
        guard allowLanEgress else { return false }
        if isLoopbackIPv4(a, b, c, d) { return false }
        return isLanPrivateIPv4(a, b, c, d)
    }

    /// Evaluates whether an IPv6 address is permitted under the active egress policy.
    /// Loopback (`::1`, `::ffff:127.0.0.0/104`), unspecified (`::`), link-local (`fe80::/10`), and multicast (`ff00::/8`)
    /// are ALWAYS blocked, even when `allowLanEgress` is `true`.
    public static func isAllowedIPv6(_ bytes: [UInt8], allowLanEgress: Bool = false) -> Bool {
        guard bytes.count == 16 else { return false }
        if isPublicIPv6(bytes) { return true }
        guard allowLanEgress else { return false }
        if isLoopbackIPv6(bytes) { return false }
        // IPv4-mapped IPv6
        let isV4Mapped = bytes[0..<10].allSatisfy { $0 == 0 } && bytes[10] == 0xFF && bytes[11] == 0xFF
        if isV4Mapped {
            return isAllowedIPv4(bytes[12], bytes[13], bytes[14], bytes[15], allowLanEgress: true)
        }
        // NAT64 well-known prefix
        if bytes[0] == 0x00 && bytes[1] == 0x64 && bytes[2] == 0xFF && bytes[3] == 0x9B
            && bytes[4..<12].allSatisfy({ $0 == 0 })
        {
            return isAllowedIPv4(bytes[12], bytes[13], bytes[14], bytes[15], allowLanEgress: true)
        }
        // fc00::/7 (ULA) allowed only when LAN egress is explicitly enabled
        if (bytes[0] & 0xFE) == 0xFC { return true }
        return false
    }

    public static func isPublicAddress(_ address: UnkernelResolvedEgressAddress) -> Bool {
        isAllowedAddress(address, allowLanEgress: false)
    }

    public static func isAllowedAddress(_ address: UnkernelResolvedEgressAddress, allowLanEgress: Bool = false) -> Bool {
        switch address {
        case let .ipv4(a, b, c, d):
            return isAllowedIPv4(a, b, c, d, allowLanEgress: allowLanEgress)
        case let .ipv6(bytes):
            return isAllowedIPv6(bytes, allowLanEgress: allowLanEgress)
        }
    }

    public static func parseIPLiteral(_ host: String) -> UnkernelResolvedEgressAddress? {
        let stripped: String
        if host.hasPrefix("[") && host.hasSuffix("]") {
            stripped = String(host.dropFirst().dropLast())
        } else {
            stripped = host
        }
        var v4 = in_addr()
        if inet_pton(AF_INET, stripped, &v4) == 1 {
            let raw = withUnsafeBytes(of: v4.s_addr) { Array($0) }
            return .ipv4(raw[0], raw[1], raw[2], raw[3])
        }
        var v6 = in6_addr()
        if inet_pton(AF_INET6, stripped, &v6) == 1 {
            let raw = withUnsafeBytes(of: v6) { Array($0) }
            return .ipv6(raw)
        }
        return nil
    }

    public static func isAllowedIPLiteral(_ host: String, allowLanEgress: Bool = false) -> Bool {
        guard let parsed = parseIPLiteral(host) else { return false }
        return isAllowedAddress(parsed, allowLanEgress: allowLanEgress)
    }

    /// Performs DNS resolution via `getaddrinfo` (blocking; must run off main thread!) and enforces
    /// that EVERY returned IP satisfies the active egress policy. Prefers IPv4 first for speed.
    public static func resolveAllowedAddresses(
        hostname: String,
        port: UInt16,
        allowLanEgress: Bool = false
    ) throws -> [UnkernelResolvedEgressAddress] {
        MainThreadGuard.assertOffMain()
        let trimmed = hostname.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 255 else {
            throw UnkernelEgressResolutionError.invalidHost
        }

        // Fast-path IP literals without touching DNS
        if let literal = parseIPLiteral(trimmed) {
            guard isAllowedAddress(literal, allowLanEgress: allowLanEgress) else {
                throw UnkernelEgressResolutionError.blockedPrivateIP(literal.stringValue)
            }
            return [literal]
        }

        let lower = trimmed.lowercased()
        // localhost and the internal LLM virtual host are ALWAYS blocked from general egress,
        // even when allowLanEgress == true.
        if lower == "localhost"
            || lower.hasSuffix(".localhost")
            || lower == UnkernelWispSession.llmProxyHostname
            || lower.hasSuffix(".\(UnkernelWispSession.llmProxyHostname)")
        {
            throw UnkernelEgressResolutionError.blockedPrivateIP(trimmed)
        }
        if !allowLanEgress && (lower.hasSuffix(".local") || lower.hasSuffix(".internal")) {
            throw UnkernelEgressResolutionError.blockedPrivateIP(trimmed)
        }

        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        hints.ai_protocol = IPPROTO_TCP

        var resultPtr: UnsafeMutablePointer<addrinfo>?
        let status = getaddrinfo(trimmed, String(port), &hints, &resultPtr)
        guard status == 0, let head = resultPtr else {
            throw UnkernelEgressResolutionError.dnsFailed(trimmed)
        }
        defer { freeaddrinfo(head) }

        var v4Addrs: [UnkernelResolvedEgressAddress] = []
        var v6Addrs: [UnkernelResolvedEgressAddress] = []
        var cursor: UnsafeMutablePointer<addrinfo>? = head
        while let info = cursor {
            if info.pointee.ai_family == AF_INET, let sa = info.pointee.ai_addr {
                let sin = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
                let bytes = withUnsafeBytes(of: sin.sin_addr.s_addr) { Array($0) }
                let addr = UnkernelResolvedEgressAddress.ipv4(bytes[0], bytes[1], bytes[2], bytes[3])
                guard isAllowedAddress(addr, allowLanEgress: allowLanEgress) else {
                    throw UnkernelEgressResolutionError.blockedPrivateIP(addr.stringValue)
                }
                v4Addrs.append(addr)
            } else if info.pointee.ai_family == AF_INET6, let sa = info.pointee.ai_addr {
                let sin6 = sa.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee }
                let bytes = withUnsafeBytes(of: sin6.sin6_addr) { Array($0) }
                let addr = UnkernelResolvedEgressAddress.ipv6(bytes)
                guard isAllowedAddress(addr, allowLanEgress: allowLanEgress) else {
                    throw UnkernelEgressResolutionError.blockedPrivateIP(addr.stringValue)
                }
                v6Addrs.append(addr)
            }
            cursor = info.pointee.ai_next
        }

        let combined = v4Addrs + v6Addrs
        guard !combined.isEmpty else {
            throw UnkernelEgressResolutionError.dnsFailed(trimmed)
        }
        return combined
    }
}

// MARK: - Wisp Telemetry & Session

public struct UnkernelWispMetrics: Codable, Sendable, Equatable {
    public var activeStreams: Int = 0
    public var totalConnections: Int = 0
    public var blockedConnections: Int = 0
    public var failedConnections: Int = 0
    public var bytesSentToRemote: Int64 = 0
    public var bytesReceivedFromRemote: Int64 = 0

    public init() {}
}

public protocol UnkernelWispBinarySender: Sendable {
    func sendBinary(_ data: Data)
}

/// Manages one Wisp v1 multiplexed WebSocket session over `NWConnection` outbound TCP sockets.
public actor UnkernelWispSession {
    public static let initialBufferCredit: UInt32 = 128
    public static let llmProxyHostname = "cobalt-llm.internal"
    public static let llmProxyVirtualPort: UInt16 = 80
    private static let creditRefillThreshold: UInt32 = 32
    private static let maxPendingBufferedBytes = 4 * 1024 * 1024

    private final class StreamState {
        let id: UInt32
        var connection: NWConnection?
        var isReady = false
        var isClosed = false
        var pendingWrites: [Data] = []
        var pendingWriteBytes = 0
        var consumedSinceRefill: UInt32 = 0

        init(id: UInt32) {
            self.id = id
        }
    }

    private let sender: any UnkernelWispBinarySender
    private let connectionQueue = DispatchQueue(label: "com.capybaraharmony.cobalt.unkernel.wisp", qos: .userInitiated)
    private let dnsQueue = DispatchQueue(label: "com.capybaraharmony.cobalt.unkernel.wisp.dns", qos: .userInitiated, attributes: .concurrent)
    private var allowLanEgress: Bool
    private var llmProxyPort: UInt16?
    private var streams: [UInt32: StreamState] = [:]
    private var closed = false
    private let onMetrics: (@Sendable (UnkernelWispMetrics) -> Void)?
    private var metrics = UnkernelWispMetrics()

    public init(
        sender: any UnkernelWispBinarySender,
        allowLanEgress: Bool = false,
        llmProxyPort: UInt16? = nil,
        onMetrics: (@Sendable (UnkernelWispMetrics) -> Void)? = nil
    ) {
        self.sender = sender
        self.allowLanEgress = allowLanEgress
        self.llmProxyPort = (llmProxyPort ?? 0) > 0 ? llmProxyPort : nil
        self.onMetrics = onMetrics
    }

    public func setAllowLanEgress(_ allow: Bool) {
        self.allowLanEgress = allow
    }

    public func setLLMProxyPort(_ port: UInt16?) {
        self.llmProxyPort = (port ?? 0) > 0 ? port : nil
    }

    /// Sends the mandatory Wisp v1 server greeting: CONTINUE on stream 0 with initial buffer credit.
    public func start() {
        MainThreadGuard.assertOffMain()
        let greeting = UnkernelWispPacket.continue(streamId: 0, bufferRemaining: Self.initialBufferCredit).encode()
        sender.sendBinary(greeting)
    }

    public func currentMetrics() -> UnkernelWispMetrics {
        metrics
    }

    public func handleClientFrame(_ frame: Data) {
        MainThreadGuard.assertOffMain()
        guard !closed else { return }
        guard let packet = UnkernelWispPacket.decode(frame) else { return }

        switch packet {
        case let .connect(streamId, streamType, port, hostname):
            handleConnect(streamId: streamId, streamType: streamType, port: port, hostname: hostname)
        case let .data(streamId, payload):
            handleClientData(streamId: streamId, payload: payload)
        case let .close(streamId, _):
            closeStream(streamId: streamId, notifyClientReason: nil)
        case .continue:
            break
        }
    }

    public func shutdown() {
        guard !closed else { return }
        closed = true
        for (_, stream) in streams {
            stream.isClosed = true
            stream.connection?.stateUpdateHandler = nil
            stream.connection?.cancel()
            stream.connection = nil
        }
        streams.removeAll()
        metrics.activeStreams = 0
        publishMetrics()
    }

    private func handleConnect(streamId: UInt32, streamType: UnkernelWispStreamType, port: UInt16, hostname: String) {
        guard streamId != 0, port > 0 else {
            sendClose(streamId: streamId, reason: .invalidInfo)
            return
        }
        guard streamType == .tcp else {
            sendClose(streamId: streamId, reason: .invalidInfo)
            return
        }
        if streams[streamId] != nil {
            closeStream(streamId: streamId, notifyClientReason: nil)
        }

        let state = StreamState(id: streamId)
        streams[streamId] = state
        metrics.totalConnections += 1
        metrics.activeStreams = streams.count
        publishMetrics()

        // Safe host-only intercept for the isolated UnkernelLLMServer (`cobalt-llm.internal:80`).
        // Connects strictly to 127.0.0.1:<llmPort>; never exposes UnkernelLoopbackServer or arbitrary loopback/LAN hosts.
        let normalizedHost = hostname.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if normalizedHost == Self.llmProxyHostname,
           port == Self.llmProxyVirtualPort,
           let llmPort = llmProxyPort,
           llmPort > 0
        {
            finishConnect(
                streamId: streamId,
                port: llmPort,
                resolution: .success([.ipv4(127, 0, 0, 1)])
            )
            return
        }

        let lanAllowed = allowLanEgress
        dnsQueue.async { [weak self] in
            let resolutionResult: Result<[UnkernelResolvedEgressAddress], UnkernelEgressResolutionError>
            do {
                let addrs = try UnkernelEgressIPFilter.resolveAllowedAddresses(
                    hostname: hostname,
                    port: port,
                    allowLanEgress: lanAllowed
                )
                resolutionResult = .success(addrs)
            } catch let error as UnkernelEgressResolutionError {
                resolutionResult = .failure(error)
            } catch {
                resolutionResult = .failure(.dnsFailed(hostname))
            }

            Task { [weak self] in
                await self?.finishConnect(streamId: streamId, port: port, resolution: resolutionResult)
            }
        }
    }

    private func finishConnect(
        streamId: UInt32,
        port: UInt16,
        resolution: Result<[UnkernelResolvedEgressAddress], UnkernelEgressResolutionError>
    ) {
        guard !closed, let state = streams[streamId], !state.isClosed else { return }

        switch resolution {
        case let .failure(error):
            switch error {
            case .blockedPrivateIP:
                metrics.blockedConnections += 1
                closeStream(streamId: streamId, notifyClientReason: .blockedByProxy)
            case .invalidHost:
                metrics.failedConnections += 1
                closeStream(streamId: streamId, notifyClientReason: .invalidInfo)
            case .dnsFailed:
                metrics.failedConnections += 1
                closeStream(streamId: streamId, notifyClientReason: .hostUnreachable)
            }
            return

        case let .success(addresses):
            guard let target = addresses.first, let nwPort = NWEndpoint.Port(rawValue: port) else {
                metrics.failedConnections += 1
                closeStream(streamId: streamId, notifyClientReason: .invalidInfo)
                return
            }

            let tcpOptions = NWProtocolTCP.Options()
            tcpOptions.noDelay = true
            tcpOptions.connectionTimeout = 15
            let params = NWParameters(tls: nil, tcp: tcpOptions)

            // Connect strictly to the already-validated numeric IP (prevents DNS rebinding TOCTOU).
            let connection = NWConnection(host: target.nwHost, port: nwPort, using: params)
            state.connection = connection

            connection.stateUpdateHandler = { [weak self] newState in
                Task { [weak self] in
                    await self?.handleConnectionState(streamId: streamId, newState: newState)
                }
            }
            connection.start(queue: connectionQueue)
        }
    }

    private func handleConnectionState(streamId: UInt32, newState: NWConnection.State) {
        guard !closed, let state = streams[streamId], !state.isClosed else { return }

        switch newState {
        case .ready:
            guard !state.isReady else { return }
            state.isReady = true
            flushPendingWrites(state)
            scheduleRemoteRead(streamId: streamId)

        case let .failed(error):
            metrics.failedConnections += 1
            let reason = mapNWError(error)
            closeStream(streamId: streamId, notifyClientReason: reason)

        case .cancelled:
            closeStream(streamId: streamId, notifyClientReason: nil)

        default:
            break
        }
    }

    private func handleClientData(streamId: UInt32, payload: Data) {
        guard let state = streams[streamId], !state.isClosed else { return }
        if !state.isReady {
            guard state.pendingWriteBytes + payload.count <= Self.maxPendingBufferedBytes else {
                closeStream(streamId: streamId, notifyClientReason: .throttled)
                return
            }
            state.pendingWrites.append(payload)
            state.pendingWriteBytes += payload.count
            return
        }
        sendToRemote(state: state, payload: payload)
    }

    private func flushPendingWrites(_ state: StreamState) {
        guard !state.pendingWrites.isEmpty else { return }
        let queued = state.pendingWrites
        state.pendingWrites.removeAll(keepingCapacity: false)
        state.pendingWriteBytes = 0
        for chunk in queued {
            sendToRemote(state: state, payload: chunk)
        }
    }

    private func sendToRemote(state: StreamState, payload: Data) {
        guard let connection = state.connection, !state.isClosed else { return }
        let streamId = state.id
        let byteCount = Int64(payload.count)
        connection.send(content: payload, completion: .contentProcessed { [weak self] error in
            Task { [weak self] in
                await self?.handleRemoteWriteComplete(streamId: streamId, byteCount: byteCount, error: error)
            }
        })
    }

    private func handleRemoteWriteComplete(streamId: UInt32, byteCount: Int64, error: NWError?) {
        guard !closed, let state = streams[streamId], !state.isClosed else { return }
        if let error {
            metrics.failedConnections += 1
            closeStream(streamId: streamId, notifyClientReason: mapNWError(error))
            return
        }
        metrics.bytesSentToRemote += byteCount
        state.consumedSinceRefill += 1
        if state.consumedSinceRefill >= Self.creditRefillThreshold {
            state.consumedSinceRefill = 0
            let refill = UnkernelWispPacket.continue(
                streamId: streamId,
                bufferRemaining: Self.initialBufferCredit
            ).encode()
            sender.sendBinary(refill)
        }
    }

    private func scheduleRemoteRead(streamId: UInt32) {
        guard !closed, let state = streams[streamId], !state.isClosed, let connection = state.connection else {
            return
        }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] content, _, isComplete, error in
            Task { [weak self] in
                await self?.handleRemoteRead(streamId: streamId, content: content, isComplete: isComplete, error: error)
            }
        }
    }

    private func handleRemoteRead(streamId: UInt32, content: Data?, isComplete: Bool, error: NWError?) {
        guard !closed, let state = streams[streamId], !state.isClosed else { return }

        if let content, !content.isEmpty {
            metrics.bytesReceivedFromRemote += Int64(content.count)
            let frame = UnkernelWispPacket.data(streamId: streamId, payload: content).encode()
            sender.sendBinary(frame)
        }

        if let error {
            metrics.failedConnections += 1
            closeStream(streamId: streamId, notifyClientReason: mapNWError(error))
            return
        }

        if isComplete {
            closeStream(streamId: streamId, notifyClientReason: .voluntary)
            return
        }

        scheduleRemoteRead(streamId: streamId)
    }

    private func closeStream(streamId: UInt32, notifyClientReason: UnkernelWispCloseReason?) {
        if let state = streams.removeValue(forKey: streamId) {
            state.isClosed = true
            state.pendingWrites.removeAll()
            state.connection?.stateUpdateHandler = nil
            if notifyClientReason == nil {
                state.connection?.forceCancel()
            } else {
                state.connection?.cancel()
            }
            state.connection = nil
        }
        metrics.activeStreams = streams.count
        publishMetrics()

        if let reason = notifyClientReason {
            sendClose(streamId: streamId, reason: reason)
        }
    }

    private func sendClose(streamId: UInt32, reason: UnkernelWispCloseReason) {
        sender.sendBinary(UnkernelWispPacket.close(streamId: streamId, reason: reason.rawValue).encode())
    }

    private func mapNWError(_ error: NWError) -> UnkernelWispCloseReason {
        switch error {
        case let .posix(code):
            switch code {
            case .ECONNREFUSED:
                return .connectionRefused
            case .ETIMEDOUT:
                return .connectTimedOut
            case .EHOSTUNREACH, .ENETUNREACH:
                return .hostUnreachable
            default:
                return .networkError
            }
        default:
            return .networkError
        }
    }

    private func publishMetrics() {
        onMetrics?(metrics)
    }
}
