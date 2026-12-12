import Foundation

// MARK: - Cloud Providers & Model Descriptors

/// Supported host-proxied cloud LLM providers for `fx` inside Unkernel Linux.
///
/// API keys are stored strictly in Apple Keychain on the host (isolated per provider) and injected
/// by `UnkernelLLMServer` on `/cloud/v1/*` — never written in plaintext into `/mnt/io/.fx/settings.json`.
public enum UnkernelCloudProvider: String, Sendable, CaseIterable, Codable, Identifiable {
    case openrouter
    case vercelAIGateway = "vercel-ai-gateway"
    case openai
    case anthropic
    case gemini
    case xai
    case custom

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .openrouter: "OpenRouter"
        case .vercelAIGateway: "Vercel AI Gateway"
        case .openai: "OpenAI"
        case .anthropic: "Anthropic"
        case .gemini: "Google Gemini"
        case .xai: "xAI / Grok"
        case .custom: "Custom OpenAI-Compatible"
        }
    }

    /// Compact lowercase label for status pills and badges.
    public var shortName: String {
        switch self {
        case .openrouter: "openrouter"
        case .vercelAIGateway: "vercel"
        case .openai: "openai"
        case .anthropic: "anthropic"
        case .gemini: "gemini"
        case .xai: "xai"
        case .custom: "cloud"
        }
    }

    public var defaultBaseURLString: String {
        switch self {
        case .openrouter: "https://openrouter.ai/api/v1"
        case .vercelAIGateway: "https://ai-gateway.vercel.sh/v1"
        case .openai: "https://api.openai.com/v1"
        case .anthropic: "https://api.anthropic.com/v1"
        case .gemini: "https://generativelanguage.googleapis.com/v1beta/openai"
        case .xai: "https://api.x.ai/v1"
        case .custom: ""
        }
    }

    public var defaultBaseURL: URL? {
        defaultBaseURLString.isEmpty ? nil : URL(string: defaultBaseURLString)
    }

    /// Whether `UnkernelLLMServer` translates OpenAI Chat Completions <-> Anthropic Messages API for this provider.
    public var usesAnthropicMessagesProtocol: Bool {
        self == .anthropic
    }

    /// Custom OpenAI-compatible endpoints may optionally omit a Bearer key; all built-in cloud providers require one.
    public var requiresAPIKey: Bool {
        self != .custom
    }

    public var apiKeyPlaceholder: String {
        switch self {
        case .openrouter: "sk-or-v1-…"
        case .vercelAIGateway: "vck_…"
        case .openai: "sk-…"
        case .anthropic: "sk-ant-…"
        case .gemini: "AIza…"
        case .xai: "xai-…"
        case .custom: "optional bearer token"
        }
    }

    /// Distinct Apple Keychain account per provider so switching providers remembers every saved key.
    public var keychainAccount: String {
        "unkernel.cloud.apiKey.\(rawValue)"
    }

    /// UserDefaults key storing the last chosen model ID for this provider.
    public var modelDefaultsKey: String {
        "unkernel.llm.cloudModel.\(rawValue)"
    }

    public var curatedModels: [UnkernelCloudModelDescriptor] {
        switch self {
        case .openrouter:
            return [
                UnkernelCloudModelDescriptor(
                    id: "anthropic/claude-sonnet-4",
                    displayName: "Claude Sonnet 4",
                    contextWindow: 200_000,
                    supportsToolUse: true,
                    supportsVision: true
                ),
                UnkernelCloudModelDescriptor(
                    id: "anthropic/claude-opus-4",
                    displayName: "Claude Opus 4",
                    contextWindow: 200_000,
                    supportsToolUse: true,
                    supportsVision: true
                ),
                UnkernelCloudModelDescriptor(
                    id: "openai/gpt-5",
                    displayName: "GPT-5",
                    contextWindow: 200_000,
                    supportsToolUse: true,
                    supportsVision: true
                ),
                UnkernelCloudModelDescriptor(
                    id: "openai/gpt-4.1",
                    displayName: "GPT-4.1",
                    contextWindow: 1_000_000,
                    supportsToolUse: true,
                    supportsVision: true
                ),
                UnkernelCloudModelDescriptor(
                    id: "google/gemini-2.5-pro",
                    displayName: "Gemini 2.5 Pro",
                    contextWindow: 1_000_000,
                    supportsToolUse: true,
                    supportsVision: true
                ),
                UnkernelCloudModelDescriptor(
                    id: "google/gemini-2.5-flash",
                    displayName: "Gemini 2.5 Flash",
                    contextWindow: 1_000_000,
                    supportsToolUse: true,
                    supportsVision: true
                ),
                UnkernelCloudModelDescriptor(
                    id: "x-ai/grok-4",
                    displayName: "Grok 4",
                    contextWindow: 256_000,
                    supportsToolUse: true,
                    supportsVision: true
                ),
                UnkernelCloudModelDescriptor(
                    id: "deepseek/deepseek-r1",
                    displayName: "DeepSeek R1",
                    contextWindow: 128_000,
                    supportsToolUse: true,
                    supportsVision: false
                ),
                UnkernelCloudModelDescriptor(
                    id: "qwen/qwen3-coder",
                    displayName: "Qwen3 Coder",
                    contextWindow: 256_000,
                    supportsToolUse: true,
                    supportsVision: false
                ),
            ]
        case .vercelAIGateway:
            return [
                UnkernelCloudModelDescriptor(
                    id: "anthropic/claude-sonnet-4",
                    displayName: "Claude Sonnet 4",
                    contextWindow: 200_000,
                    supportsToolUse: true,
                    supportsVision: true
                ),
                UnkernelCloudModelDescriptor(
                    id: "openai/gpt-5",
                    displayName: "GPT-5",
                    contextWindow: 200_000,
                    supportsToolUse: true,
                    supportsVision: true
                ),
                UnkernelCloudModelDescriptor(
                    id: "google/gemini-2.5-pro",
                    displayName: "Gemini 2.5 Pro",
                    contextWindow: 1_000_000,
                    supportsToolUse: true,
                    supportsVision: true
                ),
                UnkernelCloudModelDescriptor(
                    id: "xai/grok-4",
                    displayName: "Grok 4",
                    contextWindow: 256_000,
                    supportsToolUse: true,
                    supportsVision: true
                ),
            ]
        case .openai:
            return [
                UnkernelCloudModelDescriptor(
                    id: "gpt-5",
                    displayName: "GPT-5",
                    contextWindow: 200_000,
                    supportsToolUse: true,
                    supportsVision: true
                ),
                UnkernelCloudModelDescriptor(
                    id: "gpt-5-mini",
                    displayName: "GPT-5 Mini",
                    contextWindow: 200_000,
                    supportsToolUse: true,
                    supportsVision: true
                ),
                UnkernelCloudModelDescriptor(
                    id: "gpt-4.1",
                    displayName: "GPT-4.1",
                    contextWindow: 1_000_000,
                    supportsToolUse: true,
                    supportsVision: true
                ),
                UnkernelCloudModelDescriptor(
                    id: "o4-mini",
                    displayName: "o4-mini",
                    contextWindow: 200_000,
                    supportsToolUse: true,
                    supportsVision: true
                ),
            ]
        case .anthropic:
            return [
                UnkernelCloudModelDescriptor(
                    id: "claude-sonnet-4-20250514",
                    displayName: "Claude Sonnet 4",
                    contextWindow: 200_000,
                    supportsToolUse: true,
                    supportsVision: true
                ),
                UnkernelCloudModelDescriptor(
                    id: "claude-opus-4-20250514",
                    displayName: "Claude Opus 4",
                    contextWindow: 200_000,
                    supportsToolUse: true,
                    supportsVision: true
                ),
                UnkernelCloudModelDescriptor(
                    id: "claude-3-7-sonnet-latest",
                    displayName: "Claude 3.7 Sonnet",
                    contextWindow: 200_000,
                    supportsToolUse: true,
                    supportsVision: true
                ),
                UnkernelCloudModelDescriptor(
                    id: "claude-3-5-haiku-latest",
                    displayName: "Claude 3.5 Haiku",
                    contextWindow: 200_000,
                    supportsToolUse: true,
                    supportsVision: true
                ),
            ]
        case .gemini:
            return [
                UnkernelCloudModelDescriptor(
                    id: "gemini-2.5-pro",
                    displayName: "Gemini 2.5 Pro",
                    contextWindow: 1_000_000,
                    supportsToolUse: true,
                    supportsVision: true
                ),
                UnkernelCloudModelDescriptor(
                    id: "gemini-2.5-flash",
                    displayName: "Gemini 2.5 Flash",
                    contextWindow: 1_000_000,
                    supportsToolUse: true,
                    supportsVision: true
                ),
                UnkernelCloudModelDescriptor(
                    id: "gemini-2.5-flash-lite",
                    displayName: "Gemini 2.5 Flash-Lite",
                    contextWindow: 1_000_000,
                    supportsToolUse: true,
                    supportsVision: true
                ),
            ]
        case .xai:
            return [
                UnkernelCloudModelDescriptor(
                    id: "grok-4",
                    displayName: "Grok 4",
                    contextWindow: 256_000,
                    supportsToolUse: true,
                    supportsVision: true
                ),
                UnkernelCloudModelDescriptor(
                    id: "grok-3",
                    displayName: "Grok 3",
                    contextWindow: 131_072,
                    supportsToolUse: true,
                    supportsVision: false
                ),
                UnkernelCloudModelDescriptor(
                    id: "grok-3-mini",
                    displayName: "Grok 3 Mini",
                    contextWindow: 131_072,
                    supportsToolUse: true,
                    supportsVision: false
                ),
            ]
        case .custom:
            return []
        }
    }

    public var defaultModelID: String {
        curatedModels.first?.id ?? ""
    }

    /// Resolves metadata for `modelID` from curated entries or sensible cloud defaults.
    public func metadata(for modelID: String) -> UnkernelCloudModelDescriptor {
        let trimmed = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        if let match = curatedModels.first(where: { $0.id.caseInsensitiveCompare(trimmed) == .orderedSame }) {
            return match
        }
        return UnkernelCloudModelDescriptor(
            id: trimmed,
            displayName: trimmed,
            contextWindow: inferredContextWindow(for: trimmed),
            supportsToolUse: true,
            supportsVision: inferredVisionSupport(for: trimmed)
        )
    }

    private func inferredContextWindow(for modelID: String) -> Int {
        let lower = modelID.lowercased()
        if lower.contains("gemini-2") || lower.contains("gemini-1.5") || lower.contains("gpt-4.1") {
            return 1_000_000
        }
        if lower.contains("claude") || lower.contains("gpt-5") || lower.contains("o3") || lower.contains("o4") {
            return 200_000
        }
        if lower.contains("grok-4") || lower.contains("qwen3") {
            return 256_000
        }
        return 128_000
    }

    private func inferredVisionSupport(for modelID: String) -> Bool {
        let lower = modelID.lowercased()
        if lower.contains("deepseek-r1") || lower.contains("qwen3-coder") || lower.contains("grok-3") {
            return false
        }
        return true
    }
}

