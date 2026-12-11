import CryptoKit
import Foundation
import Network
import Synchronization
import Testing
@testable import CobaltKit

@Suite struct UnkernelRootfsDownloaderTests {
    private let apiBaseURL = URL(string: "https://api.example.test")!
    private let apiKey = "sk-test-unkernel-key-123"

    private func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("unkernel-downloader-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test func fetchManifestSendsApiKeyAuthAndParsesImages() async throws {
        let manifestJSON = """
        {
          "version": "2026.12.1",
          "updated_at": "2026-12-10T10:00:00Z",
          "images": [
            {
              "name": "alpine-cobalt.erofs",
              "profile": "full",
              "bytes": 167772160,
              "sha256": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
              "url": "/unkernel/assets/alpine-cobalt.erofs",
              "includes_agent": true,
              "agent_cli": "codex"
            },
            {
              "name": "alpine-workbench.erofs",
              "profile": "workbench",
              "bytes": 62914560,
              "sha256": "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
              "url": "/unkernel/assets/alpine-workbench.erofs",
              "includes_agent": false
            }
          ]
        }
        """

        let transport = MockRootfsDownloadTransport(
            manifestData: Data(manifestJSON.utf8),
            manifestStatus: 200
        )
        let downloader = UnkernelRootfsDownloader(transport: transport)

        let manifest = try await downloader.fetchManifest(apiBaseURL: apiBaseURL, apiKey: apiKey)
        #expect(manifest.version == "2026.12.1")
        #expect(manifest.updatedAt == "2026-12-10T10:00:00Z")
        #expect(manifest.images.count == 2)
        #expect(manifest.images[0].name == "alpine-cobalt.erofs")
        #expect(manifest.images[0].profile == .full)
        #expect(manifest.images[0].bytes == 167_772_160)
        #expect(manifest.images[0].includesAgent == true)
        #expect(manifest.images[0].agentCli == "codex")
        #expect(manifest.images[1].profile == .workbench)
        #expect(manifest.images[1].includesAgent == false)
        #expect(manifest.images[1].agentCli == nil)

        let req = try #require(transport.recordedRequests.first)
        #expect(req.url?.absoluteString == "https://api.example.test/unkernel/manifest")
        #expect(req.value(forHTTPHeaderField: "Authorization") == "Api-Key \(apiKey)")
    }

    @Test func freshDownloadStreamsVerifiesSHA256ExcludesFromBackupAndInstallsAtomically() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let payload = Data((0..<(320 * 1024)).map { UInt8($0 & 0xFF) })
        let expectedSha = sha256Hex(payload)
        let image = UnkernelRemoteImage(
            name: "alpine-cobalt.erofs",
            profile: .full,
            bytes: Int64(payload.count),
            sha256: expectedSha,
            url: "/unkernel/assets/alpine-cobalt.erofs",
            includesAgent: true,
            agentCli: "claude"
        )

        let transport = MockRootfsDownloadTransport(assetPayload: payload, chunkSize: 64 * 1024)
        let downloader = UnkernelRootfsDownloader(transport: transport)

        let observedPhases = Mutex<[UnkernelDownloadPhase]>([])
        let installedURL = try await downloader.downloadImage(
            image,
            apiBaseURL: apiBaseURL,
            apiKey: apiKey,
            destinationDir: dir
        ) { state in
            observedPhases.withLock { $0.append(state.phase) }
        }

