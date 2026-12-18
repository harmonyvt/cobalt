import Foundation
import Synchronization

public extension UnkernelService {
    /// Local Cobalt download API service running inside the guest VM on port 9000.
    static let cobalt = UnkernelService(rawValue: "cobalt")
}

/// Hybrid `CobaltClient` that routes downloads, local studio sessions, media probing, and local EBU R128 audio
/// leveling to the on-device `UnkernelEngine` Linux VM while seamlessly falling back to and publishing through
/// the remote Cloudflare `CobaltClient`.
///
/// Routing summary:
/// - `.cloud` mode (or unsupported device): 100% zero-overhead passthrough to `remote` (0 calls to `engine`).
/// - `.hybrid` mode: merges `localKernel = true` into `capabilities()`, routes `resolve` and local-file audio
///   leveling through `engine` with automatic `remote` fallback, and forwards studio/Tier 2/Tier 3 calls to `remote`.
/// - `.unkernel` mode: advertises local `studio`, `ytdlp`, `audioLeveling`, `directLinks`, and `localKernel` even
///   when offline; routes `resolve`, non-gallery `createStudio` (`"local-<uuid>"` sessions backed by `/mnt/io`),
///   local `download`, and local audio leveling through `engine`, with Tier 2 `publish` / `upload` / `library`
///   and Tier 3 (`shareSets`, `stage`, `chat`, `swarms`, `mcpSettings`, `account*`, `editor`, `booru`, `7tv`)
///   forwarded to `remote`.
public final class HybridCobaltClient: CobaltClient, EditorClient, RemoteFileRequests, ChatLiveClient, BooruClient,
    SevenTvClient, TwitchSessionClient, TwitchFavoritesClient, CutoutClient, ImageCropClient, RmbgClient, Sendable
{
    public static let localSessionPrefix = "local-"
    public static let cobaltPort: UInt16 = 9000
    public static let helperPort: UInt16 = 9100
    public static let ytdlpPort: UInt16 = 9300

    public let remote: any CobaltClient
    public let engine: UnkernelEngine
    public let modeProvider: @Sendable () -> ComputeEngineMode

    private let urlSession: URLSession
    private let localSessions: LocalSessionRegistry
    private let localSessionURLs = Mutex<[String: URL]>([:])
    private let latestRouteReceipt = Mutex<ComputeRouteReceipt?>(nil)
    private let onRouteReceipt: (@Sendable (ComputeRouteReceipt) -> Void)?

    public init(
        remote: any CobaltClient,
        engine: UnkernelEngine,
        modeProvider: @escaping @Sendable () -> ComputeEngineMode,
        urlSession: URLSession = .shared,
        onRouteReceipt: (@Sendable (ComputeRouteReceipt) -> Void)? = nil
    ) {
        self.remote = remote
        self.engine = engine
        self.modeProvider = modeProvider
        self.urlSession = urlSession
        self.localSessions = LocalSessionRegistry()
        self.onRouteReceipt = onRouteReceipt
    }

    /// Most recent honest Capture execution route receipt recorded by this client.
    public var lastRouteReceipt: ComputeRouteReceipt? {
        latestRouteReceipt.withLock { $0 }
    }

    /// Underlying `HTTPCobaltClient` when `remote` is live HTTP (used by `LibrarySync`).
    public var httpRemote: HTTPCobaltClient? { remote as? HTTPCobaltClient }

    public var baseURL: URL { remote.baseURL }

    public static func isLocalSessionID(_ id: String) -> Bool {
        id.hasPrefix(localSessionPrefix)
    }

    // MARK: - Capabilities

    public func capabilities() async -> Capabilities {
        let mode = modeProvider()
        guard mode != .cloud else {
            return await remote.capabilities()
        }

        let snap = await engine.currentSnapshot()
        guard snap.isSupported, snap.state != .unsupported else {
            return await remote.capabilities()
        }

        var caps = await remote.capabilities()
        caps.localKernel = true
        if mode == .unkernel {
            caps.studio = true
            caps.ytdlp = true
            caps.audioLeveling = true
            caps.directLinks = true
        }
        return caps
    }

    // MARK: - Resolve

    public func resolve(_ link: URL) async throws -> CobaltResult {
        let startedAt = ContinuousClock.now
        let mode = modeProvider()
        guard mode != .cloud else {
            do {
                let result = try await remote.resolve(link)
                await recordRoute(origin: .cloudDirect, link: link, startedAt: startedAt)
                emitComputeRoute(op: "resolve", mode: mode, route: .cloudDirect, service: "cloud", startedAt: startedAt, ok: true)
                return result
            } catch {
                emitComputeRoute(op: "resolve", mode: mode, route: .cloudDirect, service: "cloud", startedAt: startedAt, ok: false, error: error)
                throw error
            }
        }

        let snap = await engine.currentSnapshot()
        guard Self.canAttemptLocalExecution(snap) else {
            let reasonCode = Self.telemetryUnavailableReason(for: snap)
            do {
                let result = try await remote.resolve(link)
                await recordRoute(
                    origin: .cloudFallback,
                    link: link,
                    startedAt: startedAt,
                    fallbackReason: Self.unavailableReason(for: snap)
                )
                emitComputeRoute(
                    op: "resolve",
                    mode: mode,
                    route: .cloudFallback,
                    service: "cloud",
                    startedAt: startedAt,
                    ok: true,
                    fallbackReason: reasonCode
                )
                return result
            } catch {
                emitComputeRoute(
                    op: "resolve",
                    mode: mode,
                    route: .cloudFallback,
                    service: "cloud",
                    startedAt: startedAt,
                    ok: false,
                    fallbackReason: reasonCode,
                    error: error
                )
                throw error
            }
        }

        let needsBoot = !snap.state.isReady
        if needsBoot, !(await engine.hasInstalledImage()) {
            let reason = "rootfs image not installed"
            let reasonCode = "image_not_installed"
            do {
                let result = try await remote.resolve(link)
                await recordRoute(
                    origin: .cloudFallback,
                    link: link,
                    startedAt: startedAt,
                    fallbackReason: reason
                )
                emitComputeRoute(
                    op: "resolve",
                    mode: mode,
                    route: .cloudFallback,
                    service: "cloud",
                    startedAt: startedAt,
                    ok: true,
                    fallbackReason: reasonCode
                )
                return result
            } catch {
                emitComputeRoute(
                    op: "resolve",
                    mode: mode,
                    route: .cloudFallback,
                    service: "cloud",
                    startedAt: startedAt,
                    ok: false,
                    fallbackReason: reasonCode,
                    error: error
                )
                throw error
            }
        }
        do {
            let result = try await localResolve(link, needsBoot: needsBoot)
            await recordRoute(origin: .localResidential, link: link, startedAt: startedAt)
            emitComputeRoute(op: "resolve", mode: mode, route: .localResidential, service: "cobalt", startedAt: startedAt, ok: true)
            return result
        } catch let localError {
            if needsBoot {
                await engine.setBootingForCapture(false)
            }
            let reasonCode = UnkernelTelemetry.errorCode(localError)
            do {
                let result = try await remote.resolve(link)
                await recordRoute(
                    origin: .cloudFallback,
                    link: link,
                    startedAt: startedAt,
                    fallbackReason: Self.fallbackReason(for: localError)
                )
                emitComputeRoute(
                    op: "resolve",
                    mode: mode,
                    route: .cloudFallback,
                    service: "cloud",
                    startedAt: startedAt,
                    ok: true,
                    fallbackReason: reasonCode
                )
                return result
            } catch {
                emitComputeRoute(
                    op: "resolve",
                    mode: mode,
                    route: .cloudFallback,
                    service: "cloud",
                    startedAt: startedAt,
                    ok: false,
                    fallbackReason: reasonCode,
                    error: error
                )
                throw error
            }
        }
    }

    private func localResolve(_ link: URL, needsBoot: Bool) async throws -> CobaltResult {
        if needsBoot {
            await engine.setBootingForCapture(true)
        }
        do {
            try await engine.ensureService(.cobalt)
        } catch {
            if needsBoot {
                await engine.setBootingForCapture(false)
            }
            throw error
        }
        if needsBoot {
            await engine.setBootingForCapture(false)
        }
        let payload = try JSONSerialization.data(withJSONObject: ["url": link.absoluteString])
        let response = try await engine.guestFetch(
            port: Self.cobaltPort,
            method: "POST",
            path: "/",
            headers: [
                "Accept": "application/json",
                "Content-Type": "application/json",
            ],
            body: payload,
            timeoutMs: 30_000,
            caller: .cobalt
        )
        guard (200..<300).contains(response.status) else {
            throw CobaltError.invalidResponse(httpStatus: response.status)
        }
        let wire = try CobaltJSON.decoder().decode(LocalResolveWire.self, from: response.body)
        switch wire.status {
        case "tunnel", "redirect":
            guard let urlString = wire.url, !urlString.isEmpty else {
                throw CobaltError.invalidResponse(httpStatus: response.status)
            }
            if wire.status == "tunnel" || Self.isGuestLocalTunnel(urlString) {
                if let localURL = try await pullTunnelIntoIOIfLocal(urlString: urlString, filename: wire.filename) {
                    return .file(url: localURL, filename: wire.filename)
                }
            }
            guard let parsed = URL(string: urlString) else {
                throw CobaltError.invalidResponse(httpStatus: response.status)
            }
            return .file(url: parsed, filename: wire.filename)

        case "picker":
            let items = (wire.picker ?? []).enumerated().compactMap { index, p -> PickerItem? in
                guard let url = URL(string: p.url) else { return nil }
                return PickerItem(
                    id: index,
                    type: p.type.flatMap(MediaType.init(rawValue:)) ?? .photo,
                    url: url,
                    thumb: p.thumb.flatMap(URL.init(string:))
                )
            }
            return .picker(items: items, audio: wire.audio.flatMap(URL.init(string:)))

        case "local-processing":
            return .localProcessing

        case "error":
            throw CobaltError.api(code: wire.error?.code ?? "error.api.generic", httpStatus: response.status)

        default:
            throw CobaltError.invalidResponse(httpStatus: response.status)
        }
    }

    /// Pulls a guest-local `/tunnel` URL (relative or `127.0.0.1` / `localhost`) into `/mnt/io/resolve/<uuid>/<name>`
    /// and returns the host `file://` URL. Returns `nil` for external `https://` URLs so callers keep them intact.
    private func pullTunnelIntoIOIfLocal(urlString: String, filename: String?) async throws -> URL? {
        guard let target = Self.guestTunnelTarget(urlString) else { return nil }
        let startedAt = ContinuousClock.now
        let mode = modeProvider()
        do {
            let fetched = try await engine.guestFetch(
                port: target.port,
                method: "GET",
                path: target.path,
                headers: ["Accept": "*/*"],
                body: nil,
                timeoutMs: 60_000,
                caller: .cobalt
            )
            guard (200..<300).contains(fetched.status), !fetched.body.isEmpty else {
                throw CobaltError.invalidResponse(httpStatus: fetched.status)
            }
            let safeName = Self.sanitizeFilename(filename ?? "media.mp4")
            let virtualPath = "/resolve/\(UUID().uuidString.lowercased())/\(safeName)"
            _ = try await engine.writeFile(path: virtualPath, data: fetched.body)
            let localURL = try engine.nineP.resolveJailedURL(mount: .io, for: virtualPath)
            emitComputeRoute(
                op: "tunnel_pull",
                mode: mode,
                route: .localResidential,
                service: "cobalt",
                startedAt: startedAt,
                ok: true,
                bytes: Int64(fetched.body.count)
            )
            return localURL
        } catch {
            emitComputeRoute(
                op: "tunnel_pull",
                mode: mode,
                route: .localResidential,
                service: "cobalt",
                startedAt: startedAt,
                ok: false,
                error: error
            )
            throw error
        }
    }

    // MARK: - Studio Sessions (Local in `.unkernel` mode, Remote otherwise)

    private enum StudioRouteDecision {
        case local
        case cloudDirect
        case cloudFallback(reason: String, telemetryCode: String)
    }

    public func createStudio(link: URL) async throws -> StudioCreated {
        let startedAt = ContinuousClock.now
        let mode = modeProvider()
        switch await evaluateStudioRoute(options: StudioCreateOptions()) {
        case .local:
            let created = await startLocalStudio(url: link, options: StudioCreateOptions())
            await recordRoute(origin: .localResidential, link: link, startedAt: startedAt)
            return created
        case .cloudDirect:
            do {
                let created = try await remote.createStudio(link: link)
                await recordRoute(origin: .cloudDirect, link: link, startedAt: startedAt)
                emitComputeRoute(op: "studio_session", mode: mode, route: .cloudDirect, service: "cloud", startedAt: startedAt, ok: true)
                return created
            } catch {
                emitComputeRoute(op: "studio_session", mode: mode, route: .cloudDirect, service: "cloud", startedAt: startedAt, ok: false, error: error)
                throw error
            }
        case let .cloudFallback(reason, telemetryCode):
            do {
                let created = try await remote.createStudio(link: link)
                await recordRoute(origin: .cloudFallback, link: link, startedAt: startedAt, fallbackReason: reason)
                emitComputeRoute(op: "studio_session", mode: mode, route: .cloudFallback, service: "cloud", startedAt: startedAt, ok: true, fallbackReason: telemetryCode)
                return created
            } catch {
                emitComputeRoute(op: "studio_session", mode: mode, route: .cloudFallback, service: "cloud", startedAt: startedAt, ok: false, fallbackReason: telemetryCode, error: error)
                throw error
            }
        }
    }

    public func createStudio(link: URL, public makePublic: Bool?) async throws -> StudioCreated {
        let startedAt = ContinuousClock.now
        let mode = modeProvider()
        let options = StudioCreateOptions(makePublic: makePublic)
        switch await evaluateStudioRoute(options: options) {
        case .local:
            let created = await startLocalStudio(url: link, options: options)
            await recordRoute(origin: .localResidential, link: link, startedAt: startedAt)
            return created
        case .cloudDirect:
            do {
                let created = try await remote.createStudio(link: link, public: makePublic)
                await recordRoute(origin: .cloudDirect, link: link, startedAt: startedAt)
                emitComputeRoute(op: "studio_session", mode: mode, route: .cloudDirect, service: "cloud", startedAt: startedAt, ok: true)
                return created
            } catch {
                emitComputeRoute(op: "studio_session", mode: mode, route: .cloudDirect, service: "cloud", startedAt: startedAt, ok: false, error: error)
                throw error
            }
        case let .cloudFallback(reason, telemetryCode):
            do {
                let created = try await remote.createStudio(link: link, public: makePublic)
                await recordRoute(origin: .cloudFallback, link: link, startedAt: startedAt, fallbackReason: reason)
                emitComputeRoute(op: "studio_session", mode: mode, route: .cloudFallback, service: "cloud", startedAt: startedAt, ok: true, fallbackReason: telemetryCode)
                return created
            } catch {
                emitComputeRoute(op: "studio_session", mode: mode, route: .cloudFallback, service: "cloud", startedAt: startedAt, ok: false, fallbackReason: telemetryCode, error: error)
                throw error
            }
        }
    }

    public func createStudio(link: URL, public makePublic: Bool?, queue: Bool, title: String?) async throws -> StudioCreated {
        let startedAt = ContinuousClock.now
        let mode = modeProvider()
        let options = StudioCreateOptions(makePublic: makePublic, queue: queue, title: title)
        switch await evaluateStudioRoute(options: options) {
        case .local:
            let created = await startLocalStudio(url: link, options: options)
            await recordRoute(origin: .localResidential, link: link, startedAt: startedAt)
            return created
        case .cloudDirect:
            do {
                let created = try await remote.createStudio(link: link, public: makePublic, queue: queue, title: title)
                await recordRoute(origin: .cloudDirect, link: link, startedAt: startedAt)
                emitComputeRoute(op: "studio_session", mode: mode, route: .cloudDirect, service: "cloud", startedAt: startedAt, ok: true)
                return created
            } catch {
                emitComputeRoute(op: "studio_session", mode: mode, route: .cloudDirect, service: "cloud", startedAt: startedAt, ok: false, error: error)
                throw error
            }
        case let .cloudFallback(reason, telemetryCode):
            do {
                let created = try await remote.createStudio(link: link, public: makePublic, queue: queue, title: title)
                await recordRoute(origin: .cloudFallback, link: link, startedAt: startedAt, fallbackReason: reason)
                emitComputeRoute(op: "studio_session", mode: mode, route: .cloudFallback, service: "cloud", startedAt: startedAt, ok: true, fallbackReason: telemetryCode)
                return created
            } catch {
                emitComputeRoute(op: "studio_session", mode: mode, route: .cloudFallback, service: "cloud", startedAt: startedAt, ok: false, fallbackReason: telemetryCode, error: error)
                throw error
            }
        }
    }

    public func createStudio(url: URL, options: StudioCreateOptions) async throws -> StudioCreated {
        let startedAt = ContinuousClock.now
        let mode = modeProvider()
        switch await evaluateStudioRoute(options: options) {
        case .local:
            let created = await startLocalStudio(url: url, options: options)
            await recordRoute(origin: .localResidential, link: url, startedAt: startedAt)
            return created
        case .cloudDirect:
            do {
                let created = try await remote.createStudio(url: url, options: options)
                await recordRoute(origin: .cloudDirect, link: url, startedAt: startedAt)
                emitComputeRoute(op: "studio_session", mode: mode, route: .cloudDirect, service: "cloud", startedAt: startedAt, ok: true)
                return created
            } catch {
                emitComputeRoute(op: "studio_session", mode: mode, route: .cloudDirect, service: "cloud", startedAt: startedAt, ok: false, error: error)
                throw error
            }
        case let .cloudFallback(reason, telemetryCode):
            do {
                let created = try await remote.createStudio(url: url, options: options)
                await recordRoute(origin: .cloudFallback, link: url, startedAt: startedAt, fallbackReason: reason)
                emitComputeRoute(op: "studio_session", mode: mode, route: .cloudFallback, service: "cloud", startedAt: startedAt, ok: true, fallbackReason: telemetryCode)
                return created
            } catch {
                emitComputeRoute(op: "studio_session", mode: mode, route: .cloudFallback, service: "cloud", startedAt: startedAt, ok: false, fallbackReason: telemetryCode, error: error)
                throw error
            }
        }
    }

    private func evaluateStudioRoute(options: StudioCreateOptions) async -> StudioRouteDecision {
        guard modeProvider() == .unkernel else { return .cloudDirect }
        // Multi-item galleries and chained cloud makes remain on the remote Cloudflare pipeline.
        guard options.items == nil, options.slideshow == nil, options.galleryImage == nil else {
            return .cloudDirect
        }
        let snap = await engine.currentSnapshot()
        guard Self.canAttemptLocalExecution(snap) else {
            return .cloudFallback(
                reason: Self.unavailableReason(for: snap),
                telemetryCode: Self.telemetryUnavailableReason(for: snap)
            )
        }
        if !snap.state.isReady {
            guard await engine.hasInstalledImage() else {
                return .cloudFallback(
                    reason: "rootfs image not installed",
                    telemetryCode: "image_not_installed"
                )
            }
        }
        return .local
    }

    private func startLocalStudio(url: URL, options: StudioCreateOptions) async -> StudioCreated {
        let sid = "\(Self.localSessionPrefix)\(UUID().uuidString.lowercased())"
        let now = Date()
        let initialVirtualPath = "/studio/\(sid)/source.mp4"
        let initialHostURL = (try? engine.nineP.resolveJailedURL(mount: .io, for: initialVirtualPath))
            ?? engine.nineP.ioRootURL.appendingPathComponent("studio/\(sid)/source.mp4")

        localSessionURLs.withLock { $0[sid] = initialHostURL }

        let initialEngine: SaveEngine = options.engine == "ytdlp" ? .ytdlp : .cobalt
        let initialRecord = LocalStudioRecord(
            id: sid,
            status: .saving,
            link: url.absoluteString,
            service: LinkInfo(url)?.service,
            title: options.title,
            duration: nil,
            width: nil,
            height: nil,
            bytes: nil,
            createdAt: now,
            expiresAt: now.addingTimeInterval(7 * 86_400),
            errorCode: nil,
            step: .fetching,
            stepBytes: nil,
            stepTotal: nil,
            waking: false,
            engine: initialEngine,
            fallbackFrom: nil,
            fallbackCode: nil,
            localFileURL: initialHostURL,
            virtualPath: initialVirtualPath,
            filename: "source.mp4",
            contentType: "video/mp4"
        )
        await localSessions.insert(initialRecord)

        let worker = Task<Void, Never> { [weak self] in
            guard let self else { return }
            await self.runLocalStudioPipeline(sessionID: sid, url: url, options: options)
        }
        await localSessions.attachTask(worker, for: sid)

        return StudioCreated(id: sid, pageURL: nil, queued: false, queueAhead: nil, make: nil)
    }

    private func runLocalStudioPipeline(sessionID sid: String, url: URL, options: StudioCreateOptions) async {
        let startedAt = ContinuousClock.now
        let mode = modeProvider()
        let needsBoot = !(await engine.currentSnapshot().state.isReady)
        if needsBoot {
            await engine.setBootingForCapture(true)
        }
        defer {
            if needsBoot {
                Task { [engine] in
                    await engine.setBootingForCapture(false)
                }
            }
        }
        do {
            try Task.checkCancellation()
            let fetched = try await fetchMediaIntoIO(sessionID: sid, url: url, preferredEngine: options.engine)
            if needsBoot {
                await engine.setBootingForCapture(false)
            }
            try Task.checkCancellation()

            await localSessions.update(id: sid) { record in
                record.step = .reading
                record.bytes = fetched.bytes
                record.stepBytes = fetched.bytes
                record.stepTotal = fetched.bytes
                record.localFileURL = fetched.hostURL
                record.virtualPath = fetched.virtualPath
                record.filename = fetched.filename
                record.contentType = fetched.contentType
                record.engine = fetched.usedEngine
                record.fallbackFrom = fetched.fallbackFrom
                record.fallbackCode = fetched.fallbackCode
            }
            localSessionURLs.withLock { $0[sid] = fetched.hostURL }

            let probed = await probeLocalMedia(virtualPath: fetched.virtualPath, existing: fetched.probe)
            try Task.checkCancellation()

            let finalBytes = probed.bytes ?? fetched.bytes
            await localSessions.update(id: sid) { record in
                record.status = .ready
                record.step = nil
                record.waking = false
                record.title = options.title ?? probed.title ?? fetched.title ?? fetched.filename
                record.duration = probed.duration ?? fetched.probe?.duration
                record.width = probed.width ?? fetched.probe?.width
                record.height = probed.height ?? fetched.probe?.height
                record.bytes = finalBytes
                record.localFileURL = fetched.hostURL
                record.virtualPath = fetched.virtualPath
                record.filename = fetched.filename
                record.contentType = fetched.contentType
                record.errorCode = nil
            }
            emitComputeRoute(
                op: "studio_session",
                mode: mode,
                route: .localResidential,
                service: fetched.usedEngine == .ytdlp ? "ytdlp" : "cobalt",
                startedAt: startedAt,
                ok: true,
                bytes: finalBytes
            )
        } catch is CancellationError {
            await localSessions.update(id: sid) { record in
                record.status = .error
                record.step = nil
                record.errorCode = "error.studio.cancelled"
            }
            emitComputeRoute(
                op: "studio_session",
                mode: mode,
                route: .localResidential,
                service: options.engine == "ytdlp" ? "ytdlp" : "cobalt",
                startedAt: startedAt,
                ok: false,
                error: CancellationError()
            )
        } catch let cobaltErr as CobaltError {
            let code: String
            if case let .api(apiCode, _) = cobaltErr {
                code = apiCode
            } else {
                code = "error.api.fetch.empty"
            }
            await localSessions.update(id: sid) { record in
                record.status = .error
                record.step = nil
                record.errorCode = code
            }
            emitComputeRoute(
                op: "studio_session",
                mode: mode,
                route: .localResidential,
                service: options.engine == "ytdlp" ? "ytdlp" : "cobalt",
                startedAt: startedAt,
                ok: false,
                error: cobaltErr
            )
        } catch {
            await localSessions.update(id: sid) { record in
                record.status = .error
                record.step = nil
                record.errorCode = "error.api.fetch.empty"
            }
            emitComputeRoute(
                op: "studio_session",
                mode: mode,
                route: .localResidential,
                service: options.engine == "ytdlp" ? "ytdlp" : "cobalt",
                startedAt: startedAt,
                ok: false,
                error: error
            )
        }
    }

    private func fetchMediaIntoIO(
        sessionID sid: String,
        url: URL,
        preferredEngine: String?
    ) async throws -> LocalFetchedMedia {
        if preferredEngine == "ytdlp" {
            return try await fetchWithLocalYtdlp(sessionID: sid, url: url, fallbackFrom: nil, fallbackCode: nil)
        }

        do {
            return try await fetchWithLocalCobalt(sessionID: sid, url: url)
        } catch let cobaltErr {
            let code: String
            if case let CobaltError.api(apiCode, _) = cobaltErr {
                code = apiCode
            } else {
                code = "error.api.fetch.empty"
            }
            let fallbackStart = ContinuousClock.now
            let mode = modeProvider()
            let fallbackReason = UnkernelTelemetry.errorCode(cobaltErr)
            do {
                let fetched = try await fetchWithLocalYtdlp(
                    sessionID: sid,
                    url: url,
                    fallbackFrom: .cobalt,
                    fallbackCode: code
                )
                emitComputeRoute(
                    op: "ytdlp_fallback",
                    mode: mode,
                    route: .localResidential,
                    service: "ytdlp",
                    startedAt: fallbackStart,
                    ok: true,
                    bytes: fetched.bytes,
                    fallbackReason: fallbackReason
                )
                return fetched
            } catch {
                emitComputeRoute(
                    op: "ytdlp_fallback",
                    mode: mode,
                    route: .localResidential,
                    service: "ytdlp",
                    startedAt: fallbackStart,
                    ok: false,
                    fallbackReason: fallbackReason,
                    error: error
                )
                throw error
            }
        }
    }

    private func fetchWithLocalCobalt(sessionID sid: String, url: URL) async throws -> LocalFetchedMedia {
        try await engine.ensureService(.cobalt)
        let payload = try JSONSerialization.data(withJSONObject: ["url": url.absoluteString])
        let resp = try await engine.guestFetch(
            port: Self.cobaltPort,
            method: "POST",
            path: "/",
            headers: [
                "Accept": "application/json",
                "Content-Type": "application/json",
            ],
            body: payload,
            timeoutMs: 45_000,
            caller: .cobalt
        )
        guard (200..<300).contains(resp.status) else {
            throw CobaltError.invalidResponse(httpStatus: resp.status)
        }
        let wire = try CobaltJSON.decoder().decode(LocalResolveWire.self, from: resp.body)
        if wire.status == "error" {
            throw CobaltError.api(code: wire.error?.code ?? "error.api.fetch.empty", httpStatus: resp.status)
        }
        guard wire.status == "tunnel" || wire.status == "redirect",
              let urlString = wire.url, !urlString.isEmpty
        else {
            throw CobaltError.api(code: "error.api.fetch.empty", httpStatus: resp.status)
        }

        let safeName = Self.sanitizeFilename(wire.filename ?? "source.mp4")
        let virtualPath = "/studio/\(sid)/\(safeName)"
        let data: Data
        let contentType: String

        if let target = Self.guestTunnelTarget(urlString) {
            let fileResp = try await engine.guestFetch(
                port: target.port,
                method: "GET",
                path: target.path,
                headers: ["Accept": "*/*"],
                body: nil,
                timeoutMs: 90_000,
                caller: .cobalt
            )
            guard (200..<300).contains(fileResp.status), !fileResp.body.isEmpty else {
                throw CobaltError.invalidResponse(httpStatus: fileResp.status)
            }
            data = fileResp.body
            contentType = Self.headerValue("content-type", in: fileResp.headers) ?? Self.inferContentType(for: safeName)
        } else if let remoteURL = URL(string: urlString), remoteURL.isFileURL {
            let fileData = try await Self.readHostFileOffMain(remoteURL)
            data = fileData
            contentType = Self.inferContentType(for: safeName)
        } else if let remoteURL = URL(string: urlString) {
            let (downloaded, httpResp) = try await urlSession.data(from: remoteURL)
            if let http = httpResp as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                throw CobaltError.invalidResponse(httpStatus: http.statusCode)
            }
            data = downloaded
            let ct = (httpResp as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Type")
            contentType = ct ?? Self.inferContentType(for: safeName)
        } else {
            throw CobaltError.invalidResponse(httpStatus: resp.status)
        }

        let writeResp = try await engine.writeFile(path: virtualPath, data: data)
        let hostURL = try engine.nineP.resolveJailedURL(mount: .io, for: virtualPath)
        return LocalFetchedMedia(
            hostURL: hostURL,
            virtualPath: virtualPath,
            filename: safeName,
            contentType: contentType,
            bytes: writeResp.size,
            title: wire.filename,
            probe: nil,
            usedEngine: .cobalt,
            fallbackFrom: nil,
            fallbackCode: nil
        )
    }

    private func fetchWithLocalYtdlp(
        sessionID sid: String,
        url: URL,
        fallbackFrom: SaveEngine?,
        fallbackCode: String?
    ) async throws -> LocalFetchedMedia {
        try await engine.ensureService(.ytdlp)
        let guestDir = "/mnt/io/studio/\(sid)"
        let payload = try JSONSerialization.data(withJSONObject: [
            "url": url.absoluteString,
            "output_dir": guestDir,
        ])
        let resp = try await engine.guestFetch(
            port: Self.ytdlpPort,
            method: "POST",
            path: "/download",
            headers: [
                "Accept": "application/json",
                "Content-Type": "application/json",
            ],
            body: payload,
            timeoutMs: 120_000,
            caller: .ytdlp
        )
        guard (200..<300).contains(resp.status) else {
            throw CobaltError.invalidResponse(httpStatus: resp.status)
        }

        if let wire = try? CobaltJSON.decoder().decode(LocalYtdlpWire.self, from: resp.body),
           wire.filename != nil || wire.path != nil || wire.dataBase64 != nil
        {
            let safeName = Self.sanitizeFilename(wire.filename ?? wire.path.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "source.mp4")
            let virtualPath: String
            if let guestPath = wire.path, guestPath.hasPrefix("/mnt/io/") {
                virtualPath = String(guestPath.dropFirst("/mnt/io".count))
            } else {
                virtualPath = "/studio/\(sid)/\(safeName)"
            }

            let bytes: Int64
            if let b64 = wire.dataBase64, let raw = Data(base64Encoded: b64) {
                let wr = try await engine.writeFile(path: virtualPath, data: raw)
                bytes = wr.size
            } else if let st = try? await engine.nineP.stat(mount: .io, virtualPath: virtualPath) {
                bytes = st.size
            } else {
                let wr = try await engine.writeFile(path: virtualPath, data: Data())
                bytes = wire.bytes ?? wr.size
            }

            let hostURL = try engine.nineP.resolveJailedURL(mount: .io, for: virtualPath)
            let probe = LocalMediaProbe(
                title: wire.title,
                duration: wire.duration,
                width: wire.width,
                height: wire.height,
                bytes: wire.bytes ?? bytes
            )
            return LocalFetchedMedia(
                hostURL: hostURL,
                virtualPath: virtualPath,
                filename: safeName,
                contentType: wire.contentType ?? Self.inferContentType(for: safeName),
                bytes: wire.bytes ?? bytes,
                title: wire.title ?? safeName,
                probe: probe,
                usedEngine: .ytdlp,
                fallbackFrom: fallbackFrom,
                fallbackCode: fallbackCode
            )
        }

        guard !resp.body.isEmpty else {
            throw CobaltError.api(code: "error.api.fetch.empty", httpStatus: resp.status)
        }
        let safeName = "source.mp4"
        let virtualPath = "/studio/\(sid)/\(safeName)"
        let wr = try await engine.writeFile(path: virtualPath, data: resp.body)
        let hostURL = try engine.nineP.resolveJailedURL(mount: .io, for: virtualPath)
        return LocalFetchedMedia(
            hostURL: hostURL,
            virtualPath: virtualPath,
            filename: safeName,
            contentType: Self.headerValue("content-type", in: resp.headers) ?? "video/mp4",
            bytes: wr.size,
            title: nil,
            probe: nil,
            usedEngine: .ytdlp,
            fallbackFrom: fallbackFrom,
            fallbackCode: fallbackCode
        )
    }

    private func probeLocalMedia(virtualPath: String, existing: LocalMediaProbe?) async -> LocalMediaProbe {
        let guestPath = "/mnt/io\(virtualPath.hasPrefix("/") ? virtualPath : "/\(virtualPath)")"

        // Fast path: local Helper :9100 POST /probe
        if let body = try? JSONSerialization.data(withJSONObject: ["path": guestPath]),
           let resp = try? await engine.guestFetch(
               port: Self.helperPort,
               method: "POST",
               path: "/probe",
               headers: [
                   "Accept": "application/json",
                   "Content-Type": "application/json",
               ],
               body: body,
               timeoutMs: 15_000,
               caller: .helper
           ),
           (200..<300).contains(resp.status),
           let probed = try? CobaltJSON.decoder().decode(LocalProbeWire.self, from: resp.body),
           probed.duration != nil || probed.width != nil || probed.height != nil || probed.bytes != nil || probed.title != nil
        {
            return LocalMediaProbe(
                title: probed.title ?? existing?.title,
                duration: probed.duration ?? existing?.duration,
                width: probed.width ?? existing?.width,
                height: probed.height ?? existing?.height,
                bytes: probed.bytes ?? existing?.bytes
            )
        }

        if let existing, existing.duration != nil || existing.width != nil || existing.height != nil {
            return existing
        }

        // Secondary path: ffprobe inside guest VM
        let escaped = guestPath.replacingOccurrences(of: "'", with: "'\\''")
        let cmd = "ffprobe -v quiet -print_format json -show_format -show_streams '\(escaped)'"
        if let exec = try? await engine.exec(cmd, timeoutMs: 15_000, caller: .helper, tool: "ffprobe"),
           exec.exitCode == 0,
           let data = exec.stdout.data(using: .utf8),
           let parsed = Self.parseFFProbe(data)
        {
            return LocalMediaProbe(
                title: parsed.title ?? existing?.title,
                duration: parsed.duration ?? existing?.duration,
                width: parsed.width ?? existing?.width,
                height: parsed.height ?? existing?.height,
                bytes: parsed.bytes ?? existing?.bytes
            )
        }

        return existing ?? LocalMediaProbe(title: nil, duration: nil, width: nil, height: nil, bytes: nil)
    }

    public func session(_ id: String, wait: Int) async throws -> StudioSession {
        if Self.isLocalSessionID(id) {
            return try await localSessions.session(id: id, wait: wait)
        }
        return try await remote.session(id, wait: wait)
    }

    public func sourceURL(session id: String) -> URL {
        if Self.isLocalSessionID(id) {
            if let recorded = localSessionURLs.withLock({ $0[id] }) {
                return recorded
            }
            return engine.nineP.ioRootURL.appendingPathComponent("studio/\(id)/source.mp4")
        }
        return remote.sourceURL(session: id)
    }

    public func download(
        _ file: RemoteFile,
        to destination: URL,
        progress: @escaping @Sendable (TransferProgress) -> Void
    ) async throws -> URL {
        let startedAt = ContinuousClock.now
        let mode = modeProvider()
        switch file {
        case .open(let url) where url.isFileURL:
            do {
                let (dest, bytes) = try await localSessions.copyLocalFileWithBytes(from: url, to: destination, progress: progress)
                emitComputeRoute(op: "remote_file", mode: mode, route: .localResidential, service: "helper", startedAt: startedAt, ok: true, bytes: bytes)
                return dest
            } catch {
                emitComputeRoute(op: "remote_file", mode: mode, route: .localResidential, service: "helper", startedAt: startedAt, ok: false, error: error)
                throw error
            }

        case .studioSource(let id) where Self.isLocalSessionID(id):
            do {
                guard let sourceFile = await localSessions.readyFileURL(for: id) else {
                    throw CobaltError.api(code: "error.studio.not_found", httpStatus: 404)
                }
                let (dest, bytes) = try await localSessions.copyLocalFileWithBytes(from: sourceFile, to: destination, progress: progress)
                emitComputeRoute(op: "remote_file", mode: mode, route: .localResidential, service: "helper", startedAt: startedAt, ok: true, bytes: bytes)
                return dest
            } catch {
                emitComputeRoute(op: "remote_file", mode: mode, route: .localResidential, service: "helper", startedAt: startedAt, ok: false, error: error)
                throw error
            }

        default:
            do {
                let dest = try await remote.download(file, to: destination, progress: progress)
                emitComputeRoute(op: "remote_file", mode: mode, route: .cloudDirect, service: "cloud", startedAt: startedAt, ok: true)
                return dest
            } catch {
                emitComputeRoute(op: "remote_file", mode: mode, route: .cloudDirect, service: "cloud", startedAt: startedAt, ok: false, error: error)
                throw error
            }
        }
    }

    // MARK: - Tier 2 Cloud Publish (Local -> Remote Upload + Publish)

    public func publish(session id: String) async throws -> HostedFile {
        if Self.isLocalSessionID(id) {
            guard let info = await localSessions.publishableFile(for: id) else {
                throw CobaltError.api(code: "error.studio.not_found", httpStatus: 404)
            }
            let uploaded = try await remote.upload(
                file: info.url,
                name: info.filename,
                contentType: info.contentType,
                public: true,
                progress: { _ in }
            )
            if let hostedURL = uploaded.item.url {
                return HostedFile(
                    url: hostedURL,
                    bytes: uploaded.item.bytes ?? info.bytes,
                    contentType: uploaded.item.contentType ?? info.contentType,
                    itemID: uploaded.item.id.isEmpty ? nil : uploaded.item.id
                )
            }
            if let remoteSessionID = uploaded.sessionID {
                return try await remote.publish(session: remoteSessionID)
            }
            if !uploaded.item.id.isEmpty {
                return try await remote.publish(item: uploaded.item.id)
            }
            throw CobaltError.invalidResponse(httpStatus: 0)
        }
        return try await remote.publish(session: id)
    }

    public func publish(item id: String) async throws -> HostedFile {
        try await remote.publish(item: id)
    }

    // MARK: - Audio Loudness Leveling (Local EBU R128 Fast Path)

    public func audioSettings() async throws -> AudioLevelSettings {
        try await remote.audioSettings()
    }

    public func updateAudioSettings(_ patch: AudioLevelSettingsPatch) async throws -> AudioLevelSettings {
        try await remote.updateAudioSettings(patch)
    }

    public func levelItemAudio(id: String, target: AudioTargetLufs?) async throws -> AudioLevelQueued {
        let startedAt = ContinuousClock.now
        let mode = modeProvider()
        guard mode != .cloud else {
            do {
                let res = try await remote.levelItemAudio(id: id, target: target)
                emitComputeRoute(op: "loudnorm", mode: mode, route: .cloudDirect, service: "cloud", startedAt: startedAt, ok: true)
                return res
            } catch {
                emitComputeRoute(op: "loudnorm", mode: mode, route: .cloudDirect, service: "cloud", startedAt: startedAt, ok: false, error: error)
                throw error
            }
        }

        let snap = await engine.currentSnapshot()
        guard Self.canAttemptLocalExecution(snap) else {
            let reasonCode = Self.telemetryUnavailableReason(for: snap)
            do {
                let res = try await remote.levelItemAudio(id: id, target: target)
                emitComputeRoute(op: "loudnorm", mode: mode, route: .cloudFallback, service: "cloud", startedAt: startedAt, ok: true, fallbackReason: reasonCode)
                return res
            } catch {
                emitComputeRoute(op: "loudnorm", mode: mode, route: .cloudFallback, service: "cloud", startedAt: startedAt, ok: false, fallbackReason: reasonCode, error: error)
                throw error
            }
        }

        var fallbackCode = "not_local_file"
        if let localGuestPath = await resolveLocalAudioGuestPath(for: id) {
            let chosenTarget = target ?? .lufs14
            if await runLocalLoudnessLeveling(guestPath: localGuestPath, itemID: id, target: chosenTarget) {
                emitComputeRoute(op: "loudnorm", mode: mode, route: .localResidential, service: "helper", startedAt: startedAt, ok: true)
                return AudioLevelQueued(state: .ready, target: chosenTarget, queued: false)
            }
            fallbackCode = "local_loudnorm_failed"
        }

        do {
            let res = try await remote.levelItemAudio(id: id, target: target)
            emitComputeRoute(op: "loudnorm", mode: mode, route: .cloudFallback, service: "cloud", startedAt: startedAt, ok: true, fallbackReason: fallbackCode)
            return res
        } catch {
            emitComputeRoute(op: "loudnorm", mode: mode, route: .cloudFallback, service: "cloud", startedAt: startedAt, ok: false, fallbackReason: fallbackCode, error: error)
            throw error
        }
    }

    private func resolveLocalAudioGuestPath(for id: String) async -> String? {
        if Self.isLocalSessionID(id), let virtualPath = await localSessions.virtualPath(for: id) {
            return "/mnt/io\(virtualPath.hasPrefix("/") ? virtualPath : "/\(virtualPath)")"
        }
        if let entries = try? await engine.listFiles(mount: .library, path: "/") {
            if let match = entries.first(where: { !$0.isDirectory && ($0.name == id || $0.name.hasPrefix("\(id).")) }) {
                return "/mnt/library\(match.path)"
            }
        }
        return nil
    }

    private func runLocalLoudnessLeveling(guestPath: String, itemID: String, target: AudioTargetLufs) async -> Bool {
        let safeID = Self.sanitizeFilename(itemID)
        let outputPath = "/mnt/io/audio/\(safeID)-lufs\(abs(target.rawValue)).mp4"

        // Fast path: local Helper :9100 POST /audio/level
        if let body = try? JSONSerialization.data(withJSONObject: [
            "path": guestPath,
            "output": outputPath,
            "target_lufs": target.rawValue,
        ]),
           let resp = try? await engine.guestFetch(
               port: Self.helperPort,
               method: "POST",
               path: "/audio/level",
               headers: [
                   "Accept": "application/json",
                   "Content-Type": "application/json",
               ],
               body: body,
               timeoutMs: 120_000,
               caller: .helper
           ),
           (200..<300).contains(resp.status)
        {
            return true
        }

        // Fallback path: local ffmpeg EBU R128 loudnorm inside guest VM
        guard (try? await engine.ensureService(.ffmpeg)) != nil else { return false }
        let escapedIn = guestPath.replacingOccurrences(of: "'", with: "'\\''")
        let escapedOut = outputPath.replacingOccurrences(of: "'", with: "'\\''")
        let cmd = "mkdir -p /mnt/io/audio && ffmpeg -y -i '\(escapedIn)' -c:v copy -af loudnorm=I=\(target.rawValue):TP=-1.5:LRA=11 '\(escapedOut)'"
        if let res = try? await engine.exec(cmd, timeoutMs: 120_000, caller: .helper, tool: "audio_level") {
            return res.exitCode == 0
        }
        return false
    }

    public func removeItemAudioLevel(id: String) async throws -> AudioLevelRemoval {
        try await remote.removeItemAudioLevel(id: id)
    }

    public func backfillAudioLoudness(limit: Int?) async throws -> AudioBackfillResult {
        try await remote.backfillAudioLoudness(limit: limit)
    }

    public func putTVHandoff(_ payload: TVHandoffPayload) async throws -> Date {
        try await remote.putTVHandoff(payload)
    }

    public func fetchPendingTVHandoff(consume: Bool) async throws -> TVHandoffPayload? {
        try await remote.fetchPendingTVHandoff(consume: consume)
    }

    public func clearPendingTVHandoff() async throws {
        try await remote.clearPendingTVHandoff()
    }

    // MARK: - RemoteFileRequests

    /// Returns `nil` for local `file://` URLs and local studio sessions; forwards remote URLs to `remote`.
    public func remoteURLRequest(for file: RemoteFile) throws -> URLRequest? {
        switch file {
        case .open(let url) where url.isFileURL:
            return nil
        case .studioSource(let id) where Self.isLocalSessionID(id):
            return nil
        default:
            guard let requests = remote as? any RemoteFileRequests else {
                return nil
            }
            return try requests.urlRequest(for: file)
        }
    }

    public func urlRequest(for file: RemoteFile) throws -> URLRequest {
        guard let request = try remoteURLRequest(for: file) else {
            throw PipelineFailure.unsupported
        }
        return request
    }

    // MARK: - Local-Aware Session Control

    public func cancelQueued(session id: String) async throws -> QueueCancel {
        if Self.isLocalSessionID(id) {
            return await localSessions.cancel(id: id)
        }
        return try await remote.cancelQueued(session: id)
    }

    public func cancelQueued(session id: String, job: String) async throws -> QueueCancel {
        try await remote.cancelQueued(session: id, job: job)
    }

    public func setNotify(session id: String, _ optIn: NotifyOptIn) async throws {
        if Self.isLocalSessionID(id) { return }
        try await remote.setNotify(session: id, optIn)
    }

    public func cancelNotify(session id: String) async throws {
        if Self.isLocalSessionID(id) { return }
        try await remote.cancelNotify(session: id)
    }

    // MARK: - Remote Forwarding (Tier 2 & Tier 3 CobaltClient Routes)

    public func upload(
        file: URL, name: String, contentType: String,
        progress: @escaping @Sendable (TransferProgress) -> Void
    ) async throws -> UploadResult {
        try await remote.upload(file: file, name: name, contentType: contentType, progress: progress)
    }

    public func upload(
        file: URL, name: String, contentType: String, public makePublic: Bool?,
        progress: @escaping @Sendable (TransferProgress) -> Void
    ) async throws -> UploadResult {
        try await remote.upload(file: file, name: name, contentType: contentType, public: makePublic, progress: progress)
    }

    public func upload(
        file: URL, name: String, contentType: String, public makePublic: Bool?, queue: Bool, title: String?,
        progress: @escaping @Sendable (TransferProgress) -> Void
    ) async throws -> UploadResult {
        try await remote.upload(
            file: file, name: name, contentType: contentType, public: makePublic, queue: queue, title: title, progress: progress
        )
    }

    public func render(session id: String, _ request: RenderRequest) async throws -> String {
        try await remote.render(session: id, request)
    }

    public func renderStatus(session id: String, job: String, wait: Int) async throws -> RenderStatus {
        try await remote.renderStatus(session: id, job: job, wait: wait)
    }

    public func openStudio(item id: String) async throws -> StudioCreated {
        try await remote.openStudio(item: id)
    }

    public func openStudio(item id: String, queue: Bool) async throws -> StudioCreated {
        try await remote.openStudio(item: id, queue: queue)
    }

    public func library(cursor: String?, limit: Int) async throws -> LibraryPage {
        try await remote.library(cursor: cursor, limit: limit)
    }

    public func library(cursor: String?, limit: Int, v2: Bool) async throws -> LibraryPage {
        try await remote.library(cursor: cursor, limit: limit, v2: v2)
    }

    public func library(cursor: String?, limit: Int, v3: Bool) async throws -> LibraryPage {
        try await remote.library(cursor: cursor, limit: limit, v3: v3)
    }

    public func setVisibility(item id: String, public makePublic: Bool) async throws -> VisibilityChange {
        try await remote.setVisibility(item: id, public: makePublic)
    }

    public func line() async throws -> ServerLineSnapshot {
        try await remote.line()
    }

    public func setLineNotify() async throws -> Int {
        try await remote.setLineNotify()
    }

    public func cancelLineNotify() async throws {
        try await remote.cancelLineNotify()
    }

    public func queue() async throws -> QueueSnapshot {
        try await remote.queue()
    }

    public func deleteMedia(name: String) async throws {
        try await remote.deleteMedia(name: name)
    }

    public func deletePost(anchor itemID: String) async throws -> PostDeleteResult {
        try await remote.deletePost(anchor: itemID)
    }

    public func setTitle(anchor itemID: String, _ title: String?) async throws -> PostTitleResult {
        try await remote.setTitle(anchor: itemID, title)
    }

    public func registerLiveStartToken(_ token: String, environment: LiveEnvironment) async throws {
        try await remote.registerLiveStartToken(token, environment: environment)
    }

    public func registerLiveRun(_ r: LiveRunRegistration) async throws -> LiveRunReply {
        try await remote.registerLiveRun(r)
    }

    public func relayLiveState(run: UUID, _ state: LiveContentState) async throws {
        try await remote.relayLiveState(run: run, state)
    }

    public func endLiveRun(_ run: UUID) async throws {
        try await remote.endLiveRun(run)
    }

    public func liveSelftest() async throws -> LiveSelftest {
        try await remote.liveSelftest()
    }

    public func makeSlideshow(
        session: String, plan: SlideshowPlan, items: [GalleryItem], focused: Bool, notify: Bool
    ) async throws -> RenderAccepted {
        try await remote.makeSlideshow(session: session, plan: plan, items: items, focused: focused, notify: notify)
    }

    public func makeGalleryImage(
        session: String, plan: GalleryImagePlan, focused: Bool, notify: Bool
    ) async throws -> RenderAccepted {
        try await remote.makeGalleryImage(session: session, plan: plan, focused: focused, notify: notify)
    }

    public func makeStatus(session: String, job: String, wait: Int) async throws -> MakeStatus {
        try await remote.makeStatus(session: session, job: job, wait: wait)
    }

    public func retryItems(session: String, items: [Int]) async throws -> StudioCreated {
        try await remote.retryItems(session: session, items: items)
    }

    public func deleteItem(_ itemID: String) async throws {
        try await remote.deleteItem(itemID)
    }

    public func uploadMade(
        item itemID: String, role: GalleryRole, file: URL, contentType: String, name: String, spec: Data,
        progress: @escaping @Sendable (TransferProgress) -> Void
    ) async throws -> MadeUpload {
        try await remote.uploadMade(
            item: itemID, role: role, file: file, contentType: contentType, name: name, spec: spec, progress: progress
        )
    }

    public func setPostVisibility(anchor itemID: String, public makePublic: Bool) async throws -> VisibilityResult {
        try await remote.setPostVisibility(anchor: itemID, public: makePublic)
    }

    public func searchEmotes(query: String) async throws -> [EmoteHit] {
        try await remote.searchEmotes(query: query)
    }

    public func browseEmotes(query: String, sort: EmoteSort, page: Int) async throws -> EmotePage {
        try await remote.browseEmotes(query: query, sort: sort, page: page)
    }

    public func emoteVariants(name: String, page: Int) async throws -> EmotePage {
        try await remote.emoteVariants(name: name, page: page)
    }

    public func saveEmote(id: String) async throws -> SavedEmote {
        try await remote.saveEmote(id: id)
    }

    public func librarySearch(query: String, limit: Int, version: Int?) async throws -> LibrarySearchResult {
        try await remote.librarySearch(query: query, limit: limit, version: version)
    }

    public func librarySearch(query: String, limit: Int, version: Int?, names: Bool) async throws -> LibrarySearchResult {
        try await remote.librarySearch(query: query, limit: limit, version: version, names: names)
    }

    public func warmLibrarySearch() async throws {
        try await remote.warmLibrarySearch()
    }

    public func librarySearchStatus(postKey: String) async throws -> LibrarySearchStatus {
        try await remote.librarySearchStatus(postKey: postKey)
    }

    public func libraryAbout(postKey: String) async throws -> LibraryAbout {
        try await remote.libraryAbout(postKey: postKey)
    }

    public func setLibraryAboutTags(postKey: String, tags: [String]?) async throws -> LibraryAbout {
        try await remote.setLibraryAboutTags(postKey: postKey, tags: tags)
    }

    public func libraryTranscript(postKey: String) async throws -> LibraryTranscript {
        try await remote.libraryTranscript(postKey: postKey)
    }

    public func libraryMap() async throws -> LibraryMap {
        try await remote.libraryMap()
    }

    public func mcpSettings() async throws -> McpSettings {
        try await remote.mcpSettings()
    }

    public func setMcpMode(_ mode: McpSettings.Mode) async throws -> McpChange {
        try await remote.setMcpMode(mode)
    }

    public func rotateMcpLink() async throws -> McpChange {
        try await remote.rotateMcpLink()
    }

    public func createShareSet(items: [String], title: String?) async throws -> ShareSet {
        try await remote.createShareSet(items: items, title: title)
    }

    public func shareSets() async throws -> [ShareSet] {
        try await remote.shareSets()
    }

    public func revokeShareSet(id: String) async throws {
        try await remote.revokeShareSet(id: id)
    }

    public func createShareSet(items: [String], title: String?, private isPrivate: Bool?) async throws -> ShareSet {
        try await remote.createShareSet(items: items, title: title, private: isPrivate)
    }

    public func updateShareSet(
        id: String, items: [String]?, title: ShareSetTitleChange, expect: [String]?
    ) async throws -> ShareSet {
        try await remote.updateShareSet(id: id, items: items, title: title, expect: expect)
    }

    public func privateLinks() async throws -> PrivateLinkList {
        try await remote.privateLinks()
    }

    public func enablePrivateLink(_ kind: PrivateLink.Kind, id: String) async throws -> PrivateLink {
        try await remote.enablePrivateLink(kind, id: id)
    }

    public func revokePrivateLink(_ kind: PrivateLink.Kind, id: String) async throws {
        try await remote.revokePrivateLink(kind, id: id)
    }

    public func rotatePrivateLink(_ kind: PrivateLink.Kind, id: String) async throws -> PrivateLink {
        try await remote.rotatePrivateLink(kind, id: id)
    }

    public func rotateAllPrivateLinks() async throws -> PrivateLinkRotation {
        try await remote.rotateAllPrivateLinks()
    }

    public func setNewLinks(_ value: NewLinks) async throws -> NewLinks {
        try await remote.setNewLinks(value)
    }

    public func setCollectionPrivacy(id: String, _ change: CollectionPrivacy) async throws -> [PrivateLink] {
        try await remote.setCollectionPrivacy(id: id, change)
    }

    public func exchangeSignIn(code: String, verifier: String, oldKey: String?) async throws -> AuthExchange {
        try await remote.exchangeSignIn(code: code, verifier: verifier, oldKey: oldKey)
    }

    public func accountMe() async throws -> AccountMe {
        try await remote.accountMe()
    }

    public func accountSessions() async throws -> [AccountSession] {
        try await remote.accountSessions()
    }

    public func deleteAccountSession(id: String) async throws {
        try await remote.deleteAccountSession(id: id)
    }

    public func signOutSession() async throws -> Bool {
        try await remote.signOutSession()
    }

    public func signOutOtherSessions() async throws -> Int {
        try await remote.signOutOtherSessions()
    }

    public func accountKeys() async throws -> [AccountKey] {
        try await remote.accountKeys()
    }

    public func deleteAccountKey(id: String) async throws {
        try await remote.deleteAccountKey(id: id)
    }

    public func createAccountKey(name: String) async throws -> AccountKeyCreated {
        try await remote.createAccountKey(name: name)
    }

    public func renameAccountKey(id: String, name: String) async throws -> AccountKey {
        try await remote.renameAccountKey(id: id, name: name)
    }

    public func shareCollections() async throws -> [ShareCollection] {
        try await remote.shareCollections()
    }

    public func createShareCollection(name: String, setIDs: [String]) async throws -> ShareCollection {
        try await remote.createShareCollection(name: name, setIDs: setIDs)
    }

    public func updateShareCollection(id: String, name: String?, add: [String], remove: [String]) async throws -> ShareCollection {
        try await remote.updateShareCollection(id: id, name: name, add: add, remove: remove)
    }

    public func deleteShareCollection(id: String) async throws {
        try await remote.deleteShareCollection(id: id)
    }

    public func rerollShareCollection(id: String) async throws -> ShareCollectionReroll {
        try await remote.rerollShareCollection(id: id)
    }

    public func collectionGroups() async throws -> [CollectionGroup] {
        try await remote.collectionGroups()
    }

    public func createCollectionGroup(name: String, collectionIDs: [String]) async throws -> CollectionGroup {
        try await remote.createCollectionGroup(name: name, collectionIDs: collectionIDs)
    }

    public func updateCollectionGroup(id: String, name: String?, add: [String], remove: [String]) async throws -> CollectionGroup {
        try await remote.updateCollectionGroup(id: id, name: name, add: add, remove: remove)
    }

    public func deleteCollectionGroup(id: String) async throws {
        try await remote.deleteCollectionGroup(id: id)
    }

    public func chatThreads() async throws -> [ChatThread] {
        try await remote.chatThreads()
    }

    public func createChatThread(title: String?) async throws -> ChatThread {
        try await remote.createChatThread(title: title)
    }

    public func chatThread(id: String) async throws -> ChatThreadDetail {
        try await remote.chatThread(id: id)
    }

    public func renameChatThread(id: String, title: String) async throws -> ChatThread {
        try await remote.renameChatThread(id: id, title: title)
    }

    public func deleteChatThread(id: String) async throws {
        try await remote.deleteChatThread(id: id)
    }

    public func sendChatMessage(threadID: String, text: String, postIDs: [String]) -> AsyncThrowingStream<ChatEvent, Error> {
        remote.sendChatMessage(threadID: threadID, text: text, postIDs: postIDs)
    }

    public func chatCollage(threadID: String, messageID: String, offset: Int, limit: Int) async throws -> ChatCollagePage {
        try await remote.chatCollage(threadID: threadID, messageID: messageID, offset: offset, limit: limit)
    }

    public func answerChatConfirm(threadID: String, confirmID: String, yes: Bool) -> AsyncThrowingStream<ChatEvent, Error> {
        remote.answerChatConfirm(threadID: threadID, confirmID: confirmID, yes: yes)
    }

    public func chatAgents(threadID: String) async throws -> ChatAgentList {
        try await remote.chatAgents(threadID: threadID)
    }

    public func makeChatVideo(
        threadID: String, shape: ChatVideoShape?, theme: ChatVideoTheme?, speed: Double?, from: String?, to: String?, notify: Bool
    ) async throws -> EditRender {
        try await remote.makeChatVideo(
            threadID: threadID, shape: shape, theme: theme, speed: speed, from: from, to: to, notify: notify
        )
    }

    public func postDetails(item id: String, refresh: Bool) async throws -> PostDetails {
        try await remote.postDetails(item: id, refresh: refresh)
    }

    public func setPostDetails(item id: String, _ patch: PostDetailsPatch) async throws -> PostDetails {
        try await remote.setPostDetails(item: id, patch)
    }

    public func postAvatar(item id: String) async throws -> Data {
        try await remote.postAvatar(item: id)
    }

    public func postFrame(item id: String, options: PostFrameOptions) async throws -> EditRender {
        try await remote.postFrame(item: id, options: options)
    }

    public func chatShare(threadID: String) async throws -> ChatShare? {
        try await remote.chatShare(threadID: threadID)
    }

    public func shareChat(threadID: String, _ change: ChatShareChange) async throws -> ChatShare {
        try await remote.shareChat(threadID: threadID, change)
    }

    public func rotateChatShare(threadID: String) async throws -> ChatShare {
        try await remote.rotateChatShare(threadID: threadID)
    }

    public func stopChatShare(threadID: String) async throws {
        try await remote.stopChatShare(threadID: threadID)
    }

    public func stage() async throws -> StageSnapshot {
        try await remote.stage()
    }

    public func updateStage(_ patch: StagePatch) async throws -> StageSettings {
        try await remote.updateStage(patch)
    }

    public func rotateStage() async throws -> StageSettings {
        try await remote.rotateStage()
    }

    public func stageAction(_ action: StageAction) async throws -> StageSettings {
        try await remote.stageAction(action)
    }

    public func stagePool(offset: Int, limit: Int) async throws -> StagePoolPage {
        try await remote.stagePool(offset: offset, limit: limit)
    }

    public func stageRedemptions(limit: Int, before: Date?) async throws -> [StageRedemption] {
        try await remote.stageRedemptions(limit: limit, before: before)
    }

    public func stageRedemptionsPage(limit: Int, before: Date?) async throws -> StageRedemptionsPage {
        try await remote.stageRedemptionsPage(limit: limit, before: before)
    }

    public func updateStageReward(
        _ kind: StageRewardKind, cost: Int?, cooldownSeconds: Int?, enabled: Bool?
    ) async throws -> StageReward {
        try await remote.updateStageReward(kind, cost: cost, cooldownSeconds: cooldownSeconds, enabled: enabled)
    }

    public func connectStageTwitch() async throws -> URL {
        try await remote.connectStageTwitch()
    }

    public func disconnectStageTwitch() async throws -> StageSettings {
        try await remote.disconnectStageTwitch()
    }

    public func setStatus(ids: [String], status: PostStatus) async throws -> StatusChange {
        try await remote.setStatus(ids: ids, status: status)
    }

    public func hiddenLibrary(cursor: String?, limit: Int) async throws -> LibraryPage {
        try await remote.hiddenLibrary(cursor: cursor, limit: limit)
    }

    public func hiddenRules() async throws -> HiddenRules {
        try await remote.hiddenRules()
    }

    public func createHiddenRule(kind: HiddenRuleKind, value: String, apply: Bool) async throws -> (rule: HideRule, applied: Int) {
        try await remote.createHiddenRule(kind: kind, value: value, apply: apply)
    }

    public func previewHiddenRule(kind: HiddenRuleKind, value: String) async throws -> HiddenRulePreview {
        try await remote.previewHiddenRule(kind: kind, value: value)
    }

    public func updateHiddenRule(
        id: String, enabled: Bool?, value: String?, apply: Bool
    ) async throws -> (rule: HideRule, applied: Int) {
        try await remote.updateHiddenRule(id: id, enabled: enabled, value: value, apply: apply)
    }

    public func deleteHiddenRule(id: String) async throws {
        try await remote.deleteHiddenRule(id: id)
    }

    public func searchNames() async throws -> [TaughtName] {
        try await remote.searchNames()
    }

    public func createSearchName(_ draft: SearchNameDraft) async throws -> TaughtName {
        try await remote.createSearchName(draft)
    }

    public func updateSearchName(id: String, _ patch: SearchNamePatch) async throws -> TaughtName {
        try await remote.updateSearchName(id: id, patch)
    }

    public func deleteSearchName(id: String) async throws {
        try await remote.deleteSearchName(id: id)
    }

    public func previewSearchName(_ request: SearchNamePreviewRequest) async throws -> SearchNamePreview {
        try await remote.previewSearchName(request)
    }

    public func searchNames(forPost postKey: String) async throws -> [PostName] {
        try await remote.searchNames(forPost: postKey)
    }

    public func swarms() async throws -> [Swarm] {
        try await remote.swarms()
    }

    public func swarm(id: String) async throws -> Swarm {
        try await remote.swarm(id: id)
    }

    public func swarmAgent(id: String, agent: Int) async throws -> SwarmAgent {
        try await remote.swarmAgent(id: id, agent: agent)
    }

    public func swarmChanges(id: String, offset: Int, limit: Int) async throws -> SwarmChangePage {
        try await remote.swarmChanges(id: id, offset: offset, limit: limit)
    }

    public func swarmMessages(id: String, agent: Int?) async throws -> [SwarmMessage] {
        try await remote.swarmMessages(id: id, agent: agent)
    }

    public func approveSwarm(id: String, hash: String) async throws -> Swarm {
        try await remote.approveSwarm(id: id, hash: hash)
    }

    public func declineSwarm(id: String) async throws -> Swarm {
        try await remote.declineSwarm(id: id)
    }

    public func stopSwarm(id: String) async throws -> Swarm {
        try await remote.stopSwarm(id: id)
    }

    public func retrySwarm(id: String) async throws -> Swarm {
        try await remote.retrySwarm(id: id)
    }

    public func decideSwarm(id: String, changes: [SwarmDecision]) async throws -> SwarmDecided {
        try await remote.decideSwarm(id: id, changes: changes)
    }

    public func applySwarm(id: String, hash: String, skipClashes: Bool, count: Int?) async throws -> Swarm {
        try await remote.applySwarm(id: id, hash: hash, skipClashes: skipClashes, count: count)
    }

    public func sendSwarm(id: String, to: SwarmRecipient, text: String) async throws -> SwarmSent {
        try await remote.sendSwarm(id: id, to: to, text: text)
    }

    public func swarmBoard(
        id: String, query: String?, agent: Int?, status: String?, group: String?, sort: BoardSort, offset: Int, limit: Int
    ) async throws -> SwarmBoard {
        try await remote.swarmBoard(
            id: id, query: query, agent: agent, status: status, group: group, sort: sort, offset: offset, limit: limit
        )
    }

    // MARK: - EditorClient Forwarding

    private func requireEditor() throws -> any EditorClient {
        guard let editor = remote as? any EditorClient else { throw EditError.off }
        return editor
    }

    public func editProjects() async throws -> [EditProject] {
        try await requireEditor().editProjects()
    }

    public func createEditProject(title: String?, timeline: EditTimeline) async throws -> EditProject {
        try await requireEditor().createEditProject(title: title, timeline: timeline)
    }

    public func editProject(id: String) async throws -> (EditProject, [String: EditSource]) {
        try await requireEditor().editProject(id: id)
    }

    public func saveEditProject(id: String, timeline: EditTimeline, baseRevision: Int, title: String?) async throws -> EditProject {
        try await requireEditor().saveEditProject(id: id, timeline: timeline, baseRevision: baseRevision, title: title)
    }

    public func renameEditProject(id: String, title: String) async throws -> EditProject {
        try await requireEditor().renameEditProject(id: id, title: title)
    }

    public func deleteEditProject(id: String) async throws {
        try await requireEditor().deleteEditProject(id: id)
    }

    public func renderEdit(id: String, revision: Int, notify: Bool) async throws -> EditRender {
        try await requireEditor().renderEdit(id: id, revision: revision, notify: notify)
    }

    public func editRenders(limit: Int) async throws -> [EditRender] {
        try await requireEditor().editRenders(limit: limit)
    }

    public func editRender(id: String) async throws -> EditRender {
        try await requireEditor().editRender(id: id)
    }

    public func cancelEditRender(id: String) async throws -> EditRender {
        try await requireEditor().cancelEditRender(id: id)
    }

    public func putEditLiveToken(renderID: String, token: String, environment: LiveEnvironment) async throws -> Bool {
        try await requireEditor().putEditLiveToken(renderID: renderID, token: token, environment: environment)
    }

    public func deleteEditLiveToken(renderID: String) async throws {
        try await requireEditor().deleteEditLiveToken(renderID: renderID)
    }

    // MARK: - Auxiliary Remote Protocol Forwarding

    public func putChatLiveToken(threadID: String, token: String, environment: LiveEnvironment, job: Bool) async throws {
        guard let live = remote as? any ChatLiveClient else { return }
        try await live.putChatLiveToken(threadID: threadID, token: token, environment: environment, job: job)
    }

    public func booruPosts(_ query: BooruQuery, page: Int, level: BooruLevel?) async throws -> BooruPage {
        guard let booru = remote as? any BooruClient else { throw PipelineFailure.unsupported }
        return try await booru.booruPosts(query, page: page, level: level)
    }

    public func booruViewed(date: String?, refine: BooruQuery, level: BooruLevel?) async throws -> BooruViewedPage {
        guard let booru = remote as? any BooruClient else { throw PipelineFailure.unsupported }
        return try await booru.booruViewed(date: date, refine: refine, level: level)
    }

    public func booruAutocomplete(_ q: String) async throws -> [BooruSuggestion] {
        guard let booru = remote as? any BooruClient else { throw PipelineFailure.unsupported }
        return try await booru.booruAutocomplete(q)
    }

    public func booruSettings() async throws -> BooruSettings {
        guard let booru = remote as? any BooruClient else { throw PipelineFailure.unsupported }
        return try await booru.booruSettings()
    }

    public func updateBooruSettings(_ patch: BooruSettingsPatch) async throws -> BooruSettings {
        guard let booru = remote as? any BooruClient else { throw PipelineFailure.unsupported }
        return try await booru.updateBooruSettings(patch)
    }

    public func booruFind(jpeg: Data) async throws -> [BooruMatch] {
        guard let booru = remote as? any BooruClient else { throw PipelineFailure.unsupported }
        return try await booru.booruFind(jpeg: jpeg)
    }

    public func booruLink(item: String, match: BooruMatch) async throws -> BooruCredit {
        guard let booru = remote as? any BooruClient else { throw PipelineFailure.unsupported }
        return try await booru.booruLink(item: item, match: match)
    }

    private func requireSevenTv() throws -> any SevenTvClient {
        guard let client = remote as? any SevenTvClient else { throw SevenTvError.off }
        return client
    }

    public func sevenTvStatus() async throws -> SevenTvStatus {
        try await requireSevenTv().sevenTvStatus()
    }

    public func linkSevenTv(token: String) async throws -> SevenTvStatus {
        try await requireSevenTv().linkSevenTv(token: token)
    }

    public func unlinkSevenTv(logout: Bool) async throws -> SevenTvStatus {
        try await requireSevenTv().unlinkSevenTv(logout: logout)
    }

    public func sevenTvSets(channelID: String) async throws -> SevenTvChannelSets {
        try await requireSevenTv().sevenTvSets(channelID: channelID)
    }

    public func sevenTvSet(id: String, query: String?, page: Int) async throws -> SevenTvSetPage {
        try await requireSevenTv().sevenTvSet(id: id, query: query, page: page)
    }

    public func createSevenTvSet(ownerID: String, name: String) async throws -> SevenTvSetInfo {
        try await requireSevenTv().createSevenTvSet(ownerID: ownerID, name: name)
    }

    public func renameSevenTvSet(id: String, name: String) async throws -> SevenTvSetInfo {
        try await requireSevenTv().renameSevenTvSet(id: id, name: name)
    }

    public func addSevenTvEmote(
        setID: String, emoteID: String, alias: String?, overrideConflicts: Bool
    ) async throws -> SevenTvEmoteChange {
        try await requireSevenTv().addSevenTvEmote(
            setID: setID, emoteID: emoteID, alias: alias, overrideConflicts: overrideConflicts
        )
    }

    public func renameSevenTvEmote(setID: String, emoteID: String, alias: String, from: String?) async throws -> SevenTvEmoteChange {
        try await requireSevenTv().renameSevenTvEmote(setID: setID, emoteID: emoteID, alias: alias, from: from)
    }

    public func removeSevenTvEmote(setID: String, emoteID: String, alias: String?) async throws -> SevenTvEmoteChange {
        try await requireSevenTv().removeSevenTvEmote(setID: setID, emoteID: emoteID, alias: alias)
    }

    public func makeSevenTvSetLive(channelID: String, setID: String?) async throws -> SevenTvLiveChange {
        try await requireSevenTv().makeSevenTvSetLive(channelID: channelID, setID: setID)
    }

    public func uploadSevenTvEmote(_ draft: SevenTvUploadDraft) async throws -> SevenTvUploadResult {
        try await requireSevenTv().uploadSevenTvEmote(draft)
    }

    public func sevenTvEmote(id: String) async throws -> SevenTvEmoteInfo {
        try await requireSevenTv().sevenTvEmote(id: id)
    }

    public func makeEmoteDraft(_ request: EmoteMakeRequest) async throws -> EmoteDraft {
        try await requireSevenTv().makeEmoteDraft(request)
    }

    public func emoteDraftData(id: String) async throws -> Data {
        try await requireSevenTv().emoteDraftData(id: id)
    }

    public func deleteEmoteDraft(id: String) async throws {
        try await requireSevenTv().deleteEmoteDraft(id: id)
    }

    public func saveEmoteDraft(id: String, title: String?) async throws -> EmoteDraftSaved {
        try await requireSevenTv().saveEmoteDraft(id: id, title: title)
    }

    public func sevenTvUploads() async throws -> [SevenTvUploadedEmote] {
        try await requireSevenTv().sevenTvUploads()
    }

    public func sevenTvOwned() async throws -> SevenTvOwnedList {
        try await requireSevenTv().sevenTvOwned()
    }

    public func twitchSession() async throws -> TwitchSession {
        guard let client = remote as? any TwitchSessionClient else { throw PipelineFailure.unsupported }
        return try await client.twitchSession()
    }

    public func fetchTwitchFavorites() async throws -> [SyncedTwitchFavorite]? {
        guard let client = remote as? any TwitchFavoritesClient else { return nil }
        return try await client.fetchTwitchFavorites()
    }

    public func syncTwitchFavorites(_ items: [SyncedTwitchFavorite]) async throws -> [SyncedTwitchFavorite]? {
        guard let client = remote as? any TwitchFavoritesClient else { return nil }
        return try await client.syncTwitchFavorites(items)
    }

    public func makeCutout(of id: String, spec: CutoutSpec) async throws -> CutoutResult {
        guard let client = remote as? any CutoutClient else { throw CutoutError.off }
        return try await client.makeCutout(of: id, spec: spec)
    }

    public func uploadCutout(of id: String, png: Data, mode: CutoutMode, title: String?) async throws -> CutoutResult {
        guard let client = remote as? any CutoutClient else { throw CutoutError.off }
        return try await client.uploadCutout(of: id, png: png, mode: mode, title: title)
    }

    public func cropImage(of id: String, spec: ImageCropSpec) async throws -> ImageCropResult {
        guard let client = remote as? any ImageCropClient else { throw ImageCropError.off }
        return try await client.cropImage(of: id, spec: spec)
    }

    public func uploadImageCrop(of id: String, png: Data, spec: ImageCropSpec) async throws -> ImageCropResult {
        guard let client = remote as? any ImageCropClient else { throw ImageCropError.off }
        return try await client.uploadImageCrop(of: id, png: png, spec: spec)
    }

    public func rmbgQuote(of id: String) async throws -> RmbgQuote {
        guard let client = remote as? any RmbgClient else { throw RmbgError.off }
        return try await client.rmbgQuote(of: id)
    }

    public func rmbgStart(of id: String, spill: Double) async throws -> RmbgJob {
        guard let client = remote as? any RmbgClient else { throw RmbgError.off }
        return try await client.rmbgStart(of: id, spill: spill)
    }

    public func rmbgStatus(of id: String, job: String) async throws -> RmbgJob {
        guard let client = remote as? any RmbgClient else { throw RmbgError.off }
        return try await client.rmbgStatus(of: id, job: job)
    }

    // MARK: - Helpers

    private func emitComputeRoute(
        op: String,
        mode: ComputeEngineMode,
        route: ComputeRouteOrigin,
        service: String,
        startedAt: ContinuousClock.Instant,
        ok: Bool,
        bytes: Int64? = nil,
        fallbackReason: String? = nil,
        error: (any Error)? = nil
    ) {
        var values: [String: TelemetryValue] = [
            "op": .string(op),
            "mode": .string(mode.rawValue),
            "route": .string(route.telemetryValue),
            "service": .string(service),
            "ok": .bool(ok),
            "ms": .int(UnkernelTelemetry.elapsedMs(since: startedAt)),
        ]
        if let bytes {
            values["bytes"] = .bytes(bytes)
        }
        if let fallbackReason, !fallbackReason.isEmpty {
            values["fallback_reason"] = .string(fallbackReason)
        }
        if let error {
            values["error_code"] = .string(UnkernelTelemetry.errorCode(error))
        }
        UnkernelTelemetry.capture("unkernel_compute_route", values)
    }

    private static func telemetryUnavailableReason(for snapshot: UnkernelSnapshot) -> String {
        if !snapshot.isSupported || snapshot.state == .unsupported {
            return "unsupported"
        }
        switch snapshot.state {
        case .imageMissing:
            return "image_not_installed"
        case .throttled:
            return "throttled"
        case .crashed:
            return "vm_crashed"
        default:
            return "vm_unavailable"
        }
    }

    private func recordRoute(
        origin: ComputeRouteOrigin,
        link: URL,
        startedAt: ContinuousClock.Instant,
        fallbackReason: String? = nil
    ) async {
        let receipt = ComputeRouteReceipt(
            origin: origin,
            service: Self.serviceName(for: link),
            elapsedMs: Self.elapsedMs(since: startedAt),
            fallbackReason: fallbackReason
        )
        latestRouteReceipt.withLock { $0 = receipt }
        await engine.recordRouteReceipt(receipt)
        onRouteReceipt?(receipt)
    }

    private static func serviceName(for url: URL) -> String {
        if let info = LinkInfo(url), !info.service.isEmpty {
            return info.service
        }
        return url.host?.lowercased() ?? "unknown"
    }

    private static func elapsedMs(since start: ContinuousClock.Instant) -> Int {
        let d = start.duration(to: ContinuousClock.now)
        let ms = Double(d.components.seconds) * 1000.0 + Double(d.components.attoseconds) / 1e15
        return max(0, Int(ms.rounded()))
    }

    private static func unavailableReason(for snapshot: UnkernelSnapshot) -> String {
        if !snapshot.isSupported || snapshot.state == .unsupported {
            return "device does not support unkernel"
        }
        switch snapshot.state {
        case .imageMissing:
            return "rootfs image not installed"
        case .throttled:
            return "thermal limit active"
        case .crashed:
            return snapshot.lastError ?? "local vm crashed"
        default:
            return "local vm unavailable"
        }
    }

    private static func fallbackReason(for error: Error) -> String {
        if let unkernelError = error as? UnkernelError {
            switch unkernelError {
            case .imageNotInstalled:
                return "rootfs image not installed"
            case .unsupported:
                return "device does not support unkernel"
            case .throttled:
                return "thermal limit active"
            case let .rpcError(code, message):
                return message.isEmpty ? code : message
            default:
                return unkernelError.localizedDescription
            }
        }
        return error.localizedDescription
    }

    private static func canAttemptLocalExecution(_ snapshot: UnkernelSnapshot) -> Bool {
        guard snapshot.isSupported else { return false }
        switch snapshot.state {
        case .unsupported, .imageMissing, .crashed, .throttled:
            return false
        case .cold, .booting, .warm, .running, .suspended:
            return true
        }
    }

    private static func isGuestLocalTunnel(_ urlString: String) -> Bool {
        guestTunnelTarget(urlString) != nil
    }

    private static func guestTunnelTarget(_ urlString: String) -> (port: UInt16, path: String)? {
        if urlString.hasPrefix("/") {
            return (cobaltPort, urlString)
        }
        guard let comps = URLComponents(string: urlString),
              let host = comps.host?.lowercased(),
              host == "127.0.0.1" || host == "localhost" || host == "::1"
        else {
            return nil
        }
        let port = comps.port.flatMap { UInt16(exactly: $0) } ?? cobaltPort
        let pathPart = comps.percentEncodedPath.isEmpty ? "/" : comps.percentEncodedPath
        let fullPath: String
        if let query = comps.percentEncodedQuery, !query.isEmpty {
            fullPath = "\(pathPart)?\(query)"
        } else {
            fullPath = pathPart
        }
        return (port, fullPath)
    }

    private static func sanitizeFilename(_ raw: String) -> String {
        let base = URL(fileURLWithPath: raw).lastPathComponent
        let cleaned = base.replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "\\", with: "_")
            .replacingOccurrences(of: "\0", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.isEmpty || cleaned == "." || cleaned == ".." {
            return "source.mp4"
        }
        return cleaned
    }

    private static func headerValue(_ name: String, in headers: [String: String]) -> String? {
        let target = name.lowercased()
        for (k, v) in headers where k.lowercased() == target {
            return v
        }
        return nil
    }

    private static func inferContentType(for filename: String) -> String {
        switch URL(fileURLWithPath: filename).pathExtension.lowercased() {
        case "mp4", "m4v": return "video/mp4"
        case "mov": return "video/quicktime"
        case "webm": return "video/webm"
        case "gif": return "image/gif"
        case "webp": return "image/webp"
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "mp3": return "audio/mpeg"
        case "m4a": return "audio/mp4"
        case "wav": return "audio/wav"
        default: return "application/octet-stream"
        }
    }

    private static func readHostFileOffMain(_ url: URL) async throws -> Data {
        try await Task.detached(priority: .userInitiated) {
            try Data(contentsOf: url)
        }.value
    }

    private static func parseFFProbe(_ data: Data) -> LocalMediaProbe? {
        struct Stream: Decodable {
            var codecType: String?
            var width: Int?
            var height: Int?
            var duration: String?
        }
        struct Format: Decodable {
            var duration: String?
            var size: String?
            var tags: [String: String]?
        }
        struct Root: Decodable {
            var streams: [Stream]?
            var format: Format?
        }
        guard let root = try? CobaltJSON.decoder().decode(Root.self, from: data) else { return nil }
        let video = root.streams?.first { $0.codecType == "video" } ?? root.streams?.first
        let duration = (root.format?.duration ?? video?.duration).flatMap(Double.init)
        let bytes = root.format?.size.flatMap(Int64.init)
        let title = root.format?.tags?["title"]
        guard duration != nil || video?.width != nil || video?.height != nil || bytes != nil || title != nil else {
            return nil
        }
        return LocalMediaProbe(title: title, duration: duration, width: video?.width, height: video?.height, bytes: bytes)
    }
}