/// Metadata describing a cloud model (curated or fetched from `/models`).
public struct UnkernelCloudModelDescriptor: Sendable, Equatable, Codable, Identifiable {
    public let id: String
    public let displayName: String
    public let contextWindow: Int
    public let supportsToolUse: Bool
    public let supportsVision: Bool

    public init(
        id: String,
        displayName: String? = nil,
        contextWindow: Int = 128_000,
        supportsToolUse: Bool = true,
        supportsVision: Bool = true
    ) {
        self.id = id
        self.displayName = displayName ?? id
        self.contextWindow = max(4_096, contextWindow)
        self.supportsToolUse = supportsToolUse
        self.supportsVision = supportsVision
    }
}

// MARK: - Runtime Cloud Configuration & Status

/// In-memory host configuration passed to `UnkernelLLMServer`. Never serialized to disk or `.fx/settings.json`.
public struct UnkernelCloudConfiguration: Sendable, Equatable {
    public var provider: UnkernelCloudProvider
    public var baseURL: URL?
    public var modelID: String
    public var apiKey: String?
    public var contextWindow: Int
    public var supportsToolUse: Bool
    public var supportsVision: Bool

    public init(
        provider: UnkernelCloudProvider,
        baseURL: URL? = nil,
        modelID: String? = nil,
        apiKey: String? = nil,
        contextWindow: Int? = nil,
        supportsToolUse: Bool? = nil,
        supportsVision: Bool? = nil
    ) {
        self.provider = provider
        self.baseURL = baseURL ?? provider.defaultBaseURL
        let resolvedModel = (modelID ?? provider.defaultModelID).trimmingCharacters(in: .whitespacesAndNewlines)
        self.modelID = resolvedModel
        let trimmedKey = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.apiKey = (trimmedKey?.isEmpty == false) ? trimmedKey : nil
        let meta = provider.metadata(for: resolvedModel)
        self.contextWindow = max(4_096, contextWindow ?? meta.contextWindow)
        self.supportsToolUse = supportsToolUse ?? meta.supportsToolUse
        self.supportsVision = supportsVision ?? meta.supportsVision
    }

