import Foundation
import Synchronization
import Testing
@testable import CobaltKit

@Suite struct HybridCobaltClientTests {
    // MARK: - Helpers

    private func makeEngine(
        supported: Bool = true,
        services: UnkernelServiceStatus = UnkernelServiceStatus(
            helperReady: true,
            helperPort: 9100,
            runningServices: ["cobalt", "helper", "ytdlp", "ffmpeg"],
            servicePorts: ["cobalt": 9000, "helper": 9100, "ytdlp": 9300]
        ),
        execHandler: PreviewUnkernelRuntime.ExecHandler? = nil,
        guestFetchHandler: PreviewUnkernelRuntime.GuestFetchHandler? = nil
    ) throws -> (engine: UnkernelEngine, runtime: PreviewUnkernelRuntime, bridge: UnkernelNinePBridge, baseDir: URL) {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("hybrid-client-test-\(UUID().uuidString)", isDirectory: true)
        let ioDir = base.appendingPathComponent("io", isDirectory: true)
        let libDir = base.appendingPathComponent("library", isDirectory: true)
        let bridge = try UnkernelNinePBridge(ioRootURL: ioDir, libraryRootURL: libDir)
        let runtime = PreviewUnkernelRuntime(
            supported: supported,
            services: services,
            execHandler: execHandler,
            guestFetchHandler: guestFetchHandler
        )
        let engine = UnkernelEngine(
            runtime: runtime,
            nineP: bridge,
            idleTimeout: .seconds(60),
            autoRegisterLifecycle: false
        )
        return (engine, runtime, bridge, base)
    }

    // MARK: - 1. Cloud Mode Pure Passthrough

    @Test func cloudModeDelegatesDirectlyToRemoteWithZeroUnkernelCalls() async throws {
        let (engine, runtime, _, base) = try makeEngine()
        defer { try? FileManager.default.removeItem(at: base) }

        let spy = SpyRemoteClient(capabilities: PreviewData.capabilities(for: .happy))
        let hybrid = HybridCobaltClient(remote: spy, engine: engine, modeProvider: { .cloud })

        let caps = await hybrid.capabilities()
        #expect(caps.kind == .fork)
        #expect(!caps.localKernel)

        let link = URL(string: "https://example.com/watch?v=cloud123")!
        let resolved = try await hybrid.resolve(link)
        if case let .file(url, filename) = resolved {
            #expect(url == spy.resolvedURL)
            #expect(filename == "remote.mp4")
        } else {
            Issue.record("Expected .file from remote resolve")
        }

        let created = try await hybrid.createStudio(link: link)
        #expect(!HybridCobaltClient.isLocalSessionID(created.id))
        #expect(created.id == "remote-session-1")

        #expect(await runtime.bootCount == 0)
        #expect(await runtime.execCommands.isEmpty)
        #expect(spy.recordedCalls == ["capabilities", "resolve", "createStudio"])
    }

    // MARK: - 2. Capabilities Merge (Online, Offline, Hybrid, Unsupported)

    @Test func unkernelModeMergesCapabilitiesOnlineAndOffline() async throws {
        let (engine, _, _, base) = try makeEngine()
        defer { try? FileManager.default.removeItem(at: base) }

        // Online fork server
        var onlineCaps = PreviewData.capabilities(for: .happy)
        onlineCaps.ytdlp = false
        onlineCaps.audioLeveling = false
        onlineCaps.directLinks = false
        let onlineSpy = SpyRemoteClient(capabilities: onlineCaps)
        let onlineHybrid = HybridCobaltClient(remote: onlineSpy, engine: engine, modeProvider: { .unkernel })

        let mergedOnline = await onlineHybrid.capabilities()
        #expect(mergedOnline.kind == .fork)
        #expect(mergedOnline.library)
        #expect(mergedOnline.localKernel)
        #expect(mergedOnline.studio)
        #expect(mergedOnline.ytdlp)
        #expect(mergedOnline.audioLeveling)
        #expect(mergedOnline.directLinks)

        // Offline remote server (returns .unknown / .unreachable)
        let offlineSpy = SpyRemoteClient(capabilities: .unknown)
        let offlineHybrid = HybridCobaltClient(remote: offlineSpy, engine: engine, modeProvider: { .unkernel })

        let mergedOffline = await offlineHybrid.capabilities()
        #expect(mergedOffline.kind == .unreachable)
        #expect(mergedOffline.localKernel)
        #expect(mergedOffline.studio)
        #expect(mergedOffline.ytdlp)
        #expect(mergedOffline.audioLeveling)
        #expect(mergedOffline.directLinks)

        // Hybrid mode preserves remote flags while advertising localKernel
        let hybridModeClient = HybridCobaltClient(remote: onlineSpy, engine: engine, modeProvider: { .hybrid })
        let mergedHybrid = await hybridModeClient.capabilities()
        #expect(mergedHybrid.localKernel)
        #expect(!mergedHybrid.ytdlp)
    }

