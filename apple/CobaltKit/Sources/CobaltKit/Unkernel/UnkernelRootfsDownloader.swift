import CryptoKit
import Foundation
import Synchronization

// MARK: - Rootfs Manifest & Download Models

/// Remote rootfs image manifest returned by `GET /unkernel/manifest`.
public struct UnkernelRootfsManifest: Sendable, Equatable, Codable {
    public var version: String
    public var updatedAt: String?
    public var images: [UnkernelRemoteImage]

    public init(
        version: String,
        updatedAt: String? = nil,
        images: [UnkernelRemoteImage] = []
    ) {
        self.version = version
        self.updatedAt = updatedAt
        self.images = images
    }
}

/// Metadata for a single downloadable `.erofs` rootfs image published in R2.
public struct UnkernelRemoteImage: Sendable, Equatable, Codable, Identifiable {
    public var name: String
    public var profile: UnkernelProfile
    public var bytes: Int64
    public var sha256: String
    public var url: String
    public var includesAgent: Bool
    public var agentCli: String?

    public var id: String { name }

    public init(
        name: String,
        profile: UnkernelProfile,
        bytes: Int64,
        sha256: String,
        url: String,
        includesAgent: Bool = false,
        agentCli: String? = nil
    ) {
        self.name = name
        self.profile = profile
        self.bytes = bytes
        self.sha256 = sha256
        self.url = url
        self.includesAgent = includesAgent
        self.agentCli = agentCli
    }

    private enum CodingKeys: String, CodingKey {
        case name
        case profile
        case bytes
        case sha256
        case url
        case includesAgent
        case agentCli
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.name = try container.decode(String.self, forKey: .name)
        self.profile = try container.decode(UnkernelProfile.self, forKey: .profile)
        self.bytes = try container.decode(Int64.self, forKey: .bytes)
        self.sha256 = try container.decode(String.self, forKey: .sha256)
        self.url = try container.decode(String.self, forKey: .url)
        self.includesAgent = try container.decodeIfPresent(Bool.self, forKey: .includesAgent) ?? false
        self.agentCli = try container.decodeIfPresent(String.self, forKey: .agentCli)
    }
}

/// On-disk installed `.erofs` image entry with optional verified SHA-256 sidecar.
public struct UnkernelInstalledImage: Sendable, Equatable, Identifiable, Codable {
    public let name: String
    public let bytes: Int64
    public let sha256: String?

    public var id: String { name }

    public init(name: String, bytes: Int64, sha256: String? = nil) {
        self.name = name
        self.bytes = bytes
        self.sha256 = sha256
    }
}

/// Lifecycle phase of rootfs manifest checks and `.erofs` image downloads.
public enum UnkernelDownloadPhase: String, Sendable, Equatable, Codable {
    case idle
    case checking
    case downloading
    case verifying
    case installing
    case completed
    case failed
}

/// Immutable, equality-gated download and update status surfaced by `UnkernelStore`.
public struct UnkernelDownloadState: Sendable, Equatable {
    public var phase: UnkernelDownloadPhase
    public var imageName: String?
    public var bytesReceived: Int64
    public var totalBytes: Int64
    public var error: String?
    public var availableUpdateVersion: String?
    public var remoteManifest: UnkernelRootfsManifest?

    public static let idle = UnkernelDownloadState()

    public init(
        phase: UnkernelDownloadPhase = .idle,
        imageName: String? = nil,
        bytesReceived: Int64 = 0,
        totalBytes: Int64 = 0,
        error: String? = nil,
        availableUpdateVersion: String? = nil,
        remoteManifest: UnkernelRootfsManifest? = nil
    ) {
        self.phase = phase
        self.imageName = imageName
        self.bytesReceived = bytesReceived
        self.totalBytes = totalBytes
        self.error = error
        self.availableUpdateVersion = availableUpdateVersion
        self.remoteManifest = remoteManifest
    }

    /// Fractional download progress in `[0, 1]`.
    public var progress: Double {
        guard totalBytes > 0 else { return 0 }
        return min(1, max(0, Double(bytesReceived) / Double(totalBytes)))
    }

    /// True while a manifest check, transfer, verification, or install is actively in flight.
    public var isActive: Bool {
        switch phase {
        case .checking, .downloading, .verifying, .installing:
            return true
        case .idle, .completed, .failed:
            return false
        }
    }
}

/// Typed errors thrown by `UnkernelRootfsDownloader`.
public enum UnkernelDownloadError: Error, LocalizedError, Sendable, Equatable {
    case missingAPIKey
    case invalidURL(String)
    case invalidImageName(String)
    case httpError(status: Int, message: String?)
    case invalidManifest(String)
    case imageNotFoundInManifest(UnkernelProfile)
    case checksumMismatch(expected: String, actual: String)
    case cancelled

