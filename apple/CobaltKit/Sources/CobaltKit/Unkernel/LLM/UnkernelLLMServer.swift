import Foundation
import Network

// MARK: - Server Lifecycle Errors

public enum UnkernelLLMServerError: Error, LocalizedError, Sendable, Equatable {
    case alreadyRunning
    case listenerFailed(String)
    case missingPort

    public var errorDescription: String? {
        switch self {
        case .alreadyRunning:
            return "UnkernelLLMServer is already running."
        case let .listenerFailed(msg):
            return "UnkernelLLMServer failed to start: \(msg)"
        case .missingPort:
            return "UnkernelLLMServer did not bind an ephemeral port."
        }
    }
}

// MARK: - UnkernelLLMServer

/// Isolated `127.0.0.1:0` OpenAI-compatible HTTP/1.1 + SSE proxy server for Unkernel Linux (`fx`).
///
/// Serves ONLY:
/// - `GET /health`
/// - `GET /apple/v1/models`
/// - `POST /apple/v1/chat/completions` (streaming SSE + non-streaming JSON via `UnkernelAppleModelBackend`)
/// - `GET /mlx/v1/models`
/// - `POST /mlx/v1/chat/completions` (streaming SSE + non-streaming JSON via `LocalModelRuntimeBackend`)
/// - `GET /lan/v1/models`
/// - `POST /lan/v1/chat/completions`
/// - `POST /lan/v1/responses`
/// - `GET /cloud/v1/models`
/// - `POST /cloud/v1/chat/completions` (OpenAI-compatible pass-through + Anthropic Messages adapter)
/// - `POST /cloud/v1/responses`
///
/// Completely isolated from `UnkernelLoopbackServer` (never exposes `/ctrl`, `/io`, `/block`, or bearer tokens).
public actor UnkernelLLMServer {
    private let appleBackend: any UnkernelAppleModelBackend
    private var mlxBackend: any LocalModelRuntimeBackend
    private let urlSession: URLSession
    private let listenerQueue = DispatchQueue(label: "com.capybaraharmony.cobalt.unkernel.llm", qos: .userInitiated)

    private var listener: NWListener?
    private var boundPort: UInt16 = 0
    private var connections: [UUID: LLMClientConnection] = [:]

    private var lanBaseURL: URL?
    private var lanModelName: String
    private var lanAPIKey: String?

    private var cloudConfig: UnkernelCloudConfiguration?
    private var cachedCloudStatus: UnkernelCloudStatus = .unconfigured

    private var mlxDescriptor: LocalModelDescriptor?
    private var mlxDirectory: URL?
    private var mlxOptions: LocalModelInferenceOptions = LocalModelInferenceOptions()
    private var mlxPhase: LocalModelInferencePhase = .idle
    private var cachedMLXStatus: UnkernelLocalMLXStatus = .unconfigured

    private var cachedAppleStatus: UnkernelAppleModelStatus
    private var hasResolvedAppleStatus = false
    private var lastTelemetryAppleStatus: UnkernelAppleModelStatus?
    private var requestsServed: Int = 0
    private var lastError: String?
    private var turnTelemetry: UnkernelLLMTurnTelemetry = .idle

    private var statusSubscribers: [UUID: AsyncStream<UnkernelLLMServerStatus>.Continuation] = [:]
    private var lastPublishedStatus: UnkernelLLMServerStatus?

    public init(
        appleBackend: (any UnkernelAppleModelBackend)? = nil,
        mlxBackend: (any LocalModelRuntimeBackend)? = nil,
        lanBaseURL: URL? = nil,
        lanModelName: String = "qwen3-coder:30b",
        lanAPIKey: String? = nil,
        cloudConfig: UnkernelCloudConfiguration? = nil,
        urlSession: URLSession = .shared
    ) {
        self.appleBackend = appleBackend ?? UnkernelAppleModelBackendFactory.makeDefault()
        let resolvedMLX = mlxBackend ?? UnavailableLocalModelBackend()
        self.mlxBackend = resolvedMLX
        self.lanBaseURL = Self.validatedLANURL(lanBaseURL)
        self.lanModelName = lanModelName
        self.lanAPIKey = lanAPIKey
        self.cloudConfig = cloudConfig
        self.cachedCloudStatus = cloudConfig?.statusSnapshot() ?? .unconfigured
        self.urlSession = urlSession
        self.cachedAppleStatus = .unavailable(reason: "Checking Apple on-device model availability…")
        self.cachedMLXStatus = UnkernelLocalMLXStatus(
            runtimeAvailable: resolvedMLX.isRuntimeSupported,
            ready: false,
            reason: resolvedMLX.isRuntimeSupported
                ? "Select a downloaded model in Settings."
                : "On-device MLX requires a physical Apple Silicon iPhone, iPad, or Mac."
        )
    }

    // MARK: - Lifecycle

    /// Starts an isolated `NWListener` bound strictly to `127.0.0.1:0` and returns the ephemeral port.
    public func start() async throws -> UInt16 {
        MainThreadGuard.assertOffMain()
        if listener != nil, boundPort > 0 {
            return boundPort
        }
        guard listener == nil else {
            throw UnkernelLLMServerError.alreadyRunning
        }

        cachedAppleStatus = await appleBackend.status()
        hasResolvedAppleStatus = true
        emitAppleStatusTelemetryIfChanged(cachedAppleStatus)

        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let params = NWParameters(tls: nil, tcp: tcp)
        params.allowLocalEndpointReuse = true
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)

        let nwListener = try NWListener(using: params)
        self.listener = nwListener

        let port: UInt16 = try await withCheckedThrowingContinuation { continuation in
            let gate = LLMStartContinuationGate(continuation)

            nwListener.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    if let assignedPort = nwListener.port?.rawValue, assignedPort > 0 {
                        gate.resume(returning: assignedPort)
                    } else {
                        gate.resume(throwing: UnkernelLLMServerError.missingPort)
                    }
                case let .failed(error):
                    gate.resume(throwing: UnkernelLLMServerError.listenerFailed(error.localizedDescription))
                    Task { await self?.stop() }
                case .cancelled:
                    gate.resume(throwing: UnkernelLLMServerError.listenerFailed("Cancelled before ready"))
                default:
                    break
                }
            }

            nwListener.newConnectionHandler = { [weak self] nwConn in
                Task { [weak self] in
                    await self?.accept(nwConn)
                }
            }

            nwListener.start(queue: listenerQueue)
        }

        self.boundPort = port
        self.lastError = nil
        publishStatusIfChanged()
        return port
    }

    /// Stops the listener and cancels all active client connections and in-flight streams.
    public func stop() async {
        MainThreadGuard.assertOffMain()
        listener?.stateUpdateHandler = nil
        listener?.newConnectionHandler = nil
        listener?.cancel()
        listener = nil
        boundPort = 0

        let active = connections.values
        connections.removeAll()
        for conn in active {
            conn.close()
        }

        await appleBackend.resetSession()
        publishStatusIfChanged()
    }

    public func port() -> UInt16 {
        boundPort
    }

    public func isRunning() -> Bool {
        listener != nil && boundPort > 0
    }

    // MARK: - LAN Configuration & Status

    /// Configures or clears the single allowed Mac / LAN upstream OpenAI-compatible server.
    public func configureLAN(baseURL: URL?, modelName: String, apiKey: String? = nil) {
        MainThreadGuard.assertOffMain()
        self.lanBaseURL = Self.validatedLANURL(baseURL)
        let trimmedModel = modelName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedModel.isEmpty {
            self.lanModelName = trimmedModel
        }
        let trimmedKey = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.lanAPIKey = (trimmedKey?.isEmpty == false) ? trimmedKey : nil
        publishStatusIfChanged()
    }

    /// Configures or clears the host-side Keychain-backed cloud provider served on `/cloud/v1/*`.
    public func configureCloud(_ configuration: UnkernelCloudConfiguration?) {
        MainThreadGuard.assertOffMain()
        self.cloudConfig = configuration
        self.cachedCloudStatus = configuration?.statusSnapshot() ?? .unconfigured
        publishStatusIfChanged()
    }

    /// Fetches live available models from the configured (or supplied) cloud provider's `/models` endpoint.
    public func fetchCloudModels(configuration: UnkernelCloudConfiguration? = nil) async throws -> [UnkernelCloudModelDescriptor] {
        MainThreadGuard.assertOffMain()
        let config = configuration ?? cloudConfig
        guard let config else {
            throw UnkernelLLMError.cloudUnconfigured("No cloud provider configured.")
        }
        guard let baseURL = UnkernelCloudConfiguration.validatedCloudURL(config.baseURL) else {
            throw UnkernelLLMError.invalidRequest("Cloud base URL must use https:// with a valid host.")
        }
        if config.provider.requiresAPIKey, (config.apiKey?.isEmpty ?? true) {
            throw UnkernelLLMError.cloudUnconfigured("Add your \(config.provider.displayName) API key in Settings.")
        }
        guard let modelsURL = Self.buildUpstreamURL(baseURL: baseURL, suffix: "/models", rawQuery: nil) else {
            throw UnkernelLLMError.invalidRequest("Could not construct upstream cloud models URL.")
        }

        var req = URLRequest(url: modelsURL)
        req.httpMethod = "GET"
        req.timeoutInterval = 20
        Self.applyCloudHeaders(to: &req, config: config, accept: "application/json")

        let (data, response) = try await urlSession.data(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw UnkernelLLMError.upstreamError(status: 502, message: "Upstream cloud provider returned a non-HTTP response.")
        }
        guard (200..<300).contains(http.statusCode) else {
            let envelope = Self.extractCloudErrorEnvelope(provider: config.provider, status: http.statusCode, data: data)
            throw UnkernelLLMError.upstreamError(status: http.statusCode, message: envelope.error.message)
        }
        return Self.parseCloudModelsList(data: data, provider: config.provider)
    }

    /// Tests connectivity and authentication against the configured (or supplied) cloud provider's `/models` endpoint.
    public func testCloudConnection(configuration: UnkernelCloudConfiguration? = nil) async -> UnkernelCloudTestResult {
        MainThreadGuard.assertOffMain()
        let startedAt = ContinuousClock.now
        let config = configuration ?? cloudConfig
        guard let config else {
            return UnkernelCloudTestResult(ok: false, latencyMs: 0, message: "No cloud provider configured.")
        }
        guard let baseURL = UnkernelCloudConfiguration.validatedCloudURL(config.baseURL) else {
            return UnkernelCloudTestResult(ok: false, latencyMs: 0, message: "Cloud base URL must start with https://.")
        }
        if config.provider.requiresAPIKey, (config.apiKey?.isEmpty ?? true) {
            return UnkernelCloudTestResult(ok: false, latencyMs: 0, message: "API key is required for \(config.provider.displayName).")
        }
        guard let modelsURL = Self.buildUpstreamURL(baseURL: baseURL, suffix: "/models", rawQuery: nil) else {
            return UnkernelCloudTestResult(ok: false, latencyMs: 0, message: "Invalid cloud endpoint URL.")
        }

        var req = URLRequest(url: modelsURL)
        req.httpMethod = "GET"
        req.timeoutInterval = 15
        Self.applyCloudHeaders(to: &req, config: config, accept: "application/json")

        do {
            let (data, response) = try await urlSession.data(for: req)
            let latencyMs = UnkernelTelemetry.elapsedMs(since: startedAt)
            guard let http = response as? HTTPURLResponse else {
                return UnkernelCloudTestResult(ok: false, latencyMs: latencyMs, message: "Non-HTTP response from \(config.provider.displayName).")
            }
            guard (200..<300).contains(http.statusCode) else {
                let envelope = Self.extractCloudErrorEnvelope(provider: config.provider, status: http.statusCode, data: data)
                let summary: String
                switch http.statusCode {
                case 401:
                    summary = "Invalid API key (HTTP 401)."
                case 403:
                    summary = "Access forbidden (HTTP 403)."
                case 429:
                    summary = "Rate limited (HTTP 429)."
                default:
                    summary = "HTTP \(http.statusCode): \(envelope.error.message)"
                }
                return UnkernelCloudTestResult(ok: false, latencyMs: latencyMs, message: summary)
            }
            let models = Self.parseCloudModelsList(data: data, provider: config.provider)
            let count = models.count
            let detail = count > 0
                ? "Connected (\(latencyMs)ms · \(count) \(count == 1 ? "model" : "models"))"
                : "Connected (\(latencyMs)ms)"
            return UnkernelCloudTestResult(ok: true, latencyMs: latencyMs, modelCount: count, message: detail)
        } catch {
            let latencyMs = UnkernelTelemetry.elapsedMs(since: startedAt)
            return UnkernelCloudTestResult(
                ok: false,
                latencyMs: latencyMs,
                message: "Connection failed: \(error.localizedDescription)"
            )
        }
    }

    /// Injects a concrete on-device MLX runtime backend (e.g., `MLXLocalModelBackend` from the app target).
    public func setMLXBackend(_ backend: any LocalModelRuntimeBackend) async {
        MainThreadGuard.assertOffMain()
        self.mlxBackend = backend
        await refreshCachedMLXStatus()
        publishStatusIfChanged()
    }

    /// Configures the active downloaded on-device MLX model served on `/mlx/v1/*`.
    public func configureMLX(
        descriptor: LocalModelDescriptor?,
        directory: URL?,
        options: LocalModelInferenceOptions
    ) async {
        MainThreadGuard.assertOffMain()
        if self.mlxDescriptor?.id != descriptor?.id || self.mlxDirectory?.path != directory?.path {
            self.mlxPhase = .idle
            self.lastError = nil
        }
        self.mlxDescriptor = descriptor
        self.mlxDirectory = directory
        self.mlxOptions = options
        await mlxBackend.setMetalCacheLimit(bytes: options.metalCacheLimitMB * 1024 * 1024)
        await refreshCachedMLXStatus()
        publishStatusIfChanged()
    }

    /// Releases resident MLX weights from GPU/unified memory immediately (files remain on disk).
    public func unloadMLXModel() async {
        MainThreadGuard.assertOffMain()
        await mlxBackend.unloadModel()
        await refreshCachedMLXStatus()
        publishStatusIfChanged()
    }

    /// Preloads the currently configured MLX model into Metal unified memory.
    public func preloadMLXModel() async throws {
        MainThreadGuard.assertOffMain()
        guard let desc = mlxDescriptor, let dir = mlxDirectory else {
            throw UnkernelLLMError.modelUnavailable("No downloaded on-device MLX model is selected.")
        }
        do {
            try await mlxBackend.loadModel(descriptor: desc, directory: dir, options: mlxOptions)
            lastError = nil
            await refreshCachedMLXStatus()
            publishStatusIfChanged()
        } catch {
            lastError = error.localizedDescription
            await refreshCachedMLXStatus()
            publishStatusIfChanged()
            throw error
        }
    }

    /// Clears transient Metal cache buffers immediately without unloading resident weights.
    public func clearMLXCache() async {
        MainThreadGuard.assertOffMain()
        await mlxBackend.clearMetalCache()
        await refreshCachedMLXStatus()
        publishStatusIfChanged()
    }

    /// Clears the last recorded LLM error banner.
    public func clearLastError() {
        guard lastError != nil else { return }
        lastError = nil
        publishStatusIfChanged()
    }

    /// Refreshes live Metal memory, residency phase, and token throughput counters.
    public func refreshTelemetry() async {
        MainThreadGuard.assertOffMain()
        await refreshCachedMLXStatus()
        publishStatusIfChanged()
    }

    private func refreshCachedMLXStatus() async {
        let supported = mlxBackend.isRuntimeSupported
        let loadedID = await mlxBackend.loadedModelID()
        let telemetry = await mlxBackend.runtimeTelemetry()
        guard let desc = mlxDescriptor, let dir = mlxDirectory else {
            cachedMLXStatus = UnkernelLocalMLXStatus(
                runtimeAvailable: supported,
                ready: false,
                contextWindow: mlxOptions.contextCap,
                loadedInMemory: loadedID != nil,
                phase: mlxPhase,
                telemetry: telemetry,
                reason: supported
                    ? "Download and select an on-device MLX model in Settings."
                    : "On-device MLX requires a physical Apple Silicon iPhone, iPad, or Mac."
            )
            return
        }
        let dirExists = FileManager.default.fileExists(atPath: dir.path)
        let ready = supported && dirExists
        let reason: String?
        if !supported {
            reason = "On-device MLX inference is unavailable in iOS Simulator."
        } else if !dirExists {
            reason = "Model weights missing on disk. Re-download \(desc.displayName)."
        } else {
            reason = nil
        }
        cachedMLXStatus = UnkernelLocalMLXStatus(
            runtimeAvailable: supported,
            ready: ready,
            modelID: desc.id,
            displayName: desc.displayName,
            repoID: desc.repoID,
            contextWindow: min(desc.maxContextWindow, mlxOptions.contextCap),
            supportsToolCalling: desc.supportsTools,
            supportsVision: desc.supportsVision,
            loadedInMemory: loadedID == desc.id,
            phase: mlxPhase,
            telemetry: telemetry,
            reason: reason
        )
    }

    /// Refreshes on-device Apple and MLX model status and returns a snapshot of the server state.
    public func currentStatus() async -> UnkernelLLMServerStatus {
        MainThreadGuard.assertOffMain()
        cachedAppleStatus = await appleBackend.status()
        await refreshCachedMLXStatus()
        hasResolvedAppleStatus = true
        emitAppleStatusTelemetryIfChanged(cachedAppleStatus)
        let snapshot = makeStatusSnapshot()
        publishStatusIfChanged(snapshot)
        return snapshot
    }

    /// Streams equality-gated `UnkernelLLMServerStatus` updates (immediately yielding the current status).
    public func statusStream() -> AsyncStream<UnkernelLLMServerStatus> {
        let id = UUID()
        let initial = makeStatusSnapshot()
        return AsyncStream { continuation in
            statusSubscribers[id] = continuation
            continuation.yield(initial)
            continuation.onTermination = { [weak self] _ in
                Task { await self?.removeStatusSubscriber(id) }
            }
        }
    }

    private func removeStatusSubscriber(_ id: UUID) {
        statusSubscribers.removeValue(forKey: id)
    }

    private func makeStatusSnapshot() -> UnkernelLLMServerStatus {
        UnkernelLLMServerStatus(
            running: listener != nil && boundPort > 0,
            port: boundPort,
            appleStatus: cachedAppleStatus,
            mlxStatus: cachedMLXStatus,
            cloudStatus: cachedCloudStatus,
            lanBaseURL: lanBaseURL,
            lanModelName: lanModelName,
            requestsServed: requestsServed,
            lastError: lastError,
            turnTelemetry: turnTelemetry
        )
    }

    private func publishStatusIfChanged(_ explicit: UnkernelLLMServerStatus? = nil) {
        let snapshot = explicit ?? makeStatusSnapshot()
        guard snapshot != lastPublishedStatus else { return }
        lastPublishedStatus = snapshot
        for continuation in statusSubscribers.values {
            continuation.yield(snapshot)
        }
    }

    private func recordRequestServed() async {
        requestsServed += 1
        lastError = nil
        await refreshCachedMLXStatus()
        publishStatusIfChanged()
    }

    /// Returns the most recent server-side LLM error, if any (used by `UnkernelACPClient` on timeout/failure).
    public func currentLastError() -> String? {
        lastError
    }

    private func beginTurn(modelName: String, loadingWeights: Bool) {
        lastError = nil
        turnTelemetry.phase = loadingWeights
            ? .loadingWeights(modelName: modelName, progress: nil)
            : .prefilling(modelName: modelName)
        turnTelemetry.lastErrorMessage = nil
        turnTelemetry.lastErrorStatusCode = nil
        publishStatusIfChanged()
    }

    private func updateTurnPhase(_ phase: UnkernelLLMTurnPhase) {
        guard turnTelemetry.phase != phase else { return }
        turnTelemetry.phase = phase
        publishStatusIfChanged()
    }

    private func finishTurn(tokensPerSecond: Double?, refreshMLX: Bool = false) async {
        turnTelemetry.phase = .idle
        if let tokensPerSecond, tokensPerSecond.isFinite, tokensPerSecond > 0 {
            turnTelemetry.lastTokensPerSecond = (tokensPerSecond * 10).rounded() / 10
        }
        if refreshMLX {
            mlxPhase = .idle
            await refreshCachedMLXStatus()
        }
        publishStatusIfChanged()
    }

    private func recordError(_ message: String, modelName: String? = nil, statusCode: Int? = nil) async {
        lastError = message
        turnTelemetry.errorSequence += 1
        turnTelemetry.lastErrorMessage = message
        turnTelemetry.lastErrorStatusCode = statusCode
        turnTelemetry.phase = .failed(modelName: modelName, message: message, statusCode: statusCode)
        await refreshCachedMLXStatus()
        publishStatusIfChanged()
    }

    private func recordMLXFailure(_ message: String, modelName: String? = nil, statusCode: Int? = nil) async {
        lastError = message
        mlxPhase = .failed
        turnTelemetry.errorSequence += 1
        turnTelemetry.lastErrorMessage = message
        turnTelemetry.lastErrorStatusCode = statusCode
        turnTelemetry.phase = .failed(modelName: modelName, message: message, statusCode: statusCode)
        await refreshCachedMLXStatus()
        publishStatusIfChanged()
    }

    private func clearErrorOnRequestStart(isMLX: Bool) async {
        lastError = nil
        turnTelemetry.lastErrorMessage = nil
        turnTelemetry.lastErrorStatusCode = nil
        if isMLX, mlxPhase == .failed {
            mlxPhase = .idle
            await refreshCachedMLXStatus()
        }
        publishStatusIfChanged()
    }

    private func updateMLXPhase(_ phase: LocalModelInferencePhase, refreshLoaded: Bool = false) async {
        mlxPhase = phase
        if refreshLoaded {
            await refreshCachedMLXStatus()
        } else {
            cachedMLXStatus = UnkernelLocalMLXStatus(
                runtimeAvailable: cachedMLXStatus.runtimeAvailable,
                ready: cachedMLXStatus.ready,
                modelID: cachedMLXStatus.modelID,
                displayName: cachedMLXStatus.displayName,
                repoID: cachedMLXStatus.repoID,
                contextWindow: cachedMLXStatus.contextWindow,
                supportsToolCalling: cachedMLXStatus.supportsToolCalling,
                supportsVision: cachedMLXStatus.supportsVision,
                loadedInMemory: cachedMLXStatus.loadedInMemory,
                phase: phase,
                telemetry: cachedMLXStatus.telemetry,
                reason: cachedMLXStatus.reason
            )
        }
        publishStatusIfChanged()
    }

    /// Clears the last recorded LLM error and resets any `.failed` turn/MLX phase back to `.idle`.
    public func clearLastError() async {
        MainThreadGuard.assertOffMain()
        lastError = nil
        turnTelemetry.lastErrorMessage = nil
        turnTelemetry.lastErrorStatusCode = nil
        if case .failed = turnTelemetry.phase {
            turnTelemetry.phase = .idle
        }
        if mlxPhase == .failed {
            mlxPhase = .idle
            await refreshCachedMLXStatus()
        }
        publishStatusIfChanged()
    }

    private static func validatedLANURL(_ url: URL?) -> URL? {
        guard let url,
              let scheme = url.scheme?.lowercased(),
              (scheme == "http" || scheme == "https"),
              let host = url.host,
              !host.isEmpty
        else {
            return nil
        }
        return url
    }

    // MARK: - Connection Lifecycle

    private func accept(_ nwConnection: NWConnection) {
        let id = UUID()
        let conn = LLMClientConnection(
            id: id,
            connection: nwConnection,
            queue: listenerQueue,
            server: self
        )
        connections[id] = conn
        conn.start()
    }

    fileprivate func removeConnection(_ id: UUID) {
        connections.removeValue(forKey: id)
    }

    // MARK: - HTTP Route Dispatch

    private struct RouteContext: Sendable {
        let appleBackend: any UnkernelAppleModelBackend
        let appleStatus: UnkernelAppleModelStatus
        let mlxBackend: any LocalModelRuntimeBackend
        let mlxDescriptor: LocalModelDescriptor?
        let mlxDirectory: URL?
        let mlxOptions: LocalModelInferenceOptions
        let mlxStatus: UnkernelLocalMLXStatus
        let cloudConfig: UnkernelCloudConfiguration?
        let cloudStatus: UnkernelCloudStatus
        let lanBaseURL: URL?
        let lanAPIKey: String?
        let urlSession: URLSession
    }

    private func snapshotRouteContext() -> RouteContext {
        RouteContext(
            appleBackend: appleBackend,
            appleStatus: cachedAppleStatus,
            mlxBackend: mlxBackend,
            mlxDescriptor: mlxDescriptor,
            mlxDirectory: mlxDirectory,
            mlxOptions: mlxOptions,
            mlxStatus: cachedMLXStatus,
            cloudConfig: cloudConfig,
            cloudStatus: cachedCloudStatus,
            lanBaseURL: lanBaseURL,
            lanAPIKey: lanAPIKey,
            urlSession: urlSession
        )
    }

    private func emitAppleStatusTelemetryIfChanged(_ status: UnkernelAppleModelStatus) {
        guard UnkernelTelemetry.isEnabled else { return }
        guard lastTelemetryAppleStatus != status else { return }
        lastTelemetryAppleStatus = status
        var values: [String: TelemetryValue] = [
            "backend": .string("apple_foundation_models"),
            "available": .bool(status.available),
            "context_size": .int(status.contextSize),
            "apple_model_tier": .string(status.modelID),
        ]
        if !status.available {
            values["unavailable_reason"] = .string(Self.appleUnavailableReasonCode(status.reason))
        }
        UnkernelTelemetry.capture("unkernel_llm_status", values)
    }

    /// Emits `unkernel_llm_status` for the cached Apple model status once `UnkernelTelemetry.emit`
    /// is installed, without re-querying the backend or re-emitting duplicates.
    public func emitCachedAppleStatusTelemetryIfNeeded() {
        guard hasResolvedAppleStatus else { return }
        emitAppleStatusTelemetryIfChanged(cachedAppleStatus)
    }

    private static func appleUnavailableReasonCode(_ reason: String?) -> String {
        guard let lower = reason?.lowercased(), !lower.isEmpty else {
            return "unavailable"
        }
        if lower.contains("does not support") || lower.contains("not eligible") {
            return "device_not_eligible"
        }
        if lower.contains("disabled") || lower.contains("not enabled") {
            return "apple_intelligence_not_enabled"
        }
        if lower.contains("downloading") || lower.contains("preparing") || lower.contains("not ready") {
            return "model_not_ready"
        }
        if lower.contains("requires ios") || lower.contains("requires macos") {
            return "os_unsupported"
        }
        if lower.contains("preview") {
            return "preview_mode"
        }
        return "unavailable"
    }

    /// Handles a parsed HTTP request off the actor's main serialization point so concurrent SSE streams
    /// never block status queries or other requests.
    fileprivate nonisolated func processHTTPRequest(
        _ request: LLMHTTPRequest,
        writer: LLMHTTPResponseWriter
    ) async {
        MainThreadGuard.assertOffMain()
        let normalizedPath = Self.normalizePath(request.path)

        switch normalizedPath {
        case "/health":
            guard request.method == "GET" else {
                await writer.sendError(
                    status: 405,
                    envelope: OpenAIErrorEnvelope(
                        message: "Method \(request.method) not allowed on /health",
                        type: "invalid_request_error",
                        code: "method_not_allowed"
                    )
                )
                return
            }
            let status = await currentStatus()
            let payload: [String: OpenAIJSONValue] = [
                "ok": .bool(true),
                "apple_available": .bool(status.appleStatus.available),
                "apple_context_size": .int(status.appleStatus.contextSize),
                "mlx_ready": .bool(status.mlxStatus.ready),
                "mlx_model": status.mlxStatus.modelID.map(OpenAIJSONValue.string) ?? .null,
                "cloud_configured": .bool(status.cloudStatus.configured),
                "cloud_provider": .string(status.cloudStatus.provider.rawValue),
                "cloud_model": status.cloudStatus.modelID.isEmpty ? .null : .string(status.cloudStatus.modelID),
                "lan_configured": .bool(status.lanBaseURL != nil),
            ]
            await writer.sendEncodableJSON(status: 200, value: payload)

        case "/apple/v1/models":
            guard request.method == "GET" else {
                await writer.sendError(
                    status: 405,
                    envelope: OpenAIErrorEnvelope(
                        message: "Method \(request.method) not allowed on /apple/v1/models",
                        type: "invalid_request_error",
                        code: "method_not_allowed"
                    )
                )
                return
            }
            await recordRequestServed()
            await handleAppleModels(writer: writer)

        case "/apple/v1/chat/completions":
            guard request.method == "POST" else {
                await writer.sendError(
                    status: 405,
                    envelope: OpenAIErrorEnvelope(
                        message: "Method \(request.method) not allowed on /apple/v1/chat/completions",
                        type: "invalid_request_error",
                        code: "method_not_allowed"
                    )
                )
                return
            }
            await recordRequestServed()
            await handleAppleChatCompletions(request: request, writer: writer)

        case "/mlx/v1/models":
            guard request.method == "GET" else {
                await writer.sendError(
                    status: 405,
                    envelope: OpenAIErrorEnvelope(
                        message: "Method \(request.method) not allowed on /mlx/v1/models",
                        type: "invalid_request_error",
                        code: "method_not_allowed"
                    )
                )
                return
            }
            await recordRequestServed()
            await handleMLXModels(writer: writer)

        case "/mlx/v1/chat/completions":
            guard request.method == "POST" else {
                await writer.sendError(
                    status: 405,
                    envelope: OpenAIErrorEnvelope(
                        message: "Method \(request.method) not allowed on /mlx/v1/chat/completions",
                        type: "invalid_request_error",
                        code: "method_not_allowed"
                    )
                )
                return
            }
            await recordRequestServed()
            await handleMLXChatCompletions(request: request, writer: writer)

        case "/lan/v1/models":
            guard request.method == "GET" else {
                await writer.sendError(
                    status: 405,
                    envelope: OpenAIErrorEnvelope(
                        message: "Method \(request.method) not allowed on /lan/v1/models",
                        type: "invalid_request_error",
                        code: "method_not_allowed"
                    )
                )
                return
            }
            await recordRequestServed()
            await handleLANPassThrough(request: request, suffix: "/models", writer: writer)

        case "/lan/v1/chat/completions":
            guard request.method == "POST" else {
                await writer.sendError(
                    status: 405,
                    envelope: OpenAIErrorEnvelope(
                        message: "Method \(request.method) not allowed on /lan/v1/chat/completions",
                        type: "invalid_request_error",
                        code: "method_not_allowed"
                    )
                )
                return
            }
            await recordRequestServed()
            await handleLANPassThrough(request: request, suffix: "/chat/completions", writer: writer)

        case "/lan/v1/responses":
            guard request.method == "POST" else {
                await writer.sendError(
                    status: 405,
                    envelope: OpenAIErrorEnvelope(
                        message: "Method \(request.method) not allowed on /lan/v1/responses",
                        type: "invalid_request_error",
                        code: "method_not_allowed"
                    )
                )
                return
            }
            await recordRequestServed()
            await handleLANPassThrough(request: request, suffix: "/responses", writer: writer)

        case "/cloud/v1/models":
            guard request.method == "GET" else {
                await writer.sendError(
                    status: 405,
                    envelope: OpenAIErrorEnvelope(
                        message: "Method \(request.method) not allowed on /cloud/v1/models",
                        type: "invalid_request_error",
                        code: "method_not_allowed"
                    )
                )
                return
            }
            await recordRequestServed()
            await handleCloudModels(request: request, writer: writer)

        case "/cloud/v1/chat/completions":
            guard request.method == "POST" else {
                await writer.sendError(
                    status: 405,
                    envelope: OpenAIErrorEnvelope(
                        message: "Method \(request.method) not allowed on /cloud/v1/chat/completions",
                        type: "invalid_request_error",
                        code: "method_not_allowed"
                    )
                )
                return
            }
            await recordRequestServed()
            await handleCloudChatCompletions(request: request, writer: writer)

        case "/cloud/v1/responses":
            guard request.method == "POST" else {
                await writer.sendError(
                    status: 405,
                    envelope: OpenAIErrorEnvelope(
                        message: "Method \(request.method) not allowed on /cloud/v1/responses",
                        type: "invalid_request_error",
                        code: "method_not_allowed"
                    )
                )
                return
            }
            await recordRequestServed()
            await handleCloudOpenAIPassThrough(request: request, suffix: "/responses", writer: writer)

        default:
            await writer.sendError(
                status: 404,
                envelope: OpenAIErrorEnvelope(
                    message: "Unknown endpoint: \(request.path)",
                    type: "invalid_request_error",
                    code: "not_found"
                )
            )
        }
    }

    private static func normalizePath(_ path: String) -> String {
        if path.count > 1, path.hasSuffix("/") {
            return String(path.dropLast())
        }
        return path
    }

    // MARK: - Apple On-Device Routes

    private nonisolated func handleAppleModels(writer: LLMHTTPResponseWriter) async {
        let context = await snapshotRouteContext()
        let status = await context.appleBackend.status()
        await updateCachedAppleStatus(status)

        let now = Int(Date().timeIntervalSince1970)
        let primaryID = status.modelID
        let contextWindow = status.contextSize > 0 ? status.contextSize : 4096

        var models: [OpenAIModelObject] = [
            OpenAIModelObject(
                id: primaryID,
                created: now,
                ownedBy: "apple",
                contextWindow: contextWindow,
                supportsToolUse: status.supportsToolCalling,
                supportsVision: status.supportsVision
            ),
        ]
        if primaryID != "apple-on-device" {
            models.append(
                OpenAIModelObject(
                    id: "apple-on-device",
                    created: now,
                    ownedBy: "apple",
                    contextWindow: contextWindow,
                    supportsToolUse: status.supportsToolCalling,
                    supportsVision: status.supportsVision
                )
            )
        }

        await writer.sendEncodableJSON(status: 200, value: OpenAIModelListResponse(data: models))
    }

    private func updateCachedAppleStatus(_ status: UnkernelAppleModelStatus) {
        cachedAppleStatus = status
        hasResolvedAppleStatus = true
        emitAppleStatusTelemetryIfChanged(status)
        publishStatusIfChanged()
    }

    private struct AppleTelemetryMetadata: Sendable {
        let startedAt: ContinuousClock.Instant
        let messagesCount: Int
        let toolsCount: Int
        let appleStatus: UnkernelAppleModelStatus
        let backendLabel: String
        let modelLabel: String
        let contextSizeOverride: Int?

        init(
            startedAt: ContinuousClock.Instant,
            messagesCount: Int,
            toolsCount: Int,
            appleStatus: UnkernelAppleModelStatus,
            backendLabel: String = "apple_foundation_models",
            modelLabel: String? = nil,
            contextSizeOverride: Int? = nil
        ) {
            self.startedAt = startedAt
            self.messagesCount = messagesCount
            self.toolsCount = toolsCount
            self.appleStatus = appleStatus
            self.backendLabel = backendLabel
            self.modelLabel = modelLabel ?? appleStatus.modelID
            self.contextSizeOverride = contextSizeOverride
        }
    }

    private nonisolated func emitAppleRequestTelemetry(
        meta: AppleTelemetryMetadata,
        stream: Bool,
        ok: Bool,
        status: Int,
        ttftMs: Int? = nil,
        toolCallsReturned: Int = 0,
        trimmedEntries: Int = 0,
        toolsDropped: Int = 0,
        prepMs: Int? = nil,
        usage: OpenAIUsage? = nil,
        cachedPromptTokens: Int? = nil,
        finishReason: String? = nil,
        error: (any Error)? = nil
    ) {
        var values: [String: TelemetryValue] = [
            "backend": .string(meta.backendLabel),
            "model": .string(meta.modelLabel),
            "stream": .bool(stream),
            "ok": .bool(ok),
            "status": .int(status),
            "ms": .int(UnkernelTelemetry.elapsedMs(since: meta.startedAt)),
            "tools_count": .int(meta.toolsCount),
            "tool_calls_returned": .int(toolCallsReturned),
            "messages_count": .int(meta.messagesCount),
            "context_trimmed": .bool(trimmedEntries > 0),
            "trimmed_entries": .int(trimmedEntries),
            "tools_dropped": .int(toolsDropped),
            "context_size": .int(meta.contextSizeOverride ?? meta.appleStatus.contextSize),
            "apple_model_tier": .string(meta.modelLabel),
        ]
        if let ttftMs {
            values["ttft_ms"] = .int(ttftMs)
        }
        if let prepMs {
            values["prep_ms"] = .int(prepMs)
        }
        if let usage {
            values["prompt_tokens"] = .int(usage.promptTokens)
            values["completion_tokens"] = .int(usage.completionTokens)
        }
        if let cachedPromptTokens {
            values["cached_prompt_tokens"] = .int(cachedPromptTokens)
        }
        if let finishReason {
            values["finish_reason"] = .string(finishReason)
        }
        if let error {
            values["error_code"] = .string(UnkernelTelemetry.errorCode(error))
        }
        UnkernelTelemetry.capture("unkernel_llm_request", values)
    }

    // MARK: - On-Device Downloaded MLX Routes

    private nonisolated func handleMLXModels(writer: LLMHTTPResponseWriter) async {
        let context = await snapshotRouteContext()
        let status = context.mlxStatus
        let now = Int(Date().timeIntervalSince1970)
        var models: [OpenAIModelObject] = []
        if let id = status.modelID {
            models.append(
                OpenAIModelObject(
                    id: id,
                    created: now,
                    ownedBy: "local-mlx",
                    contextWindow: status.contextWindow,
                    supportsToolUse: status.supportsToolCalling,
                    supportsVision: status.supportsVision
                )
            )
        }
        await writer.sendEncodableJSON(status: 200, value: OpenAIModelListResponse(data: models))
    }

    private nonisolated func handleMLXChatCompletions(
        request: LLMHTTPRequest,
        writer: LLMHTTPResponseWriter
    ) async {
        let startedAt = ContinuousClock.now
        let context = await snapshotRouteContext()

        guard context.mlxStatus.ready,
              let descriptor = context.mlxDescriptor,
              let directory = context.mlxDirectory
        else {
            let reason = context.mlxStatus.reason ?? "No downloaded on-device MLX model is configured."
            let err = UnkernelLLMError.localModelError(reason)
            await recordMLXFailure(reason)
            await writer.sendError(status: err.httpStatus, envelope: err.openAIErrorEnvelope)
            return
        }

        let completionRequest: OpenAIChatCompletionRequest
        do {
            completionRequest = try JSONDecoder().decode(OpenAIChatCompletionRequest.self, from: request.body)
        } catch {
            let err = UnkernelLLMError.invalidRequest("Invalid JSON request body: \(error.localizedDescription)")
            await recordMLXFailure(err.openAIErrorEnvelope.error.message)
            await writer.sendError(status: err.httpStatus, envelope: err.openAIErrorEnvelope)
            return
        }

        guard !completionRequest.messages.isEmpty else {
            let err = UnkernelLLMError.invalidRequest("Request messages must not be empty.")
            await recordMLXFailure(err.openAIErrorEnvelope.error.message)
            await writer.sendError(status: err.httpStatus, envelope: err.openAIErrorEnvelope)
            return
        }

        await clearErrorOnRequestStart(isMLX: true)

        var effectiveOptions = context.mlxOptions
        effectiveOptions.contextCap = min(descriptor.maxContextWindow, context.mlxOptions.contextCap)

        let meta = AppleTelemetryMetadata(
            startedAt: startedAt,
            messagesCount: completionRequest.messages.count,
            toolsCount: completionRequest.tools?.count ?? 0,
            appleStatus: context.appleStatus,
            backendLabel: "on_device_mlx",
            modelLabel: descriptor.id,
            contextSizeOverride: effectiveOptions.contextCap
        )
        let stream = context.mlxBackend.streamCompletion(
            completionRequest,
            descriptor: descriptor,
            directory: directory,
            options: effectiveOptions
        )
        let completionID = "chatcmpl-\(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(24))"
        let created = Int(Date().timeIntervalSince1970)
        let modelName = completionRequest.model.isEmpty ? descriptor.id : completionRequest.model
        let displayModelName = descriptor.displayName
        await beginTurn(modelName: displayModelName, loadingWeights: !context.mlxStatus.loadedInMemory)

        if completionRequest.stream == true {
            await streamAppleCompletionSSE(
                stream: stream,
                completionID: completionID,
                created: created,
                model: modelName,
                displayModelName: displayModelName,
                isMLX: true,
                meta: meta,
                writer: writer
            )
        } else {
            await collectAppleCompletionJSON(
                stream: stream,
                completionID: completionID,
                created: created,
                model: modelName,
                displayModelName: displayModelName,
                isMLX: true,
                meta: meta,
                writer: writer
            )
        }
    }

    private nonisolated static func startStallWarningTimer(
        backend: String,
        messagesCount: Int,
        toolsCount: Int,
        delaySeconds: Double = 30
    ) -> Task<Void, Never> {
        Task {
            do {
                try await Task.sleep(for: .seconds(delaySeconds))
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            Telemetry.log(.warn, .app, "unkernel llm request stalled", data: [
                "backend": .string(backend),
                "messages_count": .int(messagesCount),
                "tools_count": .int(toolsCount),
            ])
        }
    }

    private nonisolated func handleAppleChatCompletions(
        request: LLMHTTPRequest,
        writer: LLMHTTPResponseWriter
    ) async {
        let startedAt = ContinuousClock.now
        let context = await snapshotRouteContext()
        let completionRequest: OpenAIChatCompletionRequest
        do {
            completionRequest = try JSONDecoder().decode(OpenAIChatCompletionRequest.self, from: request.body)
        } catch {
            let err = UnkernelLLMError.invalidRequest("Invalid JSON request body: \(error.localizedDescription)")
            await recordError(err.openAIErrorEnvelope.error.message)
            await writer.sendError(status: err.httpStatus, envelope: err.openAIErrorEnvelope)
            emitAppleRequestTelemetry(
                meta: AppleTelemetryMetadata(
                    startedAt: startedAt,
                    messagesCount: 0,
                    toolsCount: 0,
                    appleStatus: context.appleStatus
                ),
                stream: false,
                ok: false,
                status: err.httpStatus,
                error: err
            )
            return
        }

        await clearErrorOnRequestStart(isMLX: false)

        let meta = AppleTelemetryMetadata(
            startedAt: startedAt,
            messagesCount: completionRequest.messages.count,
            toolsCount: completionRequest.tools?.count ?? 0,
            appleStatus: context.appleStatus
        )
        let stream = context.appleBackend.streamCompletion(completionRequest)
        let completionID = "chatcmpl-\(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(24))"
        let created = Int(Date().timeIntervalSince1970)
        let modelName = completionRequest.model.isEmpty ? "apple-on-device" : completionRequest.model
        let displayModelName = context.appleStatus.variantName
        await beginTurn(modelName: displayModelName, loadingWeights: false)

        if completionRequest.stream == true {
            await streamAppleCompletionSSE(
                stream: stream,
                completionID: completionID,
                created: created,
                model: modelName,
                displayModelName: displayModelName,
                isMLX: false,
                meta: meta,
                writer: writer
            )
        } else {
            await collectAppleCompletionJSON(
                stream: stream,
                completionID: completionID,
                created: created,
                model: modelName,
                displayModelName: displayModelName,
                isMLX: false,
                meta: meta,
                writer: writer
            )
        }
    }

    private nonisolated func streamAppleCompletionSSE(
        stream: AsyncThrowingStream<OpenAIStreamEvent, Error>,
        completionID: String,
        created: Int,
        model: String,
        displayModelName: String,
        isMLX: Bool,
        meta: AppleTelemetryMetadata,
        writer: LLMHTTPResponseWriter
    ) async {
        let stallTimer = Self.startStallWarningTimer(
            backend: isMLX ? "on_device_mlx" : meta.backendLabel,
            messagesCount: meta.messagesCount,
            toolsCount: meta.toolsCount
        )
        defer { stallTimer.cancel() }

        var iterator = stream.makeAsyncIterator()
        var trimmedEntriesCount = 0
        var toolsDropped = 0
        var prepMs: Int?
        var telemetryUsage: OpenAIUsage?
        var cachedPromptTokens: Int?
        var finishReason: String?
        var ttftMs: Int?
        var toolCallIndices: Set<Int> = []
        var firstTokenAt: ContinuousClock.Instant?
        var streamedChunkCount = 0
        var lastTpsPublishAt: ContinuousClock.Instant?
        var lastMeasuredTps: Double?

        // Pull the first real event BEFORE committing HTTP 200 headers so pre-stream errors
        // (such as `context_length_exceeded` 400, `chat_template_error`/`insufficient_memory` 422,
        // or `model_unavailable` 503) return proper HTTP status codes.
        var firstEvent: OpenAIStreamEvent?
        do {
            while let next = try await iterator.next() {
                switch next {
                case let .loadingWeights(progress):
                    await updateTurnPhase(.loadingWeights(modelName: displayModelName, progress: progress))
                    continue
                case .prefilling:
                    await updateTurnPhase(.prefilling(modelName: displayModelName))
                    continue
                case let .contextTrimmed(count):
                    if count > 0 { trimmedEntriesCount += count }
                    continue
                case let .prepMetrics(ms, dropped):
                    prepMs = ms
                    toolsDropped = dropped
                    continue
                case let .usageStats(promptTokens, cached, completionTokens):
                    telemetryUsage = OpenAIUsage(
                        promptTokens: promptTokens,
                        completionTokens: completionTokens,
                        totalTokens: promptTokens + completionTokens
                    )
                    cachedPromptTokens = cached
                    continue
                case let .statusPhase(phase):
                    if isMLX {
                        await updateMLXPhase(phase, refreshLoaded: phase == .preparingPrompt || phase == .generating)
                    }
                    continue
                default:
                    firstEvent = next
                }
                break
            }
        } catch {
            stallTimer.cancel()
            if Self.isClientDisconnectError(error) {
                await finishTurn(tokensPerSecond: nil, refreshMLX: isMLX)
                emitAppleRequestTelemetry(
                    meta: meta,
                    stream: true,
                    ok: false,
                    status: 499,
                    trimmedEntries: trimmedEntriesCount,
                    toolsDropped: toolsDropped,
                    prepMs: prepMs,
                    usage: telemetryUsage,
                    cachedPromptTokens: cachedPromptTokens,
                    finishReason: finishReason,
                    error: CancellationError()
                )
                return
            }
            let llmErr = Self.asLLMError(error, isMLXBackend: isMLX)
            if isMLX {
                await recordMLXFailure(
                    llmErr.openAIErrorEnvelope.error.message,
                    modelName: displayModelName,
                    statusCode: llmErr.httpStatus
                )
            } else {
                await recordError(
                    llmErr.openAIErrorEnvelope.error.message,
                    modelName: displayModelName,
                    statusCode: llmErr.httpStatus
                )
            }
            await writer.sendError(status: llmErr.httpStatus, envelope: llmErr.openAIErrorEnvelope)
            emitAppleRequestTelemetry(
                meta: meta,
                stream: true,
                ok: false,
                status: llmErr.httpStatus,
                trimmedEntries: trimmedEntriesCount,
                toolsDropped: toolsDropped,
                prepMs: prepMs,
                usage: telemetryUsage,
                cachedPromptTokens: cachedPromptTokens,
                finishReason: finishReason,
                error: llmErr
            )
            return
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]

        do {
            try await writer.sendChunkedHead(
                status: 200,
                contentType: "text/event-stream; charset=utf-8",
                extraHeaders: [
                    ("Cache-Control", "no-cache"),
                    ("X-Accel-Buffering", "no"),
                ]
            )
            stallTimer.cancel()

            var sentRole = false
            var sentFinish = false
            var capturedUsage: OpenAIUsage?

            func emitSSEChunk(_ chunk: OpenAIChatCompletionChunk) async throws {
                let data = try encoder.encode(chunk)
                var line = Data("data: ".utf8)
                line.append(data)
                line.append(Data("\n\n".utf8))
                try await writer.sendChunk(line)
            }

            func publishStreamingProgressIfNeeded(force: Bool = false) async {
                let now = ContinuousClock.now
                if firstTokenAt == nil {
                    firstTokenAt = now
                    lastTpsPublishAt = now
                    await updateTurnPhase(.streaming(modelName: displayModelName, tokensPerSecond: nil))
                    return
                }
                guard let started = firstTokenAt else { return }
                let shouldPublish = force || (lastTpsPublishAt.map { now - $0 >= .milliseconds(250) } ?? true)
                guard shouldPublish else { return }
                let elapsed = started.duration(to: now)
                let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
                if seconds > 0.08, streamedChunkCount > 1 {
                    let tps = (Double(streamedChunkCount) / seconds * 10).rounded() / 10
                    lastMeasuredTps = tps
                    lastTpsPublishAt = now
                    await updateTurnPhase(.streaming(modelName: displayModelName, tokensPerSecond: tps))
                }
            }

            func processEvent(_ event: OpenAIStreamEvent) async throws {
                switch event {
                case let .loadingWeights(progress):
                    await updateTurnPhase(.loadingWeights(modelName: displayModelName, progress: progress))

                case .prefilling:
                    await updateTurnPhase(.prefilling(modelName: displayModelName))

                case let .contentDelta(text):
                    if ttftMs == nil {
                        ttftMs = UnkernelTelemetry.elapsedMs(since: meta.startedAt)
                        stallTimer.cancel()
                    }
                    streamedChunkCount += 1
                    await publishStreamingProgressIfNeeded()
                    let role = sentRole ? nil : "assistant"
                    sentRole = true
                    let chunk = OpenAIChatCompletionChunk(
                        id: completionID,
                        created: created,
                        model: model,
                        choices: [
                            OpenAIChatCompletionChunkChoice(
                                index: 0,
                                delta: OpenAIChatCompletionDelta(role: role, content: text),
                                finishReason: nil
                            ),
                        ]
                    )
                    try await emitSSEChunk(chunk)

                case let .reasoningDelta(text):
                    if ttftMs == nil {
                        ttftMs = UnkernelTelemetry.elapsedMs(since: meta.startedAt)
                        stallTimer.cancel()
                    }
                    streamedChunkCount += 1
                    await publishStreamingProgressIfNeeded()
                    let role = sentRole ? nil : "assistant"
                    sentRole = true
                    let chunk = OpenAIChatCompletionChunk(
                        id: completionID,
                        created: created,
                        model: model,
                        choices: [
                            OpenAIChatCompletionChunkChoice(
                                index: 0,
                                delta: OpenAIChatCompletionDelta(role: role, reasoningContent: text),
                                finishReason: nil
                            ),
                        ]
                    )
                    try await emitSSEChunk(chunk)

                case let .toolCallDelta(index, id, name, argumentsDelta):
                    if ttftMs == nil {
                        ttftMs = UnkernelTelemetry.elapsedMs(since: meta.startedAt)
                        stallTimer.cancel()
                    }
                    streamedChunkCount += 1
                    await publishStreamingProgressIfNeeded()
                    toolCallIndices.insert(index)
                    let role = sentRole ? nil : "assistant"
                    sentRole = true
                    let call = OpenAIToolCall(
                        index: index,
                        id: id,
                        type: id != nil ? "function" : nil,
                        function: OpenAIFunctionCall(name: name, arguments: argumentsDelta)
                    )
                    let chunk = OpenAIChatCompletionChunk(
                        id: completionID,
                        created: created,
                        model: model,
                        choices: [
                            OpenAIChatCompletionChunkChoice(
                                index: 0,
                                delta: OpenAIChatCompletionDelta(role: role, toolCalls: [call]),
                                finishReason: nil
                            ),
                        ]
                    )
                    try await emitSSEChunk(chunk)

                case let .usage(usage):
                    capturedUsage = usage
                    telemetryUsage = usage

                case let .usageStats(promptTokens, cached, completionTokens):
                    telemetryUsage = OpenAIUsage(
                        promptTokens: promptTokens,
                        completionTokens: completionTokens,
                        totalTokens: promptTokens + completionTokens
                    )
                    cachedPromptTokens = cached

                case let .contextTrimmed(count):
                    if count > 0 { trimmedEntriesCount += count }

                case let .prepMetrics(ms, dropped):
                    prepMs = ms
                    toolsDropped = dropped

                case let .statusPhase(phase):
                    if isMLX {
                        await updateMLXPhase(phase, refreshLoaded: phase == .preparingPrompt || phase == .generating)
                    }

                case let .finish(reason):
                    sentFinish = true
                    finishReason = reason
                    let finishChunk = OpenAIChatCompletionChunk(
                        id: completionID,
                        created: created,
                        model: model,
                        choices: [
                            OpenAIChatCompletionChunkChoice(
                                index: 0,
                                delta: OpenAIChatCompletionDelta(),
                                finishReason: reason
                            ),
                        ],
                        usage: capturedUsage
                    )
                    try await emitSSEChunk(finishChunk)
                    capturedUsage = nil
                }
            }

            if let firstEvent {
                try await processEvent(firstEvent)
                while let nextEvent = try await iterator.next() {
                    try await processEvent(nextEvent)
                }
            }

            if !sentFinish {
                finishReason = finishReason ?? "stop"
                let finishChunk = OpenAIChatCompletionChunk(
                    id: completionID,
                    created: created,
                    model: model,
                    choices: [
                        OpenAIChatCompletionChunkChoice(
                            index: 0,
                            delta: OpenAIChatCompletionDelta(role: sentRole ? nil : "assistant"),
                            finishReason: "stop"
                        ),
                    ],
                    usage: capturedUsage
                )
                try await emitSSEChunk(finishChunk)
            } else if let trailingUsage = capturedUsage {
                let usageChunk = OpenAIChatCompletionChunk(
                    id: completionID,
                    created: created,
                    model: model,
                    choices: [],
                    usage: trailingUsage
                )
                try await emitSSEChunk(usageChunk)
            }

            try await writer.sendChunk(Data("data: [DONE]\n\n".utf8))
            try await writer.finishChunkedResponse()
            var finalTps = lastMeasuredTps
            if let usage = telemetryUsage, usage.completionTokens > 0, let started = firstTokenAt {
                let elapsed = started.duration(to: .now)
                let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
                if seconds > 0.05 {
                    finalTps = Double(usage.completionTokens) / seconds
                }
            }
            await finishTurn(tokensPerSecond: finalTps, refreshMLX: isMLX)
            emitAppleRequestTelemetry(
                meta: meta,
                stream: true,
                ok: true,
                status: 200,
                ttftMs: ttftMs,
                toolCallsReturned: toolCallIndices.count,
                trimmedEntries: trimmedEntriesCount,
                toolsDropped: toolsDropped,
                prepMs: prepMs,
                usage: telemetryUsage,
                cachedPromptTokens: cachedPromptTokens,
                finishReason: finishReason
            )
        } catch {
            stallTimer.cancel()
            if Self.isClientDisconnectError(error) {
                await finishTurn(tokensPerSecond: lastMeasuredTps, refreshMLX: isMLX)
                emitAppleRequestTelemetry(
                    meta: meta,
                    stream: true,
                    ok: false,
                    status: 499,
                    ttftMs: ttftMs,
                    toolCallsReturned: toolCallIndices.count,
                    trimmedEntries: trimmedEntriesCount,
                    toolsDropped: toolsDropped,
                    prepMs: prepMs,
                    usage: telemetryUsage,
                    cachedPromptTokens: cachedPromptTokens,
                    finishReason: finishReason,
                    error: CancellationError()
                )
                return
            }
            let llmErr = Self.asLLMError(error, isMLXBackend: isMLX)
            if isMLX {
                await recordMLXFailure(
                    llmErr.openAIErrorEnvelope.error.message,
                    modelName: displayModelName,
                    statusCode: llmErr.httpStatus
                )
            } else {
                await recordError(
                    llmErr.openAIErrorEnvelope.error.message,
                    modelName: displayModelName,
                    statusCode: llmErr.httpStatus
                )
            }
            if let errData = try? encoder.encode(llmErr.openAIErrorEnvelope) {
                var line = Data("data: ".utf8)
                line.append(errData)
                line.append(Data("\n\ndata: [DONE]\n\n".utf8))
                try? await writer.sendChunk(line)
                try? await writer.finishChunkedResponse()
            }
            emitAppleRequestTelemetry(
                meta: meta,
                stream: true,
                ok: false,
                status: llmErr.httpStatus,
                ttftMs: ttftMs,
                toolCallsReturned: toolCallIndices.count,
                trimmedEntries: trimmedEntriesCount,
                toolsDropped: toolsDropped,
                prepMs: prepMs,
                usage: telemetryUsage,
                cachedPromptTokens: cachedPromptTokens,
                finishReason: finishReason,
                error: llmErr
            )
        }
    }

    private nonisolated func collectAppleCompletionJSON(
        stream: AsyncThrowingStream<OpenAIStreamEvent, Error>,
        completionID: String,
        created: Int,
        model: String,
        displayModelName: String,
        isMLX: Bool,
        meta: AppleTelemetryMetadata,
        writer: LLMHTTPResponseWriter
    ) async {
        let stallTimer = Self.startStallWarningTimer(
            backend: isMLX ? "on_device_mlx" : meta.backendLabel,
            messagesCount: meta.messagesCount,
            toolsCount: meta.toolsCount
        )
        defer { stallTimer.cancel() }

        struct ToolAccumulator {
            var id: String
            var name: String
            var arguments: String
        }

        var contentText = ""
        var toolAccumulators: [Int: ToolAccumulator] = [:]
        var usage: OpenAIUsage?
        var telemetryUsage: OpenAIUsage?
        var cachedPromptTokens: Int?
        var finishReason = "stop"
        var explicitFinishReason: String?
        var trimmedEntriesCount = 0
        var toolsDropped = 0
        var prepMs: Int?
        var ttftMs: Int?
        var firstTokenAt: ContinuousClock.Instant?
        var streamedChunkCount = 0
        var lastTpsPublishAt: ContinuousClock.Instant?
        var lastMeasuredTps: Double?

        do {
            for try await event in stream {
                switch event {
                case let .loadingWeights(progress):
                    await updateTurnPhase(.loadingWeights(modelName: displayModelName, progress: progress))
                case .prefilling:
                    await updateTurnPhase(.prefilling(modelName: displayModelName))
                case let .contentDelta(delta):
                    if ttftMs == nil {
                        ttftMs = UnkernelTelemetry.elapsedMs(since: meta.startedAt)
                        firstTokenAt = .now
                        stallTimer.cancel()
                        await updateTurnPhase(.streaming(modelName: displayModelName, tokensPerSecond: nil))
                    }
                    streamedChunkCount += 1
                    if let started = firstTokenAt,
                       lastTpsPublishAt.map({ ContinuousClock.now - $0 >= .milliseconds(250) }) ?? true {
                        let elapsed = started.duration(to: .now)
                        let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
                        if seconds > 0.08, streamedChunkCount > 1 {
                            let tps = (Double(streamedChunkCount) / seconds * 10).rounded() / 10
                            lastMeasuredTps = tps
                            lastTpsPublishAt = .now
                            await updateTurnPhase(.streaming(modelName: displayModelName, tokensPerSecond: tps))
                        }
                    }
                    contentText += delta
                case .reasoningDelta:
                    if ttftMs == nil {
                        ttftMs = UnkernelTelemetry.elapsedMs(since: meta.startedAt)
                        firstTokenAt = .now
                        stallTimer.cancel()
                        await updateTurnPhase(.streaming(modelName: displayModelName, tokensPerSecond: nil))
                    }
                case let .toolCallDelta(index, id, name, argumentsDelta):
                    if ttftMs == nil {
                        ttftMs = UnkernelTelemetry.elapsedMs(since: meta.startedAt)
                        firstTokenAt = .now
                        stallTimer.cancel()
                        await updateTurnPhase(.streaming(modelName: displayModelName, tokensPerSecond: nil))
                    }
                    if var existing = toolAccumulators[index] {
                        if let id, !id.isEmpty { existing.id = id }
                        if let name, !name.isEmpty { existing.name = name }
                        existing.arguments += argumentsDelta
                        toolAccumulators[index] = existing
                    } else {
                        toolAccumulators[index] = ToolAccumulator(
                            id: id ?? "call_\(completionID.suffix(8))_\(index)",
                            name: name ?? "tool",
                            arguments: argumentsDelta
                        )
                    }
                case let .usage(u):
                    usage = u
                    telemetryUsage = u
                case let .usageStats(promptTokens, cached, completionTokens):
                    telemetryUsage = OpenAIUsage(
                        promptTokens: promptTokens,
                        completionTokens: completionTokens,
                        totalTokens: promptTokens + completionTokens
                    )
                    cachedPromptTokens = cached
                case let .contextTrimmed(count):
                    if count > 0 { trimmedEntriesCount += count }
                case let .prepMetrics(ms, dropped):
                    prepMs = ms
                    toolsDropped = dropped
                case let .statusPhase(phase):
                    if isMLX {
                        await updateMLXPhase(phase, refreshLoaded: phase == .preparingPrompt || phase == .generating)
                    }
                case let .finish(reason):
                    finishReason = reason
                    explicitFinishReason = reason
                }
            }
        } catch {
            stallTimer.cancel()
            if Self.isClientDisconnectError(error) {
                await finishTurn(tokensPerSecond: lastMeasuredTps, refreshMLX: isMLX)
                emitAppleRequestTelemetry(
                    meta: meta,
                    stream: false,
                    ok: false,
                    status: 499,
                    ttftMs: ttftMs,
                    toolCallsReturned: toolAccumulators.count,
                    trimmedEntries: trimmedEntriesCount,
                    toolsDropped: toolsDropped,
                    prepMs: prepMs,
                    usage: telemetryUsage,
                    cachedPromptTokens: cachedPromptTokens,
                    finishReason: explicitFinishReason,
                    error: CancellationError()
                )
                return
            }
            let llmErr = Self.asLLMError(error, isMLXBackend: isMLX)
            if isMLX {
                await recordMLXFailure(
                    llmErr.openAIErrorEnvelope.error.message,
                    modelName: displayModelName,
                    statusCode: llmErr.httpStatus
                )
            } else {
                await recordError(
                    llmErr.openAIErrorEnvelope.error.message,
                    modelName: displayModelName,
                    statusCode: llmErr.httpStatus
                )
            }
            await writer.sendError(status: llmErr.httpStatus, envelope: llmErr.openAIErrorEnvelope)
            emitAppleRequestTelemetry(
                meta: meta,
                stream: false,
                ok: false,
                status: llmErr.httpStatus,
                ttftMs: ttftMs,
                toolCallsReturned: toolAccumulators.count,
                trimmedEntries: trimmedEntriesCount,
                toolsDropped: toolsDropped,
                prepMs: prepMs,
                usage: telemetryUsage,
                cachedPromptTokens: cachedPromptTokens,
                finishReason: explicitFinishReason,
                error: llmErr
            )
            return
        }

        let sortedCalls: [OpenAIToolCall]? = toolAccumulators.isEmpty
            ? nil
            : toolAccumulators.keys.sorted().compactMap { idx -> OpenAIToolCall? in
                guard let acc = toolAccumulators[idx] else { return nil }
                return OpenAIToolCall(
                    index: nil,
                    id: acc.id,
                    type: "function",
                    function: OpenAIFunctionCall(name: acc.name, arguments: acc.arguments)
                )
            }

        let response = OpenAIChatCompletionResponse(
            id: completionID,
            created: created,
            model: model,
            choices: [
                OpenAIChatCompletionChoice(
                    index: 0,
                    message: OpenAIAssistantMessage(
                        role: "assistant",
                        content: contentText.isEmpty && sortedCalls != nil ? nil : contentText,
                        toolCalls: sortedCalls
                    ),
                    finishReason: finishReason
                ),
            ],
            usage: usage
        )

        stallTimer.cancel()
        var finalTps = lastMeasuredTps
        if let usage = telemetryUsage, usage.completionTokens > 0, let started = firstTokenAt {
            let elapsed = started.duration(to: .now)
            let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
            if seconds > 0.05 {
                finalTps = Double(usage.completionTokens) / seconds
            }
        }
        await finishTurn(tokensPerSecond: finalTps, refreshMLX: isMLX)
        await writer.sendEncodableJSON(status: 200, value: response)
        emitAppleRequestTelemetry(
            meta: meta,
            stream: false,
            ok: true,
            status: 200,
            ttftMs: ttftMs,
            toolCallsReturned: toolAccumulators.count,
            trimmedEntries: trimmedEntriesCount,
            toolsDropped: toolsDropped,
            prepMs: prepMs,
            usage: telemetryUsage,
            cachedPromptTokens: cachedPromptTokens,
            finishReason: finishReason
        )
    }

    // MARK: - Mac / LAN Streaming Pass-Through

    private nonisolated static func parseLANRequestStats(body: Data) -> (stream: Bool, messagesCount: Int, toolsCount: Int) {
        guard !body.isEmpty,
              let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any]
        else {
            return (false, 0, 0)
        }
        let stream = (json["stream"] as? Bool) ?? false
        let messagesCount: Int
        if let messages = json["messages"] as? [Any] {
            messagesCount = messages.count
        } else if let input = json["input"] as? [Any] {
            messagesCount = input.count
        } else if json["input"] is String {
            messagesCount = 1
        } else {
            messagesCount = 0
        }
        let toolsCount = (json["tools"] as? [Any])?.count ?? 0
        return (stream, messagesCount, toolsCount)
    }

    private nonisolated func emitLANRequestTelemetry(
        startedAt: ContinuousClock.Instant,
        stream: Bool,
        ok: Bool,
        status: Int,
        ttftMs: Int? = nil,
        messagesCount: Int,
        toolsCount: Int,
        error: (any Error)? = nil
    ) {
        var values: [String: TelemetryValue] = [
            "backend": .string("mac_lan"),
            "stream": .bool(stream),
            "ok": .bool(ok),
            "status": .int(status),
            "ms": .int(UnkernelTelemetry.elapsedMs(since: startedAt)),
            "tools_count": .int(toolsCount),
            "messages_count": .int(messagesCount),
        ]
        if let ttftMs {
            values["ttft_ms"] = .int(ttftMs)
        }
        if let error {
            values["error_code"] = .string(UnkernelTelemetry.errorCode(error))
        }
        UnkernelTelemetry.capture("unkernel_llm_request", values)
    }

    private nonisolated func handleLANPassThrough(
        request: LLMHTTPRequest,
        suffix: String,
        writer: LLMHTTPResponseWriter
    ) async {
        let startedAt = ContinuousClock.now
        let reqStats = Self.parseLANRequestStats(body: request.body)
        let context = await snapshotRouteContext()
        guard let baseURL = context.lanBaseURL else {
            let err = UnkernelLLMError.lanUnconfigured
            await writer.sendError(status: err.httpStatus, envelope: err.openAIErrorEnvelope)
            emitLANRequestTelemetry(
                startedAt: startedAt,
                stream: reqStats.stream,
                ok: false,
                status: err.httpStatus,
                messagesCount: reqStats.messagesCount,
                toolsCount: reqStats.toolsCount,
                error: err
            )
            return
        }

        guard let upstreamURL = Self.buildUpstreamURL(baseURL: baseURL, suffix: suffix, rawQuery: request.rawQuery) else {
            let err = UnkernelLLMError.invalidRequest("Could not construct upstream LAN model URL.")
            await recordError(err.openAIErrorEnvelope.error.message)
            await writer.sendError(status: err.httpStatus, envelope: err.openAIErrorEnvelope)
            emitLANRequestTelemetry(
                startedAt: startedAt,
                stream: reqStats.stream,
                ok: false,
                status: err.httpStatus,
                messagesCount: reqStats.messagesCount,
                toolsCount: reqStats.toolsCount,
                error: err
            )
            return
        }

        var upstreamRequest = URLRequest(url: upstreamURL)
        upstreamRequest.httpMethod = request.method
        upstreamRequest.timeoutInterval = 300
        if !request.body.isEmpty {
            upstreamRequest.httpBody = request.body
        }

        if let contentType = request.headers["content-type"] {
            upstreamRequest.setValue(contentType, forHTTPHeaderField: "Content-Type")
        } else if request.method == "POST" {
            upstreamRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        if let accept = request.headers["accept"] {
            upstreamRequest.setValue(accept, forHTTPHeaderField: "Accept")
        }
        if let openAIBeta = request.headers["openai-beta"] {
            upstreamRequest.setValue(openAIBeta, forHTTPHeaderField: "OpenAI-Beta")
        }
        if let apiKey = context.lanAPIKey, !apiKey.isEmpty {
            upstreamRequest.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        } else if let clientAuth = request.headers["authorization"], !clientAuth.isEmpty {
            upstreamRequest.setValue(clientAuth, forHTTPHeaderField: "Authorization")
        }

        var isStreamingResponse = reqStats.stream
        var ttftMs: Int?
        let stallTimer: Task<Void, Never>? = (suffix == "/chat/completions" || suffix == "/responses")
            ? Self.startStallWarningTimer(
                backend: "mac_lan",
                messagesCount: reqStats.messagesCount,
                toolsCount: reqStats.toolsCount
            )
            : nil
        defer { stallTimer?.cancel() }

        do {
            let (bytes, response) = try await context.urlSession.bytes(for: upstreamRequest)
            stallTimer?.cancel()
            guard let httpResponse = response as? HTTPURLResponse else {
                let err = UnkernelLLMError.upstreamError(status: 502, message: "Upstream LAN server returned a non-HTTP response.")
                await recordError(err.openAIErrorEnvelope.error.message)
                await writer.sendError(status: err.httpStatus, envelope: err.openAIErrorEnvelope)
                emitLANRequestTelemetry(
                    startedAt: startedAt,
                    stream: isStreamingResponse,
                    ok: false,
                    status: err.httpStatus,
                    messagesCount: reqStats.messagesCount,
                    toolsCount: reqStats.toolsCount,
                    error: err
                )
                return
            }

            let contentType = httpResponse.value(forHTTPHeaderField: "Content-Type") ?? "application/json; charset=utf-8"
            var extraHeaders: [(String, String)] = [
                ("Cache-Control", "no-cache"),
            ]
            if contentType.lowercased().contains("text/event-stream") {
                isStreamingResponse = true
                extraHeaders.append(("X-Accel-Buffering", "no"))
            }

            try await writer.sendChunkedHead(
                status: httpResponse.statusCode,
                contentType: contentType,
                extraHeaders: extraHeaders
            )

            // Stream bytes with zero full-body buffering: flush immediately on newline (SSE lines)
            // or every 4 KiB for binary/JSON payloads.
            var chunkBuffer = Data()
            chunkBuffer.reserveCapacity(4096)

            for try await byte in bytes {
                if isStreamingResponse && ttftMs == nil {
                    ttftMs = UnkernelTelemetry.elapsedMs(since: startedAt)
                }
                chunkBuffer.append(byte)
                if byte == 0x0A || chunkBuffer.count >= 4096 {
                    try await writer.sendChunk(chunkBuffer)
                    chunkBuffer.removeAll(keepingCapacity: true)
                }
            }

            if !chunkBuffer.isEmpty {
                try await writer.sendChunk(chunkBuffer)
            }
            try await writer.finishChunkedResponse()

            let ok = (200..<300).contains(httpResponse.statusCode)
            emitLANRequestTelemetry(
                startedAt: startedAt,
                stream: isStreamingResponse,
                ok: ok,
                status: httpResponse.statusCode,
                ttftMs: isStreamingResponse ? ttftMs : nil,
                messagesCount: reqStats.messagesCount,
                toolsCount: reqStats.toolsCount,
                error: ok ? nil : UnkernelLLMError.upstreamError(status: httpResponse.statusCode, message: "")
            )
        } catch {
            stallTimer?.cancel()
            if Self.isClientDisconnectError(error) {
                emitLANRequestTelemetry(
                    startedAt: startedAt,
                    stream: isStreamingResponse,
                    ok: false,
                    status: 499,
                    ttftMs: isStreamingResponse ? ttftMs : nil,
                    messagesCount: reqStats.messagesCount,
                    toolsCount: reqStats.toolsCount,
                    error: CancellationError()
                )
                return
            }
            let err = UnkernelLLMError.upstreamError(
                status: 502,
                message: "Failed to reach local LAN model server (\(baseURL.absoluteString)): \(error.localizedDescription)"
            )
            await recordError(err.openAIErrorEnvelope.error.message)
            await writer.sendError(status: err.httpStatus, envelope: err.openAIErrorEnvelope)
            emitLANRequestTelemetry(
                startedAt: startedAt,
                stream: isStreamingResponse,
                ok: false,
                status: err.httpStatus,
                ttftMs: isStreamingResponse ? ttftMs : nil,
                messagesCount: reqStats.messagesCount,
                toolsCount: reqStats.toolsCount,
                error: error
            )
        }
    }

    // MARK: - Cloud Proxy Routes (`/cloud/v1/*`)

    private nonisolated static func applyCloudHeaders(
        to request: inout URLRequest,
        config: UnkernelCloudConfiguration,
        accept: String? = nil
    ) {
        if let accept, !accept.isEmpty {
            request.setValue(accept, forHTTPHeaderField: "Accept")
        }
        if config.provider.usesAnthropicMessagesProtocol {
            request.setValue(AnthropicMessagesAdapter.apiVersion, forHTTPHeaderField: "anthropic-version")
            if let key = config.apiKey, !key.isEmpty {
                request.setValue(key, forHTTPHeaderField: "x-api-key")
            }
        } else {
            if let key = config.apiKey, !key.isEmpty {
                request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
            }
            if config.provider == .openrouter {
                request.setValue("https://capybaraharmony.com", forHTTPHeaderField: "HTTP-Referer")
                request.setValue("Cobalt", forHTTPHeaderField: "X-Title")
            }
        }
    }

    internal nonisolated static func parseCloudModelsList(
        data: Data,
        provider: UnkernelCloudProvider
    ) -> [UnkernelCloudModelDescriptor] {
        guard let decoded = try? JSONDecoder().decode(OpenAIJSONValue.self, from: data),
              let items = decoded.objectValue?["data"]?.arrayValue
        else {
            return []
        }

        var seen: Set<String> = []
        var parsed: [UnkernelCloudModelDescriptor] = []
        for item in items {
            guard let obj = item.objectValue,
                  let rawID = obj["id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !rawID.isEmpty,
                  seen.insert(rawID).inserted
            else {
                continue
            }

            let fallback = provider.metadata(for: rawID)
            let displayName = obj["display_name"]?.stringValue
                ?? obj["name"]?.stringValue
                ?? fallback.displayName
            let contextWindow = obj["context_length"]?.intValue
                ?? obj["context_window"]?.intValue
                ?? obj["top_provider"]?.objectValue?["context_length"]?.intValue
                ?? fallback.contextWindow

            let supportsTools: Bool
            if let supportedParams = obj["supported_parameters"]?.arrayValue {
                let paramNames = Set(supportedParams.compactMap { $0.stringValue?.lowercased() })
                supportsTools = paramNames.contains("tools") || paramNames.contains("tool_choice")
            } else {
                supportsTools = obj["supports_tool_use"]?.boolValue ?? fallback.supportsToolUse
            }

            let supportsVision: Bool
            if let arch = obj["architecture"]?.objectValue {
                if let inputs = arch["input_modalities"]?.arrayValue {
                    supportsVision = inputs.contains { $0.stringValue?.lowercased() == "image" }
                } else if let modality = arch["modality"]?.stringValue?.lowercased() {
                    supportsVision = modality.contains("image")
                } else {
                    supportsVision = fallback.supportsVision
                }
            } else {
                supportsVision = obj["supports_vision"]?.boolValue ?? fallback.supportsVision
            }

            parsed.append(
                UnkernelCloudModelDescriptor(
                    id: rawID,
                    displayName: displayName,
                    contextWindow: contextWindow,
                    supportsToolUse: supportsTools,
                    supportsVision: supportsVision
                )
            )
        }

        // Keep curated models first (in curated order), followed by remaining models alphabetically.
        let curatedOrder = Dictionary(uniqueKeysWithValues: provider.curatedModels.enumerated().map { ($1.id.lowercased(), $0) })
        return parsed.sorted { lhs, rhs in
            let lRank = curatedOrder[lhs.id.lowercased()]
            let rRank = curatedOrder[rhs.id.lowercased()]
            switch (lRank, rRank) {
            case let (l?, r?): return l < r
            case (_?, nil): return true
            case (nil, _?): return false
            case (nil, nil): return lhs.id.localizedCaseInsensitiveCompare(rhs.id) == .orderedAscending
            }
        }
    }

    private nonisolated static func extractCloudErrorEnvelope(
        provider: UnkernelCloudProvider,
        status: Int,
        data: Data
    ) -> OpenAIErrorEnvelope {
        if provider.usesAnthropicMessagesProtocol {
            return AnthropicMessagesAdapter.translateErrorEnvelope(status: status, data: data)
        }
        if let openAI = try? JSONDecoder().decode(OpenAIErrorEnvelope.self, from: data) {
            return openAI
        }
        let raw = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let message = raw.isEmpty ? "\(provider.displayName) returned HTTP \(status)." : String(raw.prefix(400))
        return OpenAIErrorEnvelope(message: message, type: "upstream_error", code: "http_\(status)")
    }

    private nonisolated func emitCloudRequestTelemetry(
        provider: UnkernelCloudProvider,
        model: String,
        startedAt: ContinuousClock.Instant,
        stream: Bool,
        ok: Bool,
        status: Int,
        ttftMs: Int? = nil,
        messagesCount: Int,
        toolsCount: Int,
        error: (any Error)? = nil
    ) {
        var values: [String: TelemetryValue] = [
            "backend": .string("cloud_proxy"),
            "cloud_provider": .string(provider.rawValue),
            "model": .string(model),
            "stream": .bool(stream),
            "ok": .bool(ok),
            "status": .int(status),
            "ms": .int(UnkernelTelemetry.elapsedMs(since: startedAt)),
            "tools_count": .int(toolsCount),
            "messages_count": .int(messagesCount),
        ]
        if let ttftMs {
            values["ttft_ms"] = .int(ttftMs)
        }
        if let error {
            values["error_code"] = .string(UnkernelTelemetry.errorCode(error))
        }
        UnkernelTelemetry.capture("unkernel_llm_request", values)
    }

    private nonisolated func handleCloudModels(
        request: LLMHTTPRequest,
        writer: LLMHTTPResponseWriter
    ) async {
        let context = await snapshotRouteContext()
        guard context.cloudStatus.configured,
              let config = context.cloudConfig,
              let baseURL = UnkernelCloudConfiguration.validatedCloudURL(config.baseURL)
        else {
            let err = UnkernelLLMError.cloudUnconfigured(context.cloudStatus.reason ?? "Cloud provider is not configured.")
            await writer.sendError(status: err.httpStatus, envelope: err.openAIErrorEnvelope)
            return
        }

        if config.provider.usesAnthropicMessagesProtocol {
            guard let modelsURL = Self.buildUpstreamURL(baseURL: baseURL, suffix: "/models", rawQuery: request.rawQuery) else {
                let err = UnkernelLLMError.invalidRequest("Could not construct upstream Anthropic models URL.")
                await writer.sendError(status: err.httpStatus, envelope: err.openAIErrorEnvelope)
                return
            }
            var upstreamRequest = URLRequest(url: modelsURL)
            upstreamRequest.httpMethod = "GET"
            upstreamRequest.timeoutInterval = 20
            Self.applyCloudHeaders(to: &upstreamRequest, config: config, accept: "application/json")
            do {
                let (data, response) = try await context.urlSession.data(for: upstreamRequest)
                guard let http = response as? HTTPURLResponse else {
                    let err = UnkernelLLMError.upstreamError(status: 502, message: "Anthropic returned a non-HTTP response.")
                    await writer.sendError(status: err.httpStatus, envelope: err.openAIErrorEnvelope)
                    return
                }
                guard (200..<300).contains(http.statusCode) else {
                    let envelope = AnthropicMessagesAdapter.translateErrorEnvelope(status: http.statusCode, data: data)
                    await writer.sendError(status: http.statusCode, envelope: envelope)
                    return
                }
                let translated = AnthropicMessagesAdapter.translateModelsResponse(data)
                await writer.sendEncodableJSON(status: 200, value: translated)
            } catch {
                let err = UnkernelLLMError.upstreamError(
                    status: 502,
                    message: "Failed to reach Anthropic (\(baseURL.host ?? "api.anthropic.com")): \(error.localizedDescription)"
                )
                await recordError(err.openAIErrorEnvelope.error.message)
                await writer.sendError(status: err.httpStatus, envelope: err.openAIErrorEnvelope)
            }
            return
        }

        await handleCloudOpenAIPassThrough(request: request, suffix: "/models", writer: writer)
    }

    private nonisolated func handleCloudChatCompletions(
        request: LLMHTTPRequest,
        writer: LLMHTTPResponseWriter
    ) async {
        let context = await snapshotRouteContext()
        guard context.cloudStatus.configured,
              let config = context.cloudConfig
        else {
            let err = UnkernelLLMError.cloudUnconfigured(context.cloudStatus.reason ?? "Cloud provider is not configured.")
            await writer.sendError(status: err.httpStatus, envelope: err.openAIErrorEnvelope)
            return
        }

        if config.provider.usesAnthropicMessagesProtocol {
            await handleCloudAnthropicChatCompletions(request: request, config: config, context: context, writer: writer)
        } else {
            await handleCloudOpenAIPassThrough(request: request, suffix: "/chat/completions", writer: writer)
        }
    }

    private nonisolated func handleCloudAnthropicChatCompletions(
        request: LLMHTTPRequest,
        config: UnkernelCloudConfiguration,
        context: RouteContext,
        writer: LLMHTTPResponseWriter
    ) async {
        let startedAt = ContinuousClock.now
        guard let baseURL = UnkernelCloudConfiguration.validatedCloudURL(config.baseURL),
              let messagesURL = Self.buildUpstreamURL(baseURL: baseURL, suffix: "/messages", rawQuery: nil)
        else {
            let err = UnkernelLLMError.invalidRequest("Could not construct upstream Anthropic messages URL.")
            await recordError(err.openAIErrorEnvelope.error.message)
            await writer.sendError(status: err.httpStatus, envelope: err.openAIErrorEnvelope)
            return
        }

        let completionRequest: OpenAIChatCompletionRequest
        do {
            completionRequest = try JSONDecoder().decode(OpenAIChatCompletionRequest.self, from: request.body)
        } catch {
            let err = UnkernelLLMError.invalidRequest("Invalid JSON request body: \(error.localizedDescription)")
            await recordError(err.openAIErrorEnvelope.error.message)
            await writer.sendError(status: err.httpStatus, envelope: err.openAIErrorEnvelope)
            return
        }

        let modelName = completionRequest.model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? config.modelID
            : completionRequest.model
        let isStream = completionRequest.stream == true
        let messagesCount = completionRequest.messages.count
        let toolsCount = completionRequest.tools?.count ?? 0

        let anthropicBody: Data
        do {
            anthropicBody = try AnthropicMessagesAdapter.translateRequest(completionRequest, fallbackModel: config.modelID)
        } catch {
            let llmErr = Self.asLLMError(error)
            await recordError(llmErr.openAIErrorEnvelope.error.message)
            await writer.sendError(status: llmErr.httpStatus, envelope: llmErr.openAIErrorEnvelope)
            emitCloudRequestTelemetry(
                provider: config.provider,
                model: modelName,
                startedAt: startedAt,
                stream: isStream,
                ok: false,
                status: llmErr.httpStatus,
                messagesCount: messagesCount,
                toolsCount: toolsCount,
                error: llmErr
            )
            return
        }

        var upstreamRequest = URLRequest(url: messagesURL)
        upstreamRequest.httpMethod = "POST"
        upstreamRequest.timeoutInterval = 300
        upstreamRequest.httpBody = anthropicBody
        upstreamRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        Self.applyCloudHeaders(
            to: &upstreamRequest,
            config: config,
            accept: isStream ? "text/event-stream" : "application/json"
        )

        let stallTimer = Self.startStallWarningTimer(
            backend: "cloud_anthropic",
            messagesCount: messagesCount,
            toolsCount: toolsCount
        )
        defer { stallTimer.cancel() }

        var ttftMs: Int?
        do {
            if isStream {
                let (bytes, response) = try await context.urlSession.bytes(for: upstreamRequest)
                stallTimer.cancel()
                guard let httpResponse = response as? HTTPURLResponse else {
                    let err = UnkernelLLMError.upstreamError(status: 502, message: "Anthropic returned a non-HTTP response.")
                    await recordError(err.openAIErrorEnvelope.error.message)
                    await writer.sendError(status: err.httpStatus, envelope: err.openAIErrorEnvelope)
                    emitCloudRequestTelemetry(
                        provider: config.provider,
                        model: modelName,
                        startedAt: startedAt,
                        stream: true,
                        ok: false,
                        status: err.httpStatus,
                        messagesCount: messagesCount,
                        toolsCount: toolsCount,
                        error: err
                    )
                    return
                }

                guard (200..<300).contains(httpResponse.statusCode) else {
                    var errData = Data()
                    for try await byte in bytes {
                        errData.append(byte)
                        if errData.count >= 65_536 { break }
                    }
                    let envelope = AnthropicMessagesAdapter.translateErrorEnvelope(status: httpResponse.statusCode, data: errData)
                    await recordError(envelope.error.message)
                    await writer.sendError(status: httpResponse.statusCode, envelope: envelope)
                    emitCloudRequestTelemetry(
                        provider: config.provider,
                        model: modelName,
                        startedAt: startedAt,
                        stream: true,
                        ok: false,
                        status: httpResponse.statusCode,
                        messagesCount: messagesCount,
                        toolsCount: toolsCount,
                        error: UnkernelLLMError.upstreamError(status: httpResponse.statusCode, message: envelope.error.message)
                    )
                    return
                }

                try await writer.sendChunkedHead(
                    status: 200,
                    contentType: "text/event-stream; charset=utf-8",
                    extraHeaders: [
                        ("Cache-Control", "no-cache"),
                        ("X-Accel-Buffering", "no"),
                    ]
                )

                let encoder = JSONEncoder()
                encoder.outputFormatting = [.withoutEscapingSlashes]
                var translator = AnthropicSSETranslator(fallbackModel: modelName)
                var lineBuffer = Data()
                var sentDone = false

                func emitOutputs(_ outputs: [AnthropicSSETranslator.Output]) async throws {
                    for output in outputs {
                        switch output {
                        case let .chunk(chunk):
                            if ttftMs == nil {
                                ttftMs = UnkernelTelemetry.elapsedMs(since: startedAt)
                            }
                            let encoded = try encoder.encode(chunk)
                            var sse = Data("data: ".utf8)
                            sse.append(encoded)
                            sse.append(Data("\n\n".utf8))
                            try await writer.sendChunk(sse)
                        case let .error(envelope):
                            if let encoded = try? encoder.encode(envelope) {
                                var sse = Data("data: ".utf8)
                                sse.append(encoded)
                                sse.append(Data("\n\ndata: [DONE]\n\n".utf8))
                                try await writer.sendChunk(sse)
                            }
                            sentDone = true
                        case .done:
                            if !sentDone {
                                try await writer.sendChunk(Data("data: [DONE]\n\n".utf8))
                                sentDone = true
                            }
                        }
                    }
                }

                func processLine(_ rawLineData: Data) async throws {
                    guard var line = String(data: rawLineData, encoding: .utf8) else { return }
                    if line.hasSuffix("\r") { line.removeLast() }
                    guard line.hasPrefix("data:") else { return }
                    let payload = String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces)
                    guard !payload.isEmpty else { return }
                    let outputs = translator.consumeEventData(payload)
                    try await emitOutputs(outputs)
                }

                for try await byte in bytes {
                    if byte == 0x0A {
                        try await processLine(lineBuffer)
                        lineBuffer.removeAll(keepingCapacity: true)
                        if sentDone { break }
                    } else {
                        lineBuffer.append(byte)
                    }
                }
                if !sentDone, !lineBuffer.isEmpty {
                    try await processLine(lineBuffer)
                }
                if !sentDone {
                    try await emitOutputs(translator.finishIfNeeded())
                }
                try await writer.finishChunkedResponse()

                emitCloudRequestTelemetry(
                    provider: config.provider,
                    model: modelName,
                    startedAt: startedAt,
                    stream: true,
                    ok: true,
                    status: 200,
                    ttftMs: ttftMs,
                    messagesCount: messagesCount,
                    toolsCount: toolsCount
                )
            } else {
                let (data, response) = try await context.urlSession.data(for: upstreamRequest)
                stallTimer.cancel()
                guard let httpResponse = response as? HTTPURLResponse else {
                    let err = UnkernelLLMError.upstreamError(status: 502, message: "Anthropic returned a non-HTTP response.")
                    await recordError(err.openAIErrorEnvelope.error.message)
                    await writer.sendError(status: err.httpStatus, envelope: err.openAIErrorEnvelope)
                    return
                }
                guard (200..<300).contains(httpResponse.statusCode) else {
                    let envelope = AnthropicMessagesAdapter.translateErrorEnvelope(status: httpResponse.statusCode, data: data)
                    await recordError(envelope.error.message)
                    await writer.sendError(status: httpResponse.statusCode, envelope: envelope)
                    emitCloudRequestTelemetry(
                        provider: config.provider,
                        model: modelName,
                        startedAt: startedAt,
                        stream: false,
                        ok: false,
                        status: httpResponse.statusCode,
                        messagesCount: messagesCount,
                        toolsCount: toolsCount,
                        error: UnkernelLLMError.upstreamError(status: httpResponse.statusCode, message: envelope.error.message)
                    )
                    return
                }
                let translated = try AnthropicMessagesAdapter.translateResponse(data, fallbackModel: modelName)
                await writer.sendEncodableJSON(status: 200, value: translated)
                emitCloudRequestTelemetry(
                    provider: config.provider,
                    model: modelName,
                    startedAt: startedAt,
                    stream: false,
                    ok: true,
                    status: 200,
                    messagesCount: messagesCount,
                    toolsCount: toolsCount
                )
            }
        } catch {
            stallTimer.cancel()
            if Self.isClientDisconnectError(error) {
                emitCloudRequestTelemetry(
                    provider: config.provider,
                    model: modelName,
                    startedAt: startedAt,
                    stream: isStream,
                    ok: false,
                    status: 499,
                    ttftMs: ttftMs,
                    messagesCount: messagesCount,
                    toolsCount: toolsCount,
                    error: CancellationError()
                )
                return
            }
            let err = UnkernelLLMError.upstreamError(
                status: 502,
                message: "Failed to reach \(config.provider.displayName): \(error.localizedDescription)"
            )
            await recordError(err.openAIErrorEnvelope.error.message)
            await writer.sendError(status: err.httpStatus, envelope: err.openAIErrorEnvelope)
            emitCloudRequestTelemetry(
                provider: config.provider,
                model: modelName,
                startedAt: startedAt,
                stream: isStream,
                ok: false,
                status: err.httpStatus,
                ttftMs: ttftMs,
                messagesCount: messagesCount,
                toolsCount: toolsCount,
                error: error
            )
        }
    }

    private nonisolated func handleCloudOpenAIPassThrough(
        request: LLMHTTPRequest,
        suffix: String,
        writer: LLMHTTPResponseWriter
    ) async {
        let startedAt = ContinuousClock.now
        let reqStats = Self.parseLANRequestStats(body: request.body)
        let context = await snapshotRouteContext()
        guard context.cloudStatus.configured,
              let config = context.cloudConfig,
              let baseURL = UnkernelCloudConfiguration.validatedCloudURL(config.baseURL)
        else {
            let err = UnkernelLLMError.cloudUnconfigured(context.cloudStatus.reason ?? "Cloud provider is not configured.")
            await writer.sendError(status: err.httpStatus, envelope: err.openAIErrorEnvelope)
            return
        }

        guard let upstreamURL = Self.buildUpstreamURL(baseURL: baseURL, suffix: suffix, rawQuery: request.rawQuery) else {
            let err = UnkernelLLMError.invalidRequest("Could not construct upstream cloud model URL.")
            await recordError(err.openAIErrorEnvelope.error.message)
            await writer.sendError(status: err.httpStatus, envelope: err.openAIErrorEnvelope)
            return
        }

        var upstreamRequest = URLRequest(url: upstreamURL)
        upstreamRequest.httpMethod = request.method
        upstreamRequest.timeoutInterval = 300
        if !request.body.isEmpty {
            upstreamRequest.httpBody = request.body
        }
        if let contentType = request.headers["content-type"] {
            upstreamRequest.setValue(contentType, forHTTPHeaderField: "Content-Type")
        } else if request.method == "POST" {
            upstreamRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        if let openAIBeta = request.headers["openai-beta"] {
            upstreamRequest.setValue(openAIBeta, forHTTPHeaderField: "OpenAI-Beta")
        }
        // Always inject host Keychain credentials — never trust or forward guest Authorization headers.
        Self.applyCloudHeaders(to: &upstreamRequest, config: config, accept: request.headers["accept"])

        var isStreamingResponse = reqStats.stream
        var ttftMs: Int?
        let stallTimer: Task<Void, Never>? = (suffix == "/chat/completions" || suffix == "/responses")
            ? Self.startStallWarningTimer(
                backend: "cloud_\(config.provider.rawValue)",
                messagesCount: reqStats.messagesCount,
                toolsCount: reqStats.toolsCount
            )
            : nil
        defer { stallTimer?.cancel() }

        do {
            let (bytes, response) = try await context.urlSession.bytes(for: upstreamRequest)
            stallTimer?.cancel()
            guard let httpResponse = response as? HTTPURLResponse else {
                let err = UnkernelLLMError.upstreamError(status: 502, message: "Upstream cloud server returned a non-HTTP response.")
                await recordError(err.openAIErrorEnvelope.error.message)
                await writer.sendError(status: err.httpStatus, envelope: err.openAIErrorEnvelope)
                emitCloudRequestTelemetry(
                    provider: config.provider,
                    model: config.modelID,
                    startedAt: startedAt,
                    stream: isStreamingResponse,
                    ok: false,
                    status: err.httpStatus,
                    messagesCount: reqStats.messagesCount,
                    toolsCount: reqStats.toolsCount,
                    error: err
                )
                return
            }

            let contentType = httpResponse.value(forHTTPHeaderField: "Content-Type") ?? "application/json; charset=utf-8"
            var extraHeaders: [(String, String)] = [
                ("Cache-Control", "no-cache"),
            ]
            if contentType.lowercased().contains("text/event-stream") {
                isStreamingResponse = true
                extraHeaders.append(("X-Accel-Buffering", "no"))
            }

            try await writer.sendChunkedHead(
                status: httpResponse.statusCode,
                contentType: contentType,
                extraHeaders: extraHeaders
            )

            var chunkBuffer = Data()
            chunkBuffer.reserveCapacity(4096)

            for try await byte in bytes {
                if isStreamingResponse && ttftMs == nil {
                    ttftMs = UnkernelTelemetry.elapsedMs(since: startedAt)
                }
                chunkBuffer.append(byte)
                if byte == 0x0A || chunkBuffer.count >= 4096 {
                    try await writer.sendChunk(chunkBuffer)
                    chunkBuffer.removeAll(keepingCapacity: true)
                }
            }

            if !chunkBuffer.isEmpty {
                try await writer.sendChunk(chunkBuffer)
            }
            try await writer.finishChunkedResponse()

            let ok = (200..<300).contains(httpResponse.statusCode)
            emitCloudRequestTelemetry(
                provider: config.provider,
                model: config.modelID,
                startedAt: startedAt,
                stream: isStreamingResponse,
                ok: ok,
                status: httpResponse.statusCode,
                ttftMs: isStreamingResponse ? ttftMs : nil,
                messagesCount: reqStats.messagesCount,
                toolsCount: reqStats.toolsCount,
                error: ok ? nil : UnkernelLLMError.upstreamError(status: httpResponse.statusCode, message: "")
            )
        } catch {
            stallTimer?.cancel()
            if Self.isClientDisconnectError(error) {
                emitCloudRequestTelemetry(
                    provider: config.provider,
                    model: config.modelID,
                    startedAt: startedAt,
                    stream: isStreamingResponse,
                    ok: false,
                    status: 499,
                    ttftMs: isStreamingResponse ? ttftMs : nil,
                    messagesCount: reqStats.messagesCount,
                    toolsCount: reqStats.toolsCount,
                    error: CancellationError()
                )
                return
            }
            let err = UnkernelLLMError.upstreamError(
                status: 502,
                message: "Failed to reach \(config.provider.displayName) (\(baseURL.host ?? baseURL.absoluteString)): \(error.localizedDescription)"
            )
            await recordError(err.openAIErrorEnvelope.error.message)
            await writer.sendError(status: err.httpStatus, envelope: err.openAIErrorEnvelope)
            emitCloudRequestTelemetry(
                provider: config.provider,
                model: config.modelID,
                startedAt: startedAt,
                stream: isStreamingResponse,
                ok: false,
                status: err.httpStatus,
                ttftMs: isStreamingResponse ? ttftMs : nil,
                messagesCount: reqStats.messagesCount,
                toolsCount: reqStats.toolsCount,
                error: error
            )
        }
    }

    internal static func buildUpstreamURL(baseURL: URL, suffix: String, rawQuery: String?) -> URL? {
        var baseString = baseURL.absoluteString
        while baseString.hasSuffix("/") {
            baseString.removeLast()
        }
        let cleanSuffix = suffix.hasPrefix("/") ? suffix : "/\(suffix)"
        var combined = baseString + cleanSuffix
        if let rawQuery, !rawQuery.isEmpty {
            combined += "?\(rawQuery)"
        }
        return URL(string: combined)
    }

    private static func isClientDisconnectError(_ error: Error) -> Bool {
        if error is CancellationError {
            return true
        }
        if case let NWError.posix(code) = error {
            switch code {
            case .EPIPE, .ECONNRESET, .ECANCELED, .ENOTCONN, .ESHUTDOWN:
                return true
            default:
                return false
            }
        }
        return false
    }

    private static func asLLMError(_ error: Error, isMLXBackend: Bool = false) -> UnkernelLLMError {
        LocalModelPromptFormatter.classifyError(error, defaultToNonRetryableLocalError: isMLXBackend)
    }
}

// MARK: - Internal Networking Primitives

private final class LLMStartContinuationGate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<UInt16, Error>?

    init(_ continuation: CheckedContinuation<UInt16, Error>) {
        self.continuation = continuation
    }

    func resume(returning port: UInt16) {
        lock.lock()
        let cont = continuation
        continuation = nil
        lock.unlock()
        cont?.resume(returning: port)
    }

    func resume(throwing error: Error) {
        lock.lock()
        let cont = continuation
        continuation = nil
        lock.unlock()
        cont?.resume(throwing: error)
    }
}