    @Test func unsupportedEngineDisablesLocalKernelCapability() async throws {
        let (engine, _, _, base) = try makeEngine(supported: false)
        defer { try? FileManager.default.removeItem(at: base) }

        _ = try await engine.checkSupport()
        #expect(!(await engine.currentSnapshot().isSupported))

        let spy = SpyRemoteClient(capabilities: .unknown)
        let hybrid = HybridCobaltClient(remote: spy, engine: engine, modeProvider: { .unkernel })

        let caps = await hybrid.capabilities()
        #expect(!caps.localKernel)
        #expect(!caps.studio)
        #expect(!caps.ytdlp)
    }

    // MARK: - 3. Resolve Routing Through Unkernel + Tunnel Rewrite + Automatic Fallback

    @Test func unkernelModeResolveRoutesThroughLocalCobaltAndRewritesTunnelToLocalFile() async throws {
        let fetchedPaths = Mutex<[String]>([])
        let mediaBytes = Data("FAKE-MP4-BYTES-123456".utf8)

        let (engine, runtime, _, base) = try makeEngine(guestFetchHandler: { port, method, path, _, _ in
            fetchedPaths.withLock { $0.append("\(port):\(method):\(path)") }
            if port == 9000, method == "POST", path == "/" {
                let json = """
                    {"status":"tunnel","url":"http://127.0.0.1:9000/tunnel?id=local-abc","filename":"capy.mp4"}
                    """
                return UnkernelGuestHTTPResponse(
                    status: 200,
                    headers: ["content-type": "application/json"],
                    body: Data(json.utf8)
                )
            }
            if port == 9000, method == "GET", path == "/tunnel?id=local-abc" {
                return UnkernelGuestHTTPResponse(
                    status: 200,
                    headers: ["content-type": "video/mp4"],
                    body: mediaBytes
                )
            }
            return UnkernelGuestHTTPResponse(status: 404)
        })
        defer { try? FileManager.default.removeItem(at: base) }

        let spy = SpyRemoteClient(capabilities: PreviewData.capabilities(for: .happy))
        let hybrid = HybridCobaltClient(remote: spy, engine: engine, modeProvider: { .unkernel })

        let result = try await hybrid.resolve(URL(string: "https://x.com/user/status/42")!)
        if case let .file(localURL, filename) = result {
            #expect(localURL.isFileURL)
            #expect(filename == "capy.mp4")
            let written = try Data(contentsOf: localURL)
            #expect(written == mediaBytes)
        } else {
            Issue.record("Expected .file pointing to local /mnt/io file")
        }

        #expect(await runtime.bootCount == 1)
        #expect(spy.recordedCalls.isEmpty)
        let seen = fetchedPaths.withLock { $0 }
        #expect(seen == ["9000:POST:/", "9000:GET:/tunnel?id=local-abc"])
    }

