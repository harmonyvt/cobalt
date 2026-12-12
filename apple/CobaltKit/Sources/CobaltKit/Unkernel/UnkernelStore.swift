import Foundation
import Observation

/// `@MainActor` adapter bridging `AppLifecycle` (`LifecycleAware` & `Purgeable`) to `UnkernelEngine`
/// while keeping zero disk/JSON calls in main-thread code (ARCHITECTURE.md Rules 1 & 9).
@MainActor
final class UnkernelLifecycleAdapter: LifecycleAware, Purgeable {
    private let onLifecycle: @MainActor (LifecycleEvent, LifecycleSnapshot) -> Void
    private let onPurge: @MainActor (PurgeLevel) -> Void

    init(
        onLifecycle: @escaping @MainActor (LifecycleEvent, LifecycleSnapshot) -> Void,
        onPurge: @escaping @MainActor (PurgeLevel) -> Void
    ) {
        self.onLifecycle = onLifecycle
        self.onPurge = onPurge
    }

    func lifecycle(_ event: LifecycleEvent, snapshot: LifecycleSnapshot) {
        onLifecycle(event, snapshot)
    }

    func purge(_ level: PurgeLevel) {
        onPurge(level)
    }
}

/// Primary workspace pane selection hoisted out of `TerminalScreen` so it survives layout swaps.
public enum TerminalPrimaryPane: String, Sendable, Equatable, CaseIterable {
    case chat, shell
}

/// Compact workspace pane selection hoisted out of `TerminalScreen`.
public enum TerminalCompactPane: String, Sendable, Equatable, CaseIterable {
    case chat, shell, activity, files
}

/// Regular-width trailing inspector pane selection hoisted out of `TerminalScreen`.
public enum TerminalInspectorPane: String, Sendable, Equatable, CaseIterable {
    case activity, files, runtime
}

/// Display-only `@MainActor @Observable` facade over `UnkernelEngine` (ARCHITECTURE.md Rules 1 & 2).
///
/// Subscribes to `engine.snapshots()` and `engine.activityStream()` using strict equality-gated assignment
/// so unchanged values never invalidate SwiftUI views.
@MainActor
@Observable
public final class UnkernelStore {
    public private(set) var snapshot: UnkernelSnapshot
    public private(set) var activities: [UnkernelActivityEvent]
    public private(set) var latestRunningMCPActivity: UnkernelActivityEvent?
    public private(set) var localMcpStatus: UnkernelMcpServerStatus
    public private(set) var relaySnapshot: KernelRelaySnapshot
    public private(set) var llmStatus: UnkernelLLMServerStatus
    public private(set) var downloadState: UnkernelDownloadState
    public private(set) var installedImageList: [UnkernelInstalledImage]
    public private(set) var lastRouteReceipt: ComputeRouteReceipt?
    public private(set) var isBootingForCapture: Bool
    public private(set) var bridgeError: String?
    /// Optional handoff signal (e.g. `"chat"`, `"shell"`, `"activity"`, `"files"`) allowing
    /// other screens (`ChatScreen`, `ChatToolCards`, `AppShell`) to deep-link into a specific `TerminalScreen` section.
    public var desiredTerminalSection: String?
    /// Hoisted `TerminalScreen` UI state that survives compact/regular layout swaps.
    public var terminalPrimaryPane: TerminalPrimaryPane = .shell
    public var terminalCompactPane: TerminalCompactPane = .shell
    public var terminalInspectorPane: TerminalInspectorPane = .activity
    public var showTerminalInspector: Bool = true
    public var selectedPTYSessionId: String? = nil
    public var terminalFontSize: Int = 13
    public var lastTrackedTerminalSection: String? = nil

    public let engine: UnkernelEngine
    public let localMcp: UnkernelMcpServer
    public let relay: KernelRelayClient
    public let llmServer: UnkernelLLMServer
    public let downloader: UnkernelRootfsDownloader
    public let acp: UnkernelACPStore

    /// True while any interactive PTY is open, a guest/MCP command is actively running, an ACP session is active,
    /// or a rootfs download is active.
    /// Views (e.g. `TerminalScreen` / `AppShell`) bind this to `UIApplication.shared.isIdleTimerDisabled`.
    public var shouldKeepScreenAwake: Bool {
        !snapshot.activePTYs.filter({ !$0.exited }).isEmpty
            || activities.contains(where: \.running)
            || acp.snapshot.isActive
            || downloadState.phase == .downloading
            || downloadState.phase == .verifying
            || downloadState.phase == .installing
    }