    /// Strictly validates HTTPS scheme and non-empty host for cloud endpoints.
    public static func validatedCloudURL(_ url: URL?) -> URL? {
        guard let url,
              url.scheme?.lowercased() == "https",
              let host = url.host,
              !host.isEmpty
        else {
            return nil
        }
        return url
    }

    /// Computes a safe, key-free status snapshot suitable for UI, telemetry, and `FxSettingsWriter`.
    public func statusSnapshot() -> UnkernelCloudStatus {
        let validURL = Self.validatedCloudURL(baseURL)
        let hasKey = !(apiKey?.isEmpty ?? true)
        let trimmedModel = modelID.trimmingCharacters(in: .whitespacesAndNewlines)

        let reason: String?
        if validURL == nil {
            reason = provider == .custom
                ? "Enter a valid https:// base URL in Settings."
                : "Invalid https:// endpoint for \(provider.displayName)."
        } else if provider.requiresAPIKey && !hasKey {
            reason = "Add your \(provider.displayName) API key in Settings."
        } else if trimmedModel.isEmpty {
            reason = "Select or enter a model ID in Settings."
        } else {
            reason = nil
        }

        return UnkernelCloudStatus(
            configured: reason == nil,
            provider: provider,
            baseURL: validURL,
            modelID: trimmedModel,
            hasAPIKey: hasKey,
            contextWindow: contextWindow,
            supportsToolUse: supportsToolUse,
            supportsVision: supportsVision,
            reason: reason
        )
    }
}

