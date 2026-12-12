import Foundation
import Synchronization

/// Privacy-safe analytics event bridge for all Unkernel, Terminal, `fx acp`, Local LLM, R2 rootfs,
/// Hybrid Compute, Local MCP, and Kernel Relay subsystems (APP-API-CONTRACT §58).
///
/// `CobaltKit` NEVER imports `PostHog`. The app target (`apple/Cobalt/App/Analytics.swift`) installs
/// `UnkernelTelemetry.emit` while PostHog is active and clears it on opt-out, matching `EngineClock.flush`
/// and `EnergySampler.shared.emit`.
///
/// Privacy & volume invariants:
/// - Zero work when `emit == nil`.
/// - Flat `[String: TelemetryValue]` only (enums, stage names, error codes, counts, sizes, timings, booleans).
/// - Every string value is clipped to `maxStringLength` (120 chars) and scrubbed of `Bearer ...` / `Api-Key ...`
///   substrings before delivery.
/// - Emitted strictly at lifecycle / request / turn boundaries (never per keystroke, PTY chunk, or SSE token).
public enum UnkernelTelemetry {
    /// Maximum character length allowed for any string property value.
    public static let maxStringLength = 120

    private struct EmitState {
        var emit: (@Sendable (String, [String: TelemetryValue]) -> Void)?
        var testObservers: [UUID: @Sendable (String, [String: TelemetryValue]) -> Void] = [:]
    }

    private static let emitSlot = Mutex<EmitState>(EmitState())

    /// Installed by `Cobalt/App/Analytics.swift` when PostHog is active; `nil` when opted out or in tests.
    public static var emit: (@Sendable (String, [String: TelemetryValue]) -> Void)? {
        get { emitSlot.withLock { $0.emit } }
        set { emitSlot.withLock { $0.emit = newValue } }
    }

    /// Whether a telemetry sink is currently installed (`emit != nil`).
    public static var isEnabled: Bool {
        emitSlot.withLock { $0.emit != nil }
    }

    internal static func addTestObserver(
        _ observer: @escaping @Sendable (String, [String: TelemetryValue]) -> Void
    ) -> UUID {
        let id = UUID()
        emitSlot.withLock { $0.testObservers[id] = observer }
        return id
    }

    internal static func removeTestObserver(_ id: UUID) {
        emitSlot.withLock { _ = $0.testObservers.removeValue(forKey: id) }
    }

    /// Emits a privacy-sanitized flat analytics event when `emit` is installed.
    /// Performs zero allocation or sanitization work when `emit == nil`.
    public static func capture(_ event: String, _ values: [String: TelemetryValue] = [:]) {
        let (handler, observers) = emitSlot.withLock { state -> (
            (@Sendable (String, [String: TelemetryValue]) -> Void)?,
            [@Sendable (String, [String: TelemetryValue]) -> Void]
        ) in
            if state.emit == nil && state.testObservers.isEmpty {
                return (nil, [])
            }
            return (state.emit, state.testObservers.isEmpty ? [] : Array(state.testObservers.values))
        }
        guard handler != nil || !observers.isEmpty else { return }
        var sanitized: [String: TelemetryValue] = [:]
        sanitized.reserveCapacity(values.count)
        for (key, value) in values {
            switch value {
            case let .string(raw):
                sanitized[key] = .string(sanitizeString(raw))
            case .int, .double, .bool:
                sanitized[key] = value
            }
        }
        handler?(event, sanitized)
        for observer in observers {
            observer(event, sanitized)
        }
    }

    /// Sanitizes a string property by redacting any `Bearer ...` or `Api-Key ...` credentials and clipping to 120 chars.
    public static func sanitizeString(_ raw: String) -> String {
        let scrubbed = redactCredentials(in: raw)
        if scrubbed.count <= maxStringLength {
            return scrubbed
        }
        return String(scrubbed.prefix(maxStringLength))
    }