    @ObservationIgnored private let deviceId: String
    @ObservationIgnored private var snapshotTask: Task<Void, Never>?
    @ObservationIgnored private var activityTask: Task<Void, Never>?
    @ObservationIgnored private var localMcpTask: Task<Void, Never>?
    @ObservationIgnored private var relayTask: Task<Void, Never>?
    @ObservationIgnored private var llmTask: Task<Void, Never>?
    @ObservationIgnored private var routeReceiptTask: Task<Void, Never>?
    @ObservationIgnored private var bootingForCaptureTask: Task<Void, Never>?
    @ObservationIgnored private var rootfsDownloadTask: Task<URL, Error>?
    @ObservationIgnored private var activeRelayKey: String?

    public init(
        engine: UnkernelEngine,
        localMcp: UnkernelMcpServer? = nil,
        relay: KernelRelayClient? = nil,
        llmServer: UnkernelLLMServer? = nil,
        downloader: UnkernelRootfsDownloader = UnkernelRootfsDownloader(),
        acp: UnkernelACPStore? = nil,
        deviceId: String? = nil,
        initialSnapshot: UnkernelSnapshot = .initial,
        initialActivities: [UnkernelActivityEvent] = [],
        initialLocalMcpStatus: UnkernelMcpServerStatus = .stopped,
        initialRelaySnapshot: KernelRelaySnapshot = .initial,
        initialLLMStatus: UnkernelLLMServerStatus = .stopped,
        initialDownloadState: UnkernelDownloadState = .idle,
        initialInstalledImages: [UnkernelInstalledImage] = [],
        initialRouteReceipt: ComputeRouteReceipt? = nil,
        initialBootingForCapture: Bool = false
    ) {
        let resolvedDeviceId = deviceId ?? Self.resolveDeviceId()
        self.engine = engine
        self.deviceId = resolvedDeviceId
        self.localMcp = localMcp ?? UnkernelMcpServer(engine: engine, deviceId: resolvedDeviceId)
        self.relay = relay ?? KernelRelayClient(engine: engine, autoRegisterLifecycle: false)
        let resolvedLLM = llmServer ?? UnkernelLLMServer()
        self.llmServer = resolvedLLM
        self.downloader = downloader
        self.acp = acp ?? UnkernelACPStore(
            engine: engine,
            llmServer: resolvedLLM,
            threadStore: RunningTests.now ? .inMemory() : UnkernelFxThreadStore()
        )
        self.snapshot = initialSnapshot
        self.activities = initialActivities
        self.latestRunningMCPActivity = initialActivities.first(where: { $0.running && $0.caller.isMCP })
        self.localMcpStatus = initialLocalMcpStatus
        self.relaySnapshot = initialRelaySnapshot
        self.llmStatus = initialLLMStatus
        self.downloadState = initialDownloadState
        self.installedImageList = initialInstalledImages
        self.lastRouteReceipt = initialRouteReceipt
        self.isBootingForCapture = initialBootingForCapture
        self.desiredTerminalSection = nil
    }

    private static func resolveDeviceId() -> String {
        if RunningTests.now {
            return "test-device"
        }
        let defaults = AppGroup.defaults()
        let key = "unkernel.deviceId"
        if let existing = defaults.string(forKey: key), !existing.isEmpty {
            return existing
        }
        let fresh = UUID().uuidString.lowercased()
        defaults.set(fresh, forKey: key)
        return fresh
    }

    /// Zero-WebView preview store backed by `PreviewUnkernelRuntime`.
    public static func preview(
        profile: UnkernelProfile = .full,
        runtime: PreviewUnkernelRuntime = PreviewUnkernelRuntime(),
        llmServer: UnkernelLLMServer? = nil
    ) -> UnkernelStore {
        let bridge = try! UnkernelNinePBridge()
        let engine = UnkernelEngine(
            runtime: runtime,
            nineP: bridge,
            profile: profile,
            autoRegisterLifecycle: false
        )
        let mcp = UnkernelMcpServer(
            engine: engine,
            tokenStore: .inMemory(initialToken: "preview-unkernel-token"),
            deviceId: "preview-device",
            deviceName: "preview-device"
        )
        let relay = KernelRelayClient(engine: engine, autoRegisterLifecycle: false)
        let llm = llmServer ?? UnkernelLLMServer(
            appleBackend: UnavailableAppleModelBackend(reason: "Preview mode")
        )
        return UnkernelStore(
            engine: engine,
            localMcp: mcp,
            relay: relay,
            llmServer: llm,
            acp: UnkernelACPStore(engine: engine, llmServer: llm, threadStore: .inMemory()),
            deviceId: "preview-device"
        )
    }