        #expect(installedURL == dir.appendingPathComponent("alpine-cobalt.erofs"))
        #expect(try Data(contentsOf: installedURL) == payload)
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("alpine-cobalt.erofs.part").path))

        // Verify backup exclusion flag
        let values = try installedURL.resourceValues(forKeys: [.isExcludedFromBackupKey])
        #expect(values.isExcludedFromBackup == true)

        // Verify SHA-256 sidecar written
        let sidecarSha = UnkernelRootfsDownloader.readSidecarSHA256(forImageAt: installedURL)
        #expect(sidecarSha == expectedSha)

        // Verify auth header sent & no Range header on fresh download
        let req = try #require(transport.recordedRequests.first)
        #expect(req.url?.absoluteString == "https://api.example.test/unkernel/assets/alpine-cobalt.erofs")
        #expect(req.value(forHTTPHeaderField: "Authorization") == "Api-Key \(apiKey)")
        #expect(req.value(forHTTPHeaderField: "Range") == nil)

        // Verify lifecycle phases progressed through downloading -> verifying -> installing -> completed
        let phases = observedPhases.withLock { $0 }
        #expect(phases.contains(.downloading))
        #expect(phases.contains(.verifying))
        #expect(phases.contains(.installing))
        #expect(phases.last == .completed)
    }

    @Test func rangeResumesFromExistingPartFileAndVerifiesFullSHA256() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let payload = Data((0..<96_000).map { UInt8(($0 * 7) & 0xFF) })
        let splitOffset = 32_000
        let expectedSha = sha256Hex(payload)

        // Pre-populate partial `.part` file from a prior interrupted download
        let partURL = dir.appendingPathComponent("alpine-workbench.erofs.part")
        try payload.prefix(splitOffset).write(to: partURL)

        let image = UnkernelRemoteImage(
            name: "alpine-workbench.erofs",
            profile: .workbench,
            bytes: Int64(payload.count),
            sha256: expectedSha,
            url: "/unkernel/assets/alpine-workbench.erofs"
        )

        let transport = MockRootfsDownloadTransport(assetPayload: payload, chunkSize: 16_000)
        let downloader = UnkernelRootfsDownloader(transport: transport)

        let installedURL = try await downloader.downloadImage(
            image,
            apiBaseURL: apiBaseURL,
            apiKey: apiKey,
            destinationDir: dir
        ) { _ in }

        // Verify Range header resumed from splitOffset
        let req = try #require(transport.recordedRequests.first)
        #expect(req.value(forHTTPHeaderField: "Range") == "bytes=\(splitOffset)-")
        #expect(req.value(forHTTPHeaderField: "Authorization") == "Api-Key \(apiKey)")

        // Verify assembled file matches full payload & sidecar matches full SHA-256
        #expect(try Data(contentsOf: installedURL) == payload)
        #expect(UnkernelRootfsDownloader.readSidecarSHA256(forImageAt: installedURL) == expectedSha)
        #expect(!FileManager.default.fileExists(atPath: partURL.path))
    }

    @Test func checksumMismatchDeletesPartAndRejectsInstall() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let payload = Data("corrupted-erofs-bytes-0123456789".utf8)
        let wrongSha = String(repeating: "0", count: 64)
        let image = UnkernelRemoteImage(
            name: "alpine-cobalt.erofs",
            profile: .full,
            bytes: Int64(payload.count),
            sha256: wrongSha,
            url: "/unkernel/assets/alpine-cobalt.erofs"
        )

        let transport = MockRootfsDownloadTransport(assetPayload: payload, chunkSize: 1024)
        let downloader = UnkernelRootfsDownloader(transport: transport)

        do {
            _ = try await downloader.downloadImage(
                image,
                apiBaseURL: apiBaseURL,
                apiKey: apiKey,
                destinationDir: dir
            ) { _ in }
            Issue.record("Expected checksumMismatch error")
        } catch let error as UnkernelDownloadError {
            if case let .checksumMismatch(expected, actual) = error {
                #expect(expected == wrongSha)
                #expect(actual == sha256Hex(payload))
            } else {
                Issue.record("Unexpected download error: \(error)")
            }
        }

        // Neither final `.erofs` nor corrupted `.part` should remain
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("alpine-cobalt.erofs").path))
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("alpine-cobalt.erofs.part").path))
    }

    @Test func cancellationPreservesPartFileForResume() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let payload = Data((0..<64_000).map { UInt8(($0 * 13) & 0xFF) })
        let expectedSha = sha256Hex(payload)
        let image = UnkernelRemoteImage(
            name: "alpine-cobalt.erofs",
            profile: .full,
            bytes: Int64(payload.count),
            sha256: expectedSha,
            url: "/unkernel/assets/alpine-cobalt.erofs"
        )

        // Cancel after the first 16 KiB chunk
        let transport = MockRootfsDownloadTransport(
            assetPayload: payload,
            chunkSize: 16_000,
            throwAfterChunkIndex: 1,
            thrownError: CancellationError()
        )
        let downloader = UnkernelRootfsDownloader(transport: transport)

        do {
            _ = try await downloader.downloadImage(
                image,
                apiBaseURL: apiBaseURL,
                apiKey: apiKey,
                destinationDir: dir
            ) { _ in }
            Issue.record("Expected CancellationError")
        } catch is CancellationError {
            // expected
        }

        let partURL = dir.appendingPathComponent("alpine-cobalt.erofs.part")
        #expect(FileManager.default.fileExists(atPath: partURL.path))
        let partialSize = try #require(FileManager.default.attributesOfItem(atPath: partURL.path)[.size] as? NSNumber).intValue
        #expect(partialSize == 16_000)

        // Now resume cleanly with a healthy transport
        let resumeTransport = MockRootfsDownloadTransport(assetPayload: payload, chunkSize: 16_000)
        let resumeDownloader = UnkernelRootfsDownloader(transport: resumeTransport)
        let installed = try await resumeDownloader.downloadImage(
            image,
            apiBaseURL: apiBaseURL,
            apiKey: apiKey,
            destinationDir: dir
        ) { _ in }
        #expect(try Data(contentsOf: installed) == payload)
        #expect(resumeTransport.recordedRequests.first?.value(forHTTPHeaderField: "Range") == "bytes=16000-")
    }

    @Test @MainActor func updateAvailableDetectionAndStoreDownloadWorkflow() async throws {
        let base = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: base) }
        let imagesDir = base.appendingPathComponent("images", isDirectory: true)
        try FileManager.default.createDirectory(at: imagesDir, withIntermediateDirectories: true)

        let v1Payload = Data("v1-rootfs-image-contents".utf8)
        let v1Sha = sha256Hex(v1Payload)
        let v2Payload = Data("v2-updated-rootfs-image-contents-newer".utf8)
        let v2Sha = sha256Hex(v2Payload)

        // Install v1 image + sidecar on disk
        let v1URL = imagesDir.appendingPathComponent("alpine-cobalt.erofs")
        try v1Payload.write(to: v1URL)
        try Data("\(v1Sha)\n".utf8).write(to: UnkernelRootfsDownloader.sha256SidecarURL(forImageAt: v1URL))

        let v1Manifest = UnkernelRootfsManifest(
            version: "2026.12.1",
            updatedAt: "2026-12-09T00:00:00Z",
            images: [
                UnkernelRemoteImage(
                    name: "alpine-cobalt.erofs",
                    profile: .full,
                    bytes: Int64(v1Payload.count),
                    sha256: v1Sha,
                    url: "/unkernel/assets/alpine-cobalt.erofs"
                ),
            ]
        )
        let v2Manifest = UnkernelRootfsManifest(
            version: "2026.12.2",
            updatedAt: "2026-12-10T12:00:00Z",
            images: [
                UnkernelRemoteImage(
                    name: "alpine-cobalt.erofs",
                    profile: .full,
                    bytes: Int64(v2Payload.count),
                    sha256: v2Sha,
                    url: "/unkernel/assets/alpine-cobalt.erofs"
                ),
            ]
        )

        let installedV1 = [UnkernelInstalledImage(name: "alpine-cobalt.erofs", bytes: Int64(v1Payload.count), sha256: v1Sha)]
        #expect(UnkernelRootfsDownloader.availableUpdateVersion(
            manifest: v1Manifest,
            installedImages: installedV1,
            preferredProfile: .full
        ) == nil)
        #expect(UnkernelRootfsDownloader.availableUpdateVersion(
            manifest: v2Manifest,
            installedImages: installedV1,
            preferredProfile: .full
        ) == "2026.12.2")

        // Verify end-to-end UnkernelStore manifest check -> update detected -> download -> update cleared
        let manifestData = try JSONEncoder().encode(v2Manifest)
        let transport = MockRootfsDownloadTransport(manifestData: manifestData, assetPayload: v2Payload, chunkSize: 1024)
        let downloader = UnkernelRootfsDownloader(transport: transport)
        let bridge = try UnkernelNinePBridge(
            ioRootURL: base.appendingPathComponent("io", isDirectory: true),
            libraryRootURL: base.appendingPathComponent("lib", isDirectory: true)
        )
        let engine = UnkernelEngine(
            runtime: PreviewUnkernelRuntime(requiresInstalledRootfsImage: true),
            nineP: bridge,
            profile: .full,
            imageSearchDirectories: [imagesDir],
            autoRegisterLifecycle: false
        )
        let store = UnkernelStore(engine: engine, downloader: downloader)

        let checked = try await store.checkForRootfsManifest(apiBaseURL: apiBaseURL, apiKey: apiKey)
        #expect(checked.version == "2026.12.2")
        #expect(store.installedImageList.count == 1)
        #expect(store.installedImageList.first?.sha256 == v1Sha)
        #expect(store.downloadState.availableUpdateVersion == "2026.12.2")

        let installedURL = try await store.downloadRootfs(
            profile: .full,
            apiBaseURL: apiBaseURL,
            apiKey: apiKey,
            destinationDirectory: imagesDir
        )
        #expect(try Data(contentsOf: installedURL) == v2Payload)
        #expect(store.downloadState.phase == .completed)
        #expect(store.downloadState.availableUpdateVersion == nil)
        #expect(store.installedImageList.first?.sha256 == v2Sha)
    }

    @Test func realCFNetworkLoopbackDownloadAndRangeResumeCompleteWithoutDelegateException() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        // Multi-chunk binary payload (~512 KiB) served over real 127.0.0.1 TCP so CFNetwork drives
        // `URLSessionDataDelegate.urlSession(_:task:didCompleteWithError:)` end-to-end.
        let payload = Data((0..<(512 * 1024)).map { UInt8(($0 &* 31 &+ 7) & 0xFF) })
        let expectedSha = sha256Hex(payload)

        let server = try LoopbackRootfsTestServer(payload: payload)
        let port = try await server.start()
        defer { server.stop() }

        let baseURL = try #require(URL(string: "http://127.0.0.1:\(port)"))
        let image = UnkernelRemoteImage(
            name: "alpine-cobalt.erofs",
            profile: .full,
            bytes: Int64(payload.count),
            sha256: expectedSha,
            url: "/unkernel/assets/alpine-cobalt.erofs"
        )

        // Verify default ephemeral session disables URLCache & cookies.
        let defaultConfig = URLSessionUnkernelDownloadTransport.defaultSession.configuration
        #expect(defaultConfig.urlCache == nil)
        #expect(defaultConfig.requestCachePolicy == .reloadIgnoringLocalCacheData)

        let downloader = UnkernelRootfsDownloader()

        // 1. Fresh full streaming download via real CFNetwork
        let installedURL = try await downloader.downloadImage(
            image,
            apiBaseURL: baseURL,
            apiKey: apiKey,
            destinationDir: dir
        ) { _ in }
        #expect(try Data(contentsOf: installedURL) == payload)
        #expect(UnkernelRootfsDownloader.readSidecarSHA256(forImageAt: installedURL) == expectedSha)

        // 2. Range-resumed download via real CFNetwork (pre-seed first 128 KiB in `.part`)
        try FileManager.default.removeItem(at: installedURL)
        let partURL = dir.appendingPathComponent("alpine-cobalt.erofs.part")
        try payload.prefix(128 * 1024).write(to: partURL)

        let resumedURL = try await downloader.downloadImage(
            image,
            apiBaseURL: baseURL,
            apiKey: apiKey,
            destinationDir: dir
        ) { _ in }
        #expect(try Data(contentsOf: resumedURL) == payload)
        #expect(!FileManager.default.fileExists(atPath: partURL.path))
    }

    @Test func rangeResumePersistsStrongETagSendsIfRangeAndHandlesStale200Restart() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let v1Payload = Data((0..<48_000).map { UInt8(($0 * 3) & 0xFF) })
        let v2Payload = Data((0..<48_000).map { UInt8(($0 * 11 + 5) & 0xFF) })
        let v1Sha = sha256Hex(v1Payload)
        let v2Sha = sha256Hex(v2Payload)

        let v1Image = UnkernelRemoteImage(
            name: "alpine-cobalt.erofs",
            profile: .full,
            bytes: Int64(v1Payload.count),
            sha256: v1Sha,
            url: "/unkernel/assets/alpine-cobalt.erofs"
        )

        // 1. Interrupted download persists strong ETag in `.part.etag`
        let interruptedTransport = MockRootfsDownloadTransport(
            assetPayload: v1Payload,
            assetETag: "\"etag-v1\"",
            chunkSize: 16_000,
            throwAfterChunkIndex: 1,
            thrownError: CancellationError()
        )
        let downloader1 = UnkernelRootfsDownloader(transport: interruptedTransport)
        do {
            _ = try await downloader1.downloadImage(v1Image, apiBaseURL: apiBaseURL, apiKey: apiKey, destinationDir: dir) { _ in }
            Issue.record("Expected CancellationError")
        } catch is CancellationError {}

        let partURL = dir.appendingPathComponent("alpine-cobalt.erofs.part")
        let etagURL = UnkernelRootfsDownloader.partETagURL(forPartAt: partURL)
        #expect(FileManager.default.fileExists(atPath: etagURL.path))
        let savedETag = try String(contentsOf: etagURL, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(savedETag == "\"etag-v1\"")

        // 2. Resume with matching ETag sends `If-Range: "etag-v1"` and receives 206;
        //    here server has rotated to `"etag-v2"` so `If-Range` mismatches and server returns 200 full v2Payload.
        let v2Image = UnkernelRemoteImage(
            name: "alpine-cobalt.erofs",
            profile: .full,
            bytes: Int64(v2Payload.count),
            sha256: v2Sha,
            url: "/unkernel/assets/alpine-cobalt.erofs"
        )
        let rotatedTransport = MockRootfsDownloadTransport(
            assetPayload: v2Payload,
            assetETag: "\"etag-v2\"",
            chunkSize: 16_000
        )
        let downloader2 = UnkernelRootfsDownloader(transport: rotatedTransport)
        let installed = try await downloader2.downloadImage(v2Image, apiBaseURL: apiBaseURL, apiKey: apiKey, destinationDir: dir) { _ in }

        let resumeReq = try #require(rotatedTransport.recordedRequests.first)
        #expect(resumeReq.value(forHTTPHeaderField: "Range") == "bytes=16000-")
        #expect(resumeReq.value(forHTTPHeaderField: "If-Range") == "\"etag-v1\"")
        #expect(try Data(contentsOf: installed) == v2Payload)
        #expect(!FileManager.default.fileExists(atPath: etagURL.path))
    }

    @Test func precompletedPartSkipsDuplicateVerifyPassAndManifestUses304ETagCache() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let payload = Data((0..<32_000).map { UInt8(($0 * 5) & 0xFF) })
        let expectedSha = sha256Hex(payload)
        let partURL = dir.appendingPathComponent("alpine-workbench.erofs.part")
        try payload.write(to: partURL)

        let image = UnkernelRemoteImage(
            name: "alpine-workbench.erofs",
            profile: .workbench,
            bytes: Int64(payload.count),
            sha256: expectedSha,
            url: "/unkernel/assets/alpine-workbench.erofs"
        )

        let manifestJSON = """
        {"version":"2026.12.5","images":[{"name":"alpine-workbench.erofs","profile":"workbench","bytes":\(payload.count),"sha256":"\(expectedSha)","url":"/unkernel/assets/alpine-workbench.erofs"}]}
        """
        let transport = MockRootfsDownloadTransport(
            manifestData: Data(manifestJSON.utf8),
            manifestETag: "\"manifest-v5\"",
            assetPayload: payload
        )
        let downloader = UnkernelRootfsDownloader(transport: transport)

        // 1. Pre-completed `.part` runs `.verifying` exactly ONCE and performs zero network requests
        let verifyingCount = Mutex<Int>(0)
        let installed = try await downloader.downloadImage(
            image,
            apiBaseURL: apiBaseURL,
            apiKey: apiKey,
            destinationDir: dir
        ) { state in
            if state.phase == .verifying {
                verifyingCount.withLock { $0 += 1 }
            }
        }
        #expect(try Data(contentsOf: installed) == payload)
        #expect(verifyingCount.withLock { $0 } == 1)
        #expect(transport.recordedRequests.isEmpty)

        // 2. Manifest fetch caches ETag and sends `If-None-Match` -> HTTP 304 returns cached manifest
        let m1 = try await downloader.fetchManifest(apiBaseURL: apiBaseURL, apiKey: apiKey)
        let m2 = try await downloader.fetchManifest(apiBaseURL: apiBaseURL, apiKey: apiKey)
        #expect(m1 == m2)
        #expect(m1.version == "2026.12.5")
        let reqs = transport.recordedRequests
        #expect(reqs.count == 2)
        #expect(reqs[0].value(forHTTPHeaderField: "If-None-Match") == nil)
        #expect(reqs[1].value(forHTTPHeaderField: "If-None-Match") == "\"manifest-v5\"")
    }

    @Test func realCFNetworkLoopbackHandlesBackpressureAboveFourMiB() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        // 5 MiB payload exercises `StreamTaskDelegate` high-water suspend (>= 4 MiB) and low-water resume (<= 1 MiB)
        let totalCount = 5 * 1024 * 1024
        var rawBytes = [UInt8](repeating: 0, count: totalCount)
        for i in 0..<totalCount {
            rawBytes[i] = UInt8((i &* 17 &+ 3) & 0xFF)
        }
        let payload = Data(rawBytes)
        let expectedSha = sha256Hex(payload)

        let server = try LoopbackRootfsTestServer(payload: payload)
        let port = try await server.start()
        defer { server.stop() }

        let baseURL = try #require(URL(string: "http://127.0.0.1:\(port)"))
        let image = UnkernelRemoteImage(
            name: "alpine-cobalt.erofs",
            profile: .full,
            bytes: Int64(payload.count),
            sha256: expectedSha,
            url: "/unkernel/assets/alpine-cobalt.erofs"
        )

        let downloader = UnkernelRootfsDownloader()
        let installed = try await downloader.downloadImage(
            image,
            apiBaseURL: baseURL,
            apiKey: apiKey,
            destinationDir: dir
        ) { _ in }
        #expect(try Data(contentsOf: installed) == payload)
        #expect(UnkernelRootfsDownloader.readSidecarSHA256(forImageAt: installed) == expectedSha)
    }
}