    public var errorDescription: String? {
        switch self {
        case .missingAPIKey:
            "API key is required to download Unkernel rootfs images."
        case let .invalidURL(raw):
            "Invalid Unkernel asset URL: \(raw)"
        case let .invalidImageName(name):
            "Invalid Unkernel image filename: \(name)"
        case let .httpError(status, message):
            if let message, !message.isEmpty {
                "Rootfs download failed (HTTP \(status)): \(message)"
            } else {
                "Rootfs download failed (HTTP \(status))."
            }
        case let .invalidManifest(reason):
            "Invalid Unkernel rootfs manifest: \(reason)"
        case let .imageNotFoundInManifest(profile):
            "No rootfs image for '\(profile.rawValue)' profile in remote manifest."
        case let .checksumMismatch(expected, actual):
            "Downloaded rootfs SHA-256 mismatch (expected \(expected.prefix(12))…, got \(actual.prefix(12))…)."
        case .cancelled:
            "Rootfs download was cancelled."
        }
    }
}

// MARK: - Injectable Streaming Transport

/// Streaming HTTP response returned by `UnkernelDownloadTransport`.
public struct UnkernelDownloadStreamResponse: Sendable {
    public let statusCode: Int
    public let headers: [String: String]
    public let body: AsyncThrowingStream<Data, Error>

    public init(
        statusCode: Int,
        headers: [String: String] = [:],
        body: AsyncThrowingStream<Data, Error>
    ) {
        self.statusCode = statusCode
        self.headers = headers
        self.body = body
    }

    /// Case-insensitive header lookup.
    public func header(_ name: String) -> String? {
        let needle = name.lowercased()
        for (key, value) in headers where key.lowercased() == needle {
            return value
        }
        return nil
    }
}

/// Injectable network transport for `UnkernelRootfsDownloader` (enables deterministic unit tests without sockets).
public protocol UnkernelDownloadTransport: Sendable {
    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse)
    func stream(for request: URLRequest) async throws -> UnkernelDownloadStreamResponse
}

