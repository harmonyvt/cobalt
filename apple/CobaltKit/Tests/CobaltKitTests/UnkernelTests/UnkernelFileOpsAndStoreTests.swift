import Foundation
import Synchronization
import Testing
@testable import CobaltKit

@Suite("unkernel file ops, store, and share dedup")
struct UnkernelFileOpsAndStoreTests {
    private func makeTempBridge() throws -> (bridge: UnkernelNinePBridge, baseDir: URL, ioDir: URL, libDir: URL) {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("unkernel-fileops-test-\(UUID().uuidString)", isDirectory: true)
        let ioDir = base.appendingPathComponent("io", isDirectory: true)
        let libDir = base.appendingPathComponent("library", isDirectory: true)
        let bridge = try UnkernelNinePBridge(ioRootURL: ioDir, libraryRootURL: libDir)
        return (bridge, base, ioDir, libDir)
    }

    // MARK: - UnkernelFileOps (Inefficiency #7)

    @Test func listFilesWithHostURLsResolvesRegularAndJailedSymlinksAndOmitsEscapes() async throws {
        let (bridge, base, ioDir, _) = try makeTempBridge()
        defer { try? FileManager.default.removeItem(at: base) }

        let outsideSecret = base.appendingPathComponent("outside.txt")
        try Data("secret".utf8).write(to: outsideSecret)

        _ = try await bridge.writeFile(path: "/hello.txt", data: Data("hello".utf8))
        try await bridge.mkdir(mount: .io, virtualPath: "/subdir")
        _ = try await bridge.writeFile(path: "/subdir/nested.txt", data: Data("nested".utf8))

        // Safe relative symlink inside jail
        let safeLink = ioDir.appendingPathComponent("good-link")
        try FileManager.default.createSymbolicLink(atPath: safeLink.path, withDestinationPath: "hello.txt")

        // Escaping symlink outside jail
        let escapeLink = ioDir.appendingPathComponent("bad-link")
        try FileManager.default.createSymbolicLink(at: escapeLink, withDestinationURL: outsideSecret)

        let result = try await bridge.listFilesWithHostURLs(mount: .io, path: "/")
        let names = Set(result.entries.map(\.name))
        #expect(names.contains("hello.txt"))
        #expect(names.contains("subdir"))
        #expect(names.contains("good-link"))
        #expect(names.contains("bad-link"))

        // Regular file gets a host URL strictly inside ioRootURL
        let helloURL = try #require(result.hostURLs["/hello.txt"])
        #expect(helloURL.path.hasPrefix(bridge.ioRootURL.path + "/"))
        #expect(helloURL.lastPathComponent == "hello.txt")

        // Jailed symlink resolves to its target inside ioRootURL
        let goodURL = try #require(result.hostURLs["/good-link"])
        #expect(goodURL.path.hasPrefix(bridge.ioRootURL.path + "/"))
        #expect(goodURL.lastPathComponent == "hello.txt")

        // Escaping symlink and directories are omitted from hostURLs
        #expect(result.hostURLs["/bad-link"] == nil)
        #expect(result.hostURLs["/subdir"] == nil)
    }

    @Test func importFileStreamsAtomicallyAndRejectsJailEscape() async throws {
        let (bridge, base, _, _) = try makeTempBridge()
        defer { try? FileManager.default.removeItem(at: base) }

        // Multi-chunk (> 256 KiB) source file outside jail simulating security-scoped file picker URL
        let sourceURL = base.appendingPathComponent("picked.bin")
        let payload = Data((0..<(600 * 1024)).map { UInt8($0 & 0xFF) })
        try payload.write(to: sourceURL)

        let importedBytes = try await bridge.importFile(from: sourceURL, to: "/imports/picked.bin")
        #expect(importedBytes == Int64(payload.count))

        let hostDest = try bridge.resolveJailedURL(mount: .io, for: "/imports/picked.bin")
        let onDisk = try Data(contentsOf: hostDest)
        #expect(onDisk == payload)

        // Overwriting an existing destination replaces atomically
        let updatedSource = base.appendingPathComponent("picked-v2.bin")
        let updatedPayload = Data("replacement-bytes".utf8)
        try updatedPayload.write(to: updatedSource)

        let replacedBytes = try await bridge.importFile(from: updatedSource, to: "/imports/picked.bin")
        #expect(replacedBytes == Int64(updatedPayload.count))
        #expect(try Data(contentsOf: hostDest) == updatedPayload)

        // Jail escape attempt throws UnkernelNinePError and writes nothing outside
        do {
            _ = try await bridge.importFile(from: updatedSource, to: "/../escaped.bin")
            Issue.record("Expected path traversal rejection")
        } catch let error as UnkernelNinePError {
            #expect(error.posixCode == "EACCES")
        }
        #expect(!FileManager.default.fileExists(atPath: base.appendingPathComponent("escaped.bin").path))
    }

