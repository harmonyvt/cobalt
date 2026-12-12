import Foundation
import Network

/// Runs on iPhone / iPad / Mac (`Cobalt`) to discover online Apple TVs running Capystore via Bonjour
/// (`_capystore-tv._tcp`) and push multi-stream handoffs directly over LAN TCP (`POST /handoff`).
///
/// Conforms to `apple/ARCHITECTURE.md` rules 1 & 2:
/// - Actor isolated off main (`MainThreadGuard.assertOffMain()`).
/// - Publishes equality-gated `[TVHandoffPeer]` snapshots via `AsyncStream`.
public actor TVHandoffBrowser {
    private static let sendTimeoutSeconds: TimeInterval = 5

    private let queue = DispatchQueue(label: "com.capybaraharmony.cobalt.tv.handoff.browser", qos: .userInitiated)
    private var browser: NWBrowser?
    private var endpointsByID: [String: NWEndpoint] = [:]
    private var peers: [TVHandoffPeer] = []
    private var lastPublishedPeers: [TVHandoffPeer]?
    private var peerContinuations: [UUID: AsyncStream<[TVHandoffPeer]>.Continuation] = [:]

    public init() {}

    deinit {
        browser?.stateUpdateHandler = nil
        browser?.browseResultsChangedHandler = nil
        browser?.cancel()
    }

    // MARK: - Streams & State

    public func currentPeers() -> [TVHandoffPeer] {
        peers
    }

    public func peersStream() -> AsyncStream<[TVHandoffPeer]> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<[TVHandoffPeer]>.makeStream(bufferingPolicy: .bufferingNewest(1))
        peerContinuations[id] = continuation
        continuation.yield(peers)
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removePeerSubscriber(id) }
        }
        return stream
    }

    // MARK: - Browsing Lifecycle

    public func startBrowsing() {
        MainThreadGuard.assertOffMain()
        guard browser == nil else { return }

        let descriptor = NWBrowser.Descriptor.bonjourWithTXTRecord(
            type: TVHandoffConstants.bonjourServiceType,
            domain: nil
        )
        let params = NWParameters()
        params.includePeerToPeer = true

        let nwBrowser = NWBrowser(for: descriptor, using: params)
        nwBrowser.browseResultsChangedHandler = { [weak self] results, _ in
            Task { [weak self] in
                await self?.handleBrowseResults(results)
            }
        }
        nwBrowser.stateUpdateHandler = { [weak self] state in
            if case .failed = state {
                Task { [weak self] in
                    await self?.handleBrowserFailed(nwBrowser)
                }
            }
        }
        nwBrowser.start(queue: queue)
        browser = nwBrowser
    }

    public func stopBrowsing() {
        browser?.stateUpdateHandler = nil
        browser?.browseResultsChangedHandler = nil
        browser?.cancel()
        browser = nil
        endpointsByID.removeAll()
        if !peers.isEmpty {
            peers = []
            publishPeers()
        }
    }

    // MARK: - Handoff Delivery

    /// Sends a normalized handoff payload directly to a discovered Apple TV peer over LAN TCP.
    public func send(_ payload: TVHandoffPayload, toPeerID peerID: String) async throws -> TVHandoffAck {
        MainThreadGuard.assertOffMain()
        guard let normalized = payload.normalized() else {
            throw TVHandoffError.invalidPayload("at least one stream channel is required")
        }
        guard let endpoint = endpointsByID[peerID] else {
            throw TVHandoffError.peerNotFound(peerID)
        }
        return try await Self.send(normalized, to: endpoint, queue: queue, timeoutSeconds: Self.sendTimeoutSeconds)
    }

    /// Fetches the rich live playback status snapshot (`GET /status`) from a discovered Apple TV peer over LAN TCP.
    public func fetchStatus(forPeerID peerID: String) async throws -> TVPresenceStatus {
        MainThreadGuard.assertOffMain()
        guard let endpoint = endpointsByID[peerID] else {
            throw TVHandoffError.peerNotFound(peerID)
        }
        return try await Self.fetchStatus(from: endpoint, queue: queue, timeoutSeconds: Self.sendTimeoutSeconds)
    }

    /// Conditional `GET /status` with `If-None-Match: "rev-<revision>"`; returns `nil` on `304 Not Modified` (0-byte body).
    public func fetchStatusIfChanged(
        forPeerID peerID: String,
        ifNoneMatchRevision knownRevision: Int?
    ) async throws -> TVPresenceStatus? {
        MainThreadGuard.assertOffMain()
        guard let endpoint = endpointsByID[peerID] else {
            throw TVHandoffError.peerNotFound(peerID)
        }
        return try await Self.fetchStatusIfChanged(
            from: endpoint,
            ifNoneMatchRevision: knownRevision,
            queue: queue,
            timeoutSeconds: Self.sendTimeoutSeconds
        )
    }

    /// Sends a live remote control command (`POST /control`) to a discovered Apple TV peer and returns the updated status.
    public func sendControl(_ command: TVRemoteControlCommand, toPeerID peerID: String) async throws -> TVRemoteControlAck {
        MainThreadGuard.assertOffMain()
        guard let endpoint = endpointsByID[peerID] else {
            throw TVHandoffError.peerNotFound(peerID)
        }
        return try await Self.sendControl(command, to: endpoint, queue: queue, timeoutSeconds: Self.sendTimeoutSeconds)
    }

    /// Low-level direct endpoint send (also used by localhost integration tests).
    public static func send(
        _ payload: TVHandoffPayload,
        to endpoint: NWEndpoint,
        timeoutSeconds: TimeInterval = 5
    ) async throws -> TVHandoffAck {
        MainThreadGuard.assertOffMain()
        guard let normalized = payload.normalized() else {
            throw TVHandoffError.invalidPayload("at least one stream channel is required")
        }
        let q = DispatchQueue(label: "com.capybaraharmony.cobalt.tv.handoff.send", qos: .userInitiated)
        return try await send(normalized, to: endpoint, queue: q, timeoutSeconds: timeoutSeconds)
    }

    /// Low-level `POST /control` command to a direct endpoint (also used by localhost integration tests).
    public static func sendControl(
        _ command: TVRemoteControlCommand,
        to endpoint: NWEndpoint,
        timeoutSeconds: TimeInterval = 5
    ) async throws -> TVRemoteControlAck {
        MainThreadGuard.assertOffMain()
        let q = DispatchQueue(label: "com.capybaraharmony.cobalt.tv.handoff.control", qos: .userInitiated)
        return try await sendControl(command, to: endpoint, queue: q, timeoutSeconds: timeoutSeconds)
    }

    /// Low-level `GET /status` probe to a direct endpoint (used by tests & diagnostics).
    public static func fetchStatus(
        from endpoint: NWEndpoint,
        timeoutSeconds: TimeInterval = 5
    ) async throws -> TVPresenceStatus {
        MainThreadGuard.assertOffMain()
        let q = DispatchQueue(label: "com.capybaraharmony.cobalt.tv.handoff.probe", qos: .userInitiated)
        return try await fetchStatus(from: endpoint, queue: q, timeoutSeconds: timeoutSeconds)
    }

    /// Low-level conditional `GET /status` probe returning `nil` on `304 Not Modified`.
    public static func fetchStatusIfChanged(
        from endpoint: NWEndpoint,
        ifNoneMatchRevision knownRevision: Int?,
        timeoutSeconds: TimeInterval = 5
    ) async throws -> TVPresenceStatus? {
        MainThreadGuard.assertOffMain()
        let q = DispatchQueue(label: "com.capybaraharmony.cobalt.tv.handoff.probe", qos: .userInitiated)
        return try await fetchStatusIfChanged(
            from: endpoint,
            ifNoneMatchRevision: knownRevision,
            queue: q,
            timeoutSeconds: timeoutSeconds
        )
    }

    private static func fetchStatus(
        from endpoint: NWEndpoint,
        queue: DispatchQueue,
        timeoutSeconds: TimeInterval
    ) async throws -> TVPresenceStatus {
        guard let status = try await fetchStatusIfChanged(
            from: endpoint,
            ifNoneMatchRevision: nil,
            queue: queue,
            timeoutSeconds: timeoutSeconds
        ) else {
            throw TVHandoffError.badResponse(304, "unexpected not modified")
        }
        return status
    }

    private static func fetchStatusIfChanged(
        from endpoint: NWEndpoint,
        ifNoneMatchRevision knownRevision: Int?,
        queue: DispatchQueue,
        timeoutSeconds: TimeInterval
    ) async throws -> TVPresenceStatus? {
        var headers: [String: String] = [:]
        if let knownRevision {
            headers["If-None-Match"] = TVHandoffHTTP.etag(forRevision: knownRevision)
        }
        let reqData = TVHandoffHTTP.encodeRequest(TVHandoffHTTP.Request(method: "GET", path: "/status", headers: headers))
        let response = try await performHTTPExchange(
            requestBytes: reqData,
            endpoint: endpoint,
            queue: queue,
            timeoutSeconds: timeoutSeconds
        )
        if response.statusCode == 304 {
            return nil
        }
        guard (200..<300).contains(response.statusCode) else {
            throw TVHandoffError.badResponse(response.statusCode, String(data: response.body, encoding: .utf8))
        }
        return try JSONDecoder().decode(TVPresenceStatus.self, from: response.body)
    }

    private static func sendControl(
        _ command: TVRemoteControlCommand,
        to endpoint: NWEndpoint,
        queue: DispatchQueue,
        timeoutSeconds: TimeInterval
    ) async throws -> TVRemoteControlAck {
        let body = try command.encodeJSON()
        let reqData = TVHandoffHTTP.encodeRequest(
            TVHandoffHTTP.Request(
                method: "POST",
                path: "/control",
                headers: ["Content-Type": "application/json"],
                body: body
            )
        )
        let response = try await performHTTPExchange(
            requestBytes: reqData,
            endpoint: endpoint,
            queue: queue,
            timeoutSeconds: timeoutSeconds
        )
        guard (200..<300).contains(response.statusCode) else {
            throw TVHandoffError.badResponse(response.statusCode, String(data: response.body, encoding: .utf8))
        }
        return try JSONDecoder().decode(TVRemoteControlAck.self, from: response.body)
    }

    private static func send(
        _ payload: TVHandoffPayload,
        to endpoint: NWEndpoint,
        queue: DispatchQueue,
        timeoutSeconds: TimeInterval
    ) async throws -> TVHandoffAck {
        let body = try payload.encodeJSON()
        let reqData = TVHandoffHTTP.encodeRequest(
            TVHandoffHTTP.Request(
                method: "POST",
                path: "/handoff",
                headers: ["Content-Type": "application/json"],
                body: body
            )
        )
        let response = try await performHTTPExchange(
            requestBytes: reqData,
            endpoint: endpoint,
            queue: queue,
            timeoutSeconds: timeoutSeconds
        )
        guard (200..<300).contains(response.statusCode) else {
            throw TVHandoffError.badResponse(response.statusCode, String(data: response.body, encoding: .utf8))
        }
        return try JSONDecoder().decode(TVHandoffAck.self, from: response.body)
    }

    private static func performHTTPExchange(
        requestBytes: Data,
        endpoint: NWEndpoint,
        queue: DispatchQueue,
        timeoutSeconds: TimeInterval
    ) async throws -> TVHandoffHTTP.Response {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let params = NWParameters(tls: nil, tcp: tcp)
        let connection = NWConnection(to: endpoint, using: params)

        return try await withCheckedThrowingContinuation { continuation in
            let gate = HandoffContinuationGate<TVHandoffHTTP.Response>(continuation)
            let client = TVHandoffClientExchange(
                connection: connection,
                requestBytes: requestBytes,
                queue: queue,
                timeoutSeconds: timeoutSeconds,
                gate: gate
            )
            client.start()
        }
    }

    // MARK: - Bonjour Results Processing

    private func handleBrowseResults(_ results: Set<NWBrowser.Result>) {
        var nextEndpoints: [String: NWEndpoint] = [:]
        var nextPeersByID: [String: TVHandoffPeer] = [:]

        for result in results {
            let serviceName: String
            switch result.endpoint {
            case .service(let name, _, _, _):
                serviceName = name
            default:
                serviceName = result.endpoint.debugDescription
            }

            var txtDict: [String: String] = [:]
            if case .bonjour(let record) = result.metadata {
                txtDict = record.dictionary
            }

            let peer = TVHandoffTXTRecord.decode(serviceName: serviceName, dictionary: txtDict)
            nextEndpoints[peer.id] = result.endpoint
            nextPeersByID[peer.id] = peer
        }

        let sorted = nextPeersByID.values.sorted { lhs, rhs in
            let cmp = lhs.deviceName.localizedCaseInsensitiveCompare(rhs.deviceName)
            if cmp != .orderedSame { return cmp == .orderedAscending }
            return lhs.id < rhs.id
        }

        endpointsByID = nextEndpoints
        peers = sorted
        publishPeers()
    }

    private func handleBrowserFailed(_ failed: NWBrowser) {
        guard browser === failed else { return }
        stopBrowsing()
    }

    private func removePeerSubscriber(_ id: UUID) {
        peerContinuations.removeValue(forKey: id)
    }

    private func publishPeers() {
        guard peers != lastPublishedPeers else { return }
        lastPublishedPeers = peers
        for cont in peerContinuations.values {
            cont.yield(peers)
        }
    }
}

