import Foundation
import Network
import Synchronization

/// Immutable status snapshot of the Apple TV Bonjour handoff advertiser.
public struct TVHandoffAdvertiserStatus: Sendable, Equatable {
    public var running: Bool
    public var port: UInt16
    public var bonjourAdvertising: Bool
    public var presence: TVPresenceStatus

    public init(
        running: Bool = false,
        port: UInt16 = 0,
        bonjourAdvertising: Bool = false,
        presence: TVPresenceStatus
    ) {
        self.running = running
        self.port = port
        self.bonjourAdvertising = bonjourAdvertising
        self.presence = presence
    }
}

/// Runs on Apple TV (`CobaltTV`) to advertise live presence over Bonjour (`_capystore-tv._tcp`)
/// and accept instant sub-100ms multi-stream handoffs over TCP (`GET /status`, `POST /handoff`).
///
/// Conforms to `apple/ARCHITECTURE.md` rules 1 & 2:
/// - Actor isolated off main (`MainThreadGuard.assertOffMain()`).
/// - Publishes immutable `TVHandoffPayload` values via `AsyncStream`.
/// - Deduplicates handoffs via `TVHandoffDeduplicator` so retries or LAN + cloud pickup never double-apply.
public actor TVHandoffAdvertiser {
    private static let maxConcurrentConnections = 8
    private static let connectionTimeoutSeconds: TimeInterval = 5

    private let queue = DispatchQueue(label: "com.capybaraharmony.cobalt.tv.handoff.advertiser", qos: .userInitiated)
    private let now: @Sendable () -> Date

    private var listener: NWListener?
    private var advertiseBonjourEnabled = true
    private var presence: TVPresenceStatus
    private var port: UInt16 = 0
    private var deduplicator: TVHandoffDeduplicator
    private var connections: [UUID: TVHandoffServerConnection] = [:]
    private var handoffContinuations: [UUID: AsyncStream<TVHandoffPayload>.Continuation] = [:]
    private var statusContinuations: [UUID: AsyncStream<TVHandoffAdvertiserStatus>.Continuation] = [:]
    private var lastPublishedStatus: TVHandoffAdvertiserStatus?

    public init(
        deviceId: String,
        deviceName: String,
        initialMode: TVPresenceMode = .wallpaper,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.now = now
        self.presence = TVPresenceStatus(
            deviceId: deviceId,
            deviceName: deviceName,
            mode: initialMode,
            channels: [],
            updatedAt: now()
        )
        self.deduplicator = TVHandoffDeduplicator()
    }

    deinit {
        listener?.stateUpdateHandler = nil
        listener?.newConnectionHandler = nil
        listener?.cancel()
        for conn in connections.values {
            conn.close()
        }
    }

    // MARK: - Streams & Inspection

    public func currentStatus() -> TVHandoffAdvertiserStatus {
        TVHandoffAdvertiserStatus(
            running: listener != nil && port > 0,
            port: port,
            bonjourAdvertising: listener != nil && advertiseBonjourEnabled,
            presence: presence
        )
    }

    public func incomingHandoffs() -> AsyncStream<TVHandoffPayload> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<TVHandoffPayload>.makeStream(bufferingPolicy: .bufferingNewest(8))
        handoffContinuations[id] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeHandoffSubscriber(id) }
        }
        return stream
    }

    public func statusStream() -> AsyncStream<TVHandoffAdvertiserStatus> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<TVHandoffAdvertiserStatus>.makeStream(bufferingPolicy: .bufferingNewest(1))
        statusContinuations[id] = continuation
        continuation.yield(currentStatus())
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeStatusSubscriber(id) }
        }
        return stream
    }

    /// Marks a payload ID as already applied (e.g. consumed from cloud fallback) so a duplicate LAN push is ignored.
    public func markApplied(_ payload: TVHandoffPayload) -> Bool {
        deduplicator.accept(payload, now: now())
    }

    // MARK: - Lifecycle

    /// Starts the TCP listener and (optionally) Bonjour `_capystore-tv._tcp` service advertisement.
    /// Pass `loopbackOnly: true` and `advertiseBonjour: false` in unit tests for deterministic localhost round-trips.
    @discardableResult
    public func start(
        preferredPort: UInt16? = nil,
        advertiseBonjour: Bool = true,
        loopbackOnly: Bool = false
    ) async throws -> TVHandoffAdvertiserStatus {
        MainThreadGuard.assertOffMain()

        if listener != nil && port > 0 && advertiseBonjourEnabled == advertiseBonjour {
            return currentStatus()
        }

        if listener != nil {
            await stop()
        }

        advertiseBonjourEnabled = advertiseBonjour

        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let params = NWParameters(tls: nil, tcp: tcp)
        params.allowLocalEndpointReuse = true

        let nwPort: NWEndpoint.Port
        if let preferredPort, preferredPort > 0, let exact = NWEndpoint.Port(rawValue: preferredPort) {
            nwPort = exact
        } else {
            nwPort = .any
        }

        let nwListener: NWListener
        if loopbackOnly {
            params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: nwPort)
            nwListener = try NWListener(using: params)
        } else if nwPort == .any {
            nwListener = try NWListener(using: params)
        } else {
            nwListener = try NWListener(using: params, on: nwPort)
        }

        if advertiseBonjour {
            nwListener.service = makeBonjourService(for: presence)
        }

        let boundPort: UInt16 = try await withCheckedThrowingContinuation { continuation in
            let gate = HandoffContinuationGate<UInt16>(continuation)

            nwListener.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    if let assigned = nwListener.port?.rawValue, assigned > 0 {
                        gate.resume(returning: assigned)
                    } else {
                        gate.resume(throwing: TVHandoffError.listenerFailed("Listener bound without a TCP port"))
                    }
                case .failed(let error):
                    gate.resume(throwing: TVHandoffError.listenerFailed(error.localizedDescription))
                    Task { await self?.handleListenerFailure(nwListener) }
                case .cancelled:
                    gate.resume(throwing: TVHandoffError.listenerFailed("Listener cancelled before ready"))
                default:
                    break
                }
            }

            nwListener.newConnectionHandler = { [weak self] nwConn in
                Task { [weak self] in
                    await self?.accept(nwConn)
                }
            }

            nwListener.start(queue: queue)
        }

        self.listener = nwListener
        self.port = boundPort
        publishStatus()
        return currentStatus()
    }

    public func stop() async {
        listener?.stateUpdateHandler = nil
        listener?.newConnectionHandler = nil
        listener?.cancel()
        listener = nil
        port = 0

        let active = connections.values
        connections.removeAll()
        for conn in active {
            conn.close()
        }
        publishStatus()
    }

    /// Updates advertised Bonjour TXT record & `/status` payload whenever Apple TV switches mode or active streams.
    public func updatePresence(mode: TVPresenceMode, channels: [String], deviceName: String? = nil) {
        MainThreadGuard.assertOffMain()
        let cleanedChannels = Array(
            channels
                .map { StreamAddress.canonicalKey(for: $0) }
                .filter { !$0.isEmpty }
                .prefix(TVHandoffConstants.maxChannels)
        )
        let resolvedName = deviceName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let nextName = (resolvedName?.isEmpty == false) ? resolvedName! : presence.deviceName
        let changed = presence.mode != mode || presence.channels != cleanedChannels || presence.deviceName != nextName
        guard changed else { return }

        presence = TVPresenceStatus(
            version: TVHandoffConstants.protocolVersion,
            deviceId: presence.deviceId,
            deviceName: nextName,
            mode: mode,
            channels: cleanedChannels,
            updatedAt: now()
        )
        if let listener, advertiseBonjourEnabled {
            listener.service = makeBonjourService(for: presence)
        }
        publishStatus()
    }

    // MARK: - Connection Handling

    private func accept(_ nwConnection: NWConnection) {
        if connections.count >= Self.maxConcurrentConnections {
            let reply = TVHandoffHTTP.errorResponse(statusCode: 503, message: "busy")
            nwConnection.start(queue: queue)
            nwConnection.send(content: reply, completion: .contentProcessed { _ in nwConnection.cancel() })
            return
        }

        let id = UUID()
        let conn = TVHandoffServerConnection(
            id: id,
            connection: nwConnection,
            queue: queue,
            timeoutSeconds: Self.connectionTimeoutSeconds,
            onRequest: { [weak self] request in
                guard let self else {
                    return TVHandoffHTTP.errorResponse(statusCode: 503, message: "stopped")
                }
                return await self.handle(request: request)
            },
            onClose: { [weak self] closedID in
                Task { await self?.removeConnection(closedID) }
            }
        )
        connections[id] = conn
        conn.start()
    }

    private func handle(request: TVHandoffHTTP.Request) -> Data {
        MainThreadGuard.assertOffMain()
        switch (request.method, request.path) {
        case ("GET", "/status"), ("GET", "/health"):
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let body = (try? encoder.encode(presence)) ?? Data("{}".utf8)
            return TVHandoffHTTP.jsonResponse(statusCode: 200, body: body)

        case ("POST", "/handoff"):
            let payload: TVHandoffPayload
            do {
                payload = try TVHandoffPayload.decodeJSON(request.body)
            } catch {
                return TVHandoffHTTP.errorResponse(statusCode: 400, message: error.localizedDescription)
            }

            let isNew = deduplicator.accept(payload, now: now())
            if isNew {
                for cont in handoffContinuations.values {
                    cont.yield(payload)
                }
            }

            let ack = TVHandoffAck(
                ok: true,
                id: payload.id,
                deviceName: presence.deviceName,
                appliedChannels: payload.channels,
                duplicate: !isNew
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let body = (try? encoder.encode(ack)) ?? Data("{\"ok\":true}".utf8)
            return TVHandoffHTTP.jsonResponse(statusCode: 200, body: body)

        case (_, "/status"), (_, "/health"), (_, "/handoff"):
            return TVHandoffHTTP.errorResponse(statusCode: 405, message: "method not allowed")

        default:
            return TVHandoffHTTP.errorResponse(statusCode: 404, message: "not found")
        }
    }

    // MARK: - Helpers

    private func makeBonjourService(for status: TVPresenceStatus) -> NWListener.Service {
        var txt = NWTXTRecord()
        for (k, v) in TVHandoffTXTRecord.encode(status) {
            txt[k] = v
        }
        let serviceName = status.deviceName.trimmingCharacters(in: .whitespacesAndNewlines)
        return NWListener.Service(
            name: serviceName.isEmpty ? "Apple TV" : String(serviceName.prefix(48)),
            type: TVHandoffConstants.bonjourServiceType,
            domain: nil,
            txtRecord: txt
        )
    }

    private func handleListenerFailure(_ failed: NWListener) async {
        guard listener === failed else { return }
        await stop()
    }

    private func removeConnection(_ id: UUID) {
        connections.removeValue(forKey: id)
    }

    private func removeHandoffSubscriber(_ id: UUID) {
        handoffContinuations.removeValue(forKey: id)
    }

    private func removeStatusSubscriber(_ id: UUID) {
        statusContinuations.removeValue(forKey: id)
    }

    private func publishStatus() {
        let next = currentStatus()
        guard next != lastPublishedStatus else { return }
        lastPublishedStatus = next
        for cont in statusContinuations.values {
            cont.yield(next)
        }
    }
}