    /// Starts observing engine, local MCP, and relay streams with equality-gated updates.
    public func startObserving() {
        if snapshotTask == nil {
            let eng = engine
            snapshotTask = Task { [weak self] in
                let stream = await eng.snapshots()
                for await next in stream {
                    guard let self, !Task.isCancelled else { break }
                    self.applySnapshot(next)
                }
            }
        }
        if activityTask == nil {
            let eng = engine
            activityTask = Task { [weak self] in
                let stream = await eng.activityStream()
                for await next in stream {
                    guard let self, !Task.isCancelled else { break }
                    if next != self.activities {
                        self.activities = next
                    }
                    let nextRunningMCP = next.first(where: { $0.running && $0.caller.isMCP })
                    if nextRunningMCP != self.latestRunningMCPActivity {
                        self.latestRunningMCPActivity = nextRunningMCP
                    }
                }
            }
        }
        if localMcpTask == nil {
            let mcp = localMcp
            localMcpTask = Task { [weak self] in
                let stream = await mcp.statusStream()
                for await next in stream {
                    guard let self, !Task.isCancelled else { break }
                    if next != self.localMcpStatus {
                        self.localMcpStatus = next
                    }
                }
            }
        }
        if relayTask == nil {
            let rel = relay
            relayTask = Task { [weak self] in
                let stream = await rel.snapshots()
                for await next in stream {
                    guard let self, !Task.isCancelled else { break }
                    if next != self.relaySnapshot {
                        self.relaySnapshot = next
                    }
                }
            }
        }
        if llmTask == nil {
            let llm = llmServer
            llmTask = Task { [weak self] in
                let stream = await llm.statusStream()
                for await next in stream {
                    guard let self, !Task.isCancelled else { break }
                    if next != self.llmStatus {
                        self.llmStatus = next
                    }
                }
            }
        }
        if routeReceiptTask == nil {
            let eng = engine
            routeReceiptTask = Task { [weak self] in
                let stream = await eng.routeReceiptStream()
                for await next in stream {
                    guard let self, !Task.isCancelled else { break }
                    if next != self.lastRouteReceipt {
                        self.lastRouteReceipt = next
                    }
                }
            }
        }
        if bootingForCaptureTask == nil {
            let eng = engine
            bootingForCaptureTask = Task { [weak self] in
                let stream = await eng.bootingForCaptureStream()
                for await next in stream {
                    guard let self, !Task.isCancelled else { break }
                    if next != self.isBootingForCapture {
                        self.isBootingForCapture = next
                    }
                }
            }
        }
        acp.startObserving()
    }

    public func stopObserving() {
        snapshotTask?.cancel()
        snapshotTask = nil
        activityTask?.cancel()
        activityTask = nil
        localMcpTask?.cancel()
        localMcpTask = nil
        relayTask?.cancel()
        relayTask = nil
        llmTask?.cancel()
        llmTask = nil
        routeReceiptTask?.cancel()
        routeReceiptTask = nil
        bootingForCaptureTask?.cancel()
        bootingForCaptureTask = nil
        acp.stopObserving()
    }

    // MARK: - Async Intents for SwiftUI Views

    @discardableResult
    public func boot(
        profile: UnkernelProfile? = nil,
        imageName: String? = nil,
        allowLanEgress: Bool? = nil
    ) async throws -> UnkernelSnapshot {
        let next = try await engine.boot(profile: profile, imageName: imageName, allowLanEgress: allowLanEgress)
        applySnapshot(next)
        return next
    }

    @discardableResult
    public func restart(
        profile: UnkernelProfile? = nil,
        memoryCapMB: Int? = nil
    ) async throws -> UnkernelSnapshot {
        let next = try await engine.restart(profile: profile, memoryCapMB: memoryCapMB)
        applySnapshot(next)
        return next
    }

    public func shutdown() async {
        await engine.shutdown()
        let next = await engine.currentSnapshot()
        applySnapshot(next)
    }