/// Production `URLSession`-backed streaming transport delivering raw HTTP chunks directly off-main.
public final class URLSessionUnkernelDownloadTransport: UnkernelDownloadTransport, Sendable {
    /// Dedicated ephemeral session with caching and cookies disabled so multi-hundred-MiB `.erofs`
    /// streams never inflate `URLCache` memory or disk footprints.
    public static let defaultSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        return URLSession(configuration: config)
    }()

    private let session: URLSession

    public init(session: URLSession = URLSessionUnkernelDownloadTransport.defaultSession) {
        self.session = session
    }

    public func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw UnkernelDownloadError.httpError(status: 0, message: "Non-HTTP response")
        }
        return (data, http)
    }

    private final class StreamCancelOnDrop: Sendable {
        private let onDrop: @Sendable () -> Void
        init(_ onDrop: @escaping @Sendable () -> Void) { self.onDrop = onDrop }
        deinit { onDrop() }
    }

    public func stream(for request: URLRequest) async throws -> UnkernelDownloadStreamResponse {
        let delegate = StreamTaskDelegate()
        let task = session.dataTask(with: request)
        task.delegate = delegate

        let dropGuard = StreamCancelOnDrop {
            delegate.cancelFromConsumer()
        }
        let bodyStream = AsyncThrowingStream<Data, Error>(unfolding: {
            _ = dropGuard
            return try await delegate.nextChunk()
        })

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (headerCont: CheckedContinuation<UnkernelDownloadStreamResponse, Error>) in
                delegate.begin(headerContinuation: headerCont, bodyStream: bodyStream, dataTask: task)
                task.resume()
            }
        } onCancel: {
            delegate.cancelFromConsumer()
        }
    }

    private final class StreamTaskDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private static let highWaterBytes = 4 * 1024 * 1024
        private static let lowWaterBytes = 1 * 1024 * 1024

        private struct State {
            var headerContinuation: CheckedContinuation<UnkernelDownloadStreamResponse, Error>?
            var bodyStream: AsyncThrowingStream<Data, Error>?
            var dataTask: URLSessionDataTask?
            var queue: [Data] = []
            var headIndex = 0
            var bufferedBytes = 0
            var suspended = false
            var consumerContinuation: CheckedContinuation<Data?, Error>?
            var completed = false
            var completionError: Error?
            var terminated = false
        }

        private let state = Mutex<State>(State())

        func begin(
            headerContinuation: CheckedContinuation<UnkernelDownloadStreamResponse, Error>,
            bodyStream: AsyncThrowingStream<Data, Error>,
            dataTask: URLSessionDataTask
        ) {
            let alreadyTerminated = state.withLock { s -> Bool in
                if s.terminated {
                    return true
                }
                s.headerContinuation = headerContinuation
                s.bodyStream = bodyStream
                s.dataTask = dataTask
                return false
            }
            if alreadyTerminated {
                headerContinuation.resume(throwing: CancellationError())
                dataTask.cancel()
            }
        }

        func nextChunk() async throws -> Data? {
            enum Step {
                case data(Data)
                case end(Error?)
                case wait
            }

            func popOrCheck(_ s: inout State) -> Step {
                if s.terminated {
                    return .end(CancellationError())
                }
                if s.headIndex < s.queue.count {
                    let chunk = s.queue[s.headIndex]
                    s.queue[s.headIndex] = Data()
                    s.headIndex += 1
                    if s.headIndex == s.queue.count {
                        s.queue.removeAll(keepingCapacity: true)
                        s.headIndex = 0
                    } else if s.headIndex >= 64, s.headIndex * 2 >= s.queue.count {
                        s.queue.removeFirst(s.headIndex)
                        s.headIndex = 0
                    }
                    s.bufferedBytes -= chunk.count
                    if s.suspended, !s.completed, !s.terminated, s.bufferedBytes <= Self.lowWaterBytes {
                        s.suspended = false
                        // Resume under the lock so it cannot overtake a concurrent `dataTask.suspend()`.
                        s.dataTask?.resume()
                    }
                    return .data(chunk)
                }
                if s.completed {
                    return .end(s.completionError)
                }
                return .wait
            }

            return try await withTaskCancellationHandler {
                switch state.withLock({ popOrCheck(&$0) }) {
                case let .data(chunk):
                    return chunk
                case let .end(err):
                    if let err { throw err }
                    return nil
                case .wait:
                    break
                }

                return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Data?, Error>) in
                    let step = state.withLock { s -> Step in
                        let immediate = popOrCheck(&s)
                        if case .wait = immediate {
                            s.consumerContinuation = cont
                        }
                        return immediate
                    }
                    switch step {
                    case let .data(chunk):
                        cont.resume(returning: chunk)
                    case let .end(err):
                        if let err {
                            cont.resume(throwing: err)
                        } else {
                            cont.resume(returning: nil)
                        }
                    case .wait:
                        break
                    }
                }
            } onCancel: {
                self.cancelFromConsumer()
            }
        }

        func cancelFromConsumer() {
            let (pendingHeader, consumer, taskToCancel): (
                CheckedContinuation<UnkernelDownloadStreamResponse, Error>?,
                CheckedContinuation<Data?, Error>?,
                URLSessionDataTask?
            ) = state.withLock { s in
                let alreadyDone = s.terminated || s.completed
                s.terminated = true
                let wasSusp = s.suspended
                s.suspended = false
                s.queue.removeAll(keepingCapacity: false)
                s.headIndex = 0
                s.bufferedBytes = 0
                let h = s.headerContinuation
                s.headerContinuation = nil
                s.bodyStream = nil
                let c = s.consumerContinuation
                s.consumerContinuation = nil
                let t = alreadyDone ? nil : s.dataTask
                s.dataTask = nil
                if let t, wasSusp {
                    t.resume()
                }
                return (h, c, t)
            }
            pendingHeader?.resume(throwing: CancellationError())
            consumer?.resume(throwing: CancellationError())
            taskToCancel?.cancel()
        }

        func urlSession(
            _ session: URLSession,
            dataTask: URLSessionDataTask,
            didReceive response: URLResponse,
            completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
        ) {
            _ = (session, dataTask)
            guard let http = response as? HTTPURLResponse else {
                let (cont, consumer): (
                    CheckedContinuation<UnkernelDownloadStreamResponse, Error>?,
                    CheckedContinuation<Data?, Error>?
                ) = state.withLock { s in
                    let h = s.headerContinuation
                    let c = s.consumerContinuation
                    s.headerContinuation = nil
                    s.bodyStream = nil
                    s.consumerContinuation = nil
                    s.completed = true
                    s.suspended = false
                    s.dataTask = nil
                    return (h, c)
                }
                cont?.resume(throwing: UnkernelDownloadError.httpError(status: 0, message: "Non-HTTP response"))
                consumer?.resume(returning: nil)
                completionHandler(.cancel)
                return
            }

            var headers: [String: String] = [:]
            for (k, v) in http.allHeaderFields {
                if let ks = k as? String {
                    headers[ks.lowercased()] = String(describing: v)
                }
            }

            let (cont, stream, terminated): (
                CheckedContinuation<UnkernelDownloadStreamResponse, Error>?,
                AsyncThrowingStream<Data, Error>?,
                Bool
            ) = state.withLock { s in
                let c = s.headerContinuation
                let b = s.bodyStream
                s.headerContinuation = nil
                s.bodyStream = nil
                return (c, b, s.terminated)
            }

            if terminated {
                cont?.resume(throwing: CancellationError())
                completionHandler(.cancel)
                return
            }

            if let cont, let stream {
                cont.resume(returning: UnkernelDownloadStreamResponse(
                    statusCode: http.statusCode,
                    headers: headers,
                    body: stream
                ))
            }
            completionHandler(.allow)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            _ = session
            guard !data.isEmpty else { return }
            let consumer: CheckedContinuation<Data?, Error>? = state.withLock { s in
                guard !s.terminated, !s.completed else { return nil }
                if let cont = s.consumerContinuation {
                    s.consumerContinuation = nil
                    return cont
                }
                s.queue.append(data)
                s.bufferedBytes += data.count
                if !s.suspended, s.bufferedBytes >= Self.highWaterBytes {
                    s.suspended = true
                    // Suspend under the lock so a concurrent `nextChunk()` cannot resume before suspend executes.
                    dataTask.suspend()
                }
                return nil
            }
            consumer?.resume(returning: data)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            _ = (session, task)
            // Never mutate `task.delegate` after `task.resume()` — CFNetwork throws
            // `NSGenericException: "Cannot set task delegate after resumption"` and releases
            // the task delegate automatically once completion finishes.
            let mappedError: Error? = error.map { err in
                if let urlErr = err as? URLError, urlErr.code == .cancelled {
                    return CancellationError()
                }
                return err
            }
            let (pendingHeader, consumer): (
                CheckedContinuation<UnkernelDownloadStreamResponse, Error>?,
                CheckedContinuation<Data?, Error>?
            ) = state.withLock { s in
                s.completed = true
                s.suspended = false
                s.dataTask = nil
                if s.completionError == nil {
                    s.completionError = mappedError
                }
                let h = s.headerContinuation
                s.headerContinuation = nil
                s.bodyStream = nil
                let c = s.consumerContinuation
                s.consumerContinuation = nil
                return (h, c)
            }

            if let pendingHeader {
                if let mappedError {
                    pendingHeader.resume(throwing: mappedError)
                } else {
                    pendingHeader.resume(throwing: UnkernelDownloadError.httpError(status: 0, message: "Empty response"))
                }
            }
            if let consumer {
                if let mappedError {
                    consumer.resume(throwing: mappedError)
                } else {
                    consumer.resume(returning: nil)
                }
            }
        }
    }
}