    @Test func unkernelResolveFallsBackToRemoteWhenGuestFetchThrowsOrVmCrashes() async throws {
        let (engine, runtime, _, base) = try makeEngine(guestFetchHandler: { _, _, _, _, _ in
            throw UnkernelError.rpcError(code: "COBALT_DOWN", message: "port 9000 refused")
        })
        defer { try? FileManager.default.removeItem(at: base) }

        let spy = SpyRemoteClient(capabilities: PreviewData.capabilities(for: .happy))
        let hybrid = HybridCobaltClient(remote: spy, engine: engine, modeProvider: { .unkernel })

        // Case 1: guestFetch throws -> automatic fallback to remote
        let first = try await hybrid.resolve(URL(string: "https://example.com/a")!)
        if case let .file(url, _) = first {
            #expect(url == spy.resolvedURL)
        } else {
            Issue.record("Expected remote fallback .file")
        }
        #expect(spy.recordedCalls == ["resolve"])

        // Case 2: VM crashes (WebContent terminated) -> immediate fallback to remote without rebooting
        let bootsBeforeCrash = await runtime.bootCount
        await runtime.simulateWebContentTerminated(reason: "Jetsam OOM")
        for _ in 0..<50 {
            if await engine.currentSnapshot().state == .crashed { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await engine.currentSnapshot().state == .crashed)

        let second = try await hybrid.resolve(URL(string: "https://example.com/b")!)
        if case let .file(url, _) = second {
            #expect(url == spy.resolvedURL)
        } else {
            Issue.record("Expected remote fallback .file after crash")
        }
        #expect(await runtime.bootCount == bootsBeforeCrash)
        #expect(spy.recordedCalls == ["resolve", "resolve"])
    }

    // MARK: - 4. Local vs Remote Studio Session Routing + RemoteFileRequests + Audio Leveling

    @Test func localStudioSessionFetchesProbesDownloadsAndPublishesWhileCloudSessionRoutesToRemote() async throws {
        let videoBytes = Data("LOCAL-STUDIO-VIDEO-PAYLOAD-0001".utf8)

        let (engine, _, _, base) = try makeEngine(guestFetchHandler: { port, method, path, _, _ in
            if port == 9000, method == "POST", path == "/" {
                let json = """
                    {"status":"tunnel","url":"/tunnel?id=vid1","filename":"clip.mp4"}
                    """
                return UnkernelGuestHTTPResponse(status: 200, headers: ["content-type": "application/json"], body: Data(json.utf8))
            }
            if port == 9000, method == "GET", path == "/tunnel?id=vid1" {
                return UnkernelGuestHTTPResponse(status: 200, headers: ["content-type": "video/mp4"], body: videoBytes)
            }
            if port == 9100, method == "POST", path == "/probe" {
                let json = """
                    {"title":"local capy","duration":12.5,"width":1920,"height":1080,"bytes":\(videoBytes.count)}
                    """
                return UnkernelGuestHTTPResponse(status: 200, headers: ["content-type": "application/json"], body: Data(json.utf8))
            }
            if port == 9100, method == "POST", path == "/audio/level" {
                return UnkernelGuestHTTPResponse(status: 200, headers: ["content-type": "application/json"], body: Data("{\"ok\":true}".utf8))
            }
            return UnkernelGuestHTTPResponse(status: 404)
        })
        defer { try? FileManager.default.removeItem(at: base) }

        let spy = SpyRemoteClient(capabilities: PreviewData.capabilities(for: .happy))
        let hybrid = HybridCobaltClient(remote: spy, engine: engine, modeProvider: { .unkernel })

        // Local studio creation
        let created = try await hybrid.createStudio(link: URL(string: "https://x.com/capy/status/99")!)
        #expect(HybridCobaltClient.isLocalSessionID(created.id))
        #expect(spy.recordedCalls.isEmpty)

        // Poll long-poll session until background fetch + probe settles (wakes on .fetching -> .reading -> .ready)
        var ready = try await hybrid.session(created.id, wait: 5)
        for _ in 0..<10 where ready.status == .saving {
            ready = try await hybrid.session(created.id, wait: 5)
        }
        #expect(ready.id == created.id)
        #expect(ready.status == .ready)
        #expect(ready.title == "local capy")
        #expect(ready.duration == 12.5)
        #expect(ready.width == 1920)
        #expect(ready.height == 1080)
        #expect(ready.bytes == Int64(videoBytes.count))
        #expect(ready.engine == .cobalt)

        // sourceURL returns a file:// URL directly in /mnt/io
        let srcURL = hybrid.sourceURL(session: created.id)
        #expect(srcURL.isFileURL)
        #expect(try Data(contentsOf: srcURL) == videoBytes)

        // RemoteFileRequests returns nil / throws unsupported for local file URLs and local sessions
        #expect(try hybrid.remoteURLRequest(for: .open(srcURL)) == nil)
        #expect(try hybrid.remoteURLRequest(for: .studioSource(session: created.id)) == nil)
        #expect(throws: PipelineFailure.unsupported) {
            _ = try hybrid.urlRequest(for: .open(srcURL))
        }
        let remoteReq = try hybrid.urlRequest(for: .libraryItem(id: "cloud-item-1"))
        #expect(remoteReq.url?.path.contains("/library/items/cloud-item-1/file") == true)

        // Local download copies directly off-main without hitting remote
        let destURL = base.appendingPathComponent("downloaded/clip.mp4")
        let downloaded = try await hybrid.download(.studioSource(session: created.id), to: destURL) { _ in }
        #expect(downloaded == destURL)
        #expect(try Data(contentsOf: destURL) == videoBytes)
        #expect(!spy.recordedCalls.contains("download"))

        // Local EBU R128 fast path for the local session
        let leveled = try await hybrid.levelItemAudio(id: created.id, target: .lufs16)
        #expect(leveled.state == .ready)
        #expect(leveled.target == .lufs16)
        #expect(!leveled.queued)
        #expect(!spy.recordedCalls.contains("levelItemAudio"))

        // Tier 2 cloud publish uploads local file to remote
        let hosted = try await hybrid.publish(session: created.id)
        #expect(hosted.url.scheme == "https")
        #expect(spy.recordedCalls.contains("upload"))

        // Remote (non-local) session IDs route transparently to remote
        let cloudSession = try await hybrid.session("cloud-sess-42", wait: 0)
        #expect(cloudSession.id == "cloud-sess-42")
        #expect(hybrid.sourceURL(session: "cloud-sess-42").scheme == "https")
        #expect(spy.recordedCalls.contains("session:cloud-sess-42"))
    }