private struct LLMHTTPRequest: Sendable {
    let method: String
    let path: String
    let rawQuery: String?
    let headers: [String: String]
    let body: Data
}

/// Async, backpressure-aware HTTP/1.1 response writer wrapping a single `NWConnection`.
private final class LLMHTTPResponseWriter: @unchecked Sendable {
    private let connection: NWConnection
    private let lock = NSLock()
    private var headSent = false

    init(connection: NWConnection) {
        self.connection = connection
    }

    func sendEncodableJSON<T: Encodable>(status: Int, value: T) async {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        let body = (try? encoder.encode(value)) ?? Data("{}".utf8)
        await sendFixedResponse(
            status: status,
            contentType: "application/json; charset=utf-8",
            body: body
        )
    }

    func sendError(status: Int, envelope: OpenAIErrorEnvelope) async {
        await sendEncodableJSON(status: status, value: envelope)
    }

    func sendFixedResponse(status: Int, contentType: String, body: Data) async {
        guard markHeadSentIfNeeded() else { return }
        var head = "HTTP/1.1 \(status) \(Self.reasonPhrase(for: status))\r\n"
        head += "Content-Type: \(contentType)\r\n"
        head += "Cache-Control: no-store\r\n"
        head += "Content-Length: \(body.count)\r\n"
        head += "Connection: close\r\n\r\n"
        var payload = Data(head.utf8)
        payload.append(body)
        try? await sendRaw(payload, final: true)
    }