    /// Refreshes live VM JIT/RAM/services, host process Jetsam footprint, and MLX Metal telemetry
    /// on demand while the Runtime Inspector is visible.
    public func refreshStats() async {
        await engine.refreshHostMemoryTelemetry()
        await llmServer.refreshTelemetry()
        let nextLLM = await llmServer.currentStatus()
        if nextLLM != llmStatus {
            llmStatus = nextLLM
        }
        guard snapshot.state.isReady else {
            let nextHost = await engine.currentSnapshot()
            applySnapshot(nextHost)
            return
        }
        guard let latest = try? await engine.runtime.stats() else {
            let nextHost = await engine.currentSnapshot()
            applySnapshot(nextHost)
            return
        }
        guard snapshot.state.isReady else { return }
        var updated = await engine.currentSnapshot()
        updated.jitStats = latest.jit
        updated.ramMB = latest.ramMB
        updated.services = latest.services
        if updated != snapshot {
            snapshot = updated
        }
    }

    /// Updates the desired guest RAM cap override in MiB (applies on next boot or restart).
    public func setPreferredMemoryCapMB(_ memoryCapMB: Int?) async {
        await engine.setPreferredMemoryCapMB(memoryCapMB)
        let next = await engine.currentSnapshot()
        applySnapshot(next)
    }

    /// Releases resident on-device MLX weights from GPU/unified memory immediately.
    public func unloadLocalModel() async {
        await llmServer.unloadMLXModel()
        let next = await llmServer.currentStatus()
        if next != llmStatus { llmStatus = next }
        await engine.refreshHostMemoryTelemetry()
        let nextSnap = await engine.currentSnapshot()
        applySnapshot(nextSnap)
    }

    /// Preloads the selected on-device MLX model into Metal unified memory.
    public func preloadLocalModel() async throws {
        try await llmServer.preloadMLXModel()
        let next = await llmServer.currentStatus()
        if next != llmStatus { llmStatus = next }
        await engine.refreshHostMemoryTelemetry()
        let nextSnap = await engine.currentSnapshot()
        applySnapshot(nextSnap)
    }

    /// Clears transient Metal cache buffers without unloading resident MLX weights.
    public func clearLocalModelCache() async {
        await llmServer.clearMLXCache()
        let next = await llmServer.currentStatus()
        if next != llmStatus { llmStatus = next }
        await engine.refreshHostMemoryTelemetry()
        let nextSnap = await engine.currentSnapshot()
        applySnapshot(nextSnap)
    }

    /// Clears the last recorded LLM error banner.
    public func clearLLMError() async {
        await llmServer.clearLastError()
        let next = await llmServer.currentStatus()
        if next != llmStatus { llmStatus = next }
    }

    /// Replays startup LLM availability telemetry once analytics becomes active.
    public func replayStartupTelemetryIfNeeded() async {
        _ = await llmServer.currentStatus()
    }

    public func exec(
        _ command: String,
        cwd: String? = nil,
        env: [String: String]? = nil,
        timeoutMs: Int? = nil,
        caller: UnkernelCaller = .user,
        tool: String = "exec"
    ) async throws -> UnkernelExecResult {
        try await engine.exec(command, cwd: cwd, env: env, timeoutMs: timeoutMs, caller: caller, tool: tool)
    }

    public func openPTY(
        name: String? = nil,
        shell: String = "/bin/sh",
        cwd: String = "/mnt/io",
        cols: Int = 80,
        rows: Int = 24,
        env: [String: String]? = nil,
        origin: UnkernelCaller = .user
    ) async throws -> UnkernelPTYInfo {
        let info = try await engine.openPTY(
            name: name,
            shell: shell,
            cwd: cwd,
            cols: cols,
            rows: rows,
            env: env,
            origin: origin
        )
        let next = await engine.currentSnapshot()
        if next != snapshot { snapshot = next }
        return info
    }

    public func writePTY(sessionId: String, data: Data) async throws {
        try await engine.writePTY(sessionId: sessionId, data: data)
    }

    public func writePTY(sessionId: String, text: String) async throws {
        try await engine.writePTY(sessionId: sessionId, text: text)
    }

    public func readPTY(
        sessionId: String,
        sinceSeq: UInt64 = 0,
        maxBytes: Int? = nil
    ) async throws -> UnkernelPTYReadResult {
        try await engine.readPTY(sessionId: sessionId, sinceSeq: sinceSeq, maxBytes: maxBytes)
    }

    public func resizePTY(sessionId: String, cols: Int, rows: Int) async throws {
        try await engine.resizePTY(sessionId: sessionId, cols: cols, rows: rows)
    }

    public func signalPTY(sessionId: String, signal: UnkernelPTYSignal) async throws {
        try await engine.signalPTY(sessionId: sessionId, signal: signal)
    }

    public func closePTY(sessionId: String) async throws {
        try await engine.closePTY(sessionId: sessionId)
        let next = await engine.currentSnapshot()
        if next != snapshot { snapshot = next }
    }