// MARK: - Local Wire DTOs

private struct LocalResolveWire: Decodable {
    struct Picker: Decodable {
        var type: String?
        var url: String
        var thumb: String?
    }
    var status: String
    var url: String?
    var filename: String?
    var picker: [Picker]?
    var audio: String?
    var error: ErrorEnvelope.Body?
}

private struct LocalYtdlpWire: Decodable {
    var path: String?
    var filename: String?
    var title: String?
    var contentType: String?
    var duration: Double?
    var width: Int?
    var height: Int?
    var bytes: Int64?
    var dataBase64: String?
}

private struct LocalProbeWire: Decodable {
    var title: String?
    var duration: Double?
    var width: Int?
    var height: Int?
    var bytes: Int64?
}

private struct LocalMediaProbe: Sendable {
    var title: String?
    var duration: Double?
    var width: Int?
    var height: Int?
    var bytes: Int64?
}

private struct LocalFetchedMedia: Sendable {
    var hostURL: URL
    var virtualPath: String
    var filename: String
    var contentType: String
    var bytes: Int64
    var title: String?
    var probe: LocalMediaProbe?
    var usedEngine: SaveEngine
    var fallbackFrom: SaveEngine?
    var fallbackCode: String?
}

private struct LocalStudioRecord: Sendable {
    var id: String
    var status: SessionStatus
    var link: String?
    var service: String?
    var title: String?
    var duration: Double?
    var width: Int?
    var height: Int?
    var bytes: Int64?
    var createdAt: Date
    var expiresAt: Date
    var errorCode: String?
    var step: SaveStep?
    var stepBytes: Int64?
    var stepTotal: Int64?
    var waking: Bool?
    var engine: SaveEngine?
    var fallbackFrom: SaveEngine?
    var fallbackCode: String?
    var localFileURL: URL
    var virtualPath: String
    var filename: String
    var contentType: String