    func sendChunkedHead(
        status: Int,
        contentType: String,
        extraHeaders: [(String, String)] = []
    ) async throws {
        guard markHeadSentIfNeeded() else { return }
        var head = "HTTP/1.1 \(status) \(Self.reasonPhrase(for: status))\r\n"
        head += "Content-Type: \(contentType)\r\n"
        for (key, value) in extraHeaders {
            head += "\(key): \(value)\r\n"
        }
        head += "Transfer-Encoding: chunked\r\n"
        head += "Connection: close\r\n\r\n"
        try await sendRaw(Data(head.utf8))
    }

    func sendChunk(_ data: Data) async throws {
        guard !data.isEmpty else { return }
        let hexLen = String(data.count, radix: 16)
        var frame = Data("\(hexLen)\r\n".utf8)
        frame.append(data)
        frame.append(Data("\r\n".utf8))
        try await sendRaw(frame)
    }

    func finishChunkedResponse() async throws {
        try await sendRaw(Data("0\r\n\r\n".utf8), final: true)
    }

    private func markHeadSentIfNeeded() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if headSent { return false }
        headSent = true
        return true
    }

    private func sendRaw(_ data: Data, final: Bool = false) async throws {
        try Task.checkCancellation()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(
                content: data,
                contentContext: final ? .finalMessage : .defaultMessage,
                isComplete: true,
                completion: .contentProcessed { error in
                    if let error {
                        continuation.resume(throwing: error)
                    } else {
                        continuation.resume(returning: ())
                    }
                }
            )
        }
    }

    private static func reasonPhrase(for status: Int) -> String {
        switch status {
        case 200: "OK"
        case 201: "Created"
        case 204: "No Content"
        case 400: "Bad Request"
        case 401: "Unauthorized"
        case 403: "Forbidden"
        case 404: "Not Found"
        case 405: "Method Not Allowed"
        case 413: "Payload Too Large"
        case 422: "Unprocessable Entity"
        case 429: "Too Many Requests"
        case 500: "Internal Server Error"
        case 502: "Bad Gateway"
        case 503: "Service Unavailable"
        case 504: "Gateway Timeout"
        default: "OK"
        }
    }
}