// MARK: - Single TCP Connection Handler

private final class TVHandoffServerConnection: @unchecked Sendable {
    private let id: UUID
    private let connection: NWConnection
    private let queue: DispatchQueue
    private let timeoutSeconds: TimeInterval
    private let onRequest: @Sendable (TVHandoffHTTP.Request) async -> Data
    private let onClose: @Sendable (UUID) -> Void

    private var buffer = Data()
    private var closed = false
    private var responded = false
    private var timeoutItem: DispatchWorkItem?

    init(
        id: UUID,
        connection: NWConnection,
        queue: DispatchQueue,
        timeoutSeconds: TimeInterval,
        onRequest: @escaping @Sendable (TVHandoffHTTP.Request) async -> Data,
        onClose: @escaping @Sendable (UUID) -> Void
    ) {
        self.id = id
        self.connection = connection
        self.queue = queue
        self.timeoutSeconds = timeoutSeconds
        self.onRequest = onRequest
        self.onClose = onClose
    }

    func start() {
        let item = DispatchWorkItem { [weak self] in
            self?.close()
        }
        timeoutItem = item
        queue.asyncAfter(deadline: .now() + timeoutSeconds, execute: item)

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
        queue.async { [weak self] in
            self?.closeOnQueue()
        }
    }

    private func closeOnQueue() {
        guard !closed else { return }
        closed = true
        timeoutItem?.cancel()
        timeoutItem = nil
        connection.stateUpdateHandler = nil
        connection.cancel()
        onClose(id)
    }

