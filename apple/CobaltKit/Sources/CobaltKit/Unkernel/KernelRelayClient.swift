import Foundation
import Synchronization

// MARK: - Relay State & Snapshot (Rule 2)

/// Connection lifecycle state of `KernelRelayClient` against Cloudflare's `DeviceKernelRelay` DO.
public enum KernelRelayState: String, Sendable, Equatable, Codable {
    case disconnected
    case connecting
    case connected
    case paused
    case failed
}

/// Immutable, equality-gated snapshot of `KernelRelayClient` state (ARCHITECTURE.md Rule 2).
public struct KernelRelaySnapshot: Sendable, Equatable {
    public var state: KernelRelayState
    public var deviceId: String?
    public var connectedSince: Date?
    public var lastPingAt: Date?
    public var requestsHandled: Int
    public var inFlightCount: Int
    public var lastError: String?
    public var allowRemoteBox: Bool

    public static let initial = KernelRelaySnapshot()

    public init(
        state: KernelRelayState = .disconnected,
        deviceId: String? = nil,
        connectedSince: Date? = nil,
        lastPingAt: Date? = nil,
        requestsHandled: Int = 0,
        inFlightCount: Int = 0,
        lastError: String? = nil,
        allowRemoteBox: Bool = true
    ) {
        self.state = state
        self.deviceId = deviceId
        self.connectedSince = connectedSince
        self.lastPingAt = lastPingAt
        self.requestsHandled = requestsHandled
        self.inFlightCount = inFlightCount
        self.lastError = lastError
        self.allowRemoteBox = allowRemoteBox
    }
}

// MARK: - Dynamic JSON Value (Sendable Wire Helper)

/// Strict-concurrency-safe dynamic JSON value for Phase 3A/3B relay RPC payloads.
public enum KernelRelayJSONValue: Sendable, Equatable, Codable {
    case null
    case bool(Bool)
    case int(Int64)
    case double(Double)
    case string(String)
    case array([KernelRelayJSONValue])
    case object([String: KernelRelayJSONValue])

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let bool = try? container.decode(Bool.self) {
            self = .bool(bool)
        } else if let intVal = try? container.decode(Int64.self) {
            self = .int(intVal)
        } else if let doubleVal = try? container.decode(Double.self) {
            self = .double(doubleVal)
        } else if let stringVal = try? container.decode(String.self) {
            self = .string(stringVal)
        } else if let arrayVal = try? container.decode([KernelRelayJSONValue].self) {
            self = .array(arrayVal)
        } else if let dictVal = try? container.decode([String: KernelRelayJSONValue].self) {
            self = .object(dictVal)
        } else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Unsupported JSON value in relay frame"
            )
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null:
            try container.encodeNil()
        case let .bool(v):
            try container.encode(v)
        case let .int(v):
            try container.encode(v)
        case let .double(v):
            try container.encode(v)
        case let .string(v):
            try container.encode(v)
        case let .array(v):
            try container.encode(v)
        case let .object(v):
            try container.encode(v)
        }
    }

    public var stringValue: String? {
        if case let .string(v) = self { return v }
        return nil
    }

    public var boolValue: Bool? {
        if case let .bool(v) = self { return v }
        return nil
    }

    public var intValue: Int? {
        switch self {
        case let .int(v):
            return Int(exactly: v)
        case let .double(v) where v.isFinite && v.rounded() == v:
            return Int(exactly: v)
        default:
            return nil
        }
    }

    public var int64Value: Int64? {
        switch self {
        case let .int(v):
            return v
        case let .double(v) where v.isFinite && v.rounded() == v:
            return Int64(exactly: v)
        default:
            return nil
        }
    }

    public var doubleValue: Double? {
        switch self {
        case let .double(v): v
        case let .int(v): Double(v)
        default: nil
        }
    }

    public var arrayValue: [KernelRelayJSONValue]? {
        if case let .array(v) = self { return v }
        return nil
    }

    public var objectValue: [String: KernelRelayJSONValue]? {
        if case let .object(v) = self { return v }
        return nil
    }

    public subscript(key: String) -> KernelRelayJSONValue? {
        objectValue?[key]
    }

    public static func fromInt(_ value: Int) -> KernelRelayJSONValue {
        .int(Int64(value))
    }

    public static func fromOptionalInt(_ value: Int?) -> KernelRelayJSONValue {
        value.map { .int(Int64($0)) } ?? .null
    }

    public static func fromOptionalInt32(_ value: Int32?) -> KernelRelayJSONValue {
        value.map { .int(Int64($0)) } ?? .null
    }

    public static func fromOptionalDouble(_ value: Double?) -> KernelRelayJSONValue {
        value.map { .double($0) } ?? .null
    }

    public static func fromOptionalString(_ value: String?) -> KernelRelayJSONValue {
        value.map { .string($0) } ?? .null
    }
}

// MARK: - Socket & Transfer Abstractions (Rule 6)

/// Errors raised by `KernelRelaySocket` / `KernelRelaySocketFactory`.
public enum KernelRelaySocketError: Error, LocalizedError, Sendable, Equatable {
    case invalidURL(String)
    case unauthorized(statusCode: Int, message: String?)
    case closed(code: Int?, reason: String?)
    case transportFailed(String)

    public var isAuthFailure: Bool {
        if case let .unauthorized(code, _) = self {
            return code == 401 || code == 403
        }
        return false
    }

    public var errorDescription: String? {
        switch self {
        case let .invalidURL(reason):
            "Invalid relay WebSocket URL: \(reason)"
        case let .unauthorized(statusCode, message):
            if let message, !message.isEmpty {
                "Relay authentication failed (HTTP \(statusCode)): \(message)"
            } else {
                "Relay authentication failed (HTTP \(statusCode))"
            }
        case let .closed(code, reason):
            if let code, let reason, !reason.isEmpty {
                "Relay socket closed (\(code)): \(reason)"
            } else if let code {
                "Relay socket closed (\(code))"
            } else {
                "Relay socket closed"
            }
        case let .transportFailed(message):
            "Relay transport error: \(message)"
        }
    }
}

/// Abstract bidirectional text WebSocket for `KernelRelayClient` (ARCHITECTURE.md Rule 6).
public protocol KernelRelaySocket: Sendable {
    func send(text: String) async throws
    func receive() async throws -> String
    func close(code: Int, reason: String?) async
}

/// Factory opening outbound WebSocket connections for `KernelRelayClient`.
public protocol KernelRelaySocketFactory: Sendable {
    func connect(request: URLRequest) async throws -> any KernelRelaySocket
}

/// Streaming HTTP file transfer client for large (>256 KiB) `box.write` / `box.read` signed URLs.
public protocol KernelRelayTransferClient: Sendable {
    func download(from url: URL, headers: [String: String], to destinationURL: URL) async throws -> Int64
    func upload(fileURL: URL, to url: URL, contentType: String, headers: [String: String]) async throws -> (status: Int, body: Data)
}

/// Default `URLSessionWebSocketTask`-backed `KernelRelaySocketFactory`.
public struct URLSessionKernelRelaySocketFactory: KernelRelaySocketFactory, Sendable {
    /// Authorization header scheme when caller supplies a raw token without an explicit prefix.
    /// Defaults to `.apiKey` (`Authorization: Api-Key <sessionKey>`) to match Cloudflare API's
    /// `GET /kernel/bridge` (`auth: "key"` / `gate.ts:parseAuthorization`) and `HTTPCobaltClient`.
    public enum AuthorizationScheme: String, Sendable, Equatable {
        case apiKey = "Api-Key"
        case bearer = "Bearer"
    }

    private let session: URLSession
    public let authorizationScheme: AuthorizationScheme

    public init(
        session: URLSession = .shared,
        authorizationScheme: AuthorizationScheme = .apiKey
    ) {
        self.session = session
        self.authorizationScheme = authorizationScheme
    }

    /// Builds the `wss://<apiHost>/kernel/bridge?device_id=<deviceId>` upgrade request.
    public static func makeWebSocketRequest(
        apiBaseURL: URL,
        bearerToken: String,
        deviceId: String,
        authorizationScheme: AuthorizationScheme = .apiKey,
        analyticsHeaders: [(String, String)] = AnalyticsContext.headers()
    ) throws -> URLRequest {
        guard var components = URLComponents(url: apiBaseURL, resolvingAgainstBaseURL: true),
              let scheme = components.scheme?.lowercased(),
              let host = components.host, !host.isEmpty
        else {
            throw KernelRelaySocketError.invalidURL(apiBaseURL.absoluteString)
        }

        switch scheme {
        case "https", "wss":
            components.scheme = "wss"
        case "http", "ws":
            components.scheme = "ws"
        default:
            throw KernelRelaySocketError.invalidURL("Unsupported scheme '\(scheme)'")
        }

        let trimmedPath = components.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if trimmedPath.isEmpty {
            components.path = "/kernel/bridge"
        } else if trimmedPath.hasSuffix("kernel/bridge") {
            components.path = "/" + trimmedPath
        } else {
            components.path = "/" + trimmedPath + "/kernel/bridge"
        }

        var queryItems = components.queryItems ?? []
        queryItems.removeAll { $0.name == "device_id" }
        let trimmedDeviceId = deviceId.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedDeviceId.isEmpty {
            queryItems.append(URLQueryItem(name: "device_id", value: trimmedDeviceId))
        }
        components.queryItems = queryItems.isEmpty ? nil : queryItems

        guard let wsURL = components.url else {
            throw KernelRelaySocketError.invalidURL(apiBaseURL.absoluteString)
        }

        var request = URLRequest(url: wsURL)
        request.httpMethod = "GET"
        if !trimmedDeviceId.isEmpty {
            request.setValue(trimmedDeviceId, forHTTPHeaderField: "X-Device-Id")
        }

        let trimmedToken = bearerToken.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedToken.isEmpty {
            let lower = trimmedToken.lowercased()
            if lower.hasPrefix("api-key ") || lower.hasPrefix("bearer ") {
                request.setValue(trimmedToken, forHTTPHeaderField: "Authorization")
            } else {
                request.setValue("\(authorizationScheme.rawValue) \(trimmedToken)", forHTTPHeaderField: "Authorization")
            }
        }
        for (name, value) in analyticsHeaders {
            request.setValue(value, forHTTPHeaderField: name)
        }
        return request
    }

    public func connect(request: URLRequest) async throws -> any KernelRelaySocket {
        let task = session.webSocketTask(with: request)
        let delegate = URLSessionWebSocketHandshakeDelegate()
        task.delegate = delegate
        task.resume()
        do {
            try await delegate.waitForOpen()
        } catch {
            task.cancel(with: .goingAway, reason: nil)
            throw error
        }
        return URLSessionKernelRelaySocket(task: task, delegate: delegate)
    }
}