/// Safe, Keychain-secret-free live status snapshot of the host `/cloud/v1/*` proxy.
public struct UnkernelCloudStatus: Sendable, Equatable, Codable {
    public let configured: Bool
    public let provider: UnkernelCloudProvider
    public let baseURL: URL?
    public let modelID: String
    public let hasAPIKey: Bool
    public let contextWindow: Int
    public let supportsToolUse: Bool
    public let supportsVision: Bool
    public let reason: String?

    public init(
        configured: Bool,
        provider: UnkernelCloudProvider = .openrouter,
        baseURL: URL? = nil,
        modelID: String = "",
        hasAPIKey: Bool = false,
        contextWindow: Int = 128_000,
        supportsToolUse: Bool = true,
        supportsVision: Bool = true,
        reason: String? = nil
    ) {
        self.configured = configured
        self.provider = provider
        self.baseURL = baseURL
        self.modelID = modelID
        self.hasAPIKey = hasAPIKey
        self.contextWindow = contextWindow
        self.supportsToolUse = supportsToolUse
        self.supportsVision = supportsVision
        self.reason = reason
    }

    public static let unconfigured = UnkernelCloudStatus(
        configured: false,
        provider: .openrouter,
        baseURL: UnkernelCloudProvider.openrouter.defaultBaseURL,
        modelID: UnkernelCloudProvider.openrouter.defaultModelID,
        hasAPIKey: false,
        contextWindow: 200_000,
        supportsToolUse: true,
        supportsVision: true,
        reason: "Add your OpenRouter API key in Settings."
    )
}

/// Result returned by `UnkernelLLMServer.testCloudConnection(configuration:)`.
public struct UnkernelCloudTestResult: Sendable, Equatable {
    public let ok: Bool
    public let latencyMs: Int
    public let modelCount: Int?
    public let message: String

