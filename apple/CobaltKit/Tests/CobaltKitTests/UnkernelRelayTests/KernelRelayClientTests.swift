import Foundation
import Synchronization
import Testing
@testable import CobaltKit

// MARK: - Deterministic Mock Socket, Factory & Transfer Client

private actor MockRelaySocket: KernelRelaySocket {
    private var inboundQueue: [Result<String, any Error>] = []
    private var receiveWaiter: CheckedContinuation<String, any Error>?
    private var sentWaiters: [(Int, CheckedContinuation<Void, Never>)] = []

    public private(set) var sentTexts: [String] = []
    public private(set) var closeCalls: [(code: Int, reason: String?)] = []
    private var isClosed = false

    func send(text: String) async throws {
        if isClosed {
            throw KernelRelaySocketError.closed(code: 1006, reason: "already closed")
        }
        sentTexts.append(text)
        let currentCount = sentTexts.count
        var remaining: [(Int, CheckedContinuation<Void, Never>)] = []
        for (target, waiter) in sentWaiters {
            if currentCount >= target {
                waiter.resume()
            } else {
                remaining.append((target, waiter))
            }
        }
        sentWaiters = remaining
    }

    func receive() async throws -> String {
        if !inboundQueue.isEmpty {
            return try inboundQueue.removeFirst().get()
        }
        if isClosed {
            throw KernelRelaySocketError.closed(code: 1000, reason: "closed")
        }
        return try await withCheckedThrowingContinuation { cont in
            self.receiveWaiter = cont
        }
    }

    func close(code: Int, reason: String?) async {
        guard !isClosed else { return }
        isClosed = true
        closeCalls.append((code: code, reason: reason))
        if let waiter = receiveWaiter {
            receiveWaiter = nil
            waiter.resume(throwing: KernelRelaySocketError.closed(code: code, reason: reason))
        }
    }

    // MARK: Test Helpers

    func pushInbound(_ text: String) {
        if let waiter = receiveWaiter {
            receiveWaiter = nil
            waiter.resume(returning: text)
        } else {
            inboundQueue.append(.success(text))
        }
    }

    func pushInboundJSON(_ value: KernelRelayJSONValue) throws {
        let data = try JSONEncoder().encode(value)
        pushInbound(String(decoding: data, as: UTF8.self))
    }

    func simulateDrop(_ error: any Error = KernelRelaySocketError.closed(code: 1006, reason: "network dropped")) {
        isClosed = true
        if let waiter = receiveWaiter {
            receiveWaiter = nil
            waiter.resume(throwing: error)
        } else {
            inboundQueue.append(.failure(error))
        }
    }

    func waitForSentCount(_ count: Int) async {
        if sentTexts.count >= count { return }
        await withCheckedContinuation { cont in
            sentWaiters.append((count, cont))
        }
    }

    func parsedJSONMessages() -> [KernelRelayJSONValue] {
        let decoder = JSONDecoder()
        return sentTexts.compactMap { text in
            try? decoder.decode(KernelRelayJSONValue.self, from: Data(text.utf8))
        }
    }

    func waitForResponse(id: String, timeoutMs: Int = 3_000) async throws -> KernelRelayJSONValue {
        let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000.0)
        while Date() < deadline {
            for msg in parsedJSONMessages() {
                if msg["t"]?.stringValue == "res", msg["id"]?.stringValue == id {
                    return msg
                }
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw KernelRelaySocketError.transportFailed("Timed out waiting for res frame id=\(id)")
    }
}

private actor MockRelaySocketFactory: KernelRelaySocketFactory {
    enum ConnectBehavior: Sendable {
        case socket(MockRelaySocket)
        case fail(any Error)
    }

    private var script: [ConnectBehavior]
    public private(set) var requests: [URLRequest] = []
    public private(set) var connectCount = 0
    private var connectWaiters: [(Int, CheckedContinuation<Void, Never>)] = []

    init(script: [ConnectBehavior] = []) {
        self.script = script
    }

    func enqueue(_ behavior: ConnectBehavior) {
        script.append(behavior)
    }

    func connect(request: URLRequest) async throws -> any KernelRelaySocket {
        requests.append(request)
        connectCount += 1
        let current = connectCount
        var remaining: [(Int, CheckedContinuation<Void, Never>)] = []
        for (target, cont) in connectWaiters {
            if current >= target {
                cont.resume()
            } else {
                remaining.append((target, cont))
            }
        }
        connectWaiters = remaining

        if !script.isEmpty {
            let next = script.removeFirst()
            switch next {
            case let .socket(sock):
                return sock
            case let .fail(err):
                throw err
            }
        }
        return MockRelaySocket()
    }

    func waitForConnectCount(_ count: Int) async {
        if connectCount >= count { return }
        await withCheckedContinuation { cont in
            connectWaiters.append((count, cont))
        }
    }
}

private actor MockRelayTransferClient: KernelRelayTransferClient {
    public private(set) var downloads: [(url: URL, headers: [String: String], destinationURL: URL)] = []
    public private(set) var uploads: [(fileURL: URL, url: URL, contentType: String, headers: [String: String], data: Data)] = []

    var downloadPayload = Data(repeating: 0xAB, count: 300_000)
    var uploadResponseStatus = 201
    var uploadResponseBody = Data(#"{"item":{"id":"UploadedBig00001","bytes":300000},"id":null,"public_url":null}"#.utf8)

    func download(from url: URL, headers: [String: String], to destinationURL: URL) async throws -> Int64 {
        downloads.append((url, headers, destinationURL))
        let parent = destinationURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        try downloadPayload.write(to: destinationURL)
        return Int64(downloadPayload.count)
    }

    func upload(
        fileURL: URL,
        to url: URL,
        contentType: String,
        headers: [String: String]
    ) async throws -> (status: Int, body: Data) {
        let data = try Data(contentsOf: fileURL)
        uploads.append((fileURL, url, contentType, headers, data))
        return (uploadResponseStatus, uploadResponseBody)
    }
}

// MARK: - Test Suite

@Suite struct KernelRelayClientTests {
    private func makeHarness(
        runtime: PreviewUnkernelRuntime = PreviewUnkernelRuntime(),
        factory: MockRelaySocketFactory = MockRelaySocketFactory(),
        transfer: MockRelayTransferClient = MockRelayTransferClient(),
        pingInterval: Duration = .seconds(60),
        statusDebounce: Duration = .milliseconds(20),
        backoffDelays: [Duration] = [.milliseconds(20), .milliseconds(40), .milliseconds(80)]
    ) throws -> (
        client: KernelRelayClient,
        engine: UnkernelEngine,
        runtime: PreviewUnkernelRuntime,
        factory: MockRelaySocketFactory,
        transfer: MockRelayTransferClient,
        baseDir: URL
    ) {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("unkernel-relay-test-\(UUID().uuidString)", isDirectory: true)
        let ioDir = base.appendingPathComponent("io", isDirectory: true)
        let libDir = base.appendingPathComponent("library", isDirectory: true)
        let nineP = try UnkernelNinePBridge(ioRootURL: ioDir, libraryRootURL: libDir)
        let engine = UnkernelEngine(
            runtime: runtime,
            nineP: nineP,
            idleTimeout: .seconds(120),
            autoRegisterLifecycle: false
        )
        let client = KernelRelayClient(
            engine: engine,
            socketFactory: factory,
            transferClient: transfer,
            pingInterval: pingInterval,
            statusDebounceInterval: statusDebounce,
            backoffDelays: backoffDelays,
            platform: "ios",
            autoRegisterLifecycle: false
        )
        return (client, engine, runtime, factory, transfer, base)
    }

    private func reqFrame(
        id: String,
        op: String,
        args: [String: KernelRelayJSONValue] = [:],
        timeoutMs: Int = 10_000,
        caller: String = "mcp"
    ) -> KernelRelayJSONValue {
        .object([
            "t": .string("req"),
            "id": .string(id),
            "op": .string(op),
            "args": .object(args),
            "timeout_ms": .fromInt(timeoutMs),
            "caller": .string(caller),
        ])
    }

    @Test func buildsWebSocketUpgradeRequestWithExactPathQueryAndAuth() throws {
        let req = try URLSessionKernelRelaySocketFactory.makeWebSocketRequest(
            apiBaseURL: URL(string: "https://api.capybaraharmony.com/")!,
            bearerToken: "2a4c6e80-1111-4222-8333-444455556666",
            deviceId: "iphone-16-pro"
        )
        #expect(req.url?.absoluteString == "wss://api.capybaraharmony.com/kernel/bridge?device_id=iphone-16-pro")
        #expect(req.value(forHTTPHeaderField: "Authorization") == "Api-Key 2a4c6e80-1111-4222-8333-444455556666")
        #expect(req.value(forHTTPHeaderField: "X-Device-Id") == "iphone-16-pro")

        // Explicit Bearer prefix is preserved verbatim, and http upgrades to ws.
        let explicitBearer = try URLSessionKernelRelaySocketFactory.makeWebSocketRequest(
            apiBaseURL: URL(string: "http://127.0.0.1:8787")!,
            bearerToken: "Bearer custom-token",
            deviceId: "mac-studio"
        )
        #expect(explicitBearer.url?.absoluteString == "ws://127.0.0.1:8787/kernel/bridge?device_id=mac-studio")
        #expect(explicitBearer.value(forHTTPHeaderField: "Authorization") == "Bearer custom-token")
    }

    @Test func sendsExactPhase3AHelloFrameAndTracksAttachedCountAndPingPong() async throws {
        let sock = MockRelaySocket()
        let factory = MockRelaySocketFactory(script: [.socket(sock)])
        let (client, engine, _, _, _, base) = try makeHarness(
            factory: factory,
            pingInterval: .milliseconds(30)
        )
        defer { try? FileManager.default.removeItem(at: base) }

        _ = try await engine.boot(profile: .full)

        await client.connect(
            apiBaseURL: URL(string: "https://api.capybaraharmony.com")!,
            bearerToken: "2a4c6e80-1111-4222-8333-444455556666",
            deviceId: "iphone-16-pro",
            deviceName: "Harmony's iPhone",
            allowRemoteBox: true
        )

        await sock.waitForSentCount(1)
        let messages = await sock.parsedJSONMessages()
        let hello = try #require(messages.first)

        // Exact Phase 3A DeviceHelloFrame keys
        #expect(hello["t"]?.stringValue == "hello")
        #expect(hello["device_id"]?.stringValue == "iphone-16-pro")
        #expect(hello["name"]?.stringValue == "Harmony's iPhone")
        #expect(hello["platform"]?.stringValue == "ios")
        #expect(hello["vm_state"]?.stringValue == "running")
        #expect(hello["rootfs_profile"]?.stringValue == "full")
        #expect(hello["rootfs_ver"]?.stringValue == "alpine-cobalt-2026.12")
        #expect(hello["ram_mb"]?.intValue == 184)
        #expect(hello["memory_cap_mb"]?.intValue == 512)
        #expect(hello["allow_remote_box"]?.boolValue == true)
        let caps = try #require(hello["capabilities"]?.arrayValue).compactMap(\.stringValue)
        #expect(caps.contains("exec"))
        #expect(caps.contains("pty"))
        #expect(caps.contains("fs"))
        #expect(caps.contains("media"))
        #expect(caps.contains("box"))

        // Attached count updated on UnkernelEngine
        for _ in 0..<50 {
            if await client.currentSnapshot().state == .connected { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await client.currentSnapshot().state == .connected)
        #expect(await client.currentSnapshot().connectedSince != nil)
        #expect(await engine.currentSnapshot().mcpAttachedCount == 1)

        // Keepalive literal "ping" sent and "pong" updates lastPingAt
        await sock.waitForSentCount(2)
        let rawSent = await sock.sentTexts
        #expect(rawSent.contains("ping"))

        await sock.pushInbound("pong")
        for _ in 0..<50 {
            if await client.currentSnapshot().lastPingAt != nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await client.currentSnapshot().lastPingAt != nil)

        await client.disconnect()
        #expect(await client.currentSnapshot().state == .disconnected)
        #expect(await engine.currentSnapshot().mcpAttachedCount == 0)
    }

    @Test func roundtripsAllTwelveKernelOpsAndRecordsRelayMCPActivities() async throws {
        let sock = MockRelaySocket()
        let factory = MockRelaySocketFactory(script: [.socket(sock)])
        let (client, engine, _, _, _, base) = try makeHarness(factory: factory)
        defer { try? FileManager.default.removeItem(at: base) }

        await client.connect(
            apiBaseURL: URL(string: "https://api.capybaraharmony.com")!,
            bearerToken: "2a4c6e80-1111-4222-8333-444455556666",
            deviceId: "iphone-16",
            deviceName: "Harmony's iPhone"
        )
        await sock.waitForSentCount(1)

        // 1. kernel.status
        try await sock.pushInboundJSON(reqFrame(id: "r-status", op: "kernel.status"))
        let statusRes = try await sock.waitForResponse(id: "r-status")
        #expect(statusRes["ok"]?.boolValue == true)
        let statusBody = try #require(statusRes["result"])
        #expect(statusBody["device_id"]?.stringValue == "iphone-16")
        #expect(statusBody["vm_state"]?.stringValue == "cold")

        // 2. kernel.boot
        try await sock.pushInboundJSON(reqFrame(
            id: "r-boot",
            op: "kernel.boot",
            args: ["profile": .string("workbench")],
            timeoutMs: 30_000
        ))
        let bootRes = try await sock.waitForResponse(id: "r-boot")
        #expect(bootRes["ok"]?.boolValue == true)
        let bootBody = try #require(bootRes["result"])
        #expect(bootBody["ok"]?.boolValue == true)
        #expect(bootBody["vm_state"]?.stringValue == "running")
        #expect(bootBody["rootfs_profile"]?.stringValue == "workbench")
        #expect(bootBody["memory_cap_mb"]?.intValue == 384)

        // 3. kernel.exec
        try await sock.pushInboundJSON(reqFrame(
            id: "r-exec",
            op: "kernel.exec",
            args: ["cmd": .string("uname -a"), "timeout_s": .fromInt(15)],
            timeoutMs: 20_000
        ))
        let execRes = try await sock.waitForResponse(id: "r-exec")
        #expect(execRes["ok"]?.boolValue == true)
        let execBody = try #require(execRes["result"])
        #expect(execBody["code"]?.intValue == 0)
        #expect(execBody["stdout"]?.stringValue == "preview: uname -a\n")
        #expect(execBody["stderr"]?.stringValue == "")
        #expect(execBody["timed_out"]?.boolValue == false)
        #expect(execBody["truncated"]?.boolValue == false)
        #expect((execBody["ram_mb"]?.intValue ?? 0) > 0)

        // 4. kernel.pty.open
        try await sock.pushInboundJSON(reqFrame(
            id: "r-pty-open",
            op: "kernel.pty.open",
            args: ["name": .string("dev"), "cols": .fromInt(120), "rows": .fromInt(36)]
        ))
        let ptyOpenRes = try await sock.waitForResponse(id: "r-pty-open")
        #expect(ptyOpenRes["ok"]?.boolValue == true)
        let ptyOpenBody = try #require(ptyOpenRes["result"])
        let sessionId = try #require(ptyOpenBody["session_id"]?.stringValue)
        #expect(ptyOpenBody["name"]?.stringValue == "dev")
        #expect(ptyOpenBody["cols"]?.intValue == 120)
        #expect(ptyOpenBody["rows"]?.intValue == 36)

        // 5. kernel.pty.write
        try await sock.pushInboundJSON(reqFrame(
            id: "r-pty-write",
            op: "kernel.pty.write",
            args: [
                "session_id": .string(sessionId),
                "data": .string("\u{1B}[32mhello\u{1B}[0m"),
                "enter": .bool(true),
            ]
        ))
        let ptyWriteRes = try await sock.waitForResponse(id: "r-pty-write")
        #expect(ptyWriteRes["ok"]?.boolValue == true)
        let ptyWriteBody = try #require(ptyWriteRes["result"])
        #expect(ptyWriteBody["ok"]?.boolValue == true)

        // 6. kernel.pty.read (with strip_ansi: true and wait_ms)
        try await sock.pushInboundJSON(reqFrame(
            id: "r-pty-read",
            op: "kernel.pty.read",
            args: [
                "session_id": .string(sessionId),
                "since_seq": .fromInt(0),
                "wait_ms": .fromInt(500),
                "strip_ansi": .bool(true),
            ]
        ))
        let ptyReadRes = try await sock.waitForResponse(id: "r-pty-read")
        #expect(ptyReadRes["ok"]?.boolValue == true)
        let ptyReadBody = try #require(ptyReadRes["result"])
        let ptyText = try #require(ptyReadBody["text"]?.stringValue)
        #expect(ptyText.contains("hello"))
        #expect(!ptyText.contains("\u{1B}[32m"))
        #expect(ptyReadBody["exited"]?.boolValue == false)

        // 7. kernel.pty.close
        try await sock.pushInboundJSON(reqFrame(
            id: "r-pty-close",
            op: "kernel.pty.close",
            args: ["session_id": .string(sessionId)]
        ))
        let ptyCloseRes = try await sock.waitForResponse(id: "r-pty-close")
        #expect(ptyCloseRes["ok"]?.boolValue == true)
        let ptyCloseBody = try #require(ptyCloseRes["result"])
        #expect(ptyCloseBody["closed"]?.boolValue == true)

        // 8-10. kernel.fs.write, kernel.fs.list, kernel.fs.read
        try await sock.pushInboundJSON(reqFrame(
            id: "r-fs-write",
            op: "kernel.fs.write",
            args: [
                "path": .string("/workspace/hello.txt"),
                "content": .string("hello world"),
                "encoding": .string("utf8"),
                "mode": .string("0644"),
            ]
        ))
        let fsWriteRes = try await sock.waitForResponse(id: "r-fs-write")
        #expect(fsWriteRes["ok"]?.boolValue == true)
        let fsWriteBody = try #require(fsWriteRes["result"])
        #expect(fsWriteBody["path"]?.stringValue == "/workspace/hello.txt")
        #expect(fsWriteBody["bytes_written"]?.intValue == 11)

        try await sock.pushInboundJSON(reqFrame(
            id: "r-fs-list",
            op: "kernel.fs.list",
            args: ["path": .string("/workspace")]
        ))
        let fsListRes = try await sock.waitForResponse(id: "r-fs-list")
        #expect(fsListRes["ok"]?.boolValue == true)
        let fsListBody = try #require(fsListRes["result"])
        #expect(fsListBody["path"]?.stringValue == "/workspace")
        let entries = try #require(fsListBody["entries"]?.arrayValue)
        #expect(entries.contains {
            $0["name"]?.stringValue == "hello.txt"
                && $0["kind"]?.stringValue == "file"
                && $0["bytes"]?.intValue == 11
        })

        try await sock.pushInboundJSON(reqFrame(
            id: "r-fs-read",
            op: "kernel.fs.read",
            args: ["path": .string("/workspace/hello.txt"), "encoding": .string("utf8")]
        ))
        let fsReadRes = try await sock.waitForResponse(id: "r-fs-read")
        #expect(fsReadRes["ok"]?.boolValue == true)
        let fsReadBody = try #require(fsReadRes["result"])
        #expect(fsReadBody["content"]?.stringValue == "hello world")
        #expect(fsReadBody["bytes"]?.intValue == 11)
        #expect(fsReadBody["total_bytes"]?.intValue == 11)
        #expect(fsReadBody["eof"]?.boolValue == true)

        // 11. kernel.media.fetch
        try await sock.pushInboundJSON(reqFrame(
            id: "r-media",
            op: "kernel.media.fetch",
            args: [
                "url": .string("https://example.com/clip.mp4"),
                "engine": .string("ytdlp"),
                "output_name": .string("clip.mp4"),
            ],
            timeoutMs: 30_000
        ))
        let mediaRes = try await sock.waitForResponse(id: "r-media")
        #expect(mediaRes["ok"]?.boolValue == true)
        let mediaBody = try #require(mediaRes["result"])
        #expect(mediaBody["engine_used"]?.stringValue == "ytdlp")
        #expect(mediaBody["ip_kind"]?.stringValue == "residential")
        #expect(mediaBody["path"]?.stringValue == "/workspace/clip.mp4")

        // 12. kernel.smokeTest
        try await sock.pushInboundJSON(reqFrame(
            id: "r-smoke",
            op: "kernel.smokeTest",
            args: ["iterations": .fromInt(2)],
            timeoutMs: 30_000
        ))
        let smokeRes = try await sock.waitForResponse(id: "r-smoke")
        #expect(smokeRes["ok"]?.boolValue == true)
        let smokeBody = try #require(smokeRes["result"])
        #expect(smokeBody["pass"]?.boolValue == true)
        #expect(smokeBody["jspi_ok"]?.boolValue == true)
        #expect(smokeBody["secure_context"]?.boolValue == true)
        #expect(smokeBody["cross_origin_isolated"]?.boolValue == true)
        #expect((smokeBody["jit_mips"]?.doubleValue ?? 0) > 0)
        #expect(smokeBody["wisp_tls_ok"]?.boolValue == true)
        #expect(smokeBody["pipe3_ok"]?.boolValue == true)
        #expect(smokeBody["jit_gc"]?.boolValue == true)

        // Verify activity feed mirrored with caller == .relayMCP
        let activities = await engine.currentActivities()
        #expect(!activities.isEmpty)
        #expect(activities.allSatisfy { $0.caller == .relayMCP })
        let tools = Set(activities.map(\.tool))
        #expect(tools.contains("kernel.exec"))
        #expect(tools.contains("kernel.boot"))
        #expect(tools.contains("kernel.fs.write"))
        #expect(tools.contains("kernel.smokeTest"))

        #expect(await client.currentSnapshot().requestsHandled == 12)
        await client.disconnect()
    }

    @Test func roundtripsUnifiedBoxOpsInlineAndSignedURLTransfers() async throws {
        let sock = MockRelaySocket()
        let factory = MockRelaySocketFactory(script: [.socket(sock)])
        let transfer = MockRelayTransferClient()
        let (client, _, _, _, _, base) = try makeHarness(factory: factory, transfer: transfer)
        defer { try? FileManager.default.removeItem(at: base) }

        await client.connect(
            apiBaseURL: URL(string: "https://api.capybaraharmony.com")!,
            bearerToken: "2a4c6e80-1111-4222-8333-444455556666",
            deviceId: "iphone-16",
            deviceName: "Harmony's iPhone",
            allowRemoteBox: true
        )
        await sock.waitForSentCount(1)

        // box.run
        try await sock.pushInboundJSON(reqFrame(
            id: "b-run",
            op: "box.run",
            args: ["cmd": .string("ffmpeg -version"), "timeoutS": .fromInt(30)],
            timeoutMs: 35_000
        ))
        let runRes = try await sock.waitForResponse(id: "b-run")
        #expect(runRes["ok"]?.boolValue == true)
        let runBody = try #require(runRes["result"])
        #expect(runBody["code"]?.intValue == 0)
        #expect(runBody["stdout"]?.stringValue == "preview: ffmpeg -version\n")

        // box.write (inline <= 256 KiB base64)
        let pngHead = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        try await sock.pushInboundJSON(reqFrame(
            id: "b-write-inline",
            op: "box.write",
            args: [
                "name": .string("small.png"),
                "content": .string(pngHead.base64EncodedString()),
                "encoding": .string("base64"),
            ]
        ))
        let writeInlineRes = try await sock.waitForResponse(id: "b-write-inline")
        #expect(writeInlineRes["ok"]?.boolValue == true)
        let writeInlineBody = try #require(writeInlineRes["result"])
        #expect(writeInlineBody["bytes_written"]?.intValue == 8)

        // box.stat
        try await sock.pushInboundJSON(reqFrame(
            id: "b-stat",
            op: "box.stat",
            args: ["path": .string("small.png")]
        ))
        let statRes = try await sock.waitForResponse(id: "b-stat")
        #expect(statRes["ok"]?.boolValue == true)
        let statBody = try #require(statRes["result"])
        #expect(statBody["size"]?.intValue == 8)
        let headInts = try #require(statBody["head"]?.arrayValue).compactMap(\.intValue)
        #expect(headInts == [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])

        // box.read (inline <= 256 KiB base64)
        try await sock.pushInboundJSON(reqFrame(
            id: "b-read-inline",
            op: "box.read",
            args: ["path": .string("small.png"), "encoding": .string("base64")]
        ))
        let readInlineRes = try await sock.waitForResponse(id: "b-read-inline")
        #expect(readInlineRes["ok"]?.boolValue == true)
        let readInlineBody = try #require(readInlineRes["result"])
        #expect(readInlineBody["content"]?.stringValue == pngHead.base64EncodedString())
        #expect(readInlineBody["eof"]?.boolValue == true)

        // box.write (large > 256 KiB via signed GET download_url streaming directly into /mnt/io)
        try await sock.pushInboundJSON(reqFrame(
            id: "b-write-url",
            op: "box.write",
            args: [
                "path": .string("/workspace/big.mp4"),
                "download_url": .string("https://api.capybaraharmony.com/mcp/media/signed-token-123"),
            ],
            timeoutMs: 60_000
        ))
        let writeURLRes = try await sock.waitForResponse(id: "b-write-url")
        #expect(writeURLRes["ok"]?.boolValue == true)
        let writeURLBody = try #require(writeURLRes["result"])
        #expect(writeURLBody["size"]?.intValue == 300_000)
        #expect(await transfer.downloads.count == 1)

        // box.read (large > 256 KiB via signed PUT upload_url streaming directly from /mnt/io)
        try await sock.pushInboundJSON(reqFrame(
            id: "b-read-url",
            op: "box.read",
            args: [
                "path": .string("/workspace/big.mp4"),
                "upload_url": .string("https://api.capybaraharmony.com/mcp/upload/signed-upload-456"),
                "content_type": .string("video/mp4"),
            ],
            timeoutMs: 60_000
        ))
        let readURLRes = try await sock.waitForResponse(id: "b-read-url")
        #expect(readURLRes["ok"]?.boolValue == true)
        let readURLBody = try #require(readURLRes["result"])
        #expect(readURLBody["uploaded"]?.boolValue == true)
        #expect(readURLBody["size"]?.intValue == 300_000)
        #expect(readURLBody["status"]?.intValue == 201)
        let uploads = await transfer.uploads
        #expect(uploads.count == 1)
        #expect(uploads[0].data.count == 300_000)
        #expect(uploads[0].contentType == "video/mp4")

        // Disabling allowRemoteBox pushes status update and refuses box.run
        await client.setAllowRemoteBox(false)
        try await sock.pushInboundJSON(reqFrame(
            id: "b-run-denied",
            op: "box.run",
            args: ["cmd": .string("echo no")]
        ))
        let deniedRes = try await sock.waitForResponse(id: "b-run-denied")
        #expect(deniedRes["ok"]?.boolValue == false)
        let errObj = try #require(deniedRes["error"])
        #expect(errObj["code"]?.stringValue == "error.kernel.remote_box_disabled")

        await client.disconnect()
    }

    @Test func cancelFrameCancelsInFlightRequestCleanly() async throws {
        let startedFlag = FlagBox()
        let cancelledFlag = FlagBox()

        let runtime = PreviewUnkernelRuntime(execHandler: { _, _, _, _ in
            await startedFlag.set()
            do {
                try await Task.sleep(for: .seconds(30))
            } catch {
                await cancelledFlag.set()
                throw error
            }
            return UnkernelExecResult(exitCode: 0, stdout: "done", stderr: "")
        })

        let sock = MockRelaySocket()
        let factory = MockRelaySocketFactory(script: [.socket(sock)])
        let (client, engine, _, _, _, base) = try makeHarness(runtime: runtime, factory: factory)
        defer { try? FileManager.default.removeItem(at: base) }

        _ = try await engine.boot()
        await client.connect(
            apiBaseURL: URL(string: "https://api.capybaraharmony.com")!,
            bearerToken: "2a4c6e80-1111-4222-8333-444455556666",
            deviceId: "iphone-16",
            deviceName: "Harmony's iPhone"
        )
        await sock.waitForSentCount(1)

        try await sock.pushInboundJSON(reqFrame(
            id: "slow-1",
            op: "kernel.exec",
            args: ["cmd": .string("sleep 30")],
            timeoutMs: 60_000
        ))

        for _ in 0..<100 {
            if await startedFlag.value { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await startedFlag.value)
        #expect(await client.currentSnapshot().inFlightCount == 1)

        // Send cancel frame
        try await sock.pushInboundJSON(.object(["t": .string("cancel"), "id": .string("slow-1")]))

        for _ in 0..<100 {
            let cancelled = await cancelledFlag.value
            let inFlight = await client.currentSnapshot().inFlightCount
            if cancelled && inFlight == 0 {
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }

        #expect(await cancelledFlag.value)
        #expect(await client.currentSnapshot().inFlightCount == 0)

        // Verify no stale res frame was emitted for the cancelled request
        try await Task.sleep(for: .milliseconds(30))
        let resForCancelled = await sock.parsedJSONMessages().filter {
            $0["t"]?.stringValue == "res" && $0["id"]?.stringValue == "slow-1"
        }
        #expect(resForCancelled.isEmpty)

        await client.disconnect()
    }

    @Test func mcpPausedReturnsPausedErrorWithoutExecuting() async throws {
        let sock = MockRelaySocket()
        let factory = MockRelaySocketFactory(script: [.socket(sock)])
        let (client, engine, runtime, _, _, base) = try makeHarness(factory: factory)
        defer { try? FileManager.default.removeItem(at: base) }

        _ = try await engine.boot()
        await engine.setMCPPaused(true)

        await client.connect(
            apiBaseURL: URL(string: "https://api.capybaraharmony.com")!,
            bearerToken: "2a4c6e80-1111-4222-8333-444455556666",
            deviceId: "iphone-16",
            deviceName: "Harmony's iPhone"
        )
        await sock.waitForSentCount(1)

        for _ in 0..<50 {
            if await client.currentSnapshot().state == .paused { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await client.currentSnapshot().state == .paused)

        try await sock.pushInboundJSON(reqFrame(
            id: "paused-1",
            op: "kernel.exec",
            args: ["cmd": .string("rm -rf /")]
        ))

        let res = try await sock.waitForResponse(id: "paused-1")
        #expect(res["ok"]?.boolValue == false)
        let err = try #require(res["error"])
        #expect(err["code"]?.stringValue == "error.kernel.paused")
        #expect(err["message"]?.stringValue == "MCP paused by user on device")
        #expect(await runtime.execCommands.isEmpty)

        // Unpausing transitions back to .connected and allows execution
        await engine.setMCPPaused(false)
        for _ in 0..<50 {
            if await client.currentSnapshot().state == .connected { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await client.currentSnapshot().state == .connected)

        try await sock.pushInboundJSON(reqFrame(
            id: "resumed-1",
            op: "kernel.exec",
            args: ["cmd": .string("echo ok")]
        ))
        let okRes = try await sock.waitForResponse(id: "resumed-1")
        #expect(okRes["ok"]?.boolValue == true)
        #expect(await runtime.execCommands == ["echo ok"])

        await client.disconnect()
    }

    @Test func reconnectsWithBackoffOnDropStopsOnExplicitDisconnectAndStopsImmediatelyOn401() async throws {
        // Part 1: Transient drop triggers automatic backoff reconnect; explicit disconnect stops loop.
        let sock1 = MockRelaySocket()
        let sock2 = MockRelaySocket()
        let factory = MockRelaySocketFactory(script: [.socket(sock1), .socket(sock2)])
        let (client, _, _, _, _, base) = try makeHarness(
            factory: factory,
            backoffDelays: [.milliseconds(20), .milliseconds(40)]
        )
        defer { try? FileManager.default.removeItem(at: base) }

        await client.connect(
            apiBaseURL: URL(string: "https://api.capybaraharmony.com")!,
            bearerToken: "2a4c6e80-1111-4222-8333-444455556666",
            deviceId: "iphone-16",
            deviceName: "Harmony's iPhone"
        )
        await sock1.waitForSentCount(1)
        #expect(await factory.connectCount == 1)

        // Simulate transient socket drop
        await sock1.simulateDrop()
        await factory.waitForConnectCount(2)
        await sock2.waitForSentCount(1)
        let hello2 = try #require(await sock2.parsedJSONMessages().first)
        #expect(hello2["t"]?.stringValue == "hello")

        // Explicit disconnect stops reconnect loop even if socket closes
        await client.disconnect()
        #expect(await client.currentSnapshot().state == .disconnected)
        try await Task.sleep(for: .milliseconds(80))
        #expect(await factory.connectCount == 2)

        // Part 2: HTTP 401 stops immediately without retrying and enters .failed
        let authFactory = MockRelaySocketFactory(script: [
            .fail(KernelRelaySocketError.unauthorized(statusCode: 401, message: "invalid key")),
        ])
        let (authClient, _, _, _, _, base2) = try makeHarness(
            factory: authFactory,
            backoffDelays: [.milliseconds(15)]
        )
        defer { try? FileManager.default.removeItem(at: base2) }

        await authClient.connect(
            apiBaseURL: URL(string: "https://api.capybaraharmony.com")!,
            bearerToken: "bad-key",
            deviceId: "iphone-16",
            deviceName: "Harmony's iPhone"
        )
        for _ in 0..<50 {
            if await authClient.currentSnapshot().state == .failed { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await authClient.currentSnapshot().state == .failed)
        #expect(await authClient.currentSnapshot().lastError?.contains("401") == true)
        try await Task.sleep(for: .milliseconds(60))
        #expect(await authFactory.connectCount == 1)
    }

    @Test func debouncesEngineSnapshotChangesIntoStatusFrames() async throws {
        let sock = MockRelaySocket()
        let factory = MockRelaySocketFactory(script: [.socket(sock)])
        let (client, engine, runtime, _, _, base) = try makeHarness(
            factory: factory,
            statusDebounce: .milliseconds(25)
        )
        defer { try? FileManager.default.removeItem(at: base) }

        await client.connect(
            apiBaseURL: URL(string: "https://api.capybaraharmony.com")!,
            bearerToken: "2a4c6e80-1111-4222-8333-444455556666",
            deviceId: "iphone-16",
            deviceName: "Harmony's iPhone"
        )
        await sock.waitForSentCount(1)

        // Boot VM + emit stats change -> triggers debounced status frame
        _ = try await engine.boot(profile: .full)
        await runtime.simulateStats(
            jit: .empty,
            ramMB: 245,
            services: UnkernelServiceStatus(helperReady: true, helperPort: 8787, runningServices: ["ffmpeg", "ytdlp"])
        )

        var statusFrame: KernelRelayJSONValue?
        for _ in 0..<80 {
            let msgs = await sock.parsedJSONMessages()
            if let found = msgs.last(where: { $0["t"]?.stringValue == "status" && $0["ram_mb"]?.intValue == 245 }) {
                statusFrame = found
                break
            }
            try await Task.sleep(for: .milliseconds(15))
        }
        let status = try #require(statusFrame)
        #expect(status["vm_state"]?.stringValue == "running")
        #expect(status["ram_mb"]?.intValue == 245)
        #expect(status["active_ptys"]?.intValue == 0)
        #expect(status["allow_remote_box"]?.boolValue == true)
        let services = try #require(status["services"]?.arrayValue).compactMap(\.stringValue)
        #expect(services.contains("ffmpeg"))
        #expect(services.contains("helper"))

        await client.disconnect()
    }

    @Test func localMcpCountResetPreservesConnectedRelayAttachedCount() async throws {
        let sock = MockRelaySocket()
        let factory = MockRelaySocketFactory(script: [.socket(sock)])
        let (client, engine, _, _, _, base) = try makeHarness(factory: factory)
        defer { try? FileManager.default.removeItem(at: base) }

        await client.connect(
            apiBaseURL: URL(string: "https://api.capybaraharmony.com")!,
            bearerToken: "2a4c6e80-1111-4222-8333-444455556666",
            deviceId: "iphone-16",
            deviceName: "Harmony's iPhone"
        )
        await sock.waitForSentCount(1)
        for _ in 0..<50 {
            if await client.currentSnapshot().state == .connected { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await engine.currentSnapshot().mcpAttachedCount == 1)

        // Local MCP client attaches and later prunes/stops -> relay stays counted at 1
        await engine.setLocalMCPAttachedCount(2)
        #expect(await engine.currentSnapshot().mcpAttachedCount == 3)

        await engine.setLocalMCPAttachedCount(0)
        #expect(await engine.currentSnapshot().mcpAttachedCount == 1)

        await client.disconnect()
        #expect(await engine.currentSnapshot().mcpAttachedCount == 0)
    }

    @Test func pausesCleanlyOnBackgroundAndReconnectsSmoothlyOnBecameActiveWithoutTransportError() async throws {
        let sock1 = MockRelaySocket()
        let sock2 = MockRelaySocket()
        let factory = MockRelaySocketFactory(script: [.socket(sock1), .socket(sock2)])
        let (client, _, _, _, _, base) = try makeHarness(factory: factory)
        defer { try? FileManager.default.removeItem(at: base) }

        let telemetryBox = Mutex<[(String, [String: TelemetryValue])]>([])
        let observerID = UnkernelTelemetry.addTestObserver { name, values in
            telemetryBox.withLock { $0.append((name, values)) }
        }
        defer { UnkernelTelemetry.removeTestObserver(observerID) }

        let lifecycle = await MainActor.run { AppLifecycle() }
        await client.registerLifecycle(with: lifecycle)

        await client.connect(
            apiBaseURL: URL(string: "https://api.capybaraharmony.com")!,
            bearerToken: "2a4c6e80-1111-4222-8333-444455556666",
            deviceId: "iphone-16",
            deviceName: "Harmony's iPhone"
        )
        await sock1.waitForSentCount(1)
        for _ in 0..<50 {
            if await client.currentSnapshot().state == .connected { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await client.currentSnapshot().state == .connected)

        // App enters background -> clean pause (code 1001, no relay_transport_failed telemetry, no lastError).
        await MainActor.run { lifecycle.feed(.didEnterBackground) }
        for _ in 0..<50 {
            if await client.currentSnapshot().state == .paused { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let pausedSnap = await client.currentSnapshot()
        #expect(pausedSnap.state == .paused)
        #expect(pausedSnap.lastError == nil)
        let closeCalls = await sock1.closeCalls
        #expect(closeCalls.contains { $0.code == 1001 && $0.reason == "app_background" })

        let bgEvents = telemetryBox.withLock { $0.filter { $0.0 == "unkernel_relay" } }
        #expect(bgEvents.contains { $0.1["event"] == .string("paused") && $0.1["reason"] == .string("app_background") })
        #expect(!bgEvents.contains { $0.1["event"] == .string("disconnected") && $0.1["error_code"] == .string("relay_transport_failed") })

        // App returns to foreground -> immediate smooth reconnect on fresh socket.
        await MainActor.run { lifecycle.feed(.becameActive) }
        await sock2.waitForSentCount(1)
        for _ in 0..<50 {
            if await client.currentSnapshot().state == .connected { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await client.currentSnapshot().state == .connected)
        #expect(await factory.connectCount == 2)

        // Explicit disconnect stays disconnected even across background/foreground transitions.
        await client.disconnect()
        #expect(await client.currentSnapshot().state == .disconnected)
        await MainActor.run {
            lifecycle.feed(.didEnterBackground)
            lifecycle.feed(.becameActive)
        }
        try await Task.sleep(for: .milliseconds(30))
        #expect(await client.currentSnapshot().state == .disconnected)
        #expect(await factory.connectCount == 2)
    }
}

private actor FlagBox {
    var value = false
    func set() { value = true }
}