    public func ptyWebSocketURL(sessionId: String) async -> URL? {
        await engine.ptyWebSocketURL(sessionId: sessionId)
    }

    public func terminalWebURL(sessionId: String, fontSize: Int = 13) async -> URL? {
        await engine.terminalWebURL(sessionId: sessionId, fontSize: fontSize)
    }

    public func applyBridgeSettings(
        localMcpEnabled: Bool,
        localMcpAllowLan: Bool,
        relayEnabled: Bool,
        relayAllowRemoteBox: Bool,
        apiBaseURL: URL?,
        apiKey: String?
    ) async {
        bridgeError = nil

        if localMcpEnabled {
            let bindMode: UnkernelMcpBindMode = localMcpAllowLan ? .lan : .loopback
            do {
                let status = try await localMcp.start(
                    bindMode: bindMode,
                    preferredPort: UnkernelMcpServer.defaultPort,
                    advertiseBonjour: localMcpAllowLan
                )
                if status != localMcpStatus { localMcpStatus = status }
            } catch {
                bridgeError = error.localizedDescription
                let status = await localMcp.currentStatus()
                if status != localMcpStatus { localMcpStatus = status }
            }
        } else {
            await localMcp.stop()
            let status = await localMcp.currentStatus()
            if status != localMcpStatus { localMcpStatus = status }
        }

        let trimmedKey = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if relayEnabled, let apiBaseURL, !trimmedKey.isEmpty {
            let targetKey = "\(apiBaseURL.absoluteString)|\(trimmedKey)|\(deviceId)"
            let currentRelay = await relay.currentSnapshot()
            if activeRelayKey == targetKey,
               currentRelay.state == .connected || currentRelay.state == .connecting || currentRelay.state == .paused
            {
                await relay.setAllowRemoteBox(relayAllowRemoteBox)
            } else {
                activeRelayKey = targetKey
                let name = localMcp.dispatcher.deviceName
                await relay.connect(
                    apiBaseURL: apiBaseURL,
                    bearerToken: trimmedKey,
                    deviceId: deviceId,
                    deviceName: name,
                    allowRemoteBox: relayAllowRemoteBox
                )
            }
        } else {
            activeRelayKey = nil
            await relay.disconnect()
        }

        let updatedLocal = await localMcp.currentStatus()
        if updatedLocal != localMcpStatus { localMcpStatus = updatedLocal }

        let updatedRelay = await relay.currentSnapshot()
        if updatedRelay != relaySnapshot { relaySnapshot = updatedRelay }

        let nextSnap = await engine.currentSnapshot()
        applySnapshot(nextSnap)
    }

    /// Configures `UnkernelLLMServer` (Apple `FoundationModels` + downloaded MLX + host-proxied Cloud + optional Mac/LAN),
    /// registers its isolated loopback port with `UnkernelEngine` / Wisp (`cobalt-llm.internal:80`),
    /// syncs `/mnt/io/.fx/settings.json` off-main while preserving existing manual cloud API keys, and updates `llmStatus`.
    public func applyLLMSettings(
        preset: UnkernelLLMProviderPreset,
        lanBaseURL: URL? = nil,
        lanModelName: String = "qwen3-coder:30b",
        lanAPIKey: String? = nil,
        mlxDescriptor: LocalModelDescriptor? = nil,
        mlxDirectory: URL? = nil,
        mlxOptions: LocalModelInferenceOptions = LocalModelInferenceOptions(),
        cloudConfig: UnkernelCloudConfiguration? = nil
    ) async {
        await acp.client.setLLMPreset(preset)
        await llmServer.clearLastError()
        await llmServer.configureLAN(baseURL: lanBaseURL, modelName: lanModelName, apiKey: lanAPIKey)
        await llmServer.configureMLX(descriptor: mlxDescriptor, directory: mlxDirectory, options: mlxOptions)
        await llmServer.configureCloud(cloudConfig)
        var status = await llmServer.currentStatus()

        let shouldRun = (preset != .cloud)
            || status.cloudStatus.configured
            || (status.lanBaseURL != nil)
            || status.appleStatus.available
            || status.mlxStatus.ready
        if shouldRun {
            do {
                let port = try await llmServer.start()
                await engine.setLLMProxyPort(port)
            } catch {
                await engine.setLLMProxyPort(nil)
            }
        } else {
            await llmServer.stop()
            await engine.setLLMProxyPort(nil)
        }

        status = await llmServer.currentStatus()
        if status != llmStatus {
            llmStatus = status
        }

        let resolvedModelLabel: String? = switch preset {
        case .appleLocal:
            status.appleStatus.available ? "apple local" : nil
        case .onDeviceMLX:
            status.mlxStatus.displayName?.lowercased() ?? mlxDescriptor?.displayName.lowercased()
        case .macLan:
            status.lanModelName.isEmpty ? nil : "lan · \(status.lanModelName.lowercased())"
        case .cloud:
            "cloud"
        }
        acp.updateModelContext(preset: preset, modelLabel: resolvedModelLabel)

        try? await engine.syncFxSettings(
            preset: preset,
            appleStatus: status.appleStatus,
            mlxStatus: status.mlxStatus,
            cloudStatus: status.cloudStatus,
            lanModelName: status.lanModelName
        )
    }