// MARK: - Real Loopback HTTP Server (CFNetwork End-to-End Test)

private final class LoopbackRootfsTestServer: @unchecked Sendable {
    private let payload: Data
    private let queue = DispatchQueue(label: "com.capybaraharmony.cobalt.test.rootfs-loopback")
    private var listener: NWListener?

    init(payload: Data) throws {
        self.payload = payload
    }

    func start() async throws -> UInt16 {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let params = NWParameters(tls: nil, tcp: tcp)
        params.allowLocalEndpointReuse = true
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)

        let nwListener = try NWListener(using: params)
        self.listener = nwListener

        return try await withCheckedThrowingContinuation { cont in
            let resumed = Mutex<Bool>(false)
            nwListener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    let already = resumed.withLock { v in let o = v; v = true; return o }
                    guard !already else { return }
                    if let p = nwListener.port?.rawValue, p > 0 {
                        cont.resume(returning: p)
                    } else {
                        cont.resume(throwing: URLError(.cannotOpenFile))
                    }
                case let .failed(error):
                    let already = resumed.withLock { v in let o = v; v = true; return o }
                    guard !already else { return }
                    cont.resume(throwing: error)
                default:
                    break
                }
            }
            nwListener.newConnectionHandler = { [payload, queue] conn in
                Self.handle(connection: conn, payload: payload, queue: queue)
            }
            nwListener.start(queue: queue)
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
    }

    private static func handle(connection: NWConnection, payload: Data, queue: DispatchQueue) {
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { data, _, _, _ in
            guard let data, let text = String(data: data, encoding: .utf8) else {
                connection.cancel()
                return
            }
            var startOffset = 0
            var statusLine = "HTTP/1.1 200 OK"
            var extraHeader = ""
            for line in text.components(separatedBy: "\r\n") {
                if line.lowercased().hasPrefix("range:") {
                    let val = line.dropFirst(6).trimmingCharacters(in: .whitespaces)
                    if val.lowercased().hasPrefix("bytes="),
                       let startStr = val.dropFirst(6).split(separator: "-").first,
                       let parsed = Int(startStr),
                       parsed >= 0, parsed < payload.count
                    {
                        startOffset = parsed
                        statusLine = "HTTP/1.1 206 Partial Content"
                        extraHeader = "Content-Range: bytes \(startOffset)-\(payload.count - 1)/\(payload.count)\r\n"
                    }
                }
            }
            let slice = payload.subdata(in: startOffset..<payload.count)
            let head = "\(statusLine)\r\nContent-Type: application/octet-stream\r\n\(extraHeader)Content-Length: \(slice.count)\r\nConnection: close\r\n\r\n"
            var out = Data(head.utf8)
            out.append(slice)
            connection.send(content: out, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
                connection.cancel()
            })
        }
    }
}