/// Bridges `URLSessionWebSocketDelegate` open/failure callbacks into async/await cleanly.
private final class URLSessionWebSocketHandshakeDelegate: NSObject, URLSessionWebSocketDelegate, @unchecked Sendable {
    private struct State {
        var opened = false
        var finishedError: (any Error)?
        var continuation: CheckedContinuation<Void, any Error>?
    }

    private let state = Mutex(State())

    func waitForOpen() async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                enum Immediate {
                    case resumeSuccess
                    case resumeError(any Error)
                    case wait
                }
                let decision: Immediate = state.withLock { s in
                    if s.opened {
                        return .resumeSuccess
                    }
                    if let err = s.finishedError {
                        return .resumeError(err)
                    }
                    s.continuation = cont
                    return .wait
                }
                switch decision {
                case .resumeSuccess:
                    cont.resume()
                case let .resumeError(err):
                    cont.resume(throwing: err)
                case .wait:
                    break
                }
            }
        } onCancel: {
            let cont = state.withLock { s -> CheckedContinuation<Void, any Error>? in
                if !s.opened && s.finishedError == nil {
                    s.finishedError = CancellationError()
                }
                let c = s.continuation
                s.continuation = nil
                return c
            }
            cont?.resume(throwing: CancellationError())
        }
    }

    func urlSession(
        _ session: URLSession,
        webSocketTask: URLSessionWebSocketTask,
        didOpenWithProtocol protocol: String?
    ) {
        _ = (session, webSocketTask, `protocol`)
        let cont = state.withLock { s -> CheckedContinuation<Void, any Error>? in
            s.opened = true
            let c = s.continuation
            s.continuation = nil
            return c
        }
        cont?.resume()
    }

    func urlSession(
        _ session: URLSession,
        webSocketTask: URLSessionWebSocketTask,
        didCloseWith closeCode: URLSessionWebSocketTask.CloseCode,
        reason: Data?
    ) {
        _ = session
        let reasonText = reason.flatMap { String(data: $0, encoding: .utf8) }
        let err: any Error = Self.mapError(
            task: webSocketTask,
            fallback: KernelRelaySocketError.closed(code: closeCode.rawValue, reason: reasonText)
        )
        let cont = state.withLock { s -> CheckedContinuation<Void, any Error>? in
            if !s.opened && s.finishedError == nil {
                s.finishedError = err
            }
            let c = s.continuation
            s.continuation = nil
            return c
        }
        cont?.resume(throwing: err)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        _ = session
        let fallback: any Error = error.map { KernelRelaySocketError.transportFailed($0.localizedDescription) }
            ?? KernelRelaySocketError.closed(code: nil, reason: nil)
        let err = Self.mapError(task: task, fallback: fallback)
        let cont = state.withLock { s -> CheckedContinuation<Void, any Error>? in
            if !s.opened && s.finishedError == nil {
                s.finishedError = err
            }
            let c = s.continuation
            s.continuation = nil
            return c
        }
        cont?.resume(throwing: err)
    }

    static func mapError(task: URLSessionTask, fallback: any Error) -> any Error {
        if let http = task.response as? HTTPURLResponse, http.statusCode == 401 || http.statusCode == 403 {
            return KernelRelaySocketError.unauthorized(
                statusCode: http.statusCode,
                message: HTTPURLResponse.localizedString(forStatusCode: http.statusCode)
            )
        }
        return fallback
    }
}

private final class URLSessionKernelRelaySocket: KernelRelaySocket, @unchecked Sendable {
    private let task: URLSessionWebSocketTask
    private let delegate: URLSessionWebSocketHandshakeDelegate

    init(task: URLSessionWebSocketTask, delegate: URLSessionWebSocketHandshakeDelegate) {
        self.task = task
        self.delegate = delegate
    }

    func send(text: String) async throws {
        do {
            try await task.send(.string(text))
        } catch {
            throw URLSessionWebSocketHandshakeDelegate.mapError(
                task: task,
                fallback: KernelRelaySocketError.transportFailed(error.localizedDescription)
            )
        }
    }

    func receive() async throws -> String {
        do {
            let message = try await task.receive()
            switch message {
            case let .string(text):
                return text
            case let .data(data):
                return String(decoding: data, as: UTF8.self)
            @unknown default:
                return ""
            }
        } catch {
            throw URLSessionWebSocketHandshakeDelegate.mapError(
                task: task,
                fallback: KernelRelaySocketError.transportFailed(error.localizedDescription)
            )
        }
    }

    func close(code: Int, reason: String?) async {
        let closeCode = URLSessionWebSocketTask.CloseCode(rawValue: code) ?? .normalClosure
        task.cancel(with: closeCode, reason: reason.map { Data($0.utf8) })
    }
}

/// Default `URLSession` streaming file transfer client for large (>256 KiB) signed `box.write` / `box.read` URLs.
public struct URLSessionKernelRelayTransferClient: KernelRelayTransferClient, Sendable {
    private let session: URLSession

    public init(session: URLSession = .shared) {
        self.session = session
    }

    public func download(from url: URL, headers: [String: String], to destinationURL: URL) async throws -> Int64 {
        MainThreadGuard.assertOffMain()
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }
        let (tempURL, response) = try await session.download(for: request)
        defer { try? FileManager.default.removeItem(at: tempURL) }

        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw KernelRelayRPCError(
                code: "error.kernel.download_failed",
                message: "Download failed with HTTP \(http.statusCode)"
            )
        }

        let fm = FileManager.default
        let parent = destinationURL.deletingLastPathComponent()
        if !fm.fileExists(atPath: parent.path) {
            try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        }
        if fm.fileExists(atPath: destinationURL.path) {
            try fm.removeItem(at: destinationURL)
        }
        try fm.moveItem(at: tempURL, to: destinationURL)

        let attrs = try fm.attributesOfItem(atPath: destinationURL.path)
        return (attrs[.size] as? NSNumber)?.int64Value ?? 0
    }

    public func upload(
        fileURL: URL,
        to url: URL,
        contentType: String,
        headers: [String: String]
    ) async throws -> (status: Int, body: Data) {
        MainThreadGuard.assertOffMain()
        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }
        let (data, response) = try await session.upload(for: request, fromFile: fileURL)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 200
        return (status, data)
    }
}

// MARK: - Wire Protocol Frames (Matches Phase 3A kernel-relay-core.ts Byte-for-Byte)

private struct DeviceHelloFrame: Encodable, Sendable {
    let t = "hello"
    let device_id: String
    let name: String
    let platform: String
    let vm_state: String
    let rootfs_profile: String
    let rootfs_ver: String
    let ram_mb: Int
    let memory_cap_mb: Int
    let capabilities: [String]
    let allow_remote_box: Bool
}

private struct DeviceStatusPayload: Equatable, Sendable {
    let vm_state: String
    let ram_mb: Int
    let active_ptys: Int
    let services: [String]
    let allow_remote_box: Bool
}

private struct DeviceStatusFrame: Encodable, Sendable {
    let t = "status"
    let vm_state: String
    let ram_mb: Int
    let active_ptys: Int
    let services: [String]
    let allow_remote_box: Bool

    init(_ payload: DeviceStatusPayload) {
        self.vm_state = payload.vm_state
        self.ram_mb = payload.ram_mb
        self.active_ptys = payload.active_ptys
        self.services = payload.services
        self.allow_remote_box = payload.allow_remote_box
    }
}

private struct DeviceResError: Encodable, Sendable {
    let code: String
    let message: String
}

private struct DeviceResFrame: Encodable, Sendable {
    let t = "res"
    let id: String
    let ok: Bool
    let result: KernelRelayJSONValue?
    let error: DeviceResError?

    static func success(id: String, result: KernelRelayJSONValue) -> DeviceResFrame {
        DeviceResFrame(id: id, ok: true, result: result, error: nil)
    }

    static func failure(id: String, code: String, message: String) -> DeviceResFrame {
        DeviceResFrame(id: id, ok: false, result: nil, error: DeviceResError(code: code, message: message))
    }
}

private struct InboundFrameEnvelope: Decodable, Sendable {
    let t: String
    let id: String?
    let op: String?
    let args: [String: KernelRelayJSONValue]?
    let timeout_ms: Int?
    let caller: String?
}

private struct KernelRelayRPCError: Error, Sendable {
    let code: String
    let message: String
}

// MARK: - KernelRelayClient Actor