    /// Refreshes `llmStatus` from `UnkernelLLMServer` (for example after unloading MLX weights).
    public func refreshLLMStatus() async {
        let next = await llmServer.currentStatus()
        if next != llmStatus {
            llmStatus = next
        }
    }

    /// Fetches live models from a cloud provider via `UnkernelLLMServer` off-main.
    public func fetchCloudModels(configuration: UnkernelCloudConfiguration) async throws -> [UnkernelCloudModelDescriptor] {
        try await llmServer.fetchCloudModels(configuration: configuration)
    }

    /// Tests connectivity and API key auth against a cloud provider via `UnkernelLLMServer` off-main.
    public func testCloudConnection(configuration: UnkernelCloudConfiguration) async -> UnkernelCloudTestResult {
        await llmServer.testCloudConnection(configuration: configuration)
    }

    public func localMcpSnippets() async throws -> UnkernelMcpClientSnippets {
        try await localMcp.clientSnippets()
    }

    @discardableResult
    public func rotateLocalMcpToken() async throws -> String {
        try await localMcp.rotateToken()
    }

    public func importRootfsImage(from securityScopedURL: URL) async throws -> String {
        let name = try await engine.importRootfsImage(from: securityScopedURL)
        await refreshInstalledImages()
        let next = await engine.currentSnapshot()
        if next != snapshot { snapshot = next }
        return name
    }

    public func installedImages() async -> [(name: String, bytes: Int64)] {
        await engine.installedImages()
    }

    /// Scans installed `.erofs` images off-main, updates `installedImageList` with equality gating,
    /// and recomputes `downloadState.availableUpdateVersion` if a manifest is cached.
    public func refreshInstalledImages() async {
        let next = await engine.installedImageDetails()
        if next != installedImageList {
            installedImageList = next
        }
        if let manifest = downloadState.remoteManifest {
            let updateVersion = UnkernelRootfsDownloader.availableUpdateVersion(
                manifest: manifest,
                installedImages: next,
                preferredProfile: snapshot.profile
            )
            if downloadState.availableUpdateVersion != updateVersion {
                var updated = downloadState
                updated.availableUpdateVersion = updateVersion
                downloadState = updated
            }
        }
    }

    /// Fetches `GET /unkernel/manifest`, refreshes installed images, and updates `downloadState.availableUpdateVersion`.
    @discardableResult
    public func checkForRootfsManifest(
        apiBaseURL: URL,
        apiKey: String
    ) async throws -> UnkernelRootfsManifest {
        if !downloadState.isActive {
            var checking = downloadState
            checking.phase = .checking
            checking.error = nil
            setDownloadStateIfChanged(checking)
        }

        do {
            let manifest = try await downloader.fetchManifest(apiBaseURL: apiBaseURL, apiKey: apiKey)
            let installed = await engine.installedImageDetails()
            if installed != installedImageList {
                installedImageList = installed
            }
            let updateVersion = UnkernelRootfsDownloader.availableUpdateVersion(
                manifest: manifest,
                installedImages: installed,
                preferredProfile: snapshot.profile
            )
            var next = downloadState
            if next.phase == .checking {
                next.phase = .idle
            }
            next.error = nil
            next.remoteManifest = manifest
            next.availableUpdateVersion = updateVersion
            setDownloadStateIfChanged(next)
            return manifest
        } catch is CancellationError {
            if downloadState.phase == .checking {
                var next = downloadState
                next.phase = .idle
                next.error = nil
                setDownloadStateIfChanged(next)
            }
            throw CancellationError()
        } catch {
            var next = downloadState
            next.phase = .failed
            next.error = error.localizedDescription
            setDownloadStateIfChanged(next)
            throw error
        }
    }