    public init(ok: Bool, latencyMs: Int, modelCount: Int? = nil, message: String) {
        self.ok = ok
        self.latencyMs = latencyMs
        self.modelCount = modelCount
        self.message = message
    }
}

// MARK: - Shared Status Formatting

/// Shared formatting for `UnkernelLLMServerStatus` across `TerminalFxChatView`, `LocalModelQuickSwitcherPopover`,
/// and `TerminalRuntimePopover`. Lives in `CobaltKit` so it is directly unit-tested.
public enum TerminalLLMStatusFormatter: Sendable {
    /// Semantic host classification for the active `fx` brain (separate from the local Alpine Linux runtime).
    public enum BrainKind: String, Sendable, Equatable {
        case onDevice
        case macLan
        case byokCloud
    }

    public static func brainKind(for preset: UnkernelLLMProviderPreset) -> BrainKind {
        switch preset {
        case .appleLocal, .onDeviceMLX:
            return .onDevice
        case .macLan:
            return .macLan
        case .cloud:
            return .byokCloud
        }
    }

    /// Concise model name tailored for the unified toolbar HUD pill and Chat Hub badges
    /// (no redundant `ternary` prefix or context suffix).
    public static func toolbarBadge(preset: UnkernelLLMProviderPreset, status: UnkernelLLMServerStatus) -> String {
        switch preset {
        case .appleLocal:
            return status.appleStatus.available ? "apple local" : "apple · off"
        case .onDeviceMLX:
            if status.mlxStatus.ready, let name = status.mlxStatus.displayName {
                return compactDisplayName(name)
            }
            return "mlx · unset"
        case .macLan:
            let shortModel = shortModelName(status.lanModelName)
            return status.lanBaseURL != nil ? "lan · \(shortModel)" : "lan · unset"
        case .cloud:
            let cloud = status.cloudStatus
            guard cloud.configured else {
                return "byok · setup"
            }
            return "\(cloud.provider.shortName) · \(shortCloudModelName(cloud.modelID))"
        }
    }

    /// Compact live turn status badge (e.g., `"loading weights"`, `"24.8 tok/s"`, `"llm error"`), or `nil` when idle.
    public static func livePhaseBadge(status: UnkernelLLMServerStatus) -> String? {
        switch status.turnTelemetry.phase {
        case .idle:
            return nil
        case let .loadingWeights(_, progress):
            if let progress {
                return "loading \(Int((progress * 100).rounded()))%"
            }
            return "loading weights"
        case .prefilling:
            return "thinking"
        case let .streaming(_, tps):
            if let tps, tps > 0 {
                return String(format: "%.1f tok/s", tps)
            }
            return "streaming"
        case .failed:
            return "llm error"
        }
    }

    public static func hasError(status: UnkernelLLMServerStatus) -> Bool {
        if case .failed = status.turnTelemetry.phase { return true }
        if let err = status.lastError, !err.isEmpty { return true }
        return false
    }

    public static func shortBadge(preset: UnkernelLLMProviderPreset, status: UnkernelLLMServerStatus) -> String {
        switch preset {
        case .appleLocal:
            if status.appleStatus.available {
                let ctxK = max(1, status.appleStatus.contextSize / 1024)
                return "apple on-device · \(ctxK)k"
            }
            return "apple on-device · off"
        case .onDeviceMLX:
            if status.mlxStatus.ready, let name = status.mlxStatus.displayName {
                let ctxK = max(1, status.mlxStatus.contextWindow / 1024)
                return "\(name.lowercased()) · \(ctxK)k"
            }
            return "local mlx · unset"
        case .macLan:
            let shortModel = shortModelName(status.lanModelName)
            return status.lanBaseURL != nil ? "mac lan · \(shortModel)" : "mac lan · unset"
        case .cloud:
            let cloud = status.cloudStatus
            guard cloud.configured else {
                return "cloud · setup"
            }
            return "\(cloud.provider.shortName) · \(shortCloudModelName(cloud.modelID))"
        }
    }

