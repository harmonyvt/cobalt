import CryptoKit
import Foundation
import WebKit
import XCTest
@testable import UnkernelSpike

#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif

final class UnkernelSpikeTests: XCTestCase {

    // MARK: - 1. Wisp v1 Wire Framing Tests

    func testWispPacketRoundTrip() throws {
        let connect = WispPacket.connect(streamId: 0x12345678, streamType: .tcp, port: 443, hostname: "example.com")
        let connectBytes = connect.encode()
        XCTAssertEqual(connectBytes[0], 0x01)
        // Little-endian streamId 0x12345678
        XCTAssertEqual(Array(connectBytes[1...4]), [0x78, 0x56, 0x34, 0x12])
        XCTAssertEqual(connectBytes[5], 0x01) // TCP
        // Little-endian port 443 = 0x01BB
        XCTAssertEqual(Array(connectBytes[6...7]), [0xBB, 0x01])
        XCTAssertEqual(WispPacket.decode(connectBytes), connect)

        let payload = Data([0xDE, 0xAD, 0xBE, 0xEF, 0x42])
        let dataPkt = WispPacket.data(streamId: 7, payload: payload)
        XCTAssertEqual(WispPacket.decode(dataPkt.encode()), dataPkt)

        let contPkt = WispPacket.continue(streamId: 0, bufferRemaining: 128)
        let contBytes = contPkt.encode()
        XCTAssertEqual(contBytes.count, 9)
        XCTAssertEqual(WispPacket.decode(contBytes), contPkt)

        let closePkt = WispPacket.close(streamId: 42, reason: WispCloseReason.blockedByProxy.rawValue)
        XCTAssertEqual(WispPacket.decode(closePkt.encode()), closePkt)

        // Malformed short packets
        XCTAssertNil(WispPacket.decode(Data([0x01, 0x00])))
        XCTAssertNil(WispPacket.decode(Data([0x03, 0, 0, 0, 0, 1])))
        XCTAssertNil(WispPacket.decode(Data([0x99, 0, 0, 0, 1])))
    }

    // MARK: - 2. RFC 6455 WebSocket Codec Tests

    func testWebSocketAcceptKeyAndMaskedParser() throws {
        // RFC 6455 Section 1.3 official test vector
        let accept = WebSocketFrame.acceptKey(for: "dGhlIHNhbXBsZSBub25jZQ==")
        XCTAssertEqual(accept, "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=")

        // Build a masked client binary frame with 300-byte payload (exercises 16-bit extended length)
        let original = Data((0..<300).map { UInt8($0 & 0xFF) })
        let mask: [UInt8] = [0x37, 0xFA, 0x21, 0x3D]
        var wire = Data([0x82, 0x80 | 126, UInt8((300 >> 8) & 0xFF), UInt8(300 & 0xFF)])
        wire.append(contentsOf: mask)
        for (idx, b) in original.enumerated() {
            wire.append(b ^ mask[idx & 3])
        }

        var parser = WebSocketFrameParser()
        // Feed in two partial chunks to test incremental reassembly
        parser.append(wire.prefix(17))
        let first = try parser.nextMessage().get()
        XCTAssertNil(first)

        parser.append(wire.dropFirst(17))
        let decoded = try parser.nextMessage().get()
        XCTAssertEqual(decoded?.opcode, .binary)
        XCTAssertEqual(decoded?.payload, original)
    }

    // MARK: - 3. RFC1918 / Loopback / IPv6 Private Egress Filter Tests