    /// Downloads, verifies (streaming SHA-256), and atomically installs the `.erofs` image for `profile`.
    @discardableResult
    public func downloadRootfs(
        profile: UnkernelProfile,
        apiBaseURL: URL,
        apiKey: String,
        destinationDirectory: URL? = nil
    ) async throws -> URL {
        cancelRootfsDownload()

        let existingManifest = downloadState.remoteManifest
        let dl = downloader
        let eng = engine
        let onProgress: @Sendable (UnkernelDownloadState) -> Void = { [weak self] progress in
            Task { @MainActor [weak self] in
                self?.applyDownloadProgress(progress)
            }
        }

        let task = Task<URL, Error> { [weak self] in
            let manifest: UnkernelRootfsManifest
            if let cached = existingManifest,
               cached.images.contains(where: { $0.profile == profile || $0.name == profile.defaultImageName })
            {
                manifest = cached
            } else {
                self?.applyManifestCheckPhase()
                manifest = try await dl.fetchManifest(apiBaseURL: apiBaseURL, apiKey: apiKey)
                self?.applyFetchedManifest(manifest)
            }

            guard let image = manifest.images.first(where: { $0.profile == profile })
                ?? manifest.images.first(where: { $0.name == profile.defaultImageName })
            else {
                throw UnkernelDownloadError.imageNotFoundInManifest(profile)
            }

            let targetDir: URL
            if let destinationDirectory {
                targetDir = destinationDirectory
            } else {
                targetDir = await eng.rootfsStorageDirectory()
            }

            let installedURL = try await dl.downloadImage(
                image,
                apiBaseURL: apiBaseURL,
                apiKey: apiKey,
                destinationDir: targetDir,
                onProgress: onProgress
            )

            await eng.registerInstalledImage(name: image.name, url: installedURL)
            return installedURL
        }

        rootfsDownloadTask = task
        do {
            let installedURL = try await task.value
            rootfsDownloadTask = nil
            await refreshInstalledImages()
            let nextSnap = await engine.currentSnapshot()
            if nextSnap != snapshot { snapshot = nextSnap }

            var finalState = downloadState
            finalState.phase = .completed
            finalState.error = nil
            setDownloadStateIfChanged(finalState)
            return installedURL
        } catch is CancellationError {
            rootfsDownloadTask = nil
            var next = downloadState
            next.phase = .idle
            next.error = nil
            setDownloadStateIfChanged(next)
            throw CancellationError()
        } catch UnkernelDownloadError.cancelled {
            rootfsDownloadTask = nil
            var next = downloadState
            next.phase = .idle
            next.error = nil
            setDownloadStateIfChanged(next)
            throw UnkernelDownloadError.cancelled
        } catch {
            rootfsDownloadTask = nil
            var next = downloadState
            next.phase = .failed
            next.error = error.localizedDescription
            setDownloadStateIfChanged(next)
            throw error
        }
    }

    /// Cancels any active rootfs download while preserving the `.part` file on disk for seamless resume.
    public func cancelRootfsDownload() {
        rootfsDownloadTask?.cancel()
        rootfsDownloadTask = nil
        if downloadState.isActive {
            var next = downloadState
            next.phase = .idle
            next.error = nil
            setDownloadStateIfChanged(next)
        }
    }

    /// Updates the engine's preferred profile immediately so subsequent `boot(profile: nil)` calls use it.
    public func setPreferredProfile(_ profile: UnkernelProfile) async {
        await engine.setPreferredProfile(profile)
        let next = await engine.currentSnapshot()
        if next != snapshot { snapshot = next }
        if let manifest = downloadState.remoteManifest {
            let updateVersion = UnkernelRootfsDownloader.availableUpdateVersion(
                manifest: manifest,
                installedImages: installedImageList,
                preferredProfile: profile
            )
            if downloadState.availableUpdateVersion != updateVersion {
                var updated = downloadState
                updated.availableUpdateVersion = updateVersion
                downloadState = updated
            }
        }
    }

    public func setIdleTimeoutSeconds(_ seconds: Int) async {
        await engine.setIdleTimeoutSeconds(seconds)
    }

    public func setAllowLanEgress(_ allow: Bool) async {
        await engine.setAllowLanEgress(allow)
    }

    public func guestFetch(
        port: UInt16,
        method: String = "GET",
        path: String,
        headers: [String: String] = [:],
        body: Data? = nil,
        timeoutMs: Int? = nil,
        caller: UnkernelCaller = .cobalt
    ) async throws -> UnkernelGuestHTTPResponse {
        try await engine.guestFetch(
            port: port,
            method: method,
            path: path,
            headers: headers,
            body: body,
            timeoutMs: timeoutMs,
            caller: caller
        )
    }

