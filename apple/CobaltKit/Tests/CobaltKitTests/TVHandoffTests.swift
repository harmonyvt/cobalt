import Foundation
import Network
import Testing
@testable import CobaltKit

@Suite struct TVHandoffTests {
    // MARK: - Payload Normalization & Codable

    @Test func payloadNormalizationDeduplicatesCapsAndValidatesFocusAndChatFilter() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let raw = TVHandoffPayload(
            id: "  handoff-01  ",
            channels: ["  XQC ", "kick:xqc", "xqc", "yt:@lofi", "caedrel", "extra_dropped"],
            focusedChannel: "YT:@LOFI",
            layoutMode: .grid,
            chatFilter: .channel("KICK:XQC"),
            showChat: false,
            audioMixAll: true,
            senderName: "  Harmony's iPhone  ",
            sentAt: now
        )

        let norm = raw.normalized()
        #expect(norm != nil)
        #expect(norm?.id == "handoff-01")
        #expect(norm?.channels == ["xqc", "kick:xqc", "yt:@lofi", "caedrel"])
        #expect(norm?.focusedChannel == "yt:@lofi")
        #expect(norm?.layoutMode == .grid)
        #expect(norm?.chatFilter == .channel("kick:xqc"))
        #expect(norm?.showChat == false)
        #expect(norm?.audioMixAll == true)
        #expect(norm?.senderName == "Harmony's iPhone")
    }

    @Test func payloadNormalizationFallsBackForInvalidFocusOrFilterAndRejectsEmpty() {
        let empty = TVHandoffPayload(channels: ["   ", ""])
        #expect(empty.normalized() == nil)

        let raw = TVHandoffPayload(
            channels: ["caedrel", "xqc"],
            focusedChannel: "not_present",
            layoutMode: .spotlight,
            chatFilter: .channel("also_absent")
        )
        let norm = raw.normalized()
        #expect(norm?.focusedChannel == "caedrel")
        #expect(norm?.chatFilter == .all)
    }

    @Test func payloadJSONRoundTripAndExpiration() throws {
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        let original = TVHandoffPayload(
            id: "roundtrip-1",
            channels: ["xqc", "caedrel", "kick:trainwreckstv"],
            focusedChannel: "caedrel",
            layoutMode: .grid,
            chatFilter: .channel("xqc"),
            showChat: true,
            audioMixAll: true,
            senderName: "MacBook Pro",
            sentAt: t0
        )

        let data = try original.encodeJSON()
        let decoded = try TVHandoffPayload.decodeJSON(data)
        #expect(decoded == original.normalized())
        #expect(!decoded.isExpired(now: t0.addingTimeInterval(599)))
        #expect(decoded.isExpired(now: t0.addingTimeInterval(601)))
    }

    // MARK: - Bonjour TXT Record & Presence Formatting

    @Test func txtRecordEncodesAndDecodesPresenceWithoutSecrets() {
        let status = TVPresenceStatus(
            deviceId: "appletv-abc123",
            deviceName: "Living Room Apple TV",
            mode: .watching,
            channels: ["XQC", "caedrel", "kick:xqc"]
        )
        let encoded = TVHandoffTXTRecord.encode(status)
        #expect(encoded[TVHandoffTXTRecord.keyVersion] == "1")
        #expect(encoded[TVHandoffTXTRecord.keyDeviceID] == "appletv-abc123")
        #expect(encoded[TVHandoffTXTRecord.keyDeviceName] == "Living Room Apple TV")
        #expect(encoded[TVHandoffTXTRecord.keyMode] == "watching")
        #expect(encoded[TVHandoffTXTRecord.keyChannels] == "xqc,caedrel,kick:xqc")
        #expect(encoded["token"] == nil)
        #expect(encoded["key"] == nil)

        let peer = TVHandoffTXTRecord.decode(serviceName: "Living Room Apple TV", dictionary: encoded)
        #expect(peer.id == "appletv-abc123")
        #expect(peer.deviceName == "Living Room Apple TV")
        #expect(peer.mode == .watching)
        #expect(peer.activeChannels == ["xqc", "caedrel", "kick:xqc"])
        #expect(peer.presenceLine(displayName: { $0 == "xqc" ? "xQc" : $0 }) == "Living Room Apple TV · Watching xQc + 2")
    }

    @Test func presenceModeSummaryFormatsWallpaperLobbyWatchingAndAccount() {
        let wallpaper = TVHandoffPeer(id: "1", serviceName: "ATV", deviceName: "Apple TV", mode: .wallpaper)
        #expect(wallpaper.presenceLine() == "Apple TV · Wallpaper")

        let lobby = TVHandoffPeer(id: "1", serviceName: "ATV", deviceName: "Apple TV", mode: .watchLobby)
        #expect(lobby.presenceLine() == "Apple TV · Watch lobby")

        let single = TVHandoffPeer(id: "1", serviceName: "ATV", deviceName: "Apple TV", mode: .watching, activeChannels: ["caedrel"])
        #expect(single.presenceLine() == "Apple TV · Watching caedrel")

        let dual = TVHandoffPeer(id: "1", serviceName: "ATV", deviceName: "Apple TV", mode: .watching, activeChannels: ["xqc", "caedrel"])
        #expect(dual.presenceLine(displayName: { $0 == "xqc" ? "xQc" : $0 }) == "Apple TV · Watching xQc + 1")

        let account = TVHandoffPeer(id: "1", serviceName: "ATV", deviceName: "Apple TV", mode: .account)
        #expect(account.presenceLine() == "Apple TV · Account")
    }

    // MARK: - HTTP Framing & Parser

    @Test func httpRequestAndResponseFramingHandlesCompleteIncompleteAndOversized() throws {
        let payload = TVHandoffPayload(id: "http-1", channels: ["xqc", "caedrel"])
        let body = try payload.encodeJSON()
        let wire = TVHandoffHTTP.encodeRequest(
            TVHandoffHTTP.Request(method: "POST", path: "/handoff", body: body)
        )

        // Truncated buffer is incomplete
        let half = wire.prefix(wire.count / 2)
        #expect(TVHandoffHTTP.parseRequest(Data(half)) == .incomplete)

        // Full buffer parses cleanly
        if case .complete(let parsed) = TVHandoffHTTP.parseRequest(wire) {
            #expect(parsed.method == "POST")
            #expect(parsed.path == "/handoff")
            #expect(parsed.body == body)
        } else {
            Issue.record("Expected complete HTTP request")
        }

        // Oversized Content-Length rejected immediately
        let huge = Data("POST /handoff HTTP/1.1\r\nContent-Length: 999999\r\n\r\n{}".utf8)
        if case .invalid = TVHandoffHTTP.parseRequest(huge) {
            // expected
        } else {
            Issue.record("Expected invalid result for oversized Content-Length")
        }

        // Response round-trip
        let ackData = try JSONEncoder().encode(TVHandoffAck(id: "http-1", deviceName: "Apple TV", appliedChannels: ["xqc"]))
        let resWire = TVHandoffHTTP.jsonResponse(statusCode: 200, body: ackData)
        if case .complete(let parsedRes) = TVHandoffHTTP.parseResponse(resWire) {
            #expect(parsedRes.statusCode == 200)
            let ack = try JSONDecoder().decode(TVHandoffAck.self, from: parsedRes.body)
            #expect(ack.ok)
            #expect(ack.id == "http-1")
        } else {
            Issue.record("Expected complete HTTP response")
        }
    }

    // MARK: - State Machine & Deduplicator

    @Test func stateMachineTracksPeersSelectionAndDeliveryTransitions() {
        var sm = TVHandoffStateMachine()
        #expect(!sm.hasOnlineTV)
        #expect(!sm.canSendNow)

        let bedroom = TVHandoffPeer(id: "b", serviceName: "Bedroom", deviceName: "Bedroom Apple TV", mode: .wallpaper)
        let living = TVHandoffPeer(id: "a", serviceName: "Living", deviceName: "Living Room Apple TV", mode: .watching, activeChannels: ["xqc"])

        sm.apply(.peersUpdated([living, bedroom]))
        #expect(sm.hasOnlineTV)
        #expect(sm.peers.map(\.deviceName) == ["Bedroom Apple TV", "Living Room Apple TV"])
        #expect(sm.preferredPeer?.id == "b")

        sm.apply(.selectPeer("a"))
        #expect(sm.preferredPeer?.id == "a")

        // Selected peer goes offline -> falls back to remaining online peer
        sm.apply(.peersUpdated([bedroom]))
        #expect(sm.preferredPeer?.id == "b")

        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        sm.apply(.beginSend(targetName: "Bedroom Apple TV"))
        #expect(sm.phase == .sending(targetName: "Bedroom Apple TV"))

        sm.apply(.lanSucceeded(targetName: "Bedroom Apple TV", channelCount: 3, at: t0))
        #expect(sm.phase == .sentLAN(targetName: "Bedroom Apple TV", channelCount: 3, sentAt: t0))

        // All peers offline, cloud queue available
        sm.apply(.peersUpdated([]))
        sm.apply(.setCloudQueueAvailable(true))
        #expect(!sm.hasOnlineTV)
        #expect(sm.canSendNow)

        sm.apply(.cloudQueued(channelCount: 2, expiresAt: t0.addingTimeInterval(600)))
        #expect(sm.phase == .queuedCloud(channelCount: 2, expiresAt: t0.addingTimeInterval(600)))

        sm.apply(.resetStatus)
        #expect(sm.phase == .idle)
    }

    @Test func deduplicatorRejectsDuplicatesAndExpiredPayloads() {
        var dedup = TVHandoffDeduplicator(ttl: 600)
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)

        let fresh = TVHandoffPayload(id: "dup-1", channels: ["xqc"], sentAt: t0)
        #expect(dedup.accept(fresh, now: t0.addingTimeInterval(10)) == true)
        #expect(dedup.hasApplied(id: "dup-1"))
        // Replay rejected
        #expect(dedup.accept(fresh, now: t0.addingTimeInterval(20)) == false)

        // Expired payload rejected
        let stale = TVHandoffPayload(id: "old-1", channels: ["caedrel"], sentAt: t0)
        #expect(dedup.accept(stale, now: t0.addingTimeInterval(601)) == false)
        #expect(!dedup.hasApplied(id: "old-1"))
    }

    // MARK: - End-to-End Localhost TCP Round-Trip

    @Test func advertiserAndClientRoundTripStatusAndHandoffOverLoopback() async throws {
        let advertiser = TVHandoffAdvertiser(
            deviceId: "test-tv-01",
            deviceName: "Test Apple TV",
            initialMode: .wallpaper
        )
        let status = try await advertiser.start(preferredPort: nil, advertiseBonjour: false, loopbackOnly: true)
        defer { Task { await advertiser.stop() } }

        #expect(status.running)
        #expect(status.port > 0)

        let endpoint = NWEndpoint.hostPort(
            host: .ipv4(.loopback),
            port: NWEndpoint.Port(rawValue: status.port)!
        )

        // 1. Verify initial GET /status reports Wallpaper
        let initialPresence = try await TVHandoffBrowser.fetchStatus(from: endpoint)
        #expect(initialPresence.deviceName == "Test Apple TV")
        #expect(initialPresence.mode == .wallpaper)
        #expect(initialPresence.channels.isEmpty)

        // 2. Update presence and verify GET /status reflects Watching xqc + 1
        await advertiser.updatePresence(mode: .watching, channels: ["xqc", "caedrel"])
        let updatedPresence = try await TVHandoffBrowser.fetchStatus(from: endpoint)
        #expect(updatedPresence.mode == .watching)
        #expect(updatedPresence.channels == ["xqc", "caedrel"])

        // 3. Subscribe to incoming handoffs and send a 3-stream payload
        let stream = await advertiser.incomingHandoffs()
        let receiverTask = Task<TVHandoffPayload?, Never> {
            for await item in stream {
                return item
            }
            return nil
        }

        let outgoing = TVHandoffPayload(
            id: "loopback-handoff-1",
            channels: ["XQC", "caedrel", "kick:xqc"],
            focusedChannel: "caedrel",
            layoutMode: .grid,
            chatFilter: .channel("xqc"),
            showChat: true,
            audioMixAll: true,
            senderName: "Harmony's iPhone"
        )

        let ack = try await TVHandoffBrowser.send(outgoing, to: endpoint)
        #expect(ack.ok)
        #expect(ack.id == "loopback-handoff-1")
        #expect(ack.deviceName == "Test Apple TV")
        #expect(ack.appliedChannels == ["xqc", "caedrel", "kick:xqc"])
        #expect(ack.duplicate == false)

        let received = await receiverTask.value
        #expect(received?.id == "loopback-handoff-1")
        #expect(received?.channels == ["xqc", "caedrel", "kick:xqc"])
        #expect(received?.focusedChannel == "caedrel")
        #expect(received?.layoutMode == .grid)
        #expect(received?.chatFilter == .channel("xqc"))
        #expect(received?.audioMixAll == true)
        #expect(received?.senderName == "Harmony's iPhone")

        // 4. Re-sending the same payload ID is acknowledged as duplicate
        let dupAck = try await TVHandoffBrowser.send(outgoing, to: endpoint)
        #expect(dupAck.ok)
        #expect(dupAck.duplicate == true)
    }
}
