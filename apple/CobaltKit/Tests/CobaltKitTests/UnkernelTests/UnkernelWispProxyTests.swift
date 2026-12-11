import Foundation
import Synchronization
import Testing
@testable import CobaltKit

@Suite struct UnkernelWispProxyTests {
    @Test func wispV1PacketEncodeDecodeRoundTrip() {
        let packets: [UnkernelWispPacket] = [
            .connect(streamId: 7, streamType: .tcp, port: 443, hostname: "example.com"),
            .connect(streamId: 9, streamType: .udp, port: 53, hostname: "1.1.1.1"),
            .data(streamId: 7, payload: Data("GET / HTTP/1.1\r\n\r\n".utf8)),
            .continue(streamId: 0, bufferRemaining: 128),
            .close(streamId: 7, reason: UnkernelWispCloseReason.blockedByProxy.rawValue),
        ]

        for packet in packets {
            let encoded = packet.encode()
            let decoded = UnkernelWispPacket.decode(encoded)
            #expect(decoded == packet)
        }

        // Malformed / truncated frames decode to nil.
        #expect(UnkernelWispPacket.decode(Data([0x01, 0x00])) == nil)
        #expect(UnkernelWispPacket.decode(Data([0xFF, 0x01, 0x00, 0x00, 0x00])) == nil)
    }

    @Test func strictDefaultPolicyBlocksPrivateLoopbackLinkLocalCGNATULAAndMulticast() {
        // Public unicast allowed
        #expect(UnkernelEgressIPFilter.isAllowedIPLiteral("1.1.1.1", allowLanEgress: false))
        #expect(UnkernelEgressIPFilter.isAllowedIPLiteral("8.8.8.8", allowLanEgress: false))
        #expect(UnkernelEgressIPFilter.isAllowedIPLiteral("93.184.216.34", allowLanEgress: false))
        #expect(UnkernelEgressIPFilter.isAllowedIPLiteral("2606:4700:4700::1111", allowLanEgress: false))

        // Private / special ranges blocked
        let blocked = [
            "127.0.0.1",
            "127.255.255.254",
            "0.0.0.0",
            "10.0.0.1",
            "172.16.0.1",
            "172.31.255.254",
            "192.168.1.1",
            "100.64.0.1",
            "100.127.255.254",
            "169.254.169.254",
            "198.18.0.1",
            "224.0.0.1",
            "255.255.255.255",
            "::1",
            "::",
            "fe80::1",
            "fc00::1",
            "fd12:3456:789a::1",
            "ff02::1",
            "::ffff:127.0.0.1",
            "::ffff:192.168.1.1",
            "::ffff:10.0.0.5",
            "64:ff9b::127.0.0.1",
            "64:ff9b::192.168.0.1",
        ]
        for ip in blocked {
            #expect(!UnkernelEgressIPFilter.isAllowedIPLiteral(ip, allowLanEgress: false), "Expected \(ip) to be blocked")
        }
    }

