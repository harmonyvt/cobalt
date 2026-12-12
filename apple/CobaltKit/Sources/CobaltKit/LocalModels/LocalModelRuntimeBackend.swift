import Foundation

// MARK: - On-Device MLX Runtime Status & Options

/// Sampling & memory policy applied to an on-device downloaded MLX model.
public struct LocalModelInferenceOptions: Sendable, Equatable, Codable {
    /// Context / KV cache token ceiling (clamped to prevent iOS Jetsam kills).
    public var contextCap: Int
    /// Disable thinking/reasoning tokens during `fx` tool loops so short prompts don't burn 3k+ tokens.
    public var disableThinkingForFx: Bool
    /// Evict GPU/unified-memory weights when the app backgrounds (keeps files on disk).
    public var evictOnBackground: Bool
    /// Default non-thinking temperature (0.7 recommended for Qwen 3.5 / Bonsai 2).
    public var temperature: Double
    /// Presence penalty (1.5 non-thinking / 1.0 thinking prevents loops on small models).
    public var presencePenalty: Double

    public init(
        contextCap: Int = 8_192,
        disableThinkingForFx: Bool = true,
        evictOnBackground: Bool = true,
        temperature: Double = 0.7,
        presencePenalty: Double = 1.5
    ) {
        self.contextCap = max(2_048, min(32_768, contextCap))
        self.disableThinkingForFx = disableThinkingForFx
        self.evictOnBackground = evictOnBackground
        self.temperature = temperature
        self.presencePenalty = presencePenalty
    }
}

/// Live inference execution phase of the on-device MLX backend.
public enum LocalModelInferencePhase: String, Sendable, Equatable, Codable {
    case idle
    case loadingWeights = "loading_weights"
    case preparingPrompt = "preparing_prompt"
    case generating
    case failed

    public var displayLabel: String {
        switch self {
        case .idle:
            return "ready"
        case .loadingWeights:
            return "loading weights…"
        case .preparingPrompt:
            return "preparing prompt…"
        case .generating:
            return "generating…"
        case .failed:
            return "failed"
        }
    }
}

/// Live status snapshot of the on-device downloaded MLX backend exposed by `UnkernelLLMServer`.
public struct UnkernelLocalMLXStatus: Sendable, Equatable, Codable {
    public let runtimeAvailable: Bool
    public let ready: Bool
    public let modelID: String?
    public let displayName: String?
    public let repoID: String?
    public let contextWindow: Int
    public let supportsToolCalling: Bool
    public let supportsVision: Bool
    public let loadedInMemory: Bool
    public let phase: LocalModelInferencePhase
    public let reason: String?

    public init(
        runtimeAvailable: Bool,
        ready: Bool,
        modelID: String? = nil,
        displayName: String? = nil,
        repoID: String? = nil,
        contextWindow: Int = 8_192,
        supportsToolCalling: Bool = true,
        supportsVision: Bool = false,
        loadedInMemory: Bool = false,
        phase: LocalModelInferencePhase = .idle,
        reason: String? = nil
    ) {
        self.runtimeAvailable = runtimeAvailable
        self.ready = ready
        self.modelID = modelID
        self.displayName = displayName
        self.repoID = repoID
        self.contextWindow = contextWindow
        self.supportsToolCalling = supportsToolCalling
        self.supportsVision = supportsVision
        self.loadedInMemory = loadedInMemory
        self.phase = phase
        self.reason = reason
    }

    public static let unconfigured = UnkernelLocalMLXStatus(
        runtimeAvailable: false,
        ready: false,
        reason: "No downloaded local model selected."
    )
}

// MARK: - Runtime Backend Protocol

/// Abstraction over `mlx-swift-lm` so `CobaltKit` stays zero-dependency and unit-testable,
/// while the `Cobalt` app target injects the live `MLXLocalModelBackend` on iOS devices & Macs.
public protocol LocalModelRuntimeBackend: Sendable {
    /// True if Metal/MLX inference is supported on this build/device (false on iOS Simulator).
    var isRuntimeSupported: Bool { get }
    /// Currently resident model ID in GPU/unified memory, if any.
    func loadedModelID() async -> String?
    /// Preloads a downloaded local model directory into memory.
    func loadModel(
        descriptor: LocalModelDescriptor,
        directory: URL,
        options: LocalModelInferenceOptions
    ) async throws
    /// Releases loaded model weights from memory immediately (weights remain on disk).
    func unloadModel() async
    /// Streams OpenAI-compatible completion deltas + parsed tool calls for a request.
    func streamCompletion(
        _ request: OpenAIChatCompletionRequest,
        descriptor: LocalModelDescriptor,
        directory: URL,
        options: LocalModelInferenceOptions
    ) -> AsyncThrowingStream<OpenAIStreamEvent, Error>
}

/// Safe fallback backend used in unit tests and iOS Simulator where Metal MLX shaders are unavailable.
public struct UnavailableLocalModelBackend: LocalModelRuntimeBackend {
    public let reason: String

    public init(reason: String = "On-device MLX inference requires a physical Apple Silicon iPhone, iPad, or Mac (unavailable in iOS Simulator).") {
        self.reason = reason
    }

    public var isRuntimeSupported: Bool { false }

    public func loadedModelID() async -> String? { nil }

    public func loadModel(
        descriptor: LocalModelDescriptor,
        directory: URL,
        options: LocalModelInferenceOptions
    ) async throws {
        throw UnkernelLLMError.modelUnavailable(reason)
    }

    public func unloadModel() async {}

    public func streamCompletion(
        _ request: OpenAIChatCompletionRequest,
        descriptor: LocalModelDescriptor,
        directory: URL,
        options: LocalModelInferenceOptions
    ) -> AsyncThrowingStream<OpenAIStreamEvent, Error> {
        let message = reason
        return AsyncThrowingStream { continuation in
            continuation.finish(throwing: UnkernelLLMError.modelUnavailable(message))
        }
    }
}
