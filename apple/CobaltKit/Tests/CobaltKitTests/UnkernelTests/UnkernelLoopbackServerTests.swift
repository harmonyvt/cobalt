import Foundation
import Synchronization
import Testing
@testable import CobaltKit

@Suite struct UnkernelLoopbackServerTests {
    private func makeFixture() throws -> (
        baseDir: URL,
        resourcesDir: URL,
        bridge: UnkernelNinePBridge,
        server: UnkernelLoopbackServer
    ) {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("unkernel-loopback-test-\(UUID().uuidString)", isDirectory: true)
        let resources = base.appendingPathComponent("resources", isDirectory: true)
        let vendor = resources.appendingPathComponent("vendor", isDirectory: true)
        let ioDir = base.appendingPathComponent("io", isDirectory: true)
        let libDir = base.appendingPathComponent("library", isDirectory: true)

        try FileManager.default.createDirectory(at: vendor, withIntermediateDirectories: true)
        try Data("<!doctype html><html><body>ok</body></html>".utf8)
            .write(to: resources.appendingPathComponent("harness.html"))

        // Deterministic 256-byte block image where byte[i] == i
        let imageBytes = Data((0..<256).map { UInt8($0) })
        try imageBytes.write(to: vendor.appendingPathComponent("test.erofs"))

        let bridge = try UnkernelNinePBridge(ioRootURL: ioDir, libraryRootURL: libDir)
        let server = UnkernelLoopbackServer(resourcesRoot: resources, nineP: bridge)
        return (base, resources, bridge, server)
    }

    private func assertIsolationHeaders(_ http: HTTPURLResponse) {
        #expect(http.value(forHTTPHeaderField: "Cross-Origin-Opener-Policy") == "same-origin")
        #expect(http.value(forHTTPHeaderField: "Cross-Origin-Embedder-Policy") == "require-corp")
        #expect(http.value(forHTTPHeaderField: "Cross-Origin-Resource-Policy") == "same-origin")
    }

    @Test func enforcesBearerAuthAndIsolationHeadersOnEveryResponse() async throws {
        let (base, _, _, server) = try makeFixture()
        defer { try? FileManager.default.removeItem(at: base) }

        let port = try await server.start()
        defer { Task { await server.stop() } }

        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }

        // 1. Missing token -> 403 + isolation headers
        let unauthURL = URL(string: "http://127.0.0.1:\(port)/harness.html")!
        let (_, unauthResp) = try await session.data(from: unauthURL)
        let unauthHTTP = try #require(unauthResp as? HTTPURLResponse)
        #expect(unauthHTTP.statusCode == 403)
        assertIsolationHeaders(unauthHTTP)

        // 2. Wrong token -> 403 + isolation headers
        var wrongReq = URLRequest(url: unauthURL)
        wrongReq.setValue("deadbeef", forHTTPHeaderField: "X-Unkernel-Token")
        let (_, wrongResp) = try await session.data(for: wrongReq)
        let wrongHTTP = try #require(wrongResp as? HTTPURLResponse)
        #expect(wrongHTTP.statusCode == 403)
        assertIsolationHeaders(wrongHTTP)

        // 3. Valid path-prefix `/t/<token>/` -> 200 + isolation headers
        let prefixURL = URL(string: "http://127.0.0.1:\(port)/t/\(server.token)/harness.html")!
        let (prefixData, prefixResp) = try await session.data(from: prefixURL)
        let prefixHTTP = try #require(prefixResp as? HTTPURLResponse)
        #expect(prefixHTTP.statusCode == 200)
        assertIsolationHeaders(prefixHTTP)
        #expect(String(decoding: prefixData, as: UTF8.self).contains("<body>ok</body>"))

        // 4. Valid `X-Unkernel-Token` header -> 200 + isolation headers
        var headerReq = URLRequest(url: unauthURL)
        headerReq.setValue(server.token, forHTTPHeaderField: "X-Unkernel-Token")
        let (_, headerResp) = try await session.data(for: headerReq)
        let headerHTTP = try #require(headerResp as? HTTPURLResponse)
        #expect(headerHTTP.statusCode == 200)
        assertIsolationHeaders(headerHTTP)