    @Test func localStudioFallsBackToYtdlpWhenCobaltFails() async throws {
        let ytdlpBytes = Data("YTDLP-FALLBACK-VIDEO".utf8)
        let (engine, _, _, base) = try makeEngine(guestFetchHandler: { port, method, path, _, _ in
            if port == 9000, method == "POST", path == "/" {
                return UnkernelGuestHTTPResponse(
                    status: 400,
                    headers: ["content-type": "application/json"],
                    body: Data("{\"status\":\"error\",\"error\":{\"code\":\"error.api.link.unsupported\"}}".utf8)
                )
            }
            if port == 9300, method == "POST", path == "/download" {
                let json = """
                    {"filename":"yt.mp4","title":"yt fallback","duration":7.2,"width":1280,"height":720,"bytes":\(ytdlpBytes.count),"data_base64":"\(ytdlpBytes.base64EncodedString())"}
                    """
                return UnkernelGuestHTTPResponse(status: 200, headers: ["content-type": "application/json"], body: Data(json.utf8))
            }
            return UnkernelGuestHTTPResponse(status: 404)
        })
        defer { try? FileManager.default.removeItem(at: base) }

        let spy = SpyRemoteClient(capabilities: .unknown)
        let hybrid = HybridCobaltClient(remote: spy, engine: engine, modeProvider: { .unkernel })

        let created = try await hybrid.createStudio(link: URL(string: "https://vimeo.com/123456")!)
        var ready = try await hybrid.session(created.id, wait: 5)
        for _ in 0..<10 where ready.status == .saving {
            ready = try await hybrid.session(created.id, wait: 5)
        }
        #expect(ready.status == .ready)
        #expect(ready.engine == .ytdlp)
        #expect(ready.fallbackFrom == .cobalt)
        #expect(ready.title == "yt fallback")
        #expect(ready.width == 1280)
        #expect(ready.height == 720)
    }