    @Test func allowLanEgressPermitsRFC1918AndCGNATButAlwaysBlocksLoopbackAndLinkLocal() {
        // LAN / Tailscale / ULA allowed when allowLanEgress == true
        #expect(UnkernelEgressIPFilter.isAllowedIPLiteral("10.0.0.1", allowLanEgress: true))
        #expect(UnkernelEgressIPFilter.isAllowedIPLiteral("172.16.4.2", allowLanEgress: true))
        #expect(UnkernelEgressIPFilter.isAllowedIPLiteral("192.168.1.42", allowLanEgress: true))
        #expect(UnkernelEgressIPFilter.isAllowedIPLiteral("100.64.10.20", allowLanEgress: true))
        #expect(UnkernelEgressIPFilter.isAllowedIPLiteral("fd12:3456::1", allowLanEgress: true))
        #expect(UnkernelEgressIPFilter.isAllowedIPLiteral("::ffff:192.168.1.10", allowLanEgress: true))

        // Loopback, link-local, metadata, unspecified, multicast ALWAYS blocked!
        let alwaysBlocked = [
            "127.0.0.1",
            "127.0.1.1",
            "0.0.0.0",
            "169.254.169.254",
            "224.0.0.251",
            "::1",
            "::",
            "fe80::1",
            "ff02::1",
            "::ffff:127.0.0.1",
            "64:ff9b::127.0.0.1",
        ]
        for ip in alwaysBlocked {
            #expect(!UnkernelEgressIPFilter.isAllowedIPLiteral(ip, allowLanEgress: true), "Expected \(ip) to stay blocked even with allowLanEgress")
        }

        #expect(throws: UnkernelEgressResolutionError.blockedPrivateIP("localhost")) {
            try UnkernelEgressIPFilter.resolveAllowedAddresses(hostname: "localhost", port: 80, allowLanEgress: true)
        }
        #expect(throws: UnkernelEgressResolutionError.blockedPrivateIP("api.localhost")) {
            try UnkernelEgressIPFilter.resolveAllowedAddresses(hostname: "api.localhost", port: 80, allowLanEgress: true)
        }
    }

    @Test func wispSessionSendsGreetingAndBlocksLoopbackAndRFC1918() async throws {
        final class CaptureSender: UnkernelWispBinarySender {
            let frames = Mutex<[Data]>([])
            func sendBinary(_ data: Data) {
                frames.withLock { $0.append(data) }
            }
            func decodedPackets() -> [UnkernelWispPacket] {
                frames.withLock { $0.compactMap(UnkernelWispPacket.decode) }
            }
        }

        let sender = CaptureSender()
        let session = UnkernelWispSession(sender: sender, allowLanEgress: false)
        await session.start()

        // Connect to loopback and RFC1918 -> both must close with .blockedByProxy
        await session.handleClientFrame(
            UnkernelWispPacket.connect(streamId: 1, streamType: .tcp, port: 8080, hostname: "127.0.0.1").encode()
        )
        await session.handleClientFrame(
            UnkernelWispPacket.connect(streamId: 2, streamType: .tcp, port: 80, hostname: "192.168.1.1").encode()
        )

        // Wait briefly for concurrent DNS queue callback to deliver close packets.
        for _ in 0..<50 {
            if sender.decodedPackets().count >= 3 { break }
            try await Task.sleep(for: .milliseconds(10))
        }

        let packets = sender.decodedPackets()
        #expect(packets.first == .continue(streamId: 0, bufferRemaining: UnkernelWispSession.initialBufferCredit))
        #expect(packets.contains(.close(streamId: 1, reason: UnkernelWispCloseReason.blockedByProxy.rawValue)))
        #expect(packets.contains(.close(streamId: 2, reason: UnkernelWispCloseReason.blockedByProxy.rawValue)))

        let metrics = await session.currentMetrics()
        #expect(metrics.blockedConnections == 2)
        await session.shutdown()
    }

    @Test func cobaltLLMInternalInterceptRoutesToConfiguredPortOnlyWhileBlockingLoopbackOtherPortsAndLAN() async throws {
        final class CaptureSender: UnkernelWispBinarySender {
            let frames = Mutex<[Data]>([])
            func sendBinary(_ data: Data) {
                frames.withLock { $0.append(data) }
            }
            func decodedPackets() -> [UnkernelWispPacket] {
                frames.withLock { $0.compactMap(UnkernelWispPacket.decode) }
            }
        }

        // Start an isolated UnkernelLLMServer on 127.0.0.1:<llmPort>
        let llmServer = UnkernelLLMServer(
            appleBackend: UnavailableAppleModelBackend(reason: "Test stub")
        )
        let llmPort = try await llmServer.start()
        defer { Task { await llmServer.stop() } }

        let sender = CaptureSender()
        let session = UnkernelWispSession(
            sender: sender,
            allowLanEgress: false,
            llmProxyPort: llmPort
        )
        await session.start()

        // 1. cobalt-llm.internal:80 MUST connect to 127.0.0.1:<llmPort> even when allowLanEgress == false
        await session.handleClientFrame(
            UnkernelWispPacket.connect(streamId: 1, streamType: .tcp, port: 80, hostname: "cobalt-llm.internal").encode()
        )
        let healthRequest = Data("GET /health HTTP/1.1\r\nHost: cobalt-llm.internal\r\nConnection: close\r\n\r\n".utf8)
        await session.handleClientFrame(
            UnkernelWispPacket.data(streamId: 1, payload: healthRequest).encode()
        )

        // 2. Direct loopback to the exact same port MUST remain blocked
        await session.handleClientFrame(
            UnkernelWispPacket.connect(streamId: 2, streamType: .tcp, port: llmPort, hostname: "127.0.0.1").encode()
        )

        // 3. cobalt-llm.internal on any non-80 port (e.g. 443) MUST remain blocked
        await session.handleClientFrame(
            UnkernelWispPacket.connect(streamId: 3, streamType: .tcp, port: 443, hostname: "cobalt-llm.internal").encode()
        )

        // 4. Private LAN Ollama/MLX host MUST remain blocked when allowLanEgress == false
        await session.handleClientFrame(
            UnkernelWispPacket.connect(streamId: 4, streamType: .tcp, port: 11434, hostname: "192.168.1.5").encode()
        )

        // Wait for stream 1 HTTP response and streams 2, 3, 4 close packets
        for _ in 0..<200 {
            let packets = sender.decodedPackets()
            let stream1Bytes = packets.reduce(into: Data()) { acc, pkt in
                if case let .data(streamId, payload) = pkt, streamId == 1 {
                    acc.append(payload)
                }
            }
            let hasHealth = String(decoding: stream1Bytes, as: UTF8.self).contains("\"ok\"")
            let blocked2 = packets.contains(.close(streamId: 2, reason: UnkernelWispCloseReason.blockedByProxy.rawValue))
            let blocked3 = packets.contains(.close(streamId: 3, reason: UnkernelWispCloseReason.blockedByProxy.rawValue))
            let blocked4 = packets.contains(.close(streamId: 4, reason: UnkernelWispCloseReason.blockedByProxy.rawValue))
            if hasHealth && blocked2 && blocked3 && blocked4 {
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }

        let packets = sender.decodedPackets()
        let stream1Bytes = packets.reduce(into: Data()) { acc, pkt in
            if case let .data(streamId, payload) = pkt, streamId == 1 {
                acc.append(payload)
            }
        }
        let responseText = String(decoding: stream1Bytes, as: UTF8.self)
        #expect(responseText.contains("HTTP/1.1 200"))
        #expect(responseText.contains("\"ok\":true") || responseText.contains("\"ok\" : true"))
        #expect(!packets.contains(.close(streamId: 1, reason: UnkernelWispCloseReason.blockedByProxy.rawValue)))

        #expect(packets.contains(.close(streamId: 2, reason: UnkernelWispCloseReason.blockedByProxy.rawValue)))
        #expect(packets.contains(.close(streamId: 3, reason: UnkernelWispCloseReason.blockedByProxy.rawValue)))
        #expect(packets.contains(.close(streamId: 4, reason: UnkernelWispCloseReason.blockedByProxy.rawValue)))

        // 5. Clearing llmProxyPort immediately restores blocking for cobalt-llm.internal:80
        await session.setLLMProxyPort(nil)
        await session.handleClientFrame(
            UnkernelWispPacket.connect(streamId: 5, streamType: .tcp, port: 80, hostname: "cobalt-llm.internal").encode()
        )
        for _ in 0..<50 {
            if sender.decodedPackets().contains(.close(streamId: 5, reason: UnkernelWispCloseReason.blockedByProxy.rawValue)) {
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(sender.decodedPackets().contains(.close(streamId: 5, reason: UnkernelWispCloseReason.blockedByProxy.rawValue)))

        let metrics = await session.currentMetrics()
        #expect(metrics.blockedConnections == 4)
        await session.shutdown()
    }

    @Test func resolvedAddressExtractsIPv4FromDirectMappedAndNAT64Only() {
        #expect(UnkernelResolvedEgressAddress.ipv4(1, 1, 1, 1).ipv4StringValue == "1.1.1.1")
        let v4Mapped: [UInt8] = [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xFF, 0xFF, 93, 184, 216, 34]
        #expect(UnkernelResolvedEgressAddress.ipv6(v4Mapped).ipv4StringValue == "93.184.216.34")
        let nat64: [UInt8] = [0x00, 0x64, 0xFF, 0x9B, 0, 0, 0, 0, 0, 0, 0, 0, 76, 76, 21, 21]
        #expect(UnkernelResolvedEgressAddress.ipv6(nat64).ipv4StringValue == "76.76.21.21")
        let nativeV6: [UInt8] = [0x26, 0x06, 0x47, 0x00, 0x47, 0x00, 0, 0, 0, 0, 0, 0, 0, 0, 0x11, 0x11]
        #expect(UnkernelResolvedEgressAddress.ipv6(nativeV6).ipv4StringValue == nil)
    }
}