        // 5. Valid `?t=` query param -> 200 + isolation headers
        let queryURL = URL(string: "http://127.0.0.1:\(port)/harness.html?t=\(server.token)")!
        let (_, queryResp) = try await session.data(from: queryURL)
        let queryHTTP = try #require(queryResp as? HTTPURLResponse)
        #expect(queryHTTP.statusCode == 200)
        assertIsolationHeaders(queryHTTP)
    }

    @Test func servesBlockImagesWithRFC9110Range206And416() async throws {
        let (base, _, _, server) = try makeFixture()
        defer { try? FileManager.default.removeItem(at: base) }

        let port = try await server.start()
        defer { Task { await server.stop() } }

        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }

        let blockURL = URL(string: "http://127.0.0.1:\(port)/block/test.erofs")!

        // HEAD returns full Content-Length and Accept-Ranges
        var headReq = URLRequest(url: blockURL)
        headReq.httpMethod = "HEAD"
        headReq.setValue(server.token, forHTTPHeaderField: "X-Unkernel-Token")
        let (_, headResp) = try await session.data(for: headReq)
        let headHTTP = try #require(headResp as? HTTPURLResponse)
        #expect(headHTTP.statusCode == 200)
        #expect(headHTTP.value(forHTTPHeaderField: "Accept-Ranges") == "bytes")
        #expect(headHTTP.value(forHTTPHeaderField: "Content-Length") == "256")
        assertIsolationHeaders(headHTTP)

        // Range GET bytes=10-29 -> 206 Partial Content
        var rangeReq = URLRequest(url: blockURL)
        rangeReq.setValue(server.token, forHTTPHeaderField: "X-Unkernel-Token")
        rangeReq.setValue("bytes=10-29", forHTTPHeaderField: "Range")
        let (sliceData, rangeResp) = try await session.data(for: rangeReq)
        let rangeHTTP = try #require(rangeResp as? HTTPURLResponse)
        #expect(rangeHTTP.statusCode == 206)
        #expect(rangeHTTP.value(forHTTPHeaderField: "Content-Range") == "bytes 10-29/256")
        #expect(sliceData == Data((10...29).map { UInt8($0) }))
        assertIsolationHeaders(rangeHTTP)

        // Unsatisfiable range -> 416
        var badRangeReq = URLRequest(url: blockURL)
        badRangeReq.setValue(server.token, forHTTPHeaderField: "X-Unkernel-Token")
        badRangeReq.setValue("bytes=999-1024", forHTTPHeaderField: "Range")
        let (_, badRangeResp) = try await session.data(for: badRangeReq)
        let badRangeHTTP = try #require(badRangeResp as? HTTPURLResponse)
        #expect(badRangeHTTP.statusCode == 416)
        #expect(badRangeHTTP.value(forHTTPHeaderField: "Content-Range") == "bytes */256")
        assertIsolationHeaders(badRangeHTTP)
    }

    @Test func routesDualMountNinePIOAndReadOnlyLibraryOverHTTP() async throws {
        let (base, _, bridge, server) = try makeFixture()
        defer { try? FileManager.default.removeItem(at: base) }

        try Data("from-library".utf8).write(to: bridge.libraryRootURL.appendingPathComponent("note.txt"))

        let port = try await server.start()
        defer { Task { await server.stop() } }

        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }

        // 1. Write & read via `/io/io/file`
        var putReq = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/io/io/file?path=/hello.txt&truncate=1")!)
        putReq.httpMethod = "PUT"
        putReq.setValue(server.token, forHTTPHeaderField: "X-Unkernel-Token")
        putReq.httpBody = Data("hello-workspace".utf8)
        let (_, putResp) = try await session.data(for: putReq)
        #expect((putResp as? HTTPURLResponse)?.statusCode == 200)

        var getReq = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/io/io/file?path=/hello.txt")!)
        getReq.setValue(server.token, forHTTPHeaderField: "X-Unkernel-Token")
        let (getData, getResp) = try await session.data(for: getReq)
        #expect((getResp as? HTTPURLResponse)?.statusCode == 200)
        #expect(String(decoding: getData, as: UTF8.self) == "hello-workspace")

        // 2. Read via `/io/library/file` succeeds
        var libGet = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/io/library/file?path=/note.txt")!)
        libGet.setValue(server.token, forHTTPHeaderField: "X-Unkernel-Token")
        let (libData, libResp) = try await session.data(for: libGet)
        #expect((libResp as? HTTPURLResponse)?.statusCode == 200)
        #expect(String(decoding: libData, as: UTF8.self) == "from-library")

        // 3. Write via `/io/library/file` fails with 403 EROFS
        var libPut = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/io/library/file?path=/note.txt&truncate=1")!)
        libPut.httpMethod = "PUT"
        libPut.setValue(server.token, forHTTPHeaderField: "X-Unkernel-Token")
        libPut.httpBody = Data("mutated".utf8)
        let (errBody, errResp) = try await session.data(for: libPut)
        let errHTTP = try #require(errResp as? HTTPURLResponse)
        #expect(errHTTP.statusCode == 403)
        #expect(String(decoding: errBody, as: UTF8.self).contains("EROFS"))
    }

    @Test func ptyWebSocketReplaysScrollbackAndRoutesResizeSignalAndInput() async throws {
        let (base, _, _, server) = try makeFixture()
        defer { try? FileManager.default.removeItem(at: base) }

        let receivedMessages = Mutex<[(String, UnkernelPTYClientMessage)]>([])
        await server.setPTYClientMessageHandler { sessionId, message in
            receivedMessages.withLock { $0.append((sessionId, message)) }
        }

        let ptyBuffer = UnkernelPTYBuffer()
        ptyBuffer.append("prior scrollback line\r\n")
        await server.registerPTYBuffer(sessionId: "pty-42", buffer: ptyBuffer)

        _ = try await server.start()
        defer { Task { await server.stop() } }

        let wsURL = try #require(await server.ptyWebSocketURL(sessionId: "pty-42"))
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }

        let task = session.webSocketTask(with: wsURL)
        task.resume()
        defer { task.cancel(with: .normalClosure, reason: nil) }

        // First message received immediately on connect must be the replayed scrollback.
        let replay = try await task.receive()
        switch replay {
        case let .data(data):
            #expect(String(decoding: data, as: UTF8.self) == "prior scrollback line\r\n")
        case let .string(text):
            #expect(text == "prior scrollback line\r\n")
        @unknown default:
            Issue.record("Unexpected WebSocket message case")
        }

        // Send resize, signal, and stdin frames from client
        try await task.send(.string("{\"t\":\"resize\",\"cols\":120,\"rows\":40}"))
        try await task.send(.string("{\"t\":\"signal\",\"sig\":\"SIGINT\"}"))
        try await task.send(.string("{\"t\":\"in\",\"data\":\"ls\\n\"}"))
        try await task.send(.data(Data("raw".utf8)))

        for _ in 0..<50 {
            if receivedMessages.withLock({ $0.count }) >= 4 { break }
            try await Task.sleep(for: .milliseconds(10))
        }

        let msgs = receivedMessages.withLock { $0 }
        #expect(msgs.count == 4)
        #expect(msgs[0].0 == "pty-42")
        #expect(msgs[0].1 == .resize(cols: 120, rows: 40))
        #expect(msgs[1].1 == .signal(.sigint))
        #expect(msgs[2].1 == .input(Data("ls\n".utf8)))
        #expect(msgs[3].1 == .input(Data("raw".utf8)))

        // Live broadcast reaches attached WebSocket client
        await server.broadcastPTYOutput(sessionId: "pty-42", data: Data("live-out".utf8))
        let live = try await task.receive()
        if case let .data(data) = live {
            #expect(String(decoding: data, as: UTF8.self) == "live-out")
        } else {
            Issue.record("Expected binary live PTY output frame")
        }
    }
}