// MARK: - Mock Streaming Transport

private final class MockRootfsDownloadTransport: UnkernelDownloadTransport, Sendable {
    private let manifestData: Data
    private let manifestStatus: Int
    private let manifestETag: String?
    private let assetPayload: Data
    private let assetETag: String?
    private let chunkSize: Int
    private let throwAfterChunkIndex: Int?
    private let thrownError: (any Error)?
    private let requests = Mutex<[URLRequest]>([])

    init(
        manifestData: Data = Data(),
        manifestStatus: Int = 200,
        manifestETag: String? = nil,
        assetPayload: Data = Data(),
        assetETag: String? = nil,
        chunkSize: Int = 4096,
        throwAfterChunkIndex: Int? = nil,
        thrownError: (any Error)? = nil
    ) {
        self.manifestData = manifestData
        self.manifestStatus = manifestStatus
        self.manifestETag = manifestETag
        self.assetPayload = assetPayload
        self.assetETag = assetETag
        self.chunkSize = max(1, chunkSize)
        self.throwAfterChunkIndex = throwAfterChunkIndex
        self.thrownError = thrownError
    }

    var recordedRequests: [URLRequest] {
        requests.withLock { $0 }
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        requests.withLock { $0.append(request) }
        let url = request.url ?? URL(string: "https://api.example.test/unkernel/manifest")!
        if let manifestETag,
           request.value(forHTTPHeaderField: "If-None-Match") == manifestETag
        {
            let http = HTTPURLResponse(
                url: url,
                statusCode: 304,
                httpVersion: "HTTP/1.1",
                headerFields: ["ETag": manifestETag]
            )!
            return (Data(), http)
        }
        var headerFields = ["Content-Type": "application/json"]
        if let manifestETag {
            headerFields["ETag"] = manifestETag
        }
        let http = HTTPURLResponse(
            url: url,
            statusCode: manifestStatus,
            httpVersion: "HTTP/1.1",
            headerFields: headerFields
        )!
        return (manifestData, http)
    }