/// Manages a single accepted loopback HTTP/1.1 connection for `UnkernelLLMServer`.
private final class LLMClientConnection: @unchecked Sendable {
    private let id: UUID
    private let connection: NWConnection
    private let queue: DispatchQueue
    private weak var server: UnkernelLLMServer?

    private var receiveBuffer = Data()
    private var isHandlingRequest = false
    private var sent100Continue = false
    private var closed = false
    private var activeTask: Task<Void, Never>?

    private static let headerDelimiter = Data([0x0D, 0x0A, 0x0D, 0x0A])
    private static let maxHeaderBytes = 64 * 1024
    private static let maxBodyBytes = 16 * 1024 * 1024

    init(id: UUID, connection: NWConnection, queue: DispatchQueue, server: UnkernelLLMServer) {
        self.id = id
        self.connection = connection
        self.queue = queue
        self.server = server
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled:
                self?.close()
            default:
                break
            }
        }
        connection.start(queue: queue)
        receiveNext()
    }

    func close() {
        queue.async { [self] in
            closeOnQueue()
        }
    }

    private func closeOnQueue() {
        guard !closed else { return }
        closed = true
        activeTask?.cancel()
        activeTask = nil
        connection.stateUpdateHandler = nil
        connection.cancel()
        let idCopy = id
        let serverRef = server
        Task { await serverRef?.removeConnection(idCopy) }
    }

    private func receiveNext() {
        guard !closed else { return }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { [weak self] data, _, isComplete, error in
            guard let self, !self.closed else { return }
            let wasHandling = self.isHandlingRequest
            if let data, !data.isEmpty {
                self.receiveBuffer.append(data)
                self.drainHTTPOnQueue()
            }
            if error != nil {
                self.closeOnQueue()
                return
            }
            if isComplete {
                // Close immediately (cancelling any in-flight request) if no request was parsed OR
                // a request was already being handled when the client sent FIN. Only when the request
                // and FIN arrived together in one shot (!wasHandling && isHandlingRequest) do we let
                // the response finish normally.
                if !self.isHandlingRequest || wasHandling {
                    self.closeOnQueue()
                }
                return
            }
            self.receiveNext()
        }
    }

    private func drainHTTPOnQueue() {
        guard !isHandlingRequest, !closed else { return }
        guard let headerEnd = receiveBuffer.range(of: Self.headerDelimiter) else {
            if receiveBuffer.count > Self.maxHeaderBytes {
                closeOnQueue()
            }
            return
        }

        let headData = receiveBuffer.subdata(in: receiveBuffer.startIndex..<headerEnd.lowerBound)
        guard let headText = String(data: headData, encoding: .utf8) else {
            closeOnQueue()
            return
        }
        let lines = headText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else {
            closeOnQueue()
            return
        }
        let tokens = requestLine.split(separator: " ", maxSplits: 2)
        guard tokens.count >= 2 else {
            closeOnQueue()
            return
        }

        let method = String(tokens[0]).uppercased()
        let rawTarget = String(tokens[1])
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if let colon = line.firstIndex(of: ":") {
                let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                headers[key] = value
            }
        }

        let bodyStart = headerEnd.upperBound
        let bodyData: Data
        let nextOffset: Data.Index

        if headers["transfer-encoding"]?.lowercased().contains("chunked") == true {
            guard let decoded = decodeChunkedBody(from: receiveBuffer, startingAt: bodyStart) else {
                maybeSend100Continue(headers: headers)
                return
            }
            bodyData = decoded.body
            nextOffset = decoded.endIndex
        } else {
            let contentLength = Int(headers["content-length"] ?? "0") ?? 0
            guard contentLength >= 0, contentLength <= Self.maxBodyBytes else {
                closeOnQueue()
                return
            }
            let available = receiveBuffer.distance(from: bodyStart, to: receiveBuffer.endIndex)
            if available < contentLength {
                maybeSend100Continue(headers: headers)
                return
            }
            bodyData = contentLength > 0
                ? receiveBuffer.subdata(in: bodyStart..<(bodyStart + contentLength))
                : Data()
            nextOffset = bodyStart + contentLength
        }

        sent100Continue = false
        receiveBuffer.removeSubrange(receiveBuffer.startIndex..<nextOffset)

        let (path, rawQuery) = splitTarget(rawTarget)
        let request = LLMHTTPRequest(
            method: method,
            path: path,
            rawQuery: rawQuery,
            headers: headers,
            body: bodyData
        )

        guard let server else {
            closeOnQueue()
            return
        }

        isHandlingRequest = true
        let writer = LLMHTTPResponseWriter(connection: connection)
        activeTask = Task { [weak self] in
            await server.processHTTPRequest(request, writer: writer)
            self?.close()
        }
    }

    private func maybeSend100Continue(headers: [String: String]) {
        if headers["expect"]?.lowercased() == "100-continue", !sent100Continue {
            sent100Continue = true
            connection.send(content: Data("HTTP/1.1 100 Continue\r\n\r\n".utf8), completion: .idempotent)
        }
    }

    private func splitTarget(_ rawTarget: String) -> (path: String, rawQuery: String?) {
        guard let qIndex = rawTarget.firstIndex(of: "?") else {
            return (rawTarget.removingPercentEncoding ?? rawTarget, nil)
        }
        let pathPart = String(rawTarget[..<qIndex])
        let queryPart = String(rawTarget[rawTarget.index(after: qIndex)...])
        return (pathPart.removingPercentEncoding ?? pathPart, queryPart)
    }

    private func decodeChunkedBody(from buffer: Data, startingAt start: Data.Index) -> (body: Data, endIndex: Data.Index)? {
        let crlf = Data([0x0D, 0x0A])
        var cursor = start
        var output = Data()

        while true {
            guard let lineEnd = buffer.range(of: crlf, in: cursor..<buffer.endIndex) else {
                return nil
            }
            let sizeLineData = buffer.subdata(in: cursor..<lineEnd.lowerBound)
            guard let sizeLine = String(data: sizeLineData, encoding: .utf8) else { return nil }
            let hexPart = sizeLine
                .split(separator: ";", maxSplits: 1)
                .first
                .map(String.init)?
                .trimmingCharacters(in: .whitespaces) ?? ""
            guard let chunkLen = Int(hexPart, radix: 16), chunkLen >= 0 else { return nil }

            cursor = lineEnd.upperBound
            if chunkLen == 0 {
                guard buffer.distance(from: cursor, to: buffer.endIndex) >= 2 else { return nil }
                if buffer[cursor] == 0x0D && buffer[cursor + 1] == 0x0A {
                    return (output, cursor + 2)
                }
                guard let trailerEnd = buffer.range(of: Self.headerDelimiter, in: cursor..<buffer.endIndex) else {
                    return nil
                }
                return (output, trailerEnd.upperBound)
            }

            guard output.count + chunkLen <= Self.maxBodyBytes else { return nil }
            guard buffer.distance(from: cursor, to: buffer.endIndex) >= chunkLen + 2 else {
                return nil
            }
            output.append(buffer.subdata(in: cursor..<(cursor + chunkLen)))
            cursor += chunkLen + 2
        }
    }
}