    private func receiveNext() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8_192) { [weak self] data, _, isComplete, error in
            guard let self, !self.closed, !self.responded else { return }
            if let data, !data.isEmpty {
                self.buffer.append(data)
            }
            switch TVHandoffHTTP.parseRequest(self.buffer) {
            case .complete(let request):
                self.responded = true
                Task { [weak self] in
                    guard let self else { return }
                    let reply = await self.onRequest(request)
                    self.sendAndClose(reply)
                }
            case .invalid(let reason):
                self.responded = true
                let status = reason.contains("size") || reason.contains("large") ? 413 : 400
                self.sendAndClose(TVHandoffHTTP.errorResponse(statusCode: status, message: reason))
            case .incomplete:
                if error != nil || isComplete {
                    self.closeOnQueue()
                } else {
                    self.receiveNext()
                }
            }
        }
    }

    private func sendAndClose(_ payload: Data) {
        queue.async { [weak self] in
            guard let self, !self.closed else { return }
            self.connection.send(content: payload, completion: .contentProcessed { [weak self] _ in
                self?.close()
            })
        }
    }
}

// MARK: - Thread-safe One-Shot Continuation Gate

final class HandoffContinuationGate<T: Sendable>: Sendable {
    private let state: Mutex<CheckedContinuation<T, Error>?>

    init(_ continuation: CheckedContinuation<T, Error>) {
        self.state = Mutex(continuation)
    }

    func resume(returning value: T) {
        let cont = state.withLock { slot -> CheckedContinuation<T, Error>? in
            let current = slot
            slot = nil
            return current
        }
        cont?.resume(returning: value)
    }

    func resume(throwing error: Error) {
        let cont = state.withLock { slot -> CheckedContinuation<T, Error>? in
            let current = slot
            slot = nil
            return current
        }
        cont?.resume(throwing: error)
    }
}