    /// Deterministic, PII-free short error code for any Swift `Error`.
    /// NEVER returns raw `localizedDescription` (which may contain file paths, URLs, or hostnames).
    public static func errorCode(_ error: any Error) -> String {
        if error is CancellationError {
            return "cancelled"
        }

        if let unkernelError = error as? UnkernelError {
            switch unkernelError {
            case .unsupported:
                return "unsupported"
            case .imageNotInstalled:
                return "image_not_installed"
            case .notBooted:
                return "not_booted"
            case .throttled:
                return "throttled"
            case .bootFailed:
                return "boot_failed"
            case .timeout:
                return "timeout"
            case .ptyLimitReached:
                return "pty_limit_reached"
            case .ptyNotFound:
                return "pty_not_found"
            case .mcpPaused:
                return "mcp_paused"
            case let .rpcError(code, _):
                let safe = sanitizeIdentifier(code)
                return safe.isEmpty ? "rpc_error" : "rpc_\(safe)"
            case .readOnlyMount:
                return "read_only_mount"
            case .pathTraversal:
                return "path_traversal"
            case .webContentTerminated:
                return "web_content_terminated"
            case .serverFailed:
                return "server_failed"
            case .invalidResponse:
                return "invalid_response"
            case .cancelled:
                return "cancelled"
            }
        }

        if let downloadError = error as? UnkernelDownloadError {
            switch downloadError {
            case .missingAPIKey:
                return "missing_api_key"
            case .invalidURL:
                return "invalid_url"
            case .invalidImageName:
                return "invalid_image_name"
            case let .httpError(status, _):
                return "http_\(status)"
            case .invalidManifest:
                return "invalid_manifest"
            case .imageNotFoundInManifest:
                return "image_not_in_manifest"
            case .checksumMismatch:
                return "checksum_mismatch"
            case .cancelled:
                return "cancelled"
            }
        }

        if let localModelError = error as? LocalModelDownloadError {
            switch localModelError {
            case .invalidRepository:
                return "invalid_repository"
            case .modelNotFound:
                return "model_not_found"
            case .insufficientDiskSpace:
                return "insufficient_disk_space"
            case let .httpError(status, _):
                return "http_\(status)"
            case .manifestFailed:
                return "manifest_failed"
            case .checksumMismatch:
                return "checksum_mismatch"
            case .cancelled:
                return "cancelled"
            }
        }

        if let acpError = error as? UnkernelACPError {
            switch acpError {
            case .notConnected:
                return "acp_not_connected"
            case .alreadyStreaming:
                return "acp_already_streaming"
            case let .rpcError(code, _):
                return "acp_rpc_\(code)"
            case .invalidResponse:
                return "acp_invalid_response"
            case let .processExited(exitCode, _):
                return "acp_exit_\(exitCode)"
            case .timeout:
                return "acp_timeout"
            case .cancelled:
                return "cancelled"
            }
        }

        if let llmError = error as? UnkernelLLMError {
            switch llmError {
            case .modelUnavailable:
                return "llm_model_unavailable"
            case .contextLengthExceeded:
                return "llm_context_length_exceeded"
            case .invalidRequest:
                return "llm_invalid_request"
            case .templateError:
                return "llm_template_error"
            case .insufficientMemory:
                return "llm_insufficient_memory"
            case .localModelError:
                return "llm_local_model_error"
            case .guardrailViolation:
                return "llm_guardrail_violation"
            case .rateLimited:
                return "llm_rate_limited"
            case .timeout:
                return "llm_timeout"
            case .lanUnconfigured:
                return "llm_lan_unconfigured"
            case .cloudUnconfigured:
                return "llm_cloud_unconfigured"
            case let .upstreamError(status, _):
                return "llm_upstream_\(status)"
            case .internalError:
                return "llm_internal_error"
            }
        }

        if let llmServerError = error as? UnkernelLLMServerError {
            switch llmServerError {
            case .alreadyRunning:
                return "llm_server_already_running"
            case .listenerFailed:
                return "llm_server_listener_failed"
            case .missingPort:
                return "llm_server_missing_port"
            }
        }

        if let mcpError = error as? UnkernelMcpServerError {
            switch mcpError {
            case .listenerFailed:
                return "mcp_listener_failed"
            case .missingPort:
                return "mcp_missing_port"
            case .notRunning:
                return "mcp_not_running"
            }
        }

        if let relayError = error as? KernelRelaySocketError {
            switch relayError {
            case .invalidURL:
                return "relay_invalid_url"
            case let .unauthorized(statusCode, _):
                return "http_\(statusCode)"
            case let .closed(code, _):
                if let code {
                    return "ws_closed_\(code)"
                }
                return "ws_closed"
            case .transportFailed:
                return "relay_transport_failed"
            }
        }

        if let cobaltError = error as? CobaltError {
            switch cobaltError {
            case let .api(code, _):
                let safe = sanitizeIdentifier(code)
                return safe.isEmpty ? "cobalt_api_error" : safe
            case let .network(code):
                return urlErrorCode(code)
            case let .invalidResponse(httpStatus):
                return "cobalt_http_\(httpStatus)"
            case .noAPIKey:
                return "cobalt_no_api_key"
            case .tooLarge:
                return "cobalt_too_large"
            case .cancelled:
                return "cancelled"
            }
        }

        if let urlError = error as? URLError {
            return urlErrorCode(urlError.code)
        }

        return sanitizeIdentifier(String(describing: type(of: error)), fallback: "unknown_error")
    }