/// Off-main outbound WebSocket relay client connecting an on-device `UnkernelEngine` to
/// Cloudflare's `DeviceKernelRelay` Durable Object (`wss://<apiHost>/kernel/bridge`).
///
/// Dispatches all 12 `kernel.*` MCP ops and unified `box.*` ops, honors `mcpPaused` and
/// `{ t: "cancel", id }`, sends hibernating `$0` `"ping"`/`"pong"` keepalives every 25 s,
/// pushes debounced `status` updates on `UnkernelSnapshot` changes, and reconnects with
/// capped exponential backoff (`2s -> 5s -> 15s -> 30s`) while stopping immediately on
/// HTTP 401/403 or explicit `disconnect()`.
///
/// Strictly complies with `apple/ARCHITECTURE.md` Rules 1, 2, 6, 7, and 9.
public actor KernelRelayClient {
    /// Keepalive ping cadence matching Cloudflare DO's hibernating auto-response `"ping"` -> `"pong"`.
    public static let defaultPingInterval: Duration = .seconds(25)
    /// Debounce window for coalescing `UnkernelSnapshot` updates into outbound `status` frames.
    public static let defaultStatusDebounce: Duration = .milliseconds(250)
    /// Capped exponential backoff schedule for transient disconnects.
    public static let defaultBackoffDelays: [Duration] = [.seconds(2), .seconds(5), .seconds(15), .seconds(30)]
    /// Inline base64 payload threshold matching `DEVICE_INLINE_MAX_BYTES` in `box.ts` (256 KiB).
    public static let inlineMaxBytes: Int = 256 * 1024

    public static var defaultPlatform: String {
        #if os(iOS)
        return "ios"
        #elseif os(macOS)
        return "macos"
        #else
        return "unknown"
        #endif
    }

    private struct ConnectionConfig: Sendable {
        let apiBaseURL: URL
        let bearerToken: String
        let deviceId: String
        let deviceName: String
    }

    public let engine: UnkernelEngine

    private let socketFactory: any KernelRelaySocketFactory
    private let transferClient: any KernelRelayTransferClient
    private let authorizationScheme: URLSessionKernelRelaySocketFactory.AuthorizationScheme
    private let pingInterval: Duration
    private let statusDebounceInterval: Duration
    private let backoffDelays: [Duration]
    private let platform: String
    private let analyticsHeaders: @Sendable () -> [(String, String)]
    private let now: @Sendable () -> Date

    private var snapshot: KernelRelaySnapshot = .initial
    private var lastPublishedSnapshot: KernelRelaySnapshot?
    private var snapshotContinuations: [UUID: AsyncStream<KernelRelaySnapshot>.Continuation] = [:]

    private var generation: UInt64 = 0
    private var connectionConfig: ConnectionConfig?
    private var activeSocket: (any KernelRelaySocket)?
    private var lastSentStatusPayload: DeviceStatusPayload?
    private var countedAsAttached = false

    private var connectionLoopTask: Task<Void, Never>?
    private var pingTask: Task<Void, Never>?
    private var engineObservationTask: Task<Void, Never>?
    private var statusDebounceTask: Task<Void, Never>?

    private var inFlightTasks: [String: Task<Void, Never>] = [:]
    private var cancelledRequestIDs: Set<String> = []

    private var lifecycleRegistered = false
    private var lifecycleAdapter: UnkernelLifecycleAdapter?
    private var pausedForBackground = false
    private let backgroundedFlag = Mutex<Bool>(false)

    public init(
        engine: UnkernelEngine,
        socketFactory: any KernelRelaySocketFactory = URLSessionKernelRelaySocketFactory(),
        transferClient: any KernelRelayTransferClient = URLSessionKernelRelayTransferClient(),
        authorizationScheme: URLSessionKernelRelaySocketFactory.AuthorizationScheme = .apiKey,
        pingInterval: Duration = KernelRelayClient.defaultPingInterval,
        statusDebounceInterval: Duration = KernelRelayClient.defaultStatusDebounce,
        backoffDelays: [Duration] = KernelRelayClient.defaultBackoffDelays,
        platform: String = KernelRelayClient.defaultPlatform,
        autoRegisterLifecycle: Bool = true,
        analyticsHeaders: @escaping @Sendable () -> [(String, String)] = { AnalyticsContext.headers() },
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.engine = engine
        self.socketFactory = socketFactory
        self.transferClient = transferClient
        self.authorizationScheme = authorizationScheme
        self.pingInterval = pingInterval
        self.statusDebounceInterval = statusDebounceInterval
        self.backoffDelays = backoffDelays.isEmpty ? Self.defaultBackoffDelays : backoffDelays
        self.platform = platform
        self.analyticsHeaders = analyticsHeaders
        self.now = now

        if autoRegisterLifecycle && !RunningTests.now {
            Task { [weak self] in
                await self?.registerLifecycle()
            }
        }
    }

    deinit {
        connectionLoopTask?.cancel()
        pingTask?.cancel()
        engineObservationTask?.cancel()
        statusDebounceTask?.cancel()
        for task in inFlightTasks.values {
            task.cancel()
        }
    }

    // MARK: - Lifecycle Registration (Rule 9)

    /// Registers once with `AppLifecycle` (`.work` order) to pause cleanly on iOS backgrounding,
    /// reconnect smoothly on `.becameActive`, and disconnect cleanly on app termination.
    public func registerLifecycle(with lifecycle: AppLifecycle? = nil) async {
        guard !lifecycleRegistered else { return }
        lifecycleRegistered = true

        let adapter = await MainActor.run {
            let target = lifecycle ?? AppLifecycle.shared
            let bridge = UnkernelLifecycleAdapter(
                onLifecycle: { [weak self] event, _ in
                    guard let self else { return }
                    switch event {
                    case .didEnterBackground:
                        // Flip synchronously before iOS tears down background sockets so any concurrent
                        // receive error is recognized as an expected lifecycle pause rather than transport failure.
                        self.markBackgrounded(true)
                        Task { await self.pauseForBackground() }
                    case .becameActive:
                        self.markBackgrounded(false)
                        Task { await self.resumeFromBackground() }
                    case .willTerminate:
                        self.markBackgrounded(false)
                        Task { await self.disconnect() }
                    default:
                        break
                    }
                },
                onPurge: { _ in }
            )
            target.register(bridge, order: .work)
            return bridge
        }
        self.lifecycleAdapter = adapter
    }

    nonisolated private func markBackgrounded(_ backgrounded: Bool) {
        backgroundedFlag.withLock { $0 = backgrounded }
    }

    nonisolated private var isBackgrounded: Bool {
        backgroundedFlag.withLock { $0 }
    }

    // MARK: - Snapshots (Rule 2)

    public func currentSnapshot() -> KernelRelaySnapshot {
        snapshot
    }

    /// Equality-gated stream of immutable `KernelRelaySnapshot` values (`bufferingNewest(1)`).
    public func snapshots() -> AsyncStream<KernelRelaySnapshot> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<KernelRelaySnapshot>.makeStream(bufferingPolicy: .bufferingNewest(1))
        snapshotContinuations[id] = continuation
        continuation.yield(snapshot)
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeSnapshotSubscriber(id) }
        }
        return stream
    }

    // MARK: - Connection Control

    /// Starts (or restarts) the persistent outbound relay connection to `wss://<apiHost>/kernel/bridge`.
    public func connect(
        apiBaseURL: URL,
        bearerToken: String,
        deviceId: String,
        deviceName: String,
        allowRemoteBox: Bool = true
    ) async {
        MainThreadGuard.assertOffMain()

        pausedForBackground = false
        markBackgrounded(false)
        await teardownCurrentSession(resetTo: .connecting, clearConfig: false)

        let config = ConnectionConfig(
            apiBaseURL: apiBaseURL,
            bearerToken: bearerToken,
            deviceId: deviceId,
            deviceName: deviceName
        )
        connectionConfig = config
        snapshot.state = .connecting
        snapshot.deviceId = deviceId
        snapshot.connectedSince = nil
        snapshot.lastError = nil
        snapshot.inFlightCount = 0
        snapshot.allowRemoteBox = allowRemoteBox
        publishSnapshot()

        let currentGen = generation
        startEngineObserver(generation: currentGen)
        connectionLoopTask = Task { [weak self] in
            await self?.runConnectionLoop(config: config, generation: currentGen)
        }
    }

    /// Explicitly disconnects the relay and stops all reconnect attempts.
    public func disconnect() async {
        MainThreadGuard.assertOffMain()
        pausedForBackground = false
        markBackgrounded(false)
        await teardownCurrentSession(resetTo: .disconnected, clearConfig: true)
    }

    /// Cleanly pauses the relay when the app enters the background on iOS, closing the WebSocket
    /// gracefully without logging a `relay_transport_failed` disconnect and preserving `connectionConfig`
    /// so `resumeFromBackground()` reconnects smoothly on `.becameActive`.
    public func pauseForBackground() async {
        MainThreadGuard.assertOffMain()
        markBackgrounded(true)
        guard connectionConfig != nil else { return }
        guard !pausedForBackground else { return }
        pausedForBackground = true
        await teardownCurrentSession(
            resetTo: .paused,
            clearConfig: false,
            closeCode: 1001,
            closeReason: "app_background",
            isBackgroundPause: true
        )
    }

    /// Reconnects smoothly after `pauseForBackground()` when the app returns to `.becameActive`.
    public func resumeFromBackground() async {
        MainThreadGuard.assertOffMain()
        markBackgrounded(false)
        guard pausedForBackground else { return }
        pausedForBackground = false
        guard let config = connectionConfig, connectionLoopTask == nil else { return }

        generation &+= 1
        snapshot.state = .connecting
        snapshot.connectedSince = nil
        snapshot.lastError = nil
        snapshot.inFlightCount = 0
        publishSnapshot()

        let currentGen = generation
        startEngineObserver(generation: currentGen)
        connectionLoopTask = Task { [weak self] in
            await self?.runConnectionLoop(config: config, generation: currentGen)
        }
    }

    /// Updates whether remote `box.*` calls are allowed to route to this device, pushing a live `status` frame if connected.
    public func setAllowRemoteBox(_ allow: Bool) async {
        MainThreadGuard.assertOffMain()
        guard snapshot.allowRemoteBox != allow else { return }
        snapshot.allowRemoteBox = allow
        publishSnapshot()

        if let socket = activeSocket {
            let engineSnap = await engine.currentSnapshot()
            await pushStatusIfNeeded(from: engineSnap, on: socket, force: true)
        }
    }

    // MARK: - Connection & Reconnect Loop

    private func runConnectionLoop(config: ConnectionConfig, generation expectedGen: UInt64) async {
        var attempt = 0

        while !Task.isCancelled && generation == expectedGen {
            let request: URLRequest
            do {
                request = try URLSessionKernelRelaySocketFactory.makeWebSocketRequest(
                    apiBaseURL: config.apiBaseURL,
                    bearerToken: config.bearerToken,
                    deviceId: config.deviceId,
                    authorizationScheme: authorizationScheme,
                    analyticsHeaders: analyticsHeaders()
                )
            } catch {
                await markPermanentFailure(error.localizedDescription, generation: expectedGen)
                return
            }

            if snapshot.state != .connecting {
                snapshot.state = .connecting
                snapshot.connectedSince = nil
                publishSnapshot()
            }

            let socket: any KernelRelaySocket
            do {
                socket = try await EngineClock.measure("unkernel.relay.connect") {
                    try await self.socketFactory.connect(request: request)
                }
            } catch let error as KernelRelaySocketError where error.isAuthFailure {
                if case let .unauthorized(statusCode, _) = error {
                    UnkernelTelemetry.capture("unkernel_relay", [
                        "event": .string("auth_failed"),
                        "status": .int(statusCode),
                    ])
                }
                await markPermanentFailure(error.localizedDescription, generation: expectedGen)
                return
            } catch {
                guard !Task.isCancelled && generation == expectedGen && !isBackgrounded && !pausedForBackground else { return }
                UnkernelTelemetry.capture("unkernel_relay", [
                    "event": .string("disconnected"),
                    "reconnect_attempt": .int(attempt),
                    "error_code": .string(UnkernelTelemetry.errorCode(error)),
                ])
                snapshot.lastError = error.localizedDescription
                snapshot.state = .connecting
                publishSnapshot()
                let delay = backoffDelay(forAttempt: attempt)
                attempt += 1
                do {
                    try await Task.sleep(for: delay)
                } catch {
                    return
                }
                continue
            }

            guard !Task.isCancelled && generation == expectedGen && !isBackgrounded && !pausedForBackground else {
                await socket.close(code: 1000, reason: "cancelled")
                return
            }

            activeSocket = socket
            let engineSnap = await engine.currentSnapshot()
            let hello = makeHelloFrame(config: config, engineSnapshot: engineSnap)

            do {
                try await sendFrame(hello, on: socket)
            } catch let error as KernelRelaySocketError where error.isAuthFailure {
                if case let .unauthorized(statusCode, _) = error {
                    UnkernelTelemetry.capture("unkernel_relay", [
                        "event": .string("auth_failed"),
                        "status": .int(statusCode),
                    ])
                }
                await clearActiveSocket(socket, code: 1000, reason: "unauthorized")
                await markPermanentFailure(error.localizedDescription, generation: expectedGen)
                return
            } catch {
                await clearActiveSocket(socket, code: 1011, reason: "hello failed")
                guard !Task.isCancelled && generation == expectedGen && !isBackgrounded && !pausedForBackground else { return }
                UnkernelTelemetry.capture("unkernel_relay", [
                    "event": .string("disconnected"),
                    "reconnect_attempt": .int(attempt),
                    "error_code": .string(UnkernelTelemetry.errorCode(error)),
                ])
                snapshot.lastError = error.localizedDescription
                snapshot.state = .connecting
                publishSnapshot()
                let delay = backoffDelay(forAttempt: attempt)
                attempt += 1
                do {
                    try await Task.sleep(for: delay)
                } catch {
                    return
                }
                continue
            }

            // Connected and greeted: reset backoff and mark attached.
            let connectedAttempt = attempt
            attempt = 0
            lastSentStatusPayload = makeStatusPayload(from: engineSnap)
            await markAttachedIfNeeded()
            snapshot.connectedSince = now()
            snapshot.lastError = nil
            snapshot.state = engineSnap.mcpPaused ? .paused : .connected
            publishSnapshot()
            UnkernelTelemetry.capture("unkernel_relay", [
                "event": .string("connected"),
                "allow_remote_box": .bool(snapshot.allowRemoteBox),
                "reconnect_attempt": .int(connectedAttempt),
            ])

            startPingLoop(socket: socket, generation: expectedGen)

            // Receive frames until dropped, cancelled, or auth-rejected.
            var authFailureMessage: String?
            var authFailureStatus: Int?
            var transientErrorMessage: String?
            var transientErrorCode: String?

            while !Task.isCancelled && generation == expectedGen {
                do {
                    let text = try await socket.receive()
                    await handleIncomingMessage(text, on: socket, generation: expectedGen)
                } catch let error as KernelRelaySocketError where error.isAuthFailure {
                    authFailureMessage = error.localizedDescription
                    if case let .unauthorized(statusCode, _) = error {
                        authFailureStatus = statusCode
                    }
                    break
                } catch {
                    transientErrorMessage = error.localizedDescription
                    transientErrorCode = UnkernelTelemetry.errorCode(error)
                    break
                }
            }

            stopPingLoop()
            cancelAllInFlightRequests()
            await clearActiveSocket(socket, code: 1000, reason: "session ended")
            await markDetachedIfNeeded()

            if let authFailureMessage {
                if let authFailureStatus {
                    UnkernelTelemetry.capture("unkernel_relay", [
                        "event": .string("auth_failed"),
                        "status": .int(authFailureStatus),
                    ])
                }
                await markPermanentFailure(authFailureMessage, generation: expectedGen)
                return
            }

            guard !Task.isCancelled && generation == expectedGen && !isBackgrounded && !pausedForBackground else { return }

            UnkernelTelemetry.capture("unkernel_relay", [
                "event": .string("disconnected"),
                "reconnect_attempt": .int(attempt),
                "error_code": .string(transientErrorCode ?? "ws_closed"),
            ])

            snapshot.connectedSince = nil
            snapshot.state = .connecting
            snapshot.lastError = transientErrorMessage
            publishSnapshot()

            let delay = backoffDelay(forAttempt: attempt)
            attempt += 1
            do {
                try await Task.sleep(for: delay)
            } catch {
                return
            }
        }
    }

    private func teardownCurrentSession(
        resetTo targetState: KernelRelayState,
        clearConfig: Bool,
        closeCode: Int = 1000,
        closeReason: String = "client disconnect",
        isBackgroundPause: Bool = false
    ) async {
        generation &+= 1
        if clearConfig {
            connectionConfig = nil
        }

        let hadActiveLoop = connectionLoopTask != nil
        connectionLoopTask?.cancel()
        connectionLoopTask = nil

        stopPingLoop()

        engineObservationTask?.cancel()
        engineObservationTask = nil

        statusDebounceTask?.cancel()
        statusDebounceTask = nil

        cancelAllInFlightRequests()

        if let socket = activeSocket {
            activeSocket = nil
            await socket.close(code: closeCode, reason: closeReason)
            if isBackgroundPause {
                UnkernelTelemetry.capture("unkernel_relay", [
                    "event": .string("paused"),
                    "reason": .string("app_background"),
                ])
            } else if targetState == .disconnected {
                UnkernelTelemetry.capture("unkernel_relay", [
                    "event": .string("disconnected"),
                    "reconnect_attempt": .int(0),
                    "error_code": .string("client_disconnect"),
                ])
            }
        } else if isBackgroundPause && hadActiveLoop {
            UnkernelTelemetry.capture("unkernel_relay", [
                "event": .string("paused"),
                "reason": .string("app_background"),
            ])
        }
        lastSentStatusPayload = nil

        await markDetachedIfNeeded()

        snapshot.state = targetState
        snapshot.connectedSince = nil
        snapshot.inFlightCount = 0
        if targetState == .disconnected || isBackgroundPause {
            snapshot.lastError = nil
        }
        publishSnapshot()
    }

    private func markPermanentFailure(_ message: String, generation expectedGen: UInt64) async {
        guard generation == expectedGen else { return }
        stopPingLoop()
        engineObservationTask?.cancel()
        engineObservationTask = nil
        statusDebounceTask?.cancel()
        statusDebounceTask = nil
        cancelAllInFlightRequests()
        await markDetachedIfNeeded()

        snapshot.state = .failed
        snapshot.connectedSince = nil
        snapshot.inFlightCount = 0
        snapshot.lastError = message
        publishSnapshot()
    }

    private func clearActiveSocket(_ socket: any KernelRelaySocket, code: Int, reason: String?) async {
        if activeSocket != nil {
            activeSocket = nil
        }
        lastSentStatusPayload = nil
        await socket.close(code: code, reason: reason)
    }

    private func markAttachedIfNeeded() async {
        guard !countedAsAttached else { return }
        countedAsAttached = true
        await engine.setRelayMCPAttached(true)
    }

    private func markDetachedIfNeeded() async {
        guard countedAsAttached else { return }
        countedAsAttached = false
        await engine.setRelayMCPAttached(false)
    }

    private func backoffDelay(forAttempt attempt: Int) -> Duration {
        let idx = min(max(0, attempt), backoffDelays.count - 1)
        return backoffDelays[idx]
    }

    // MARK: - Keepalive & Engine Snapshot Sync

    private func startPingLoop(socket: any KernelRelaySocket, generation expectedGen: UInt64) {
        stopPingLoop()
        let interval = pingInterval
        pingTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: interval)
                } catch {
                    return
                }
                guard let self, await self.isActiveGeneration(expectedGen) else { return }
                do {
                    try await socket.send(text: "ping")
                } catch {
                    return
                }
            }
        }
    }

    private func stopPingLoop() {
        pingTask?.cancel()
        pingTask = nil
    }

    private func isActiveGeneration(_ expectedGen: UInt64) -> Bool {
        generation == expectedGen && activeSocket != nil
    }

    private func startEngineObserver(generation expectedGen: UInt64) {
        engineObservationTask?.cancel()
        engineObservationTask = Task { [weak self] in
            guard let self else { return }
            let stream = await self.engine.snapshots()
            for await engineSnap in stream {
                if Task.isCancelled { break }
                await self.handleEngineSnapshotChanged(engineSnap, generation: expectedGen)
            }
        }
    }

    private func handleEngineSnapshotChanged(_ engineSnap: UnkernelSnapshot, generation expectedGen: UInt64) {
        guard generation == expectedGen else { return }

        if activeSocket != nil {
            let nextState: KernelRelayState = engineSnap.mcpPaused ? .paused : .connected
            if snapshot.state != nextState {
                snapshot.state = nextState
                publishSnapshot()
            }
        }

        statusDebounceTask?.cancel()
        let delay = statusDebounceInterval
        statusDebounceTask = Task { [weak self] in
            if delay > .zero {
                do {
                    try await Task.sleep(for: delay)
                } catch {
                    return
                }
            }
            await self?.flushDebouncedStatus(engineSnapshot: engineSnap, generation: expectedGen)
        }
    }

    private func flushDebouncedStatus(engineSnapshot: UnkernelSnapshot, generation expectedGen: UInt64) async {
        guard generation == expectedGen, let socket = activeSocket else { return }
        await pushStatusIfNeeded(from: engineSnapshot, on: socket, force: false)
    }

    private func pushStatusIfNeeded(
        from engineSnap: UnkernelSnapshot,
        on socket: any KernelRelaySocket,
        force: Bool
    ) async {
        let payload = makeStatusPayload(from: engineSnap)
        guard force || payload != lastSentStatusPayload else { return }
        do {
            try await sendFrame(DeviceStatusFrame(payload), on: socket)
            lastSentStatusPayload = payload
        } catch {
            // Transport drop will be handled by the receive loop.
        }
    }

    // MARK: - Frame Construction & Serialization

    private func makeHelloFrame(config: ConnectionConfig, engineSnapshot: UnkernelSnapshot) -> DeviceHelloFrame {
        var capabilities: [String] = []
        if engineSnapshot.isSupported {
            capabilities = ["exec", "pty", "fs", "media", "smokeTest"]
            if snapshot.allowRemoteBox {
                capabilities.append("box")
            }
        }
        return DeviceHelloFrame(
            device_id: config.deviceId,
            name: config.deviceName,
            platform: platform,
            vm_state: engineSnapshot.state.rawValue,
            rootfs_profile: engineSnapshot.profile.rawValue,
            rootfs_ver: engineSnapshot.rootfsVersion ?? "",
            ram_mb: engineSnapshot.ramMB,
            memory_cap_mb: engineSnapshot.memoryCapMB,
            capabilities: capabilities,
            allow_remote_box: snapshot.allowRemoteBox
        )
    }

    private func makeStatusPayload(from engineSnap: UnkernelSnapshot) -> DeviceStatusPayload {
        var services = engineSnap.services.runningServices
        if engineSnap.services.helperReady && !services.contains(UnkernelService.helper.rawValue) {
            services.append(UnkernelService.helper.rawValue)
            services.sort()
        }
        return DeviceStatusPayload(
            vm_state: engineSnap.state.rawValue,
            ram_mb: engineSnap.ramMB,
            active_ptys: engineSnap.activePTYs.filter { !$0.exited }.count,
            services: services,
            allow_remote_box: snapshot.allowRemoteBox
        )
    }

    private func sendFrame<T: Encodable>(_ frame: T, on socket: any KernelRelaySocket) async throws {
        let encoder = JSONEncoder()
        let data = try encoder.encode(frame)
        let text = String(decoding: data, as: UTF8.self)
        try await socket.send(text: text)
    }

    // MARK: - Inbound Message Handling

    private func handleIncomingMessage(_ text: String, on socket: any KernelRelaySocket, generation expectedGen: UInt64) async {
        guard generation == expectedGen else { return }

        if text == "pong" {
            snapshot.lastPingAt = now()
            publishSnapshot()
            return
        }

        let decoder = JSONDecoder()
        guard let envelope = try? decoder.decode(InboundFrameEnvelope.self, from: Data(text.utf8)) else {
            return
        }

        switch envelope.t {
        case "cancel":
            guard let id = envelope.id, !id.isEmpty else { return }
            cancelInFlightRequest(id: id)

        case "req":
            guard let id = envelope.id, !id.isEmpty,
                  let op = envelope.op, !op.isEmpty
            else {
                return
            }
            let args = envelope.args ?? [:]
            let timeoutMs = envelope.timeout_ms ?? 60_000

            // Immediately honor on-device MCP pause switch without executing the op.
            let currentEngineSnap = await engine.currentSnapshot()
            if currentEngineSnap.mcpPaused {
                UnkernelTelemetry.capture("unkernel_relay", [
                    "event": .string("rpc_call"),
                    "op": .string(Self.telemetryOp(op)),
                    "ok": .bool(false),
                    "ms": .int(0),
                    "error_code": .string("error.kernel.paused"),
                ])
                try? await sendFrame(
                    DeviceResFrame.failure(
                        id: id,
                        code: "error.kernel.paused",
                        message: "MCP paused by user on device"
                    ),
                    on: socket
                )
                return
            }

            // Replace any duplicate id defensively.
            if let existing = inFlightTasks.removeValue(forKey: id) {
                existing.cancel()
            }
            cancelledRequestIDs.remove(id)

            let task = Task { [weak self] in
                guard let self else { return }
                await self.runRequestTask(
                    id: id,
                    op: op,
                    args: args,
                    timeoutMs: timeoutMs,
                    on: socket,
                    generation: expectedGen
                )
            }
            inFlightTasks[id] = task
            updateInFlightCount()

        default:
            break
        }
    }

    private func cancelInFlightRequest(id: String) {
        cancelledRequestIDs.insert(id)
        if let task = inFlightTasks.removeValue(forKey: id) {
            task.cancel()
        }
        updateInFlightCount()
    }

    private func cancelAllInFlightRequests() {
        let tasks = inFlightTasks.values
        inFlightTasks.removeAll()
        cancelledRequestIDs.removeAll()
        for task in tasks {
            task.cancel()
        }
        updateInFlightCount()
    }

    private func updateInFlightCount() {
        let count = inFlightTasks.count
        if snapshot.inFlightCount != count {
            snapshot.inFlightCount = count
            publishSnapshot()
        }
    }

    private func runRequestTask(
        id: String,
        op: String,
        args: [String: KernelRelayJSONValue],
        timeoutMs: Int,
        on socket: any KernelRelaySocket,
        generation expectedGen: UInt64
    ) async {
        let startedAt = ContinuousClock.now
        let safeOp = Self.telemetryOp(op)
        let outcome: Result<KernelRelayJSONValue, KernelRelayRPCError>
        do {
            let value = try await EngineClock.measure("unkernel.relay.rpc") {
                try await self.dispatchOp(op: op, args: args, timeoutMs: timeoutMs)
            }
            outcome = .success(value)
        } catch let err as KernelRelayRPCError {
            outcome = .failure(err)
        } catch is CancellationError {
            outcome = .failure(KernelRelayRPCError(code: "error.kernel.cancelled", message: "Request cancelled"))
        } catch {
            outcome = .failure(Self.mapError(error))
        }

        let elapsedMs = UnkernelTelemetry.elapsedMs(since: startedAt)
        let wasCancelledByFrame = cancelledRequestIDs.remove(id) != nil
        inFlightTasks.removeValue(forKey: id)
        updateInFlightCount()

        guard !wasCancelledByFrame && !Task.isCancelled && generation == expectedGen else {
            if wasCancelledByFrame || Task.isCancelled {
                UnkernelTelemetry.capture("unkernel_relay", [
                    "event": .string("rpc_cancelled"),
                    "op": .string(safeOp),
                    "ms": .int(elapsedMs),
                ])
            }
            return
        }

        snapshot.requestsHandled += 1
        publishSnapshot()

        let frame: DeviceResFrame
        switch outcome {
        case let .success(result):
            UnkernelTelemetry.capture("unkernel_relay", [
                "event": .string("rpc_call"),
                "op": .string(safeOp),
                "ok": .bool(true),
                "ms": .int(elapsedMs),
            ])
            frame = .success(id: id, result: result)
        case let .failure(err):
            UnkernelTelemetry.capture("unkernel_relay", [
                "event": .string("rpc_call"),
                "op": .string(safeOp),
                "ok": .bool(false),
                "ms": .int(elapsedMs),
                "error_code": .string(UnkernelTelemetry.sanitizeIdentifier(err.code, fallback: "rpc_error")),
            ])
            frame = .failure(id: id, code: err.code, message: err.message)
        }

        try? await sendFrame(frame, on: socket)
    }

    private static let allowlistedTelemetryOps: Set<String> = [
        "kernel.status", "kernel.boot", "kernel.exec",
        "kernel.pty.open", "kernel.pty.write", "kernel.pty.read", "kernel.pty.close",
        "kernel.fs.list", "kernel.fs.read", "kernel.fs.write",
        "kernel.media.fetch", "kernel.smokeTest",
        "box.run", "box.stat", "box.read", "box.write",
    ]

    private static func telemetryOp(_ op: String) -> String {
        allowlistedTelemetryOps.contains(op) ? op : "unknown"
    }

    // MARK: - Op Dispatch (All 12 kernel.* + Unified box.* Ops)

    private func dispatchOp(
        op: String,
        args: [String: KernelRelayJSONValue],
        timeoutMs: Int
    ) async throws -> KernelRelayJSONValue {
        // Re-check pause state right before executing in case pause flipped mid-queue.
        if await engine.currentSnapshot().mcpPaused {
            throw KernelRelayRPCError(code: "error.kernel.paused", message: "MCP paused by user on device")
        }

        switch op {
        case "kernel.status":
            return await handleKernelStatus()
        case "kernel.boot":
            return try await handleKernelBoot(args: args)
        case "kernel.exec":
            return try await handleKernelExec(args: args, frameTimeoutMs: timeoutMs, tool: "kernel.exec", includeBoxOnlyShape: false)
        case "kernel.pty.open":
            return try await handlePtyOpen(args: args)
        case "kernel.pty.write":
            return try await handlePtyWrite(args: args)
        case "kernel.pty.read":
            return try await handlePtyRead(args: args)
        case "kernel.pty.close":
            return try await handlePtyClose(args: args)
        case "kernel.fs.list":
            return try await handleFsList(args: args)
        case "kernel.fs.read":
            return try await handleFsRead(args: args)
        case "kernel.fs.write":
            return try await handleFsWrite(args: args)
        case "kernel.media.fetch":
            return try await handleMediaFetch(args: args, frameTimeoutMs: timeoutMs)
        case "kernel.smokeTest":
            return try await handleSmokeTest(args: args)
        case "box.run":
            try requireRemoteBoxEnabled()
            return try await handleKernelExec(args: args, frameTimeoutMs: timeoutMs, tool: "box.run", includeBoxOnlyShape: true)
        case "box.stat":
            try requireRemoteBoxEnabled()
            return try await handleBoxStat(args: args)
        case "box.read":
            try requireRemoteBoxEnabled()
            return try await handleBoxRead(args: args)
        case "box.write":
            try requireRemoteBoxEnabled()
            return try await handleBoxWrite(args: args)
        default:
            throw KernelRelayRPCError(code: "error.kernel.unknown_op", message: "Unknown op: \(op)")
        }
    }

    private func requireRemoteBoxEnabled() throws {
        guard snapshot.allowRemoteBox else {
            throw KernelRelayRPCError(
                code: "error.kernel.remote_box_disabled",
                message: "Remote box execution is disabled on this device"
            )
        }
    }

    // 1. kernel.status
    private func handleKernelStatus() async -> KernelRelayJSONValue {
        let startedAt = now()
        let snap = await engine.currentSnapshot()
        let payload = makeStatusPayload(from: snap)
        let config = connectionConfig

        await recordRelayActivity(
            tool: "kernel.status",
            command: "status",
            startedAt: startedAt,
            exitCode: 0,
            stdoutTail: "vm=\(snap.state.rawValue) ram=\(snap.ramMB)MB ptys=\(payload.active_ptys)"
        )

        var caps: [KernelRelayJSONValue] = []
        if snap.isSupported {
            caps = [.string("exec"), .string("pty"), .string("fs"), .string("media"), .string("smokeTest")]
            if snapshot.allowRemoteBox {
                caps.append(.string("box"))
            }
        }

        return .object([
            "connected": .bool(activeSocket != nil),
            "device_id": .fromOptionalString(config?.deviceId ?? snapshot.deviceId),
            "name": .fromOptionalString(config?.deviceName),
            "platform": .string(platform),
            "vm_state": .string(snap.state.rawValue),
            "rootfs_profile": .string(snap.profile.rawValue),
            "rootfs_ver": .string(snap.rootfsVersion ?? ""),
            "ram_mb": .fromInt(snap.ramMB),
            "memory_cap_mb": .fromInt(snap.memoryCapMB),
            "jetsam_limit_mb": .fromOptionalInt(snap.jetsamLimitMB),
            "capabilities": .array(caps),
            "allow_remote_box": .bool(snapshot.allowRemoteBox),
            "active_ptys": .fromInt(payload.active_ptys),
            "services": .array(payload.services.map { .string($0) }),
            "mcp_paused": .bool(snap.mcpPaused),
            "mcp_attached_count": .fromInt(snap.mcpAttachedCount),
            "is_supported": .bool(snap.isSupported),
        ])
    }

    // 2. kernel.boot
    private func handleKernelBoot(args: [String: KernelRelayJSONValue]) async throws -> KernelRelayJSONValue {
        let startedAt = now()
        let profile: UnkernelProfile?
        if let profileStr = args["profile"]?.stringValue {
            guard let parsed = UnkernelProfile(rawValue: profileStr) else {
                throw KernelRelayRPCError(code: "error.kernel.invalid_args", message: "Invalid profile: \(profileStr)")
            }
            profile = parsed
        } else {
            profile = nil
        }
        let restart = args["restart"]?.boolValue ?? false

        do {
            let snap: UnkernelSnapshot
            if restart {
                snap = try await engine.restart(profile: profile)
            } else {
                snap = try await engine.boot(profile: profile)
            }
            let elapsedMs = max(0, Int((now().timeIntervalSince(startedAt) * 1000).rounded()))
            await recordRelayActivity(
                tool: "kernel.boot",
                command: restart ? "restart (\(snap.profile.rawValue))" : "boot (\(snap.profile.rawValue))",
                startedAt: startedAt,
                exitCode: 0,
                stdoutTail: "state=\(snap.state.rawValue) ram=\(snap.ramMB)MB"
            )
            return .object([
                "ok": .bool(true),
                "vm_state": .string(snap.state.rawValue),
                "rootfs_profile": .string(snap.profile.rawValue),
                "rootfs_ver": .string(snap.rootfsVersion ?? ""),
                "ram_mb": .fromInt(snap.ramMB),
                "memory_cap_mb": .fromInt(snap.memoryCapMB),
                "boot_ms": .fromInt(elapsedMs),
            ])
        } catch {
            await recordRelayActivity(
                tool: "kernel.boot",
                command: restart ? "restart" : "boot",
                startedAt: startedAt,
                exitCode: -1,
                stderrTail: error.localizedDescription
            )
            throw error
        }
    }

    // 3. kernel.exec & box.run
    private func handleKernelExec(
        args: [String: KernelRelayJSONValue],
        frameTimeoutMs: Int,
        tool: String,
        includeBoxOnlyShape: Bool
    ) async throws -> KernelRelayJSONValue {
        guard let cmd = args["cmd"]?.stringValue, !cmd.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw KernelRelayRPCError(code: "error.kernel.invalid_args", message: "Missing required 'cmd' string")
        }

        let cwd = args["cwd"]?.stringValue.map { Self.normalizeGuestWorkingDirectory($0) }
        var env: [String: String]?
        if let envObj = args["env"]?.objectValue {
            var dict: [String: String] = [:]
            for (k, v) in envObj {
                if let s = v.stringValue {
                    dict[k] = s
                }
            }
            env = dict
        }

        let timeoutSeconds = args["timeout_s"]?.intValue ?? args["timeoutS"]?.intValue
        let effectiveTimeoutMs: Int
        if let timeoutSeconds {
            effectiveTimeoutMs = max(1, min(timeoutSeconds, 120)) * 1000
        } else if frameTimeoutMs > 0 {
            effectiveTimeoutMs = frameTimeoutMs
        } else {
            effectiveTimeoutMs = 60_000
        }

        let maxBytes = max(1024, min(args["max_bytes"]?.intValue ?? Self.inlineMaxBytes, Self.inlineMaxBytes))

        // Note: engine.exec records its own UnkernelActivityEvent with caller == .relayMCP & tool.
        let result = try await engine.exec(
            cmd,
            cwd: cwd,
            env: env,
            timeoutMs: effectiveTimeoutMs,
            caller: .relayMCP,
            tool: tool
        )

        let (stdout, stdoutCut) = Self.truncateUTF8(result.stdout, maxBytes: maxBytes)
        let (stderr, stderrCut) = Self.truncateUTF8(result.stderr, maxBytes: maxBytes)
        let truncated = result.truncated || stdoutCut || stderrCut

        if includeBoxOnlyShape {
            return .object([
                "code": .fromInt(Int(result.exitCode)),
                "stdout": .string(stdout),
                "stderr": .string(stderr),
                "timed_out": .bool(result.timedOut),
                "ms": .fromInt(result.elapsedMs),
            ])
        }

        let snap = await engine.currentSnapshot()
        return .object([
            "code": .fromInt(Int(result.exitCode)),
            "stdout": .string(stdout),
            "stderr": .string(stderr),
            "timed_out": .bool(result.timedOut),
            "ms": .fromInt(result.elapsedMs),
            "truncated": .bool(truncated),
            "ram_mb": .fromInt(snap.ramMB),
        ])
    }

    // 4. kernel.pty.open
    private func handlePtyOpen(args: [String: KernelRelayJSONValue]) async throws -> KernelRelayJSONValue {
        let name = args["name"]?.stringValue
        let shell = args["shell"]?.stringValue ?? "/bin/sh"
        let cwd = Self.normalizeGuestWorkingDirectory(args["cwd"]?.stringValue ?? "/mnt/io")
        let cols = max(20, min(args["cols"]?.intValue ?? 80, 300))
        let rows = max(5, min(args["rows"]?.intValue ?? 24, 120))

        // engine.openPTY records activity with caller == .relayMCP.
        let info = try await engine.openPTY(
            name: name,
            shell: shell,
            cwd: cwd,
            cols: cols,
            rows: rows,
            origin: .relayMCP
        )

        return .object([
            "session_id": .string(info.id),
            "name": .string(info.name),
            "cols": .fromInt(info.cols),
            "rows": .fromInt(info.rows),
        ])
    }

    // 5. kernel.pty.write
    private func handlePtyWrite(args: [String: KernelRelayJSONValue]) async throws -> KernelRelayJSONValue {
        let startedAt = now()
        guard let sessionId = args["session_id"]?.stringValue, !sessionId.isEmpty else {
            throw KernelRelayRPCError(code: "error.kernel.invalid_args", message: "Missing required 'session_id'")
        }
        let dataText = args["data"]?.stringValue
        let enter = args["enter"]?.boolValue ?? false
        let signalStr = args["signal"]?.stringValue

        if let signalStr {
            guard let sig = UnkernelPTYSignal(rawValue: signalStr) else {
                throw KernelRelayRPCError(code: "error.kernel.invalid_args", message: "Invalid signal: \(signalStr)")
            }
            try await engine.signalPTY(sessionId: sessionId, signal: sig)
        }

        if dataText != nil || enter {
            let payload = (dataText ?? "") + (enter ? "\n" : "")
            if !payload.isEmpty {
                try await engine.writePTY(sessionId: sessionId, text: payload)
            }
        }

        let seq: UInt64
        if let read = try? await engine.readPTY(sessionId: sessionId, sinceSeq: UInt64.max) {
            seq = read.nextSeq
        } else {
            seq = 0
        }

        await recordRelayActivity(
            tool: "kernel.pty.write",
            command: signalStr != nil ? "signal \(signalStr!) -> \(sessionId)" : "write -> \(sessionId)",
            startedAt: startedAt,
            exitCode: 0,
            stdoutTail: dataText ?? signalStr ?? ""
        )

        return .object([
            "ok": .bool(true),
            "seq": .int(Int64(seq)),
        ])
    }

    // 6. kernel.pty.read
    private func handlePtyRead(args: [String: KernelRelayJSONValue]) async throws -> KernelRelayJSONValue {
        let startedAt = now()
        guard let sessionId = args["session_id"]?.stringValue, !sessionId.isEmpty else {
            throw KernelRelayRPCError(code: "error.kernel.invalid_args", message: "Missing required 'session_id'")
        }
        let sinceSeq = UInt64(max(0, args["since_seq"]?.int64Value ?? 0))
        let waitMs = max(0, min(args["wait_ms"]?.intValue ?? 0, 5_000))
        let stripAnsi = args["strip_ansi"]?.boolValue ?? false

        var read = try await engine.readPTY(sessionId: sessionId, sinceSeq: sinceSeq)
        if read.data.isEmpty && !read.exited && waitMs > 0 {
            let deadline = now().addingTimeInterval(Double(waitMs) / 1000.0)
            while read.data.isEmpty && !read.exited && now() < deadline {
                try Task.checkCancellation()
                try await Task.sleep(for: .milliseconds(25))
                read = try await engine.readPTY(sessionId: sessionId, sinceSeq: sinceSeq)
            }
        }

        let text = stripAnsi ? read.strippedText : read.text
        await recordRelayActivity(
            tool: "kernel.pty.read",
            command: "read \(sessionId) since=\(sinceSeq)",
            startedAt: startedAt,
            exitCode: 0,
            stdoutTail: text
        )

        return .object([
            "seq": .int(Int64(read.nextSeq)),
            "text": .string(text),
            "exited": .bool(read.exited),
            "exit_code": .fromOptionalInt32(read.exitCode),
        ])
    }

    // 7. kernel.pty.close
    private func handlePtyClose(args: [String: KernelRelayJSONValue]) async throws -> KernelRelayJSONValue {
        let startedAt = now()
        guard let sessionId = args["session_id"]?.stringValue, !sessionId.isEmpty else {
            throw KernelRelayRPCError(code: "error.kernel.invalid_args", message: "Missing required 'session_id'")
        }
        let existingExitCode = await engine.currentSnapshot().activePTYs
            .first(where: { $0.id == sessionId })?.exitCode

        try await engine.closePTY(sessionId: sessionId)

        await recordRelayActivity(
            tool: "kernel.pty.close",
            command: "close \(sessionId)",
            startedAt: startedAt,
            exitCode: 0,
            stdoutTail: "closed \(sessionId)"
        )

        return .object([
            "closed": .bool(true),
            "exit_code": .fromOptionalInt32(existingExitCode),
        ])
    }

    // 8. kernel.fs.list
    private func handleFsList(args: [String: KernelRelayJSONValue]) async throws -> KernelRelayJSONValue {
        let startedAt = now()
        let rawPath = args["path"]?.stringValue
        let maxEntries = max(1, min(args["max_entries"]?.intValue ?? 500, 500))
        let resolved = Self.resolveGuestFSPath(rawPath)

        let entries = try await engine.listFiles(mount: resolved.mount, path: resolved.virtualPath)
        let limited = entries.prefix(maxEntries)

        let jsonEntries: [KernelRelayJSONValue] = limited.map { entry in
            let kind: String = entry.isDirectory ? "dir" : (entry.isSymlink ? "symlink" : "file")
            let mtime: KernelRelayJSONValue = entry.modifiedAt.map { .int(Int64(($0.timeIntervalSince1970 * 1000).rounded())) } ?? .null
            let modeStr = String(format: "%04o", entry.mode & 0o7777)
            return .object([
                "name": .string(entry.name),
                "kind": .string(kind),
                "bytes": .int(entry.size),
                "mtime": mtime,
                "mode": .string(modeStr),
            ])
        }

        await recordRelayActivity(
            tool: "kernel.fs.list",
            command: resolved.displayPath,
            startedAt: startedAt,
            exitCode: 0,
            stdoutTail: "\(jsonEntries.count) entries"
        )

        return .object([
            "path": .string(resolved.displayPath),
            "entries": .array(jsonEntries),
        ])
    }

    // 9. kernel.fs.read
    private func handleFsRead(args: [String: KernelRelayJSONValue]) async throws -> KernelRelayJSONValue {
        let startedAt = now()
        guard let rawPath = args["path"]?.stringValue, !rawPath.isEmpty else {
            throw KernelRelayRPCError(code: "error.kernel.invalid_args", message: "Missing required 'path'")
        }
        let offset = UInt64(max(0, args["offset"]?.int64Value ?? 0))
        let maxBytes = max(1, min(args["max_bytes"]?.intValue ?? Self.inlineMaxBytes, Self.inlineMaxBytes))
        let encoding = args["encoding"]?.stringValue ?? "utf8"
        guard encoding == "utf8" || encoding == "base64" else {
            throw KernelRelayRPCError(code: "error.kernel.invalid_args", message: "Unsupported encoding: \(encoding)")
        }

        let resolved = Self.resolveGuestFSPath(rawPath)
        let read = try await engine.readFile(
            mount: resolved.mount,
            path: resolved.virtualPath,
            offset: offset,
            maxBytes: maxBytes
        )

        let content: String = encoding == "base64"
            ? read.data.base64EncodedString()
            : String(decoding: read.data, as: UTF8.self)

        await recordRelayActivity(
            tool: "kernel.fs.read",
            command: resolved.displayPath,
            startedAt: startedAt,
            exitCode: 0,
            stdoutTail: "\(read.data.count)/\(read.totalSize) bytes"
        )

        return .object([
            "path": .string(resolved.displayPath),
            "bytes": .fromInt(read.data.count),
            "total_bytes": .int(Int64(read.totalSize)),
            "eof": .bool(read.eof),
            "content": .string(content),
        ])
    }

    // 10. kernel.fs.write
    private func handleFsWrite(args: [String: KernelRelayJSONValue]) async throws -> KernelRelayJSONValue {
        let startedAt = now()
        guard let rawPath = args["path"]?.stringValue, !rawPath.isEmpty else {
            throw KernelRelayRPCError(code: "error.kernel.invalid_args", message: "Missing required 'path'")
        }
        guard let content = args["content"]?.stringValue else {
            throw KernelRelayRPCError(code: "error.kernel.invalid_args", message: "Missing required 'content'")
        }
        let encoding = args["encoding"]?.stringValue ?? "utf8"
        let append = args["append"]?.boolValue ?? false

        let resolved = Self.resolveGuestFSPath(rawPath)
        if resolved.mount.isReadOnly {
            throw KernelRelayRPCError(code: "error.kernel.invalid_write", message: "Mount is read-only: \(resolved.displayPath)")
        }

        let data: Data
        switch encoding {
        case "utf8":
            data = Data(content.utf8)
        case "base64":
            guard let decoded = Data(base64Encoded: content) else {
                throw KernelRelayRPCError(code: "error.kernel.invalid_args", message: "Invalid base64 content")
            }
            data = decoded
        default:
            throw KernelRelayRPCError(code: "error.kernel.invalid_args", message: "Unsupported encoding: \(encoding)")
        }

        let parsedMode: Int?
        if let modeStr = args["mode"]?.stringValue {
            guard let octal = Int(modeStr, radix: 8) else {
                throw KernelRelayRPCError(code: "error.kernel.invalid_args", message: "Invalid POSIX mode: \(modeStr)")
            }
            parsedMode = octal
        } else {
            parsedMode = nil
        }

        let response = try await engine.writeFile(
            path: resolved.virtualPath,
            data: data,
            append: append,
            mode: parsedMode
        )

        await recordRelayActivity(
            tool: "kernel.fs.write",
            command: resolved.displayPath,
            startedAt: startedAt,
            exitCode: 0,
            stdoutTail: "wrote \(response.written) bytes"
        )

        return .object([
            "path": .string(resolved.displayPath),
            "bytes_written": .fromInt(response.written),
        ])
    }

    // 11. kernel.media.fetch
    private func handleMediaFetch(
        args: [String: KernelRelayJSONValue],
        frameTimeoutMs: Int
    ) async throws -> KernelRelayJSONValue {
        guard let rawURL = args["url"]?.stringValue,
              let parsedURL = URL(string: rawURL),
              let scheme = parsedURL.scheme?.lowercased(),
              scheme == "http" || scheme == "https"
        else {
            throw KernelRelayRPCError(code: "error.kernel.invalid_args", message: "Missing or invalid http(s) 'url'")
        }

        let requestedEngine = args["engine"]?.stringValue ?? "auto"
        guard requestedEngine == "auto" || requestedEngine == "cobalt" || requestedEngine == "ytdlp" else {
            throw KernelRelayRPCError(code: "error.kernel.invalid_args", message: "Invalid engine: \(requestedEngine)")
        }

        let safeOutputName: String
        if let requested = args["output_name"]?.stringValue, !requested.isEmpty {
            let trimmed = requested.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.contains("/") || trimmed.contains("\\") || trimmed.contains("..") || trimmed.contains("\0") {
                throw KernelRelayRPCError(code: "error.kernel.invalid_args", message: "Invalid output_name: \(requested)")
            }
            safeOutputName = trimmed
        } else {
            safeOutputName = "media-\(UUID().uuidString.prefix(8).lowercased()).mp4"
        }

        let guestIOPath = "/mnt/io/\(safeOutputName)"
        let displayPath = "/workspace/\(safeOutputName)"
        let quotedURL = Self.shellQuote(rawURL)
        let quotedOut = Self.shellQuote(guestIOPath)

        let engineUsed: String
        let command: String
        switch requestedEngine {
        case "cobalt":
            engineUsed = "cobalt"
            command = "curl -fsSL -o \(quotedOut) \(quotedURL)"
        case "ytdlp":
            engineUsed = "ytdlp"
            command = "yt-dlp --no-playlist -o \(quotedOut) \(quotedURL)"
        default:
            engineUsed = "ytdlp"
            command = "yt-dlp --no-playlist -o \(quotedOut) \(quotedURL) || curl -fsSL -o \(quotedOut) \(quotedURL)"
        }

        let execResult = try await engine.exec(
            command,
            cwd: "/mnt/io",
            env: nil,
            timeoutMs: frameTimeoutMs > 0 ? frameTimeoutMs : 120_000,
            caller: .relayMCP,
            tool: "kernel.media.fetch"
        )
        guard execResult.exitCode == 0 else {
            let detail = execResult.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            throw KernelRelayRPCError(
                code: "error.kernel.media_fetch_failed",
                message: detail.isEmpty ? "media fetch failed with exit \(execResult.exitCode)" : detail
            )
        }

        let fileBytes = (try? await engine.nineP.stat(mount: .io, virtualPath: "/\(safeOutputName)").size) ?? 0

        return .object([
            "engine_used": .string(engineUsed),
            "ip_kind": .string("residential"),
            "path": .string(displayPath),
            "bytes": .int(fileBytes),
            "duration_s": .null,
            "width": .null,
            "height": .null,
            "post_id": .null,
            "public_url": .null,
        ])
    }

    // 12. kernel.smokeTest
    private func handleSmokeTest(args: [String: KernelRelayJSONValue]) async throws -> KernelRelayJSONValue {
        let startedAt = now()
        let iterations = max(1, min(args["iterations"]?.intValue ?? 5, 5))

        let report = try await engine.runSmokeTest(iterations: iterations)
        let snap = await engine.currentSnapshot()
        let peakRamMB = report.memoryMiB ?? snap.ramMB
        let limitMB = snap.jetsamLimitMB ?? snap.memoryCapMB
        let jetsamMarginMB = max(0, limitMB - peakRamMB)

        await recordRelayActivity(
            tool: "kernel.smokeTest",
            command: "smokeTest (iterations=\(iterations))",
            startedAt: startedAt,
            exitCode: report.ok ? 0 : 1,
            stdoutTail: "pass=\(report.ok) jit=\(Int(report.jitMips ?? 0)) MIPS ram=\(peakRamMB)MB"
        )

        return .object([
            "pass": .bool(report.ok),
            "jspi_ok": .bool(report.jspiOk),
            "secure_context": .bool(report.isSecureContext),
            "cross_origin_isolated": .bool(report.crossOriginIsolated),
            "jit_mips": .double(report.jitMips ?? 0),
            "wisp_tls_ok": .bool(report.wispOk ?? false),
            "pipe3_ok": .bool(report.ninePOk ?? false),
            "jit_gc": .bool(report.gcOk ?? false),
            "peak_ram_mb": .fromInt(peakRamMB),
            "jetsam_margin_mb": .fromInt(jetsamMarginMB),
        ])
    }

    // 13. box.stat
    private func handleBoxStat(args: [String: KernelRelayJSONValue]) async throws -> KernelRelayJSONValue {
        let startedAt = now()
        guard let rawPath = args["path"]?.stringValue, !rawPath.isEmpty else {
            throw KernelRelayRPCError(code: "error.kernel.invalid_args", message: "Missing required 'path'")
        }
        let resolved = Self.resolveGuestFSPath(rawPath)
        let st = try await engine.nineP.stat(mount: resolved.mount, virtualPath: resolved.virtualPath)

        var headBytes: [KernelRelayJSONValue] = []
        if st.type == "file" && st.size > 0 {
            let head = try await engine.readFile(
                mount: resolved.mount,
                path: resolved.virtualPath,
                offset: 0,
                maxBytes: 64
            )
            headBytes = head.data.map { .int(Int64($0)) }
        }

        await recordRelayActivity(
            tool: "box.stat",
            command: resolved.displayPath,
            startedAt: startedAt,
            exitCode: 0,
            stdoutTail: "type=\(st.type) size=\(st.size)"
        )

        return .object([
            "path": .string(resolved.displayPath),
            "type": .string(st.type),
            "size": .int(st.size),
            "head": .array(headBytes),
        ])
    }

    // 14. box.write (inline base64 <= 256 KiB OR signed HTTP GET download URL streaming directly to /mnt/io)
    private func handleBoxWrite(args: [String: KernelRelayJSONValue]) async throws -> KernelRelayJSONValue {
        let startedAt = now()
        guard let rawPath = args["path"]?.stringValue ?? args["name"]?.stringValue, !rawPath.isEmpty else {
            throw KernelRelayRPCError(code: "error.kernel.invalid_args", message: "Missing required 'path' or 'name'")
        }
        let resolved = Self.resolveGuestFSPath(rawPath)
        if resolved.mount.isReadOnly {
            throw KernelRelayRPCError(code: "error.kernel.invalid_write", message: "Mount is read-only: \(resolved.displayPath)")
        }

        // Large-file signed URL streaming transfer directly into jailed /mnt/io path.
        if let urlString = args["download_url"]?.stringValue ?? args["url"]?.stringValue {
            guard let downloadURL = URL(string: urlString),
                  let scheme = downloadURL.scheme?.lowercased(),
                  scheme == "http" || scheme == "https"
            else {
                throw KernelRelayRPCError(code: "error.kernel.invalid_args", message: "Invalid download URL: \(urlString)")
            }
            let headers = Self.extractStringDictionary(args["headers"])
            let destinationURL = try engine.nineP.resolveJailedURL(mount: .io, for: resolved.virtualPath)
            let bytes = try await transferClient.download(from: downloadURL, headers: headers, to: destinationURL)

            await recordRelayActivity(
                tool: "box.write",
                command: "\(resolved.displayPath) <- signed URL",
                startedAt: startedAt,
                exitCode: 0,
                stdoutTail: "streamed \(bytes) bytes"
            )

            return .object([
                "path": .string(resolved.displayPath),
                "size": .int(bytes),
                "bytes_written": .int(bytes),
            ])
        }

        // Inline payload (<= 256 KiB base64 or UTF-8).
        let data: Data
        if let b64 = args["data_base64"]?.stringValue {
            guard let decoded = Data(base64Encoded: b64) else {
                throw KernelRelayRPCError(code: "error.kernel.invalid_args", message: "Invalid base64 in 'data_base64'")
            }
            data = decoded
        } else if let content = args["content"]?.stringValue {
            let encoding = args["encoding"]?.stringValue ?? "base64"
            switch encoding {
            case "base64":
                guard let decoded = Data(base64Encoded: content) else {
                    throw KernelRelayRPCError(code: "error.kernel.invalid_args", message: "Invalid base64 in 'content'")
                }
                data = decoded
            case "utf8":
                data = Data(content.utf8)
            default:
                throw KernelRelayRPCError(code: "error.kernel.invalid_args", message: "Unsupported encoding: \(encoding)")
            }
        } else {
            throw KernelRelayRPCError(
                code: "error.kernel.invalid_args",
                message: "Expected 'content', 'data_base64', or 'download_url'"
            )
        }

        let append = args["append"]?.boolValue ?? false
        let written = try await engine.writeFile(path: resolved.virtualPath, data: data, append: append)

        await recordRelayActivity(
            tool: "box.write",
            command: resolved.displayPath,
            startedAt: startedAt,
            exitCode: 0,
            stdoutTail: "wrote \(written.written) bytes"
        )

        return .object([
            "path": .string(resolved.displayPath),
            "size": .int(written.size),
            "bytes_written": .fromInt(written.written),
        ])
    }

    // 15. box.read (inline base64 <= 256 KiB OR signed HTTP PUT upload URL streaming directly from /mnt/io)
    private func handleBoxRead(args: [String: KernelRelayJSONValue]) async throws -> KernelRelayJSONValue {
        let startedAt = now()
        guard let rawPath = args["path"]?.stringValue, !rawPath.isEmpty else {
            throw KernelRelayRPCError(code: "error.kernel.invalid_args", message: "Missing required 'path'")
        }
        let resolved = Self.resolveGuestFSPath(rawPath)

        // Large-file signed URL streaming upload directly from jailed /mnt/io path.
        if let urlString = args["upload_url"]?.stringValue ?? args["url"]?.stringValue {
            guard let uploadURL = URL(string: urlString),
                  let scheme = uploadURL.scheme?.lowercased(),
                  scheme == "http" || scheme == "https"
            else {
                throw KernelRelayRPCError(code: "error.kernel.invalid_args", message: "Invalid upload URL: \(urlString)")
            }
            let st = try await engine.nineP.stat(mount: resolved.mount, virtualPath: resolved.virtualPath)
            let fileURL = try engine.nineP.resolveJailedURL(mount: resolved.mount, for: resolved.virtualPath)
            let contentType = args["content_type"]?.stringValue ?? "application/octet-stream"
            let headers = Self.extractStringDictionary(args["headers"])

            let (status, responseBody) = try await transferClient.upload(
                fileURL: fileURL,
                to: uploadURL,
                contentType: contentType,
                headers: headers
            )
            guard (200...299).contains(status) else {
                let errText = String(decoding: responseBody, as: UTF8.self)
                throw KernelRelayRPCError(
                    code: "error.kernel.upload_failed",
                    message: "Upload failed (HTTP \(status)): \(errText)"
                )
            }

            let parsedBody: KernelRelayJSONValue
            if let decoded = try? JSONDecoder().decode(KernelRelayJSONValue.self, from: responseBody) {
                parsedBody = decoded
            } else {
                parsedBody = .string(String(decoding: responseBody, as: UTF8.self))
            }

            await recordRelayActivity(
                tool: "box.read",
                command: "\(resolved.displayPath) -> signed URL",
                startedAt: startedAt,
                exitCode: 0,
                stdoutTail: "uploaded \(st.size) bytes (HTTP \(status))"
            )

            return .object([
                "path": .string(resolved.displayPath),
                "uploaded": .bool(true),
                "size": .int(st.size),
                "status": .fromInt(status),
                "body": parsedBody,
            ])
        }

        // Inline read (<= 256 KiB).
        let offset = UInt64(max(0, args["offset"]?.int64Value ?? 0))
        let maxBytes = max(1, min(args["max_bytes"]?.intValue ?? Self.inlineMaxBytes, Self.inlineMaxBytes))
        let encoding = args["encoding"]?.stringValue ?? "base64"
        guard encoding == "base64" || encoding == "utf8" else {
            throw KernelRelayRPCError(code: "error.kernel.invalid_args", message: "Unsupported encoding: \(encoding)")
        }

        let read = try await engine.readFile(
            mount: resolved.mount,
            path: resolved.virtualPath,
            offset: offset,
            maxBytes: maxBytes
        )
        let b64 = read.data.base64EncodedString()
        let content = encoding == "base64" ? b64 : String(decoding: read.data, as: UTF8.self)

        await recordRelayActivity(
            tool: "box.read",
            command: resolved.displayPath,
            startedAt: startedAt,
            exitCode: 0,
            stdoutTail: "read \(read.data.count)/\(read.totalSize) bytes"
        )

        return .object([
            "path": .string(resolved.displayPath),
            "bytes": .fromInt(read.data.count),
            "size": .int(Int64(read.totalSize)),
            "total_bytes": .int(Int64(read.totalSize)),
            "eof": .bool(read.eof),
            "encoding": .string(encoding),
            "content": .string(content),
            "data_base64": .string(b64),
        ])
    }

    // MARK: - Helpers

    private func recordRelayActivity(
        tool: String,
        command: String,
        startedAt: Date,
        exitCode: Int32?,
        stdoutTail: String = "",
        stderrTail: String = ""
    ) async {
        let elapsedMs = max(0, Int((now().timeIntervalSince(startedAt) * 1000).rounded()))
        await engine.recordActivity(UnkernelActivityEvent(
            caller: .relayMCP,
            tool: tool,
            command: command,
            startedAt: startedAt,
            elapsedMs: elapsedMs,
            exitCode: exitCode,
            stdoutTail: stdoutTail,
            stderrTail: stderrTail,
            running: false
        ))
    }

    private func publishSnapshot() {
        guard lastPublishedSnapshot != snapshot else { return }
        lastPublishedSnapshot = snapshot
        for cont in snapshotContinuations.values {
            cont.yield(snapshot)
        }
    }

    private func removeSnapshotSubscriber(_ id: UUID) {
        snapshotContinuations.removeValue(forKey: id)
    }

    private static func normalizeGuestWorkingDirectory(_ raw: String) -> String {
        if raw == "/workspace" || raw == "/workspace/" {
            return "/mnt/io"
        }
        if raw.hasPrefix("/workspace/") {
            return "/mnt/io/" + raw.dropFirst("/workspace/".count)
        }
        return raw
    }

    private static func resolveGuestFSPath(
        _ rawPath: String?
    ) -> (mount: UnkernelMount, virtualPath: String, displayPath: String) {
        let trimmed = (rawPath ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == "/workspace" || trimmed == "/workspace/" {
            return (.io, "/", "/workspace")
        }
        if trimmed.hasPrefix("/workspace/") {
            let suffix = String(trimmed.dropFirst("/workspace".count))
            return (.io, suffix, "/workspace" + suffix)
        }
        if trimmed == "/mnt/io" || trimmed == "/mnt/io/" {
            return (.io, "/", "/mnt/io")
        }
        if trimmed.hasPrefix("/mnt/io/") {
            let suffix = String(trimmed.dropFirst("/mnt/io".count))
            return (.io, suffix, "/mnt/io" + suffix)
        }
        if trimmed == "/mnt/library" || trimmed == "/mnt/library/" {
            return (.library, "/", "/mnt/library")
        }
        if trimmed.hasPrefix("/mnt/library/") {
            let suffix = String(trimmed.dropFirst("/mnt/library".count))
            return (.library, suffix, "/mnt/library" + suffix)
        }
        if !trimmed.hasPrefix("/") {
            return (.io, "/" + trimmed, "/workspace/" + trimmed)
        }
        return (.io, trimmed, trimmed)
    }

    private static func truncateUTF8(_ string: String, maxBytes: Int) -> (String, Bool) {
        let bytes = Array(string.utf8)
        guard bytes.count > maxBytes else {
            return (string, false)
        }
        let prefix = bytes.prefix(maxBytes)
        return (String(decoding: prefix, as: UTF8.self), true)
    }

    private static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func extractStringDictionary(_ value: KernelRelayJSONValue?) -> [String: String] {
        guard let obj = value?.objectValue else { return [:] }
        var out: [String: String] = [:]
        for (k, v) in obj {
            if let s = v.stringValue {
                out[k] = s
            }
        }
        return out
    }

    private static func mapError(_ error: any Error) -> KernelRelayRPCError {
        if let rpc = error as? KernelRelayRPCError {
            return rpc
        }
        if let err = error as? UnkernelError {
            switch err {
            case .mcpPaused:
                return KernelRelayRPCError(code: "error.kernel.paused", message: "MCP paused by user on device")
            case .ptyNotFound:
                return KernelRelayRPCError(code: "error.kernel.not_found", message: err.localizedDescription)
            case .ptyLimitReached:
                return KernelRelayRPCError(code: "error.kernel.unavailable", message: err.localizedDescription)
            case .timeout:
                return KernelRelayRPCError(code: "error.kernel.timeout", message: err.localizedDescription)
            case .unsupported, .imageNotInstalled, .throttled, .notBooted, .webContentTerminated, .serverFailed:
                return KernelRelayRPCError(code: "error.kernel.unavailable", message: err.localizedDescription)
            case .pathTraversal, .readOnlyMount:
                return KernelRelayRPCError(code: "error.kernel.invalid_request", message: err.localizedDescription)
            case .bootFailed:
                return KernelRelayRPCError(code: "error.kernel.boot_failed", message: err.localizedDescription)
            case .invalidResponse:
                return KernelRelayRPCError(code: "error.kernel.failed", message: err.localizedDescription)
            case .cancelled:
                return KernelRelayRPCError(code: "error.kernel.cancelled", message: err.localizedDescription)
            case let .rpcError(code, message):
                return KernelRelayRPCError(code: code, message: message)
            }
        }
        if let nineP = error as? UnkernelNinePError {
            switch nineP.posixCode {
            case "ENOENT":
                return KernelRelayRPCError(code: "error.kernel.not_found", message: nineP.message)
            case "EACCES", "EROFS", "EISDIR", "ENOTDIR":
                return KernelRelayRPCError(code: "error.kernel.invalid_request", message: nineP.message)
            default:
                return KernelRelayRPCError(code: "error.kernel.fs_error", message: nineP.message)
            }
        }
        return KernelRelayRPCError(code: "error.kernel.failed", message: error.localizedDescription)
    }
}