// MARK: - One-Shot TCP Client Exchange

private final class TVHandoffClientExchange: @unchecked Sendable {
    private let connection: NWConnection
    private let requestBytes: Data
    private let queue: DispatchQueue
    private let timeoutSeconds: TimeInterval
    private let gate: HandoffContinuationGate<TVHandoffHTTP.Response>

    private var buffer = Data()
    private var finished = false
    private var timeoutItem: DispatchWorkItem?
    private var selfRetain: TVHandoffClientExchange?

    init(
        connection: NWConnection,
        requestBytes: Data,
        queue: DispatchQueue,
        timeoutSeconds: TimeInterval,
        gate: HandoffContinuationGate<TVHandoffHTTP.Response>
    ) {
        self.connection = connection
        self.requestBytes = requestBytes
        self.queue = queue
        self.timeoutSeconds = timeoutSeconds
        self.gate = gate
    }

    func start() {
        selfRetain = self
        queue.async { [self] in
            let item = DispatchWorkItem { [weak self] in
                self?.fail(TVHandoffError.timeout)
            }
            self.timeoutItem = item
            self.queue.asyncAfter(deadline: .now() + self.timeoutSeconds, execute: item)

            self.connection.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    self.sendRequest()
                case .waiting(let error):
                    // Fail fast if local network is denied or host unreachable rather than hanging forever.
                    if case .posix(let code) = error, code == .ECONNREFUSED || code == .EHOSTUNREACH || code == .ENETUNREACH {
                        self.fail(TVHandoffError.connectionFailed(error.localizedDescription))
                    }
                case .failed(let error):
                    self.fail(TVHandoffError.connectionFailed(error.localizedDescription))
                case .cancelled:
                    self.fail(TVHandoffError.connectionFailed("Connection cancelled"))
                default:
                    break
                }
            }
            self.connection.start(queue: self.queue)
        }
    }

    private func sendRequest() {
        connection.send(content: requestBytes, completion: .contentProcessed { [weak self] error in
            guard let self else { return }
            if let error {
                self.fail(TVHandoffError.connectionFailed(error.localizedDescription))
                return
            }
            self.receiveNext()
        })
    }

    private func receiveNext() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8_192) { [weak self] data, _, isComplete, error in
            guard let self, !self.finished else { return }
            if let data, !data.isEmpty {
                self.buffer.append(data)
            }
            switch TVHandoffHTTP.parseResponse(self.buffer, connectionClosed: isComplete || error != nil) {
            case .complete(let response):
                self.succeed(response)
            case .invalid(let reason):
                self.fail(TVHandoffError.connectionFailed(reason))
            case .incomplete:
                if let error {
                    self.fail(TVHandoffError.connectionFailed(error.localizedDescription))
                } else if isComplete {
                    self.fail(TVHandoffError.connectionFailed("Connection closed before response completed"))
                } else {
                    self.receiveNext()
                }
            }
        }
    }

    private func succeed(_ response: TVHandoffHTTP.Response) {
        guard !finished else { return }
        finished = true
        timeoutItem?.cancel()
        timeoutItem = nil
        connection.stateUpdateHandler = nil
        connection.cancel()
        selfRetain = nil
        gate.resume(returning: response)
    }

    private func fail(_ error: Error) {
        guard !finished else { return }
        finished = true
        timeoutItem?.cancel()
        timeoutItem = nil
        connection.stateUpdateHandler = nil
        connection.cancel()
        selfRetain = nil
        gate.resume(throwing: error)
    }
}