    public static func detailedLabel(preset: UnkernelLLMProviderPreset, status: UnkernelLLMServerStatus) -> String {
        switch preset {
        case .appleLocal:
            if status.appleStatus.available {
                let ctxK = max(1, status.appleStatus.contextSize / 1024)
                return "\(status.appleStatus.variantName.lowercased()) · \(ctxK)k"
            }
            let reason = status.appleStatus.reason?.lowercased() ?? "unavailable"
            return "apple on-device · \(reason)"
        case .onDeviceMLX:
            if status.mlxStatus.ready, let name = status.mlxStatus.displayName {
                let ctxK = max(1, status.mlxStatus.contextWindow / 1024)
                return "\(name.lowercased()) · \(ctxK)k ctx · mlx"
            }
            let reason = status.mlxStatus.reason?.lowercased() ?? "no model selected"
            return "local mlx · \(reason)"
        case .macLan:
            if let url = status.lanBaseURL {
                let host = url.host ?? url.absoluteString
                return "mac lan · \(status.lanModelName.lowercased()) (\(host))"
            }
            return "mac lan · no server configured"
        case .cloud:
            let cloud = status.cloudStatus
            if cloud.configured {
                let ctx = formatCloudContext(cloud.contextWindow)
                return "\(cloud.provider.displayName.lowercased()) · \(cloud.modelID.lowercased()) · \(ctx)"
            }
            let reason = cloud.reason?.lowercased() ?? "configure cloud provider in settings"
            return "cloud · \(reason)"
        }
    }

    /// Formats cloud context window cleanly (e.g., `200_000` -> `"200k"`, `1_000_000` -> `"1m"`, `131_072` -> `"128k"`).
    public static func formatCloudContext(_ tokens: Int) -> String {
        if tokens >= 1_000_000, tokens % 1_000_000 == 0 {
            return "\(tokens / 1_000_000)m"
        }
        if tokens >= 1024, tokens % 1024 == 0 {
            return "\(tokens / 1024)k"
        }
        return "\(max(1, tokens / 1000))k"
    }

    public static func isReady(preset: UnkernelLLMProviderPreset, status: UnkernelLLMServerStatus) -> Bool {
        switch preset {
        case .appleLocal:
            return status.appleStatus.available && status.running
        case .onDeviceMLX:
            return status.mlxStatus.ready && status.running
        case .macLan:
            return status.lanBaseURL != nil && status.running
        case .cloud:
            return status.cloudStatus.configured && status.running
        }
    }

    /// Produces a compact model slug for pills (e.g. `anthropic/claude-sonnet-4` -> `claude-sonnet-4`,
    /// `claude-sonnet-4-20250514` -> `claude-sonnet-4`, `openai/gpt-5:free` -> `gpt-5`).
    public static func shortCloudModelName(_ modelID: String) -> String {
        var name = modelID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !name.isEmpty else { return "model" }
        if let slash = name.lastIndex(of: "/") {
            let tail = String(name[name.index(after: slash)...])
            if !tail.isEmpty { name = tail }
        }
        if let colon = name.firstIndex(of: ":") {
            let prefix = String(name[..<colon])
            if !prefix.isEmpty { name = prefix }
        }
        // Trim trailing `-YYYYMMDD` date snapshot suffix (e.g. `claude-sonnet-4-20250514` -> `claude-sonnet-4`)
        if name.count > 9 {
            let suffix = name.suffix(9)
            if suffix.first == "-", suffix.dropFirst().allSatisfy(\.isNumber) {
                name = String(name.dropLast(9))
            }
        }
        if name.hasSuffix("-latest"), name.count > 7 {
            name = String(name.dropLast(7))
        }
        return name
    }

    private static func compactDisplayName(_ name: String) -> String {
        var lower = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower.hasPrefix("ternary ") {
            lower = String(lower.dropFirst("ternary ".count))
        }
        lower = lower
            .replacingOccurrences(of: "(", with: "")
            .replacingOccurrences(of: ")", with: "")
            .replacingOccurrences(of: "  ", with: " ")
            .trimmingCharacters(in: .whitespaces)
        return lower.isEmpty ? "local mlx" : lower
    }

    private static func shortModelName(_ name: String) -> String {
        let lower = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else { return "model" }
        if let colon = lower.firstIndex(of: ":") {
            let prefix = String(lower[..<colon])
            if !prefix.isEmpty { return prefix }
        }
        return lower
    }
}