    func testEgressIPFilterBlocksPrivateAndAllowsPublic() {
        let blockedIPs = [
            "127.0.0.1",
            "127.255.255.254",
            "10.0.0.1",
            "10.255.255.255",
            "172.16.0.1",
            "172.31.255.254",
            "192.168.0.1",
            "192.168.1.254",
            "169.254.169.254",
            "0.0.0.0",
            "100.64.0.1",
            "198.18.0.1",
            "224.0.0.1",
            "255.255.255.255",
            "::1",
            "::",
            "fc00::1",
            "fd12:3456:789a::1",
            "fe80::1",
            "ff02::1",
            "::ffff:127.0.0.1",
            "::ffff:10.0.0.1",
            "::ffff:192.168.1.1",
            "::ffff:169.254.169.254",
        ]
        for ip in blockedIPs {
            XCTAssertFalse(EgressIPFilter.isPublicIPLiteral(ip), "Expected \(ip) to be BLOCKED")
        }

        let publicIPs = [
            "1.1.1.1",
            "8.8.8.8",
            "93.184.216.34",
            "172.15.255.255",
            "172.32.0.1",
            "192.169.1.1",
            "2606:4700:4700::1111",
            "::ffff:1.1.1.1",
        ]
        for ip in publicIPs {
            XCTAssertTrue(EgressIPFilter.isPublicIPLiteral(ip), "Expected \(ip) to be ALLOWED")
        }

        // Hostname checks for localhost/.local
        XCTAssertThrowsError(try EgressIPFilter.resolvePublicAddresses(hostname: "localhost", port: 80))
        XCTAssertThrowsError(try EgressIPFilter.resolvePublicAddresses(hostname: "127.0.0.1", port: 8080))
        XCTAssertThrowsError(try EgressIPFilter.resolvePublicAddresses(hostname: "192.168.1.1", port: 80))
    }

    func testWispSessionSendsGreetingAndBlocksPrivateIP() async throws {
        let recorder = MockWispSender()
        let session = WispSession(sender: recorder)
        await session.start()

        let greetingFrames = recorder.frames()
        XCTAssertEqual(greetingFrames.count, 1)
        XCTAssertEqual(
            WispPacket.decode(greetingFrames[0]),
            .continue(streamId: 0, bufferRemaining: WispSession.initialBufferCredit)
        )

        // Attempt CONNECT to loopback 127.0.0.1:8080
        let connectLoopback = WispPacket.connect(streamId: 1, streamType: .tcp, port: 8080, hostname: "127.0.0.1").encode()
        await session.handleClientFrame(connectLoopback)

        // Wait briefly for async DNS/filter task to emit CLOSE(0x48)
        let deadline = Date().addingTimeInterval(2.0)
        while recorder.frames().count < 2 && Date() < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }

        let all = recorder.frames()
        XCTAssertEqual(all.count, 2)
        XCTAssertEqual(WispPacket.decode(all[1]), .close(streamId: 1, reason: WispCloseReason.blockedByProxy.rawValue))
        let metrics = await session.currentMetrics()
        XCTAssertEqual(metrics.blockedConnections, 1)
        await session.shutdown()
    }

    // MARK: - 4. HTTP Range Block Server & COOP/COEP Header Tests

    func testHTTPRangeParser() {
        XCTAssertEqual(HTTPRangeParser.parse(nil, fileSize: 1000), .full)
        XCTAssertEqual(HTTPRangeParser.parse("bytes=0-99", fileSize: 1000), .partial(start: 0, end: 99))
        XCTAssertEqual(HTTPRangeParser.parse("bytes=900-5000", fileSize: 1000), .partial(start: 900, end: 999))
        XCTAssertEqual(HTTPRangeParser.parse("bytes=500-", fileSize: 1000), .partial(start: 500, end: 999))
        XCTAssertEqual(HTTPRangeParser.parse("bytes=-100", fileSize: 1000), .partial(start: 900, end: 999))
        XCTAssertEqual(HTTPRangeParser.parse("bytes=1000-1001", fileSize: 1000), .unsatisfiable)
        XCTAssertEqual(HTTPRangeParser.parse("bytes=500-400", fileSize: 1000), .unsatisfiable)
    }

    func testLoopbackServerAuthIsolationHeadersAndBlockRanges() async throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("unkernel-test-\(UUID().uuidString)")
        let resDir = tmpDir.appendingPathComponent("Resources", isDirectory: true)
        let ioDir = tmpDir.appendingPathComponent("io", isDirectory: true)
        try FileManager.default.createDirectory(at: resDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        // Create a deterministic 128 KiB synthetic block image
        let blockData = Data((0..<(128 * 1024)).map { UInt8(($0 * 31 + 7) & 0xFF) })
        let blockURL = tmpDir.appendingPathComponent("synthetic.erofs")
        try blockData.write(to: blockURL)

        let nineP = try NinePBridge(rootURL: ioDir)
        let server = LoopbackServer(resourcesRoot: resDir, nineP: nineP)
        let port = try await server.start()
        defer { Task { await server.stop() } }
        _ = try await server.registerBlockImage(name: "synthetic.erofs", url: blockURL)

        let session = URLSession(configuration: .ephemeral)

        // 1. Unauthenticated request must fail with 403
        let unauthURL = URL(string: "http://127.0.0.1:\(port)/block/synthetic.erofs")!
        let (_, unauthResp) = try await session.data(from: unauthURL)
        let unauthHTTP = try XCTUnwrap(unauthResp as? HTTPURLResponse)
        XCTAssertEqual(unauthHTTP.statusCode, 403)
        XCTAssertEqual(unauthHTTP.value(forHTTPHeaderField: "Cross-Origin-Opener-Policy"), "same-origin")
        XCTAssertEqual(unauthHTTP.value(forHTTPHeaderField: "Cross-Origin-Embedder-Policy"), "require-corp")

        // 2. Authenticated HEAD returns Content-Length + isolation headers
        var headReq = URLRequest(url: unauthURL)
        headReq.httpMethod = "HEAD"
        headReq.setValue(server.token, forHTTPHeaderField: "X-Unkernel-Token")
        let (_, headResp) = try await session.data(for: headReq)
        let headHTTP = try XCTUnwrap(headResp as? HTTPURLResponse)
        XCTAssertEqual(headHTTP.statusCode, 200)
        XCTAssertEqual(headHTTP.value(forHTTPHeaderField: "Content-Length"), "\(blockData.count)")
        XCTAssertEqual(headHTTP.value(forHTTPHeaderField: "Accept-Ranges"), "bytes")
        XCTAssertEqual(headHTTP.value(forHTTPHeaderField: "Cross-Origin-Opener-Policy"), "same-origin")
        XCTAssertEqual(headHTTP.value(forHTTPHeaderField: "Cross-Origin-Embedder-Policy"), "require-corp")
        XCTAssertEqual(headHTTP.value(forHTTPHeaderField: "Cross-Origin-Resource-Policy"), "same-origin")

        // 3. Authenticated Range GET returns 206 Partial Content with exact bytes
        var rangeReq = URLRequest(url: unauthURL)
        rangeReq.setValue(server.token, forHTTPHeaderField: "X-Unkernel-Token")
        rangeReq.setValue("bytes=4096-8191", forHTTPHeaderField: "Range")
        let (sliceData, rangeResp) = try await session.data(for: rangeReq)
        let rangeHTTP = try XCTUnwrap(rangeResp as? HTTPURLResponse)
        XCTAssertEqual(rangeHTTP.statusCode, 206)
        XCTAssertEqual(rangeHTTP.value(forHTTPHeaderField: "Content-Range"), "bytes 4096-8191/\(blockData.count)")
        XCTAssertEqual(sliceData, blockData.subdata(in: 4096..<8192))

        // 4. Out-of-bounds Range returns 416
        var badRangeReq = URLRequest(url: unauthURL)
        badRangeReq.setValue(server.token, forHTTPHeaderField: "X-Unkernel-Token")
        badRangeReq.setValue("bytes=999999-1000000", forHTTPHeaderField: "Range")
        let (_, badRangeResp) = try await session.data(for: badRangeReq)
        let badRangeHTTP = try XCTUnwrap(badRangeResp as? HTTPURLResponse)
        XCTAssertEqual(badRangeHTTP.statusCode, 416)
    }

    // MARK: - 5. 9P Path-Traversal Jail & File I/O Tests

    func testNinePPathJailAndFileLifecycle() async throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("unkernel-9p-\(UUID().uuidString)")
        let ioDir = tmpDir.appendingPathComponent("jail", isDirectory: true)
        let outsideFile = tmpDir.appendingPathComponent("secret.txt")
        try FileManager.default.createDirectory(at: ioDir, withIntermediateDirectories: true)
        try Data("TOP-SECRET".utf8).write(to: outsideFile)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let bridge = try NinePBridge(rootURL: ioDir)

        // Direct traversal attempts must fail
        XCTAssertThrowsError(try bridge.resolveJailedURL(for: "/../secret.txt"))
        XCTAssertThrowsError(try bridge.resolveJailedURL(for: "/a/../../secret.txt"))
        XCTAssertThrowsError(try bridge.resolveJailedURL(for: "/bad\0name"))
        XCTAssertThrowsError(try bridge.resolveJailedURL(for: "/bad\\name"))

        // Symlink inside jail pointing outside must fail
        let escapeLink = ioDir.appendingPathComponent("escape")
        try FileManager.default.createSymbolicLink(at: escapeLink, withDestinationURL: outsideFile)
        XCTAssertThrowsError(try bridge.resolveJailedURL(for: "/escape"))

        // Normal lifecycle: mkdir, create, offset write, read, sha256, rename, remove
        try await bridge.mkdir(virtualPath: "/work", mode: 0o755)
        _ = try await bridge.createFile(virtualPath: "/work/data.bin", mode: 0o644)

        let chunk1 = Data("Hello, ".utf8)
        let chunk2 = Data("9P2000.L!".utf8)
        _ = try await bridge.writeSlice(virtualPath: "/work/data.bin", offset: 0, data: chunk1, truncate: false)
        let w2 = try await bridge.writeSlice(virtualPath: "/work/data.bin", offset: UInt64(chunk1.count), data: chunk2, truncate: false)
        XCTAssertEqual(w2.size, Int64(chunk1.count + chunk2.count))

        let readBack = try await bridge.readSlice(virtualPath: "/work/data.bin", offset: 0, length: 64)
        XCTAssertEqual(readBack.data, chunk1 + chunk2)

        let expectedHash = SHA256.hash(data: chunk1 + chunk2).map { String(format: "%02x", $0) }.joined()
        let hostHash = try await bridge.sha256(virtualPath: "/work/data.bin")
        XCTAssertEqual(hostHash.sha256, expectedHash)

        try await bridge.rename(from: "/work/data.bin", to: "/work/moved.bin")
        let listing = try await bridge.readdir(virtualPath: "/work")
        XCTAssertEqual(listing.entries.map(\.name), ["moved.bin"])

        try await bridge.remove(virtualPath: "/work/moved.bin", isDir: false)
        try await bridge.remove(virtualPath: "/work", isDir: true)
    }

    // MARK: - 6. Real End-to-End WKWebView + Unkernel Gate 0 Integration Test

    @MainActor
    func testWebKitUnkernelGate0SmokeTest() async throws {
        let resourcesRoot = SpikeEngine.discoverResourcesRoot()
        let alpinePath = resourcesRoot.appendingPathComponent("vendor/alpine.erofs").path
        try XCTSkipUnless(
            FileManager.default.fileExists(atPath: alpinePath),
            "Bundled unkernel assets missing at \(alpinePath) — run ./fetch-assets.sh first"
        )

        let ioDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("unkernel-gate0-io-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: ioDir) }

        let engine = try SpikeEngine(resourcesRoot: resourcesRoot, ioRoot: ioDir)
        let model = SpikeModel(engine: engine)
        await model.bootstrap()

        // Attach WKWebView to an active window so WebKit runs at full priority (no timer throttling).
        let webView = model.currentWebView()
        #if os(macOS)
        let activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .latencyCritical],
            reason: "Unkernel Gate 0 WebKit benchmark"
        )
        defer { ProcessInfo.processInfo.endActivity(activity) }
        let window = NSWindow(
            contentRect: NSRect(x: 40, y: 40, width: 360, height: 240),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.level = .floating
        window.contentView = webView
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        #elseif os(iOS)
        let hostWindow: UIWindow?
        if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first {
            let w = UIWindow(windowScene: scene)
            w.frame = CGRect(x: 0, y: 0, width: 320, height: 240)
            let vc = UIViewController()
            vc.view.addSubview(webView)
            webView.frame = vc.view.bounds
            w.rootViewController = vc
            w.isHidden = false
            hostWindow = w
        } else {
            hostWindow = nil
        }
        defer { hostWindow?.isHidden = true }
        #endif

        // Wait for harness.js to load & post { type: "ready" }
        let loadDeadline = Date().addingTimeInterval(20)
        while !model.snapshot.harnessLoaded && Date() < loadDeadline {
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertTrue(
            model.snapshot.harnessLoaded,
            "Harness failed to load: status=\(model.snapshot.statusLine) err=\(model.snapshot.errorMessage ?? "none") logs=\(model.snapshot.consoleTail.joined(separator: "\n"))"
        )

        // Trigger the full 6-check Gate 0 smoke test (5 iterations)
        let reportTask = Task {
            try await engine.awaitNextReport(timeoutSeconds: 90)
        }
        #if os(macOS)
        // In non-interactive macOS xcodebuild test runs, NSApp is backgrounded so WebKit can
        // throttle timers on occluded windows; a lightweight periodic JS ping keeps WebContent active.
        let keepAliveTask = Task { @MainActor in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                _ = try? await webView.evaluateJavaScript("0")
            }
        }
        defer { keepAliveTask.cancel() }
        #endif
        model.runSmokeTest(iterations: 5)

        let report: HarnessReport
        do {
            report = try await reportTask.value
        } catch {
            let snap = await engine.currentSnapshot()
            let logs = snap.consoleTail.joined(separator: "\n")
            let cards = snap.checks.map { "\($0.number).\($0.id)=\($0.status.rawValue)(\($0.headline))" }.joined(separator: "; ")
            XCTFail("Smoke test did not complete: \(error.localizedDescription)\nCards: \(cards)\nLogs:\n\(logs)")
            await engine.stopServer()
            return
        }

        // Print full JSON report so xcodebuild logs capture exact measured numbers!
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let prettyData = try encoder.encode(report)
        let prettyJSON = String(decoding: prettyData, as: UTF8.self)
        print("\n========== UNKERNEL GATE 0 REPORT ==========\n\(prettyJSON)\n============================================\n")

        let finalSnap = await engine.currentSnapshot()
        XCTAssertFalse(finalSnap.webContentTerminated, "WKWebView WebContent process terminated!")

        let ctx = try XCTUnwrap(report.context, "Missing context check")
        XCTAssertTrue(ctx.isSecureContext, "window.isSecureContext must be true on 127.0.0.1")
        XCTAssertTrue(ctx.crossOriginIsolated, "window.crossOriginIsolated must be true with COOP/COEP")
        XCTAssertTrue(ctx.jspiOk, "checkSupport().ok / JSPI must be true")

        let boot = try XCTUnwrap(report.boot, "Missing boot check")
        XCTAssertTrue(boot.ok, "Linux boot failed: \(boot.uname)")
        XCTAssertTrue(boot.uname.contains("Linux"), "Unexpected uname: \(boot.uname)")

        let jit = try XCTUnwrap(report.jit, "Missing JIT check")
        XCTAssertTrue(jit.ok, "JIT check failed: mips=\(jit.mips), compiled=\(jit.jitCompiled)")
        XCTAssertGreaterThan(jit.jitCompiled, 0, "Expected kwemu JIT to compile blocks")

        let wisp = try XCTUnwrap(report.wisp, "Missing Wisp check")
        XCTAssertTrue(wisp.privateBlockOk, "Wisp must block private/link-local egress: \(wisp.privateBlockDetail)")
        XCTAssertTrue(wisp.httpsOk, "Wisp outbound HTTPS/TLS failed: \(wisp.url)")

        let nineP = try XCTUnwrap(report.nineP, "Missing 9P check")
        XCTAssertTrue(nineP.ok, "9P /mnt/io write/read/SHA-256 verification failed")
        XCTAssertEqual(nineP.guestSha256, nineP.hostSha256)

        let gc = try XCTUnwrap(report.gc, "Missing JIT GC loop check")
        XCTAssertTrue(gc.ok, "JIT GC loop failed: retained=\(gc.jit.retained), refused=\(gc.jit.refused)")
        XCTAssertLessThan(gc.jit.retained, 1000, "JIT retained modules exceeded 1000")

        XCTAssertTrue(report.ok, "Overall Gate 0 report failed: \(report.error ?? "unknown")")

        await engine.stopServer()
    }
}

private final class MockWispSender: WispBinarySender, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [Data] = []

    func sendBinary(_ data: Data) {
        lock.lock()
        storage.append(data)
        lock.unlock()
    }

    func frames() -> [Data] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}