    /// Elapsed milliseconds since `start`, clamped to `>= 0`.
    static func elapsedMs(since start: ContinuousClock.Instant) -> Int {
        let duration = start.duration(to: ContinuousClock.now)
        let ms = Double(duration.components.seconds) * 1000.0 + Double(duration.components.attoseconds) / 1e15
        return max(0, Int(ms.rounded()))
    }

    // MARK: - Private Sanitizers

    private static let credentialRegex: NSRegularExpression = {
        try! NSRegularExpression(
            pattern: #"(?i)\b(Bearer|Api-Key)\s+[^\s,;'"&]+"#,
            options: []
        )
    }()

    private static func redactCredentials(in raw: String) -> String {
        guard !raw.isEmpty else { return raw }
        let range = NSRange(raw.startIndex..., in: raw)
        return credentialRegex.stringByReplacingMatches(
            in: raw,
            options: [],
            range: range,
            withTemplate: "$1 [redacted]"
        )
    }

    private static func urlErrorCode(_ code: URLError.Code) -> String {
        switch code {
        case .timedOut:
            return "url_timed_out"
        case .notConnectedToInternet:
            return "url_not_connected"
        case .networkConnectionLost:
            return "url_connection_lost"
        case .cannotFindHost:
            return "url_cannot_find_host"
        case .cannotConnectToHost:
            return "url_cannot_connect"
        case .dnsLookupFailed:
            return "url_dns_failed"
        case .cancelled:
            return "cancelled"
        case .badServerResponse:
            return "url_bad_server_response"
        case .secureConnectionFailed,
             .serverCertificateHasBadDate,
             .serverCertificateUntrusted,
             .serverCertificateHasUnknownRoot,
             .serverCertificateNotYetValid:
            return "url_tls_failed"
        default:
            return "url_\(code.rawValue)"
        }
    }

    static func sanitizeIdentifier(_ raw: String, fallback: String = "") -> String {
        let allowed = raw.unicodeScalars.map { scalar -> Character in
            if CharacterSet.alphanumerics.contains(scalar) || scalar == "_" || scalar == "." || scalar == "-" {
                return Character(scalar)
            }
            return "_"
        }
        let cleaned = String(allowed)
            .trimmingCharacters(in: CharacterSet(charactersIn: "_.-"))
            .lowercased()
        if cleaned.isEmpty {
            return fallback
        }
        return String(cleaned.prefix(64))
    }
}

public extension UnkernelLLMProviderPreset {
    /// Canonical PostHog property value (`"apple_local" | "on_device_mlx" | "mac_lan" | "cloud"`).
    var telemetryValue: String {
        switch self {
        case .appleLocal: return "apple_local"
        case .onDeviceMLX: return "on_device_mlx"
        case .macLan: return "mac_lan"
        case .cloud: return "cloud"
        }
    }
}

public extension ComputeRouteOrigin {
    /// Canonical PostHog property value (`"local_residential" | "cloud_fallback" | "cloud_direct"`).
    var telemetryValue: String {
        switch self {
        case .localResidential: return "local_residential"
        case .cloudFallback: return "cloud_fallback"
        case .cloudDirect: return "cloud_direct"
        }
    }
}