    // MARK: - 5. Tier 2 & Tier 3 Pass-Through

    @Test func tier2AndTier3RoutesPassThroughToRemoteInUnkernelMode() async throws {
        let (engine, runtime, _, base) = try makeEngine()
        defer { try? FileManager.default.removeItem(at: base) }

        let previewRemote = PreviewClient(scenario: .happy)
        let hybrid = HybridCobaltClient(remote: previewRemote, engine: engine, modeProvider: { .unkernel })

        let page = try await hybrid.library(cursor: nil, limit: 20)
        #expect(!page.posts.isEmpty)

        let sets = try await hybrid.shareSets()
        #expect(!sets.isEmpty)

        let stageSnap = try await hybrid.stage()
        #expect(stageSnap.stage.onAir || !stageSnap.rewards.isEmpty)

        let threads = try await hybrid.chatThreads()
        #expect(!threads.isEmpty)

        let mcp = try await hybrid.mcpSettings()
        #expect(mcp.mode == .off || mcp.mode == .private || mcp.mode == .public)

        let edits = try await hybrid.editProjects()
        #expect(!edits.isEmpty)

        // None of these Tier 2/3 routes should wake the local VM
        #expect(await runtime.bootCount == 0)
    }

    // MARK: - 6. Settings Persistence & Dynamic Mode Switching

    @Test @MainActor func settingsComputeEngineModeAndUnkernelPreferencesRoundTrip() throws {
        let suiteName = "cobalt.test.unkernel.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = Settings(defaults: defaults, keychain: .memory())

        // Defaults
        #expect(settings.computeEngineMode == .cloud)
        #expect(settings.currentComputeEngineMode() == .cloud)
        #expect(settings.unkernelProfile == .full)
        #expect(settings.unkernelMemoryCapMB == 0)
        #expect(settings.effectiveUnkernelMemoryCapMB == 512)
        #expect(settings.localModelMetalCacheLimitMB == 32)
        #expect(settings.unkernelAllowLanEgress == false)
        #expect(settings.unkernelIdleSleepSeconds == 60)
        #expect(settings.unkernelLocalMcpEnabled == false)
        #expect(settings.unkernelLocalMcpAllowLan == false)
        #expect(settings.unkernelRelayEnabled == false)
        #expect(settings.unkernelRelayAllowRemoteBox == true)

        // Mutate & verify exact UserDefaults keys + thread-safe snapshot
        settings.computeEngineMode = .unkernel
        settings.unkernelProfile = .workbench
        settings.unkernelMemoryCapMB = 768
        settings.localModelMetalCacheLimitMB = 64
        settings.unkernelAllowLanEgress = true
        settings.unkernelIdleSleepSeconds = 180
        settings.unkernelLocalMcpEnabled = true
        settings.unkernelLocalMcpAllowLan = true
        settings.unkernelRelayEnabled = true
        settings.unkernelRelayAllowRemoteBox = false

        #expect(settings.currentComputeEngineMode() == .unkernel)
        #expect(defaults.string(forKey: "unkernel.mode") == "unkernel")
        #expect(defaults.string(forKey: "unkernel.profile") == "workbench")
        #expect(defaults.bool(forKey: "unkernel.allowLanEgress") == true)
        #expect(defaults.integer(forKey: "unkernel.idleSleepSeconds") == 180)
        #expect(defaults.bool(forKey: "unkernel.localMcp.enabled") == true)
        #expect(defaults.bool(forKey: "unkernel.localMcp.allowLan") == true)
        #expect(defaults.bool(forKey: "unkernel.relay.enabled") == true)
        #expect(defaults.bool(forKey: "unkernel.relay.allowRemoteBox") == false)

        // Reload in a fresh Settings instance backed by the same UserDefaults
        let reloaded = Settings(defaults: defaults, keychain: .memory())
        #expect(reloaded.computeEngineMode == .unkernel)
        #expect(reloaded.currentComputeEngineMode() == .unkernel)
        #expect(reloaded.unkernelProfile == .workbench)
        #expect(reloaded.unkernelMemoryCapMB == 768)
        #expect(reloaded.effectiveUnkernelMemoryCapMB == 768)
        #expect(reloaded.localModelMetalCacheLimitMB == 64)
        #expect(reloaded.localModelInferenceOptions.metalCacheLimitMB == 64)
        #expect(reloaded.unkernelAllowLanEgress == true)
        #expect(reloaded.unkernelIdleSleepSeconds == 180)
        #expect(reloaded.unkernelLocalMcpEnabled == true)
        #expect(reloaded.unkernelLocalMcpAllowLan == true)
        #expect(reloaded.unkernelRelayEnabled == true)
        #expect(reloaded.unkernelRelayAllowRemoteBox == false)

        // Preview AppModel exposes UnkernelStore cleanly with zero network/WebView
        let previewModel = AppModel.preview(.happy)
        #expect(previewModel.unkernel.snapshot.state == .cold)
    }