    @Test func textPreviewDecoderTrimsUTF8BoundaryAndRejectsBinary() {
        // Complete ASCII & emoji
        let emoji = Data("hello 😀".utf8)
        #expect(UnkernelTextPreview.decodeUTF8(emoji, eof: true) == "hello 😀")

        // Split 4-byte emoji at 1, 2, and 3 bytes when eof == false
        for cut in 1...3 {
            let sliced = Data(emoji.dropLast(cut))
            #expect(UnkernelTextPreview.decodeUTF8(sliced, eof: false) == "hello ")
        }

        // Complete 3-byte CJK character when eof == false is NOT trimmed
        let cjk = Data("abc中".utf8)
        #expect(UnkernelTextPreview.decodeUTF8(cjk, eof: false) == "abc中")
        #expect(UnkernelTextPreview.decodeUTF8(Data(cjk.dropLast(1)), eof: false) == "abc")

        // NUL byte is rejected as binary even if surrounding bytes are ASCII
        let withNul = Data([0x68, 0x69, 0x00, 0x21])
        #expect(UnkernelTextPreview.decodeUTF8(withNul, eof: true) == nil)
        #expect(UnkernelTextPreview.decodeUTF8(withNul, eof: false) == nil)

        // Genuine binary bytes without NUL still fail strict UTF-8 decode
        let randomBinary = Data([0xFF, 0xFE, 0x80, 0x81, 0x90, 0xA0])
        #expect(UnkernelTextPreview.decodeUTF8(randomBinary, eof: false) == nil)
    }

    // MARK: - UnkernelStore (Bug #6, Inefficiency #3 & #8)

    @MainActor
    @Test func storeHoistsTerminalStateRefreshesStatsAndStatsFiles() async throws {
        let (bridge, base, _, _) = try makeTempBridge()
        defer { try? FileManager.default.removeItem(at: base) }

        let runtime = PreviewUnkernelRuntime()
        let engine = UnkernelEngine(runtime: runtime, nineP: bridge, autoRegisterLifecycle: false)
        let store = UnkernelStore(engine: engine)

        // Hoisted terminal UI state defaults and mutability
        #expect(store.terminalPrimaryPane == .shell)
        #expect(store.terminalCompactPane == .shell)
        #expect(store.terminalInspectorPane == .activity)
        #expect(store.showTerminalInspector == true)
        #expect(store.selectedPTYSessionId == nil)
        #expect(store.terminalFontSize == 13)
        #expect(store.lastTrackedTerminalSection == nil)

        store.terminalPrimaryPane = .chat
        store.terminalCompactPane = .chat
        store.terminalInspectorPane = .files
        store.showTerminalInspector = false
        store.selectedPTYSessionId = "pty-42"
        store.terminalFontSize = 15
        store.lastTrackedTerminalSection = "chat:files"
        #expect(store.terminalPrimaryPane == .chat)
        #expect(store.selectedPTYSessionId == "pty-42")
        #expect(store.terminalFontSize == 15)

        // refreshStats() is a safe no-op while VM is cold
        #expect(!store.snapshot.state.isReady)
        await store.refreshStats()
        #expect(store.snapshot.ramMB == 0)

        // Once booted, refreshStats() pulls live stats from engine.runtime.stats()
        _ = try await store.boot()
        #expect(store.snapshot.state.isReady)
        await store.refreshStats()
        #expect(store.snapshot.ramMB > 0)

        // statFile() returns file metadata without reading contents
        _ = try await store.writeFile(path: "/artifact.mp4", data: Data(repeating: 0xAB, count: 4096))
        let st = try await store.statFile(mount: .io, path: "/artifact.mp4")
        #expect(st.type == "file")
        #expect(st.size == 4096)
    }

    // MARK: - AppModel.pickUpSharedJobs() GET /studio/recent dedup (Inefficiency #5)

    @MainActor
    @Test func pickUpSharedJobsFetchesRecentSharesOnceWhenBothEnabledAndZeroWhenBothDisabled() async throws {
        let dir = try makeTempDirectory()
        let rig = LineRig(.server)
        let pending = PendingOriginals(directory: dir)
        let fetcher = OriginalFetcher(
            identifier: "test.bg.dedup",
            transport: FakeBackgroundTransport(),
            pending: pending,
            store: rig.app.store,
            clock: rig.clock
        )
        let fetchCount = Mutex(0)
        let session = StudioSession(
            id: "DeDuPsEsSiOn0000000001",
            status: .saving,
            link: "https://www.instagram.com/p/Dc2QA4ng-US/",
            service: "instagram",
            title: "clip",
            duration: nil,
            width: nil,
            height: nil,
            bytes: nil,
            createdAt: rig.clock.now(),
            expiresAt: rig.clock.now().addingTimeInterval(3600),
            errorCode: nil,
            renders: [],
            step: .queued,
            stepBytes: nil,
            stepTotal: nil,
            waking: false,
            queueAhead: 0
        )
        fetcher.recentShares = {
            fetchCount.withLock { $0 += 1 }
            return [session]
        }
        fetcher.discoversShares = true
        fetcher.keepsOriginals = { true }
        rig.ctx.originals = fetcher
        rig.queue.trayIsShown = true

        // Both tray and originals enabled -> fetched ONCE total.
        await rig.app.pickUpSharedJobs()
        #expect(fetchCount.withLock { $0 } == 1)

        // Both tray and originals disabled -> fetched ZERO times.
        rig.queue.trayIsShown = false
        fetcher.discoversShares = false
        fetcher.keepsOriginals = { false }
        await rig.app.pickUpSharedJobs()
        #expect(fetchCount.withLock { $0 } == 1)
    }
}