    func stream(for request: URLRequest) async throws -> UnkernelDownloadStreamResponse {
        requests.withLock { $0.append(request) }

        var startOffset = 0
        var status = 200
        var headers: [String: String] = ["content-type": "application/octet-stream"]
        if let assetETag {
            headers["etag"] = assetETag
        }

        let ifRangeMatches: Bool
        if let ifRange = request.value(forHTTPHeaderField: "If-Range"), let assetETag {
            ifRangeMatches = (ifRange == assetETag)
        } else {
            ifRangeMatches = true
        }

        if ifRangeMatches,
           let range = request.value(forHTTPHeaderField: "Range"),
           range.lowercased().hasPrefix("bytes=")
        {
            let spec = range.dropFirst(6)
            let startStr = spec.split(separator: "-", omittingEmptySubsequences: false).first.map(String.init) ?? "0"
            if let parsed = Int(startStr), parsed >= 0, parsed < assetPayload.count {
                startOffset = parsed
                status = 206
                headers["content-range"] = "bytes \(startOffset)-\(assetPayload.count - 1)/\(assetPayload.count)"
            } else {
                let empty = AsyncThrowingStream<Data, Error> { $0.finish() }
                return UnkernelDownloadStreamResponse(statusCode: 416, headers: headers, body: empty)
            }
        }

        let slice = assetPayload.subdata(in: startOffset..<assetPayload.count)
        headers["content-length"] = String(slice.count)

        let chunkLen = chunkSize
        let failAt = throwAfterChunkIndex
        let failErr = thrownError

        let body = AsyncThrowingStream<Data, Error> { continuation in
            var offset = 0
            var chunkIndex = 0
            while offset < slice.count {
                if let failAt, chunkIndex >= failAt {
                    continuation.finish(throwing: failErr ?? CancellationError())
                    return
                }
                let end = min(slice.count, offset + chunkLen)
                continuation.yield(slice.subdata(in: offset..<end))
                offset = end
                chunkIndex += 1
            }
            continuation.finish()
        }

        return UnkernelDownloadStreamResponse(statusCode: status, headers: headers, body: body)
    }
}