    // MARK: - 7. Honest Capture Route Telemetry Receipts

    @Test func resolveRecordsLocalResidentialCloudFallbackAndCloudDirectReceipts() async throws {
        let mediaBytes = Data("LOCAL-RESIDENTIAL-MP4".utf8)
        let shouldFailLocal = Mutex<Bool>(false)

        let (engine, _, _, base) = try makeEngine(guestFetchHandler: { port, method, path, _, _ in
            if shouldFailLocal.withLock({ $0 }) {
                throw UnkernelError.rpcError(code: "COBALT_DOWN", message: "guest cobalt refused connection")
            }
            if port == 9000, method == "POST", path == "/" {
                let json = """
                    {"status":"tunnel","url":"http://127.0.0.1:9000/tunnel?id=r1","filename":"local.mp4"}
                    """
                return UnkernelGuestHTTPResponse(status: 200, headers: ["content-type": "application/json"], body: Data(json.utf8))
            }
            if port == 9000, method == "GET", path == "/tunnel?id=r1" {
                return UnkernelGuestHTTPResponse(status: 200, headers: ["content-type": "video/mp4"], body: mediaBytes)
            }
            return UnkernelGuestHTTPResponse(status: 404)
        })
        defer { try? FileManager.default.removeItem(at: base) }

        let currentMode = Mutex<ComputeEngineMode>(.unkernel)
        let spy = SpyRemoteClient(capabilities: PreviewData.capabilities(for: .happy))
        let hybrid = HybridCobaltClient(
            remote: spy,
            engine: engine,
            modeProvider: { currentMode.withLock { $0 } }
        )

        let store = await MainActor.run {
            let s = UnkernelStore(engine: engine)
            s.startObserving()
            return s
        }
        defer {
            Task { @MainActor in store.stopObserving() }
        }

        // 1. Local residential IP execution publishes `.localResidential`
        _ = try await hybrid.resolve(URL(string: "https://x.com/capy/status/101")!)
        let localReceipt = try #require(hybrid.lastRouteReceipt)
        #expect(localReceipt.origin == .localResidential)
        #expect(localReceipt.fallbackReason == nil)
        #expect(!localReceipt.service.isEmpty)
        #expect(await engine.currentRouteReceipt() == localReceipt)

        for _ in 0..<40 {
            let seen = await MainActor.run { store.lastRouteReceipt }
            if seen?.id == localReceipt.id { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let storeLocal = await MainActor.run { store.lastRouteReceipt }
        #expect(storeLocal?.origin == .localResidential)
        #expect(await MainActor.run { store.isBootingForCapture } == false)

        // 2. Local failure falls back to Cloudflare and publishes `.cloudFallback` with reason
        shouldFailLocal.withLock { $0 = true }
        _ = try await hybrid.resolve(URL(string: "https://youtube.com/watch?v=dQw4w9WgXcQ")!)
        let fallbackReceipt = try #require(hybrid.lastRouteReceipt)
        #expect(fallbackReceipt.origin == .cloudFallback)
        #expect(fallbackReceipt.fallbackReason?.contains("guest cobalt refused connection") == true)

        for _ in 0..<40 {
            let seen = await MainActor.run { store.lastRouteReceipt }
            if seen?.id == fallbackReceipt.id { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let storeFallback = await MainActor.run { store.lastRouteReceipt }
        #expect(storeFallback?.origin == .cloudFallback)
        #expect(storeFallback?.fallbackReason == fallbackReceipt.fallbackReason)

        // 3. Explicit `.cloud` mode publishes `.cloudDirect`
        currentMode.withLock { $0 = .cloud }
        _ = try await hybrid.resolve(URL(string: "https://example.com/direct")!)
        let directReceipt = try #require(hybrid.lastRouteReceipt)
        #expect(directReceipt.origin == .cloudDirect)
        #expect(directReceipt.fallbackReason == nil)
    }

    @Test func createStudioFallsBackToCloudWithReasonWhenRootfsImageIsMissing() async throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("hybrid-missing-img-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let emptyImagesDir = base.appendingPathComponent("empty-images", isDirectory: true)
        try FileManager.default.createDirectory(at: emptyImagesDir, withIntermediateDirectories: true)

        let bridge = try UnkernelNinePBridge(
            ioRootURL: base.appendingPathComponent("io", isDirectory: true),
            libraryRootURL: base.appendingPathComponent("library", isDirectory: true)
        )
        let runtime = PreviewUnkernelRuntime(requiresInstalledRootfsImage: true)
        let engine = UnkernelEngine(
            runtime: runtime,
            nineP: bridge,
            profile: .full,
            imageSearchDirectories: [emptyImagesDir],
            autoRegisterLifecycle: false
        )

        let spy = SpyRemoteClient(capabilities: PreviewData.capabilities(for: .happy))
        let hybrid = HybridCobaltClient(remote: spy, engine: engine, modeProvider: { .unkernel })

        let created = try await hybrid.createStudio(link: URL(string: "https://x.com/capy/status/777")!)
        #expect(created.id == "remote-session-1")
        #expect(await runtime.bootCount == 0)

        let receipt = try #require(hybrid.lastRouteReceipt)
        #expect(receipt.origin == .cloudFallback)
        #expect(receipt.fallbackReason == "rootfs image not installed")
    }
}

// MARK: - Spy Remote Client

private final class SpyRemoteClient: CobaltClient, RemoteFileRequests, Sendable {
    let baseURL = URL(string: "https://api.example.test")!
    let resolvedURL = URL(string: "https://cdn.example.test/remote.mp4")!
    private let caps: Capabilities
    private let calls = Mutex<[String]>([])

    init(capabilities: Capabilities) {
        self.caps = capabilities
    }

    var recordedCalls: [String] {
        calls.withLock { $0 }
    }

    private func record(_ name: String) {
        calls.withLock { $0.append(name) }
    }

    func capabilities() async -> Capabilities {
        record("capabilities")
        return caps
    }

    func resolve(_ link: URL) async throws -> CobaltResult {
        _ = link
        record("resolve")
        return .file(url: resolvedURL, filename: "remote.mp4")
    }

    func createStudio(link: URL) async throws -> StudioCreated {
        _ = link
        record("createStudio")
        return StudioCreated(id: "remote-session-1", pageURL: nil)
    }

    func upload(
        file: URL, name: String, contentType: String,
        progress: @escaping @Sendable (TransferProgress) -> Void
    ) async throws -> UploadResult {
        _ = (file, progress)
        record("upload")
        let item = LibraryFile(
            id: "remote-item-1",
            kind: .public,
            source: .upload,
            name: name,
            url: URL(string: "https://media.example.test/remote-item-1.mp4"),
            contentType: contentType,
            bytes: 123,
            width: nil,
            height: nil,
            duration: nil,
            createdAt: Date(),
            mediaName: "remote-item-1.mp4",
            deletable: true
        )
        return UploadResult(sessionID: nil, item: item, studioErrorCode: nil)
    }

    func session(_ id: String, wait: Int) async throws -> StudioSession {
        _ = wait
        record("session:\(id)")
        return StudioSession(
            id: id,
            status: .ready,
            link: "https://example.com/cloud",
            service: "example",
            title: "cloud clip",
            duration: 5,
            width: 640,
            height: 360,
            bytes: 1024,
            createdAt: Date(),
            expiresAt: Date().addingTimeInterval(3600),
            errorCode: nil,
            renders: [],
            step: nil,
            stepBytes: nil,
            stepTotal: nil,
            waking: false
        )
    }

    func sourceURL(session id: String) -> URL {
        baseURL.appendingPathComponent("studio/\(id)/source")
    }

    func render(session id: String, _ request: RenderRequest) async throws -> String {
        _ = (id, request)
        record("render")
        return "job-1"
    }

    func renderStatus(session id: String, job: String, wait: Int) async throws -> RenderStatus {
        _ = (id, job, wait)
        return .failed(code: "error.api.generic")
    }

    func publish(session id: String) async throws -> HostedFile {
        _ = id
        record("publish:session")
        return HostedFile(url: URL(string: "https://media.example.test/pub.mp4")!, bytes: 100, contentType: "video/mp4", itemID: "item-1")
    }

    func publish(item id: String) async throws -> HostedFile {
        _ = id
        record("publish:item")
        return HostedFile(url: URL(string: "https://media.example.test/pub.mp4")!, bytes: 100, contentType: "video/mp4", itemID: id)
    }

    func openStudio(item id: String) async throws -> StudioCreated {
        _ = id
        return StudioCreated(id: "remote-open-1", pageURL: nil)
    }

    func library(cursor: String?, limit: Int) async throws -> LibraryPage {
        _ = (cursor, limit)
        record("library")
        return LibraryPage(posts: [], postCount: 0, fileCount: 0, publicBytes: 0, privateBytes: 0, next: nil)
    }

    func deleteMedia(name: String) async throws {
        _ = name
        record("deleteMedia")
    }

    func registerLiveStartToken(_ token: String, environment: LiveEnvironment) async throws {
        _ = (token, environment)
    }

    func registerLiveRun(_ r: LiveRunRegistration) async throws -> LiveRunReply {
        _ = r
        return LiveRunReply(pushing: false, started: false, reason: nil)
    }

    func relayLiveState(run: UUID, _ state: LiveContentState) async throws {
        _ = (run, state)
    }

    func endLiveRun(_ run: UUID) async throws {
        _ = run
    }

    func liveSelftest() async throws -> LiveSelftest {
        LiveSelftest(configured: false, transport: nil, host: nil, jwt: nil, apnsStatus: nil, apnsReason: nil)
    }

    func download(
        _ file: RemoteFile, to destination: URL,
        progress: @escaping @Sendable (TransferProgress) -> Void
    ) async throws -> URL {
        _ = (file, progress)
        record("download")
        return destination
    }

    func levelItemAudio(id: String, target: AudioTargetLufs?) async throws -> AudioLevelQueued {
        _ = id
        record("levelItemAudio")
        return AudioLevelQueued(state: .rendering, target: target ?? .lufs14, queued: true)
    }

    func urlRequest(for file: RemoteFile) throws -> URLRequest {
        switch file {
        case .open(let url):
            return URLRequest(url: url)
        case .studioSource(let id):
            return URLRequest(url: baseURL.appendingPathComponent("studio/\(id)/source"))
        case .libraryItem(let id):
            return URLRequest(url: baseURL.appendingPathComponent("library/items/\(id)/file"))
        }
    }
}