    func toStudioSession() -> StudioSession {
        StudioSession(
            id: id,
            status: status,
            link: link,
            service: service,
            title: title,
            duration: duration,
            width: width,
            height: height,
            bytes: bytes,
            createdAt: createdAt,
            expiresAt: expiresAt,
            errorCode: errorCode,
            renders: [],
            step: step,
            stepBytes: stepBytes,
            stepTotal: stepTotal,
            waking: waking,
            itemID: nil,
            visibility: nil,
            queueAhead: nil,
            itemCount: nil,
            items: [],
            itemsDone: nil,
            itemsTotal: nil,
            engine: engine,
            wakingEngine: nil,
            fallbackFrom: fallbackFrom,
            fallbackCode: fallbackCode
        )
    }
}

// MARK: - Local Session Registry Actor

private actor LocalSessionRegistry {
    private var records: [String: LocalStudioRecord] = [:]
    private var tasks: [String: Task<Void, Never>] = [:]
    private var waiters: [String: [UUID: CheckedContinuation<Void, Never>]] = [:]

    func insert(_ record: LocalStudioRecord) {
        records[record.id] = record
    }

    func attachTask(_ task: Task<Void, Never>, for id: String) {
        tasks[id] = task
    }

    func update(id: String, _ mutate: (inout LocalStudioRecord) -> Void) {
        guard var current = records[id] else { return }
        mutate(&current)
        records[id] = current
        if current.status != .saving {
            tasks.removeValue(forKey: id)
        }
        wakeWaiters(for: id)
    }

    func cancel(id: String) -> QueueCancel {
        guard var current = records[id] else { return .started }
        guard current.status == .saving else { return .started }
        tasks.removeValue(forKey: id)?.cancel()
        current.status = .error
        current.step = nil
        current.errorCode = "error.studio.cancelled"
        records[id] = current
        wakeWaiters(for: id)
        return .cancelled
    }

    func session(id: String, wait: Int) async throws -> StudioSession {
        guard let initial = records[id] else {
            throw CobaltError.api(code: "error.studio.not_found", httpStatus: 404)
        }
        if initial.status == .saving, wait > 0 {
            let clamped = max(1, min(25, wait))
            await waitForChange(id: id, timeoutSeconds: clamped)
        }
        guard let latest = records[id] else {
            throw CobaltError.api(code: "error.studio.not_found", httpStatus: 404)
        }
        return latest.toStudioSession()
    }

    func readyFileURL(for id: String) -> URL? {
        guard let record = records[id], record.status == .ready else { return nil }
        return record.localFileURL
    }

    func virtualPath(for id: String) -> String? {
        guard let record = records[id], record.status == .ready else { return nil }
        return record.virtualPath
    }

    func publishableFile(for id: String) -> (url: URL, filename: String, contentType: String, bytes: Int64?)? {
        guard let record = records[id], record.status == .ready else { return nil }
        return (record.localFileURL, record.filename, record.contentType, record.bytes)
    }

    func copyLocalFileWithBytes(
        from source: URL,
        to destination: URL,
        progress: @escaping @Sendable (TransferProgress) -> Void
    ) throws -> (url: URL, bytes: Int64) {
        MainThreadGuard.assertOffMain()
        let fm = FileManager.default
        guard fm.fileExists(atPath: source.path) else {
            throw CobaltError.api(code: "error.studio.not_found", httpStatus: 404)
        }
        let attrs = try fm.attributesOfItem(atPath: source.path)
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        progress(TransferProgress(bytes: 0, total: size))

        try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        var isDirectory: ObjCBool = false
        if fm.fileExists(atPath: destination.path, isDirectory: &isDirectory) {
            guard !isDirectory.boolValue else {
                throw CocoaError(.fileWriteInvalidFileName)
            }
            if source.standardizedFileURL != destination.standardizedFileURL {
                try fm.removeItem(at: destination)
            }
        }
        if source.standardizedFileURL != destination.standardizedFileURL {
            try fm.copyItem(at: source, to: destination)
        }
        progress(TransferProgress(bytes: size, total: size))
        return (destination, size)
    }

    private func waitForChange(id: String, timeoutSeconds: Int) async {
        guard records[id]?.status == .saving else { return }
        let waiterID = UUID()
        let timeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(timeoutSeconds))
            await self?.resumeWaiter(id: id, waiterID: waiterID)
        }
        defer { timeout.cancel() }

        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                if self.records[id]?.status != .saving {
                    continuation.resume()
                } else {
                    self.waiters[id, default: [:]][waiterID] = continuation
                }
            }
        } onCancel: {
            Task { [weak self] in
                await self?.resumeWaiter(id: id, waiterID: waiterID)
            }
        }
    }

    private func resumeWaiter(id: String, waiterID: UUID) {
        guard let cont = waiters[id]?.removeValue(forKey: waiterID) else { return }
        if waiters[id]?.isEmpty == true { waiters.removeValue(forKey: id) }
        cont.resume()
    }

    private func wakeWaiters(for id: String) {
        guard let list = waiters.removeValue(forKey: id) else { return }
        for cont in list.values {
            cont.resume()
        }
    }
}
