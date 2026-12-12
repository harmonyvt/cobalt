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
        #expect(encoded[TVHandoffTXTRecord.keyVersion] == String(TVHandoffConstants.protocolVersion))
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

    // MARK: - Rich Presence, Layouts, Granular Volumes & Bidirectional Control

    @Test func richPresenceStatusRoundTripAndMinimalV1BackwardCompat() throws {
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        let rich = TVPresenceStatus(
            deviceId: "atv-living",
            deviceName: "Living Room Apple TV",
            mode: .watching,
            channels: ["xqc", "caedrel"],
            updatedAt: t0,
            focusedChannel: "caedrel",
            layoutMode: .split7030,
            audioMode: .custom,
            audibleChannels: ["xqc", "caedrel"],
            soloChannel: nil,
            channelVolumes: ["xqc": 0.4, "caedrel": 1.0],
            isMuted: false,
            isPaused: true,
            showChat: false,
            chatFilter: .channel("xqc"),
            revision: 17
        )

        let data = try JSONEncoder().encode(rich)
        let decoded = try JSONDecoder().decode(TVPresenceStatus.self, from: data)
        #expect(decoded == rich)
        #expect(decoded.modeSummary(displayName: { $0 == "xqc" ? "xQc" : $0 }) == "Paused · xQc + 1")

        let sevenTv = TVPresenceStatus(deviceId: "atv-1", deviceName: "Apple TV", mode: .sevenTv)
        #expect(sevenTv.modeSummary() == "7TV")

        // All 5 layouts carry labels and symbols
        #expect(TVHandoffLayoutMode.allCases.count == 5)
        #expect(TVHandoffLayoutMode.spotlight.label(forStreamCount: 2) == "Focus + Inset")
        #expect(TVHandoffLayoutMode.grid.label(forStreamCount: 2) == "50 / 50 Split")
        #expect(TVHandoffLayoutMode.split7030.label(forStreamCount: 2) == "70 / 30 Split")
        #expect(TVHandoffLayoutMode.stacked.label(forStreamCount: 2) == "Top / Bottom")
        #expect(TVHandoffLayoutMode.theaterStrip.label(forStreamCount: 2) == "Cinema + Strip")
        #expect(TVHandoffLayoutMode.grid.label(forStreamCount: 3) == "1 + 2 Mosaic")
        #expect(TVHandoffLayoutMode.grid.label(forStreamCount: 4) == "2 × 2 Quad")

        // Minimal v1 JSON decodes cleanly with safe defaults
        let v1JSON = Data("""
        {
          "version": 1,
          "deviceId": "legacy-tv",
          "deviceName": "Bedroom TV",
          "mode": "watching",
          "channels": ["xqc"],
          "updatedAtMs": 1800000000000
        }
        """.utf8)
        let legacy = try JSONDecoder().decode(TVPresenceStatus.self, from: v1JSON)
        #expect(legacy.deviceId == "legacy-tv")
        #expect(legacy.channels == ["xqc"])
        #expect(legacy.focusedChannel == nil)
        #expect(legacy.layoutMode == .spotlight)
        #expect(legacy.audioMode == .followFocus)
        #expect(legacy.audibleChannels.isEmpty)
        #expect(legacy.soloChannel == nil)
        #expect(legacy.channelVolumes.isEmpty)
        #expect(legacy.isMuted == false)
        #expect(legacy.isPaused == false)
        #expect(legacy.showChat == true)
        #expect(legacy.chatFilter == .all)
        #expect(legacy.revision == 0)

        // Minimal v1 handoff payload without channelVolumes decodes cleanly
        let v1PayloadJSON = Data("""
        {
          "version": 1,
          "id": "old-handoff",
          "channels": ["xqc", "caedrel"],
          "layoutMode": "grid",
          "showChat": true,
          "audioMixAll": false,
          "sentAtMs": 1800000000000
        }
        """.utf8)
        let legacyPayload = try TVHandoffPayload.decodeJSON(v1PayloadJSON)
        #expect(legacyPayload.channels == ["xqc", "caedrel"])
        #expect(legacyPayload.channelVolumes.isEmpty)
    }

    @Test func txtRecordEncodesRevisionAndPausedCompactly() {
        let status = TVPresenceStatus(
            deviceId: "appletv-rev",
            deviceName: "Theater Apple TV",
            mode: .watching,
            channels: ["xqc", "caedrel"],
            isPaused: true,
            revision: 42
        )
        let dict = TVHandoffTXTRecord.encode(status)
        #expect(dict[TVHandoffTXTRecord.keyRevision] == "42")
        #expect(dict[TVHandoffTXTRecord.keyPaused] == "1")

        // Verify compact total TXT byte size stays well within DNS-SD limits
        let totalBytes = dict.reduce(0) { $0 + $1.key.utf8.count + $1.value.utf8.count + 2 }
        #expect(totalBytes < 255)

        let peer = TVHandoffTXTRecord.decode(serviceName: "Theater Apple TV", dictionary: dict)
        #expect(peer.revision == 42)
        #expect(peer.isPaused == true)
        #expect(peer.presenceLine() == "Theater Apple TV · Paused · xqc + 1")
    }

    @Test func loopbackRemoteControlMutatesStateAndReflectsInGetStatus() async throws {
        let advertiser = TVHandoffAdvertiser(
            deviceId: "test-tv-ctrl",
            deviceName: "Control Test TV",
            initialMode: .watching
        )
        let status = try await advertiser.start(preferredPort: nil, advertiseBonjour: false, loopbackOnly: true)
        defer { Task { await advertiser.stop() } }

        let endpoint = NWEndpoint.hostPort(
            host: .ipv4(.loopback),
            port: NWEndpoint.Port(rawValue: status.port)!
        )

        // Before wiring a handler, POST /control returns 503
        do {
            _ = try await TVHandoffBrowser.sendControl(
                TVRemoteControlCommand(action: .setPaused(true), senderName: "Test iPhone"),
                to: endpoint
            )
            Issue.record("Expected 503 when no control handler is registered")
        } catch let error as TVHandoffError {
            if case .badResponse(let code, _) = error {
                #expect(code == 503)
            } else {
                Issue.record("Unexpected TVHandoffError: \(error)")
            }
        }

        // Seed initial watching state and install a simulated TV state actor as control handler
        actor MockTVState {
            var state = TVPresenceStatus(
                deviceId: "test-tv-ctrl",
                deviceName: "Control Test TV",
                mode: .watching,
                channels: ["xqc", "caedrel"],
                focusedChannel: "xqc",
                layoutMode: .spotlight,
                audioMode: .followFocus,
                audibleChannels: ["xqc"],
                channelVolumes: ["xqc": 1.0, "caedrel": 0.0],
                isMuted: false,
                isPaused: false,
                showChat: true,
                chatFilter: .all,
                revision: 1
            )

            func apply(_ cmd: TVRemoteControlCommand) -> TVPresenceStatus {
                switch cmd.action {
                case .setPaused(let paused):
                    state.isPaused = paused
                case .setLayout(let layout):
                    state.layoutMode = layout
                case .focusChannel(let ch):
                    state.focusedChannel = ch
                case .setAudioMixAll:
                    state.audioMode = .mixAll
                    state.isMuted = false
                    state.audibleChannels = state.channels
                    state.channelVolumes = Dictionary(uniqueKeysWithValues: state.channels.map { ($0, 1.0) })
                case .setChannelVolume(let ch, let vol):
                    state.audioMode = .custom
                    state.isMuted = false
                    state.channelVolumes[ch] = vol
                    state.audibleChannels = state.channels.filter { (state.channelVolumes[$0] ?? 0) > 0.01 }
                case .setShowChat(let show):
                    state.showChat = show
                case .setChatFilter(let filter):
                    state.chatFilter = filter
                case .wallpaper(let wpAction):
                    state.mode = .wallpaper
                    var wp = state.wallpaper ?? TVWallpaperRemoteState()
                    if case .setLayout(let style) = wpAction { wp.layout = style }
                    state.wallpaper = wp
                default:
                    break
                }
                state.revision += 1
                return state
            }
        }

        let mock = MockTVState()
        await advertiser.updatePresence(await mock.state)
        await advertiser.setControlHandler { cmd in
            await mock.apply(cmd)
        }

        // 1. Pause remotely
        let pauseAck = try await TVHandoffBrowser.sendControl(
            TVRemoteControlCommand(action: .setPaused(true), senderName: "Harmony's iPhone"),
            to: endpoint
        )
        #expect(pauseAck.ok)
        #expect(pauseAck.status.isPaused == true)
        #expect(pauseAck.status.revision == 2)

        // 2. Switch layout to 70/30 Split
        let layoutAck = try await TVHandoffBrowser.sendControl(
            TVRemoteControlCommand(action: .setLayout(.split7030), senderName: "Harmony's iPhone"),
            to: endpoint
        )
        #expect(layoutAck.ok)
        #expect(layoutAck.status.layoutMode == .split7030)
        #expect(layoutAck.status.revision == 3)

        // 3. Adjust granular 2-stream channel volume + chat filter
        let volAck = try await TVHandoffBrowser.sendControl(
            TVRemoteControlCommand(action: .setChannelVolume(channel: "caedrel", volume: 0.35), senderName: "Harmony's iPhone"),
            to: endpoint
        )
        #expect(volAck.ok)
        #expect(volAck.status.audioMode == .custom)
        #expect(abs((volAck.status.channelVolumes["caedrel"] ?? 0) - 0.35) < 0.001)

        let chatAck = try await TVHandoffBrowser.sendControl(
            TVRemoteControlCommand(action: .setChatFilter(.channel("caedrel")), senderName: "Harmony's iPhone"),
            to: endpoint
        )
        #expect(chatAck.ok)
        #expect(chatAck.status.chatFilter == .channel("caedrel"))

        // 4. Verify GET /status immediately reflects all mutations
        let fetched = try await TVHandoffBrowser.fetchStatus(from: endpoint)
        #expect(fetched.isPaused == true)
        #expect(fetched.layoutMode == .split7030)
        #expect(fetched.audioMode == .custom)
        #expect(abs((fetched.channelVolumes["caedrel"] ?? 0) - 0.35) < 0.001)
        #expect(fetched.chatFilter == .channel("caedrel"))
        #expect(fetched.revision == 5)

        // 5. Verify conditional GET /status with matching revision returns nil (304 Not Modified)
        let unchanged = try await TVHandoffBrowser.fetchStatusIfChanged(from: endpoint, ifNoneMatchRevision: fetched.revision)
        #expect(unchanged == nil)

        // 6. Verify Wallpaper remote control action updates revision & breaks 304
        let wpAck = try await TVHandoffBrowser.sendControl(
            TVRemoteControlCommand(action: .wallpaper(.setLayout(.kenBurns)), senderName: "Harmony's iPhone"),
            to: endpoint
        )
        #expect(wpAck.ok)
        #expect(wpAck.status.mode == .wallpaper)
        #expect(wpAck.status.wallpaper?.layout == .kenBurns)
        let changed = try await TVHandoffBrowser.fetchStatusIfChanged(from: endpoint, ifNoneMatchRevision: fetched.revision)
        #expect(changed?.wallpaper?.layout == .kenBurns)
        #expect(changed?.revision == 6)
    }
}