    @discardableResult
    public func ensureService(_ service: UnkernelService) async throws -> UnkernelServiceStatus {
        let status = try await engine.ensureService(service)
        let next = await engine.currentSnapshot()
        if next != snapshot { snapshot = next }
        return status
    }

    public func listFiles(mount: UnkernelMount = .io, path: String = "/") async throws -> [UnkernelFileEntry] {
        try await engine.listFiles(mount: mount, path: path)
    }

    public func listFilesWithHostURLs(
        mount: UnkernelMount = .io,
        path: String = "/"
    ) async throws -> (entries: [UnkernelFileEntry], hostURLs: [String: URL]) {
        try await engine.nineP.listFilesWithHostURLs(mount: mount, path: path)
    }

    public func importFile(from securityScopedURL: URL, to virtualPath: String) async throws -> Int64 {
        try await engine.nineP.importFile(from: securityScopedURL, to: virtualPath)
    }

    public func statFile(mount: UnkernelMount = .io, path: String) async throws -> UnkernelNinePStatResponse {
        try await engine.nineP.stat(mount: mount, virtualPath: path)
    }

    public func readFile(
        mount: UnkernelMount = .io,
        path: String,
        offset: UInt64 = 0,
        maxBytes: Int = 256 * 1024
    ) async throws -> (data: Data, totalSize: UInt64, eof: Bool) {
        try await engine.readFile(mount: mount, path: path, offset: offset, maxBytes: maxBytes)
    }

    public func writeFile(
        path: String,
        data: Data,
        append: Bool = false,
        mode: Int? = nil
    ) async throws -> UnkernelNinePWriteResponse {
        try await engine.writeFile(path: path, data: data, append: append, mode: mode)
    }

    public func deleteFile(
        mount: UnkernelMount = .io,
        path: String,
        isDirectory: Bool = false
    ) async throws {
        try await engine.deleteFile(mount: mount, path: path, isDirectory: isDirectory)
    }

    public func hostFileURL(mount: UnkernelMount = .io, path: String) async throws -> URL {
        try await engine.hostFileURL(mount: mount, path: path)
    }

    public func runSmokeTest(imageName: String? = nil, iterations: Int = 5) async throws -> UnkernelSmokeReport {
        let report = try await engine.runSmokeTest(imageName: imageName, iterations: iterations)
        let next = await engine.currentSnapshot()
        if next != snapshot { snapshot = next }
        return report
    }

    public func setMCPPaused(_ paused: Bool) async {
        await engine.setMCPPaused(paused)
        let next = await engine.currentSnapshot()
        if next != snapshot { snapshot = next }
    }

    public func clearActivityHistory() async {
        await engine.clearActivityHistory()
        let next = await engine.currentActivities()
        if next != activities { activities = next }
        let nextRunningMCP = next.first(where: { $0.running && $0.caller.isMCP })
        if nextRunningMCP != latestRunningMCPActivity {
            latestRunningMCPActivity = nextRunningMCP
        }
    }

    // MARK: - Private Download State Helpers

    private func applySnapshot(_ next: UnkernelSnapshot) {
        guard next != snapshot else { return }
        let readyChanged = next.state.isReady != snapshot.state.isReady
        snapshot = next
        if readyChanged && !RunningTests.now {
            EnergySampler.shared.setUnkernelRunning(next.state.isReady)
        }
    }

    private func setDownloadStateIfChanged(_ next: UnkernelDownloadState) {
        if next != downloadState {
            downloadState = next
        }
    }

    private func applyManifestCheckPhase() {
        var next = downloadState
        next.phase = .checking
        next.error = nil
        setDownloadStateIfChanged(next)
    }

    private func applyFetchedManifest(_ manifest: UnkernelRootfsManifest) {
        var next = downloadState
        next.remoteManifest = manifest
        next.availableUpdateVersion = UnkernelRootfsDownloader.availableUpdateVersion(
            manifest: manifest,
            installedImages: installedImageList,
            preferredProfile: snapshot.profile
        )
        setDownloadStateIfChanged(next)
    }

    private func applyDownloadProgress(_ progress: UnkernelDownloadState) {
        var merged = progress
        merged.remoteManifest = progress.remoteManifest ?? downloadState.remoteManifest
        merged.availableUpdateVersion = progress.availableUpdateVersion ?? downloadState.availableUpdateVersion
        setDownloadStateIfChanged(merged)
    }
}