// MARK: - UnkernelRootfsDownloader

/// Off-main actor managing authenticated R2 `.erofs` rootfs manifest fetches, `Range`-resumable streaming
/// downloads, streaming `CryptoKit.SHA256` verification, backup-excluded atomic installation, and update detection.
///
/// Strictly complies with `apple/ARCHITECTURE.md` Rules 1, 2, and 7.
public actor UnkernelRootfsDownloader {
    /// Minimum byte delta between throttled progress callbacks (256 KiB).
    private static let progressByteThreshold: Int64 = 256 * 1024
    /// Minimum time delta between throttled progress callbacks (150 ms).
    private static let progressTimeThreshold: Duration = .milliseconds(150)
    /// Streaming read chunk size during SHA-256 verification (256 KiB).
    private static let hashChunkBytes = 256 * 1024

    private let transport: any UnkernelDownloadTransport
    private let analyticsHeaders: @Sendable () -> [(String, String)]
    private var cachedManifests: [String: (etag: String, manifest: UnkernelRootfsManifest)] = [:]

    public init(
        transport: any UnkernelDownloadTransport,
        analyticsHeaders: @escaping @Sendable () -> [(String, String)] = { AnalyticsContext.headers() }
    ) {
        self.transport = transport
        self.analyticsHeaders = analyticsHeaders
    }

    public init(
        session: URLSession = URLSessionUnkernelDownloadTransport.defaultSession,
        analyticsHeaders: @escaping @Sendable () -> [(String, String)] = { AnalyticsContext.headers() }
    ) {
        self.transport = URLSessionUnkernelDownloadTransport(session: session)
        self.analyticsHeaders = analyticsHeaders
    }

    // MARK: - Manifest Fetch

    /// Fetches `GET /unkernel/manifest` using `Authorization: Api-Key <apiKey>`.
    public func fetchManifest(
        apiBaseURL: URL,
        apiKey: String
    ) async throws -> UnkernelRootfsManifest {
        MainThreadGuard.assertOffMain()
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else {
            throw UnkernelDownloadError.missingAPIKey
        }

        let url = try Self.resolveURL(pathOrURL: "/unkernel/manifest", apiBaseURL: apiBaseURL)
        let cacheKey = url.absoluteString
        var request = URLRequest(url: url, timeoutInterval: 30)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        Self.applyAuthHeaderIfSameOrigin(request: &request, apiBaseURL: apiBaseURL, apiKey: trimmedKey)
        Self.applyAnalyticsHeadersIfSameOrigin(request: &request, apiBaseURL: apiBaseURL, headers: analyticsHeaders())
        if let cached = cachedManifests[cacheKey] {
            request.setValue(cached.etag, forHTTPHeaderField: "If-None-Match")
        }

        return try await EngineClock.measure("unkernel.manifest") {
            let (data, http) = try await self.transport.data(for: request)
            if http.statusCode == 304, let cached = self.cachedManifests[cacheKey] {
                return cached.manifest
            }
            guard (200..<300).contains(http.statusCode) else {
                let msg = String(data: data.prefix(256), encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
                throw UnkernelDownloadError.httpError(status: http.statusCode, message: msg)
            }
            let manifest: UnkernelRootfsManifest
            do {
                manifest = try CobaltJSON.decoder().decode(UnkernelRootfsManifest.self, from: data)
            } catch {
                throw UnkernelDownloadError.invalidManifest(error.localizedDescription)
            }
            if let etag = http.value(forHTTPHeaderField: "ETag")?.trimmingCharacters(in: .whitespacesAndNewlines),
               !etag.isEmpty
            {
                self.cachedManifests[cacheKey] = (etag: etag, manifest: manifest)
            }
            return manifest
        }
    }

    // MARK: - Resumable Streaming Download + SHA-256 Verification + Atomic Install

    /// Streams `image` from R2 into `<destinationDir>/<image.name>.part` (resuming via `Range` when a partial file
    /// already exists), verifies its streaming `CryptoKit.SHA256`, sets `isExcludedFromBackup = true`, and atomically
    /// installs `<destinationDir>/<image.name>` alongside a `<image.name>.sha256` sidecar.
    ///
    /// On task cancellation, `.part` is intentionally preserved on disk so the next attempt resumes seamlessly.
    @discardableResult
    public func downloadImage(
        _ image: UnkernelRemoteImage,
        apiBaseURL: URL,
        apiKey: String,
        destinationDir: URL,
        onProgress: @Sendable (UnkernelDownloadState) -> Void
    ) async throws -> URL {
        MainThreadGuard.assertOffMain()
        let startedAt = ContinuousClock.now
        var resumed = false
        var shaVerified = false
        var bytesTransferred: Int64 = 0
        var finalBytes: Int64 = 0

        func emitOutcome(_ outcome: String, error: (any Error)? = nil) {
            let ms = UnkernelTelemetry.elapsedMs(since: startedAt)
            var values: [String: TelemetryValue] = [
                "outcome": .string(outcome),
                "ok": .bool(outcome == "downloaded"),
                "profile": .string(image.profile.rawValue),
                "resumed": .bool(resumed),
                "bytes": .bytes(finalBytes),
                "bytes_transferred": .bytes(bytesTransferred),
                "ms": .int(ms),
                "sha_verified": .bool(shaVerified),
            ]
            if ms > 0, bytesTransferred > 0 {
                let raw = (Double(bytesTransferred) * 8.0) / (Double(ms) * 1_000.0)
                let mbps = (raw * 100.0).rounded() / 100.0
                values["mbps"] = .double(mbps)
            }
            if let error {
                values["error_code"] = .string(UnkernelTelemetry.errorCode(error))
            }
            UnkernelTelemetry.capture("unkernel_rootfs_download", values)
        }

        do {
            try Self.validateImageName(image.name)

            let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedKey.isEmpty else {
                throw UnkernelDownloadError.missingAPIKey
            }

            let expectedSha = image.sha256.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let downloadURL = try Self.resolveImageURL(image: image, apiBaseURL: apiBaseURL)

            let fm = FileManager.default
            try fm.createDirectory(at: destinationDir, withIntermediateDirectories: true)

            let partURL = destinationDir.appendingPathComponent("\(image.name).part")
            let partETagURL = Self.partETagURL(forPartAt: partURL)
            let destURL = destinationDir.appendingPathComponent(image.name)
            let sidecarURL = Self.sha256SidecarURL(forImageAt: destURL)

            let installedURL = try await EngineClock.measure("unkernel.download") {
                var existingSize = Self.fileSize(at: partURL)
                var totalBytes = image.bytes

                // If an existing `.part` is larger than expected, discard it and start fresh.
                if totalBytes > 0, existingSize > totalBytes {
                    try? fm.removeItem(at: partURL)
                    try? fm.removeItem(at: partETagURL)
                    existingSize = 0
                }

                resumed = existingSize > 0

                // If `.part` already reached the exact expected byte length, verify directly before re-fetching.
                var needsDownload = true
                var preverifiedSha: String?
                if totalBytes > 0, existingSize == totalBytes {
                    onProgress(UnkernelDownloadState(
                        phase: .verifying,
                        imageName: image.name,
                        bytesReceived: existingSize,
                        totalBytes: totalBytes
                    ))
                    let actual = try EngineClock.measure("unkernel.rootfs_verify") {
                        try Self.streamingSHA256Hex(ofFileAt: partURL)
                    }
                    if actual == expectedSha {
                        needsDownload = false
                        preverifiedSha = actual
                        shaVerified = true
                    } else {
                        try? fm.removeItem(at: partURL)
                        try? fm.removeItem(at: partETagURL)
                        existingSize = 0
                        resumed = false
                    }
                }

                var bytesReceived = existingSize
                finalBytes = bytesReceived

                if needsDownload {
                    try Task.checkCancellation()

                    var request = URLRequest(url: downloadURL, timeoutInterval: 300)
                    request.httpMethod = "GET"
                    request.setValue("application/octet-stream", forHTTPHeaderField: "Accept")
                    Self.applyAuthHeaderIfSameOrigin(request: &request, apiBaseURL: apiBaseURL, apiKey: trimmedKey)
                    Self.applyAnalyticsHeadersIfSameOrigin(request: &request, apiBaseURL: apiBaseURL, headers: self.analyticsHeaders())
                    if existingSize > 0 {
                        request.setValue("bytes=\(existingSize)-", forHTTPHeaderField: "Range")
                        if let savedETag = Self.readPartETag(forPartAt: partURL) {
                            request.setValue(savedETag, forHTTPHeaderField: "If-Range")
                        }
                    }

                    onProgress(UnkernelDownloadState(
                        phase: .downloading,
                        imageName: image.name,
                        bytesReceived: bytesReceived,
                        totalBytes: totalBytes
                    ))

                    let streamResponse = try await self.transport.stream(for: request)
                    let status = streamResponse.statusCode

                    if existingSize > 0, status == 416 {
                        // Server reports range unsatisfiable — drop stale partial and fail cleanly.
                        try? fm.removeItem(at: partURL)
                        try? fm.removeItem(at: partETagURL)
                        throw UnkernelDownloadError.httpError(status: status, message: "Range not satisfiable")
                    }

                    guard status == 200 || status == 206 else {
                        throw UnkernelDownloadError.httpError(status: status, message: nil)
                    }

                    // Persist strong ETag for future `If-Range` validation, or clear stale ETag on full 200 without strong ETag.
                    if let strongETag = Self.strongETag(from: streamResponse.header("etag")) {
                        Self.writePartETag(strongETag, forPartAt: partURL)
                    } else if status == 200 {
                        try? fm.removeItem(at: partETagURL)
                    }

                    // Determine whether we append (206) or restart from byte 0 (200).
                    let resuming = (existingSize > 0 && status == 206)
                    resumed = resuming
                    if !fm.fileExists(atPath: partURL.path) {
                        fm.createFile(atPath: partURL.path, contents: nil)
                    }

                    // Exclude `.part` from backups as early as possible.
                    Self.excludeFromBackup(partURL)

                    let writer = try FileHandle(forWritingTo: partURL)
                    defer { try? writer.close() }

                    if resuming {
                        try writer.seekToEnd()
                        bytesReceived = existingSize
                    } else {
                        try writer.truncate(atOffset: 0)
                        bytesReceived = 0
                    }
                    finalBytes = bytesReceived

                    if totalBytes <= 0 {
                        if let crTotal = Self.parseTotalBytes(fromContentRange: streamResponse.header("content-range")) {
                            totalBytes = crTotal
                        } else if let cl = streamResponse.header("content-length").flatMap(Int64.init), cl > 0 {
                            totalBytes = bytesReceived + cl
                        }
                    }

                    var lastReportedBytes = bytesReceived
                    var lastReportedTime = ContinuousClock.now

                    for try await chunk in streamResponse.body {
                        try Task.checkCancellation()
                        guard !chunk.isEmpty else { continue }
                        try writer.write(contentsOf: chunk)
                        bytesReceived += Int64(chunk.count)
                        bytesTransferred += Int64(chunk.count)
                        finalBytes = bytesReceived

                        let now = ContinuousClock.now
                        if bytesReceived - lastReportedBytes >= Self.progressByteThreshold
                            || now - lastReportedTime >= Self.progressTimeThreshold
                        {
                            lastReportedBytes = bytesReceived
                            lastReportedTime = now
                            onProgress(UnkernelDownloadState(
                                phase: .downloading,
                                imageName: image.name,
                                bytesReceived: bytesReceived,
                                totalBytes: max(totalBytes, bytesReceived)
                            ))
                        }
                    }

                    try writer.synchronize()

                    if bytesReceived != lastReportedBytes {
                        onProgress(UnkernelDownloadState(
                            phase: .downloading,
                            imageName: image.name,
                            bytesReceived: bytesReceived,
                            totalBytes: max(totalBytes, bytesReceived)
                        ))
                    }
                }

                try Task.checkCancellation()

                let finalTotal = max(totalBytes, bytesReceived)
                let actualSha: String
                if let preverifiedSha {
                    actualSha = preverifiedSha
                    shaVerified = true
                } else {
                    onProgress(UnkernelDownloadState(
                        phase: .verifying,
                        imageName: image.name,
                        bytesReceived: bytesReceived,
                        totalBytes: finalTotal
                    ))

                    let computedSha = try EngineClock.measure("unkernel.rootfs_verify") {
                        try Self.streamingSHA256Hex(ofFileAt: partURL)
                    }
                    guard computedSha == expectedSha else {
                        shaVerified = false
                        try? fm.removeItem(at: partURL)
                        try? fm.removeItem(at: partETagURL)
                        let mismatch = UnkernelDownloadError.checksumMismatch(expected: expectedSha, actual: computedSha)
                        onProgress(UnkernelDownloadState(
                            phase: .failed,
                            imageName: image.name,
                            bytesReceived: bytesReceived,
                            totalBytes: finalTotal,
                            error: mismatch.localizedDescription
                        ))
                        throw mismatch
                    }
                    actualSha = computedSha
                    shaVerified = true
                }

                try Task.checkCancellation()

                onProgress(UnkernelDownloadState(
                    phase: .installing,
                    imageName: image.name,
                    bytesReceived: bytesReceived,
                    totalBytes: finalTotal
                ))

                Self.excludeFromBackup(partURL)
                if fm.fileExists(atPath: destURL.path) {
                    _ = try fm.replaceItemAt(destURL, withItemAt: partURL)
                } else {
                    try fm.moveItem(at: partURL, to: destURL)
                }
                try? fm.removeItem(at: partETagURL)
                Self.excludeFromBackup(destURL)

                // Persist verified SHA-256 sidecar atomically for instant update-available detection.
                let sidecarData = Data("\(actualSha)\n".utf8)
                try sidecarData.write(to: sidecarURL, options: [.atomic])
                Self.excludeFromBackup(sidecarURL)

                onProgress(UnkernelDownloadState(
                    phase: .completed,
                    imageName: image.name,
                    bytesReceived: bytesReceived,
                    totalBytes: finalTotal
                ))

                return destURL
            }

            emitOutcome("downloaded")
            return installedURL
        } catch is CancellationError {
            emitOutcome("cancelled")
            throw CancellationError()
        } catch UnkernelDownloadError.cancelled {
            emitOutcome("cancelled")
            throw UnkernelDownloadError.cancelled
        } catch {
            emitOutcome("failed", error: error)
            throw error
        }
    }

    // MARK: - Sidecar & Update Detection Helpers

    /// Sidecar file URL storing the strong `ETag` associated with an in-progress `.part` file for `If-Range`.
    public nonisolated static func partETagURL(forPartAt partURL: URL) -> URL {
        partURL.deletingLastPathComponent().appendingPathComponent("\(partURL.lastPathComponent).etag")
    }

    private nonisolated static func strongETag(from raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              !trimmed.hasPrefix("W/"),
              !trimmed.hasPrefix("w/")
        else {
            return nil
        }
        return trimmed
    }

    private nonisolated static func readPartETag(forPartAt partURL: URL) -> String? {
        let url = partETagURL(forPartAt: partURL)
        guard let raw = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        return strongETag(from: raw)
    }

    private nonisolated static func writePartETag(_ etag: String, forPartAt partURL: URL) {
        let url = partETagURL(forPartAt: partURL)
        try? Data("\(etag)\n".utf8).write(to: url, options: [.atomic])
        excludeFromBackup(url)
    }

    /// Sidecar file URL storing the verified lowercase SHA-256 hex string for an installed `.erofs` image.
    public nonisolated static func sha256SidecarURL(forImageAt imageURL: URL) -> URL {
        imageURL.deletingLastPathComponent().appendingPathComponent("\(imageURL.lastPathComponent).sha256")
    }

    /// Reads the stored lowercase SHA-256 sidecar next to an installed `.erofs` file, if present.
    public nonisolated static func readSidecarSHA256(forImageAt imageURL: URL) -> String? {
        let sidecar = sha256SidecarURL(forImageAt: imageURL)
        guard let raw = try? String(contentsOf: sidecar, encoding: .utf8) else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Computes a streaming lowercase hex SHA-256 digest over a file without loading it into memory.
    public nonisolated static func streamingSHA256Hex(ofFileAt fileURL: URL) throws -> String {
        let reader = try FileHandle(forReadingFrom: fileURL)
        defer { try? reader.close() }

        var hasher = SHA256()
        while true {
            try Task.checkCancellation()
            guard let chunk = try reader.read(upToCount: hashChunkBytes), !chunk.isEmpty else {
                break
            }
            hasher.update(data: chunk)
        }
        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Compares a remote manifest against installed `.erofs` images and returns `manifest.version` when an installed
    /// image has a newer remote SHA-256 (or differing size when no sidecar exists), or `nil` when up to date / not installed.
    public nonisolated static func availableUpdateVersion(
        manifest: UnkernelRootfsManifest,
        installedImages: [UnkernelInstalledImage],
        preferredProfile: UnkernelProfile
    ) -> String? {
        let installedByName = Dictionary(uniqueKeysWithValues: installedImages.map { ($0.name, $0) })

        if let preferredRemote = manifest.images.first(where: { $0.profile == preferredProfile })
            ?? manifest.images.first(where: { $0.name == preferredProfile.defaultImageName }),
           let installed = installedByName[preferredRemote.name]
        {
            return Self.imageNeedsUpdate(installed: installed, remote: preferredRemote) ? manifest.version : nil
        }

        for remote in manifest.images {
            if let installed = installedByName[remote.name],
               Self.imageNeedsUpdate(installed: installed, remote: remote)
            {
                return manifest.version
            }
        }
        return nil
    }

    private nonisolated static func imageNeedsUpdate(
        installed: UnkernelInstalledImage,
        remote: UnkernelRemoteImage
    ) -> Bool {
        let remoteSha = remote.sha256.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let localSha = installed.sha256?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           !localSha.isEmpty,
           !remoteSha.isEmpty
        {
            return localSha != remoteSha
        }
        if remote.bytes > 0 {
            return installed.bytes != remote.bytes
        }
        return false
    }

    // MARK: - Private Utilities

    private static func validateImageName(_ name: String) throws {
        guard !name.isEmpty,
              !name.contains("/"),
              !name.contains("\\"),
              !name.contains("\0"),
              !name.contains(".."),
              name.lowercased().hasSuffix(".erofs")
        else {
            throw UnkernelDownloadError.invalidImageName(name)
        }
    }

    private static func resolveURL(pathOrURL: String, apiBaseURL: URL) throws -> URL {
        let trimmed = pathOrURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.lowercased().hasPrefix("https://") || trimmed.lowercased().hasPrefix("http://") {
            guard let absolute = URL(string: trimmed) else {
                throw UnkernelDownloadError.invalidURL(trimmed)
            }
            return absolute
        }
        guard var comps = URLComponents(url: apiBaseURL, resolvingAgainstBaseURL: false) else {
            throw UnkernelDownloadError.invalidURL(apiBaseURL.absoluteString)
        }
        let basePath = comps.path.hasSuffix("/") ? String(comps.path.dropLast()) : comps.path
        let normalizedPath = trimmed.hasPrefix("/") ? trimmed : "/\(trimmed)"
        // Split query string if present on a relative URL
        if let qIdx = normalizedPath.firstIndex(of: "?") {
            comps.path = basePath + String(normalizedPath[..<qIdx])
            comps.percentEncodedQuery = String(normalizedPath[normalizedPath.index(after: qIdx)...])
        } else {
            comps.path = basePath + normalizedPath
            comps.percentEncodedQuery = nil
        }
        guard let url = comps.url else {
            throw UnkernelDownloadError.invalidURL(trimmed)
        }
        return url
    }

    private static func resolveImageURL(image: UnkernelRemoteImage, apiBaseURL: URL) throws -> URL {
        let raw = image.url.trimmingCharacters(in: .whitespacesAndNewlines)
        if !raw.isEmpty {
            return try resolveURL(pathOrURL: raw, apiBaseURL: apiBaseURL)
        }
        let encoded = image.name.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? image.name
        return try resolveURL(pathOrURL: "/unkernel/assets/\(encoded)", apiBaseURL: apiBaseURL)
    }

    private static func applyAuthHeaderIfSameOrigin(request: inout URLRequest, apiBaseURL: URL, apiKey: String) {
        guard let reqURL = request.url,
              reqURL.host?.lowercased() == apiBaseURL.host?.lowercased(),
              reqURL.port == apiBaseURL.port
        else {
            return
        }
        request.setValue("Api-Key \(apiKey)", forHTTPHeaderField: "Authorization")
    }

    private static func applyAnalyticsHeadersIfSameOrigin(
        request: inout URLRequest,
        apiBaseURL: URL,
        headers: [(String, String)]
    ) {
        guard let reqURL = request.url,
              reqURL.host?.lowercased() == apiBaseURL.host?.lowercased(),
              reqURL.port == apiBaseURL.port
        else {
            return
        }
        for (name, value) in headers {
            request.setValue(value, forHTTPHeaderField: name)
        }
    }

    private static func fileSize(at url: URL) -> Int64 {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let num = attrs[.size] as? NSNumber
        else {
            return 0
        }
        return num.int64Value
    }

    private static func excludeFromBackup(_ url: URL) {
        var mutable = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? mutable.setResourceValues(values)
    }

    private static func parseTotalBytes(fromContentRange header: String?) -> Int64? {
        guard let header, let slash = header.lastIndex(of: "/") else { return nil }
        let tail = header[header.index(after: slash)...].trimmingCharacters(in: .whitespaces)
        return Int64(tail)
    }
}
