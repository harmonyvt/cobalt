import Foundation

// MARK: - Provider Presets & Status Snapshots

/// User-selectable LLM provider preset for `fx` inside Unkernel Linux.
public enum UnkernelLLMProviderPreset: String, Sendable, CaseIterable, Codable {
    case cloud
    case appleLocal = "apple-local"
    case onDeviceMLX = "on-device-mlx"
    case macLan = "mac-lan"
}

/// Snapshot of on-device Apple `FoundationModels` availability and capabilities.
public struct UnkernelAppleModelStatus: Sendable, Equatable, Codable {
    public let available: Bool
    public let reason: String?
    public let variantName: String
    public let contextSize: Int
    public let supportsToolCalling: Bool
    public let supportsVision: Bool

    public init(
        available: Bool,
        reason: String? = nil,
        variantName: String,
        contextSize: Int,
        supportsToolCalling: Bool,
        supportsVision: Bool
    ) {
        self.available = available
        self.reason = reason
        self.variantName = variantName
        self.contextSize = contextSize
        self.supportsToolCalling = supportsToolCalling
        self.supportsVision = supportsVision
    }

    /// OpenAI model identifier advertised by `/apple/v1/models` and configured in `fx`.
    public var modelID: String {
        variantName.localizedCaseInsensitiveContains("advanced")
            ? "apple-on-device-advanced"
            : "apple-on-device"
    }

    public static func unavailable(reason: String) -> UnkernelAppleModelStatus {
        UnkernelAppleModelStatus(
            available: false,
            reason: reason,
            variantName: "Unavailable",
            contextSize: 0,
            supportsToolCalling: false,
            supportsVision: false
        )
    }
}

/// Live execution phase of an active or most-recent local LLM inference request.
public enum UnkernelLLMTurnPhase: Sendable, Equatable {
    case idle
    case loadingWeights(modelName: String, progress: Double?)
    case prefilling(modelName: String)
    case streaming(modelName: String, tokensPerSecond: Double?)
    case failed(modelName: String?, message: String, statusCode: Int?)

    public var isInFlight: Bool {
        switch self {
        case .loadingWeights, .prefilling, .streaming:
            return true
        case .idle, .failed:
            return false
        }
    }
}

/// Equality-gated live inference telemetry published on `UnkernelLLMServerStatus` so Terminal UI can show
/// real-time weight loading, prompt prefill, live tok/s streaming, and immediate LLM failure root causes.
public struct UnkernelLLMTurnTelemetry: Sendable, Equatable {
    public var phase: UnkernelLLMTurnPhase
    public var lastTokensPerSecond: Double?
    public var lastErrorStatusCode: Int?
    public var lastErrorMessage: String?
    /// Monotonically incremented each time an LLM request records a failure, allowing active turns to
    /// distinguish fresh failures from earlier ones without relying on wall-clock timestamps.
    public var errorSequence: Int

    public init(
        phase: UnkernelLLMTurnPhase = .idle,
        lastTokensPerSecond: Double? = nil,
        lastErrorStatusCode: Int? = nil,
        lastErrorMessage: String? = nil,
        errorSequence: Int = 0
    ) {
        self.phase = phase
        self.lastTokensPerSecond = lastTokensPerSecond
        self.lastErrorStatusCode = lastErrorStatusCode
        self.lastErrorMessage = lastErrorMessage
        self.errorSequence = errorSequence
    }

    public static let idle = UnkernelLLMTurnTelemetry()
}

/// Equality-gated live status snapshot of `UnkernelLLMServer` (Rule 2).
public struct UnkernelLLMServerStatus: Sendable, Equatable {
    public let running: Bool
    public let port: UInt16
    public let appleStatus: UnkernelAppleModelStatus
    public let mlxStatus: UnkernelLocalMLXStatus
    public let cloudStatus: UnkernelCloudStatus
    public let lanBaseURL: URL?
    public let lanModelName: String
    public let requestsServed: Int
    public let lastError: String?
    public let turnTelemetry: UnkernelLLMTurnTelemetry

    public init(
        running: Bool,
        port: UInt16,
        appleStatus: UnkernelAppleModelStatus,
        mlxStatus: UnkernelLocalMLXStatus = .unconfigured,
        cloudStatus: UnkernelCloudStatus = .unconfigured,
        lanBaseURL: URL?,
        lanModelName: String,
        requestsServed: Int,
        lastError: String?,
        turnTelemetry: UnkernelLLMTurnTelemetry = .idle
    ) {
        self.running = running
        self.port = port
        self.appleStatus = appleStatus
        self.mlxStatus = mlxStatus
        self.cloudStatus = cloudStatus
        self.lanBaseURL = lanBaseURL
        self.lanModelName = lanModelName
        self.requestsServed = requestsServed
        self.lastError = lastError
        self.turnTelemetry = turnTelemetry
    }

    public static let stopped = UnkernelLLMServerStatus(
        running: false,
        port: 0,
        appleStatus: .unavailable(reason: "Checking Apple on-device model availability…"),
        mlxStatus: .unconfigured,
        cloudStatus: .unconfigured,
        lanBaseURL: nil,
        lanModelName: "qwen3-coder:30b",
        requestsServed: 0,
        lastError: nil,
        turnTelemetry: .idle
    )
}

// MARK: - Strict Sendable JSON Value

/// Strictly `Sendable`, `Equatable`, `Codable` JSON tree for OpenAI tool schemas and `fx` settings merges.
public enum OpenAIJSONValue: Sendable, Equatable, Codable {
    case null
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case array([OpenAIJSONValue])
    case object([String: OpenAIJSONValue])

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Int.self) {
            self = .int(value)
        } else if let value = try? container.decode(Double.self) {
            self = .double(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([OpenAIJSONValue].self) {
            self = .array(value)
        } else if let value = try? container.decode([String: OpenAIJSONValue].self) {
            self = .object(value)
        } else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Unsupported JSON value"
            )
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null:
            try container.encodeNil()
        case let .bool(value):
            try container.encode(value)
        case let .int(value):
            try container.encode(value)
        case let .double(value):
            try container.encode(value)
        case let .string(value):
            try container.encode(value)
        case let .array(value):
            try container.encode(value)
        case let .object(value):
            try container.encode(value)
        }
    }

    public var stringValue: String? {
        if case let .string(v) = self { return v }
        return nil
    }

    public var intValue: Int? {
        switch self {
        case let .int(v): return v
        case let .double(v) where v.isFinite && v.rounded() == v: return Int(v)
        default: return nil
        }
    }

    public var doubleValue: Double? {
        switch self {
        case let .double(v): return v
        case let .int(v): return Double(v)
        default: return nil
        }
    }

    public var boolValue: Bool? {
        if case let .bool(v) = self { return v }
        return nil
    }

    public var arrayValue: [OpenAIJSONValue]? {
        if case let .array(v) = self { return v }
        return nil
    }

    public var objectValue: [String: OpenAIJSONValue]? {
        if case let .object(v) = self { return v }
        return nil
    }

    public func compactJSONString() -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(self),
              let text = String(data: data, encoding: .utf8)
        else {
            return "{}"
        }
        return text
    }
}

// MARK: - OpenAI Chat Completions Wire Types

public struct OpenAIChatCompletionRequest: Sendable, Equatable, Codable {
    public var model: String
    public var messages: [OpenAIMessage]
    public var tools: [OpenAITool]?
    public var toolChoice: OpenAIToolChoice?
    public var stream: Bool?
    public var temperature: Double?
    public var topP: Double?
    public var maxTokens: Int?
    public var maxCompletionTokens: Int?
    public var stop: OpenAIStopSequence?
    public var responseFormat: OpenAIResponseFormat?
    public var streamOptions: OpenAIStreamOptions?

    public var effectiveMaxTokens: Int? {
        maxCompletionTokens ?? maxTokens
    }

    public init(
        model: String,
        messages: [OpenAIMessage],
        tools: [OpenAITool]? = nil,
        toolChoice: OpenAIToolChoice? = nil,
        stream: Bool? = nil,
        temperature: Double? = nil,
        topP: Double? = nil,
        maxTokens: Int? = nil,
        maxCompletionTokens: Int? = nil,
        stop: OpenAIStopSequence? = nil,
        responseFormat: OpenAIResponseFormat? = nil,
        streamOptions: OpenAIStreamOptions? = nil
    ) {
        self.model = model
        self.messages = messages
        self.tools = tools
        self.toolChoice = toolChoice
        self.stream = stream
        self.temperature = temperature
        self.topP = topP
        self.maxTokens = maxTokens
        self.maxCompletionTokens = maxCompletionTokens
        self.stop = stop
        self.responseFormat = responseFormat
        self.streamOptions = streamOptions
    }

    private enum CodingKeys: String, CodingKey {
        case model
        case messages
        case tools
        case toolChoice = "tool_choice"
        case stream
        case temperature
        case topP = "top_p"
        case maxTokens = "max_tokens"
        case maxCompletionTokens = "max_completion_tokens"
        case stop
        case responseFormat = "response_format"
        case streamOptions = "stream_options"
    }
}

public struct OpenAIStreamOptions: Sendable, Equatable, Codable {
    public var includeUsage: Bool?

    public init(includeUsage: Bool? = nil) {
        self.includeUsage = includeUsage
    }

    private enum CodingKeys: String, CodingKey {
        case includeUsage = "include_usage"
    }
}

public enum OpenAIStopSequence: Sendable, Equatable, Codable {
    case single(String)
    case multiple([String])

    public var values: [String] {
        switch self {
        case let .single(s): [s]
        case let .multiple(list): list
        }
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let single = try? container.decode(String.self) {
            self = .single(single)
        } else {
            self = .multiple(try container.decode([String].self))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case let .single(s): try container.encode(s)
        case let .multiple(list): try container.encode(list)
        }
    }
}

public struct OpenAIResponseFormat: Sendable, Equatable, Codable {
    public var type: String
    public var jsonSchema: OpenAIJSONSchemaFormat?

    public init(type: String, jsonSchema: OpenAIJSONSchemaFormat? = nil) {
        self.type = type
        self.jsonSchema = jsonSchema
    }

    private enum CodingKeys: String, CodingKey {
        case type
        case jsonSchema = "json_schema"
    }
}

public struct OpenAIJSONSchemaFormat: Sendable, Equatable, Codable {
    public var name: String
    public var description: String?
    public var schema: [String: OpenAIJSONValue]?
    public var strict: Bool?

    public init(
        name: String,
        description: String? = nil,
        schema: [String: OpenAIJSONValue]? = nil,
        strict: Bool? = nil
    ) {
        self.name = name
        self.description = description
        self.schema = schema
        self.strict = strict
    }
}

public struct OpenAIMessage: Sendable, Equatable, Codable {
    public var role: String
    public var content: OpenAIMessageContent?
    public var name: String?
    public var toolCallId: String?
    public var toolCalls: [OpenAIToolCall]?

    public init(
        role: String,
        content: OpenAIMessageContent? = nil,
        name: String? = nil,
        toolCallId: String? = nil,
        toolCalls: [OpenAIToolCall]? = nil
    ) {
        self.role = role
        self.content = content
        self.name = name
        self.toolCallId = toolCallId
        self.toolCalls = toolCalls
    }

    public static func system(_ text: String) -> OpenAIMessage {
        OpenAIMessage(role: "system", content: .text(text))
    }

    public static func user(_ text: String) -> OpenAIMessage {
        OpenAIMessage(role: "user", content: .text(text))
    }

    public static func assistant(_ text: String? = nil, toolCalls: [OpenAIToolCall]? = nil) -> OpenAIMessage {
        OpenAIMessage(role: "assistant", content: text.map(OpenAIMessageContent.text), toolCalls: toolCalls)
    }

    public static func tool(callId: String, name: String? = nil, content: String) -> OpenAIMessage {
        OpenAIMessage(role: "tool", content: .text(content), name: name, toolCallId: callId)
    }

    private enum CodingKeys: String, CodingKey {
        case role
        case content
        case name
        case toolCallId = "tool_call_id"
        case toolCalls = "tool_calls"
    }
}

public enum OpenAIMessageContent: Sendable, Equatable, Codable {
    case text(String)
    case parts([OpenAIMessageContentPart])

    public var combinedText: String {
        switch self {
        case let .text(s):
            return s
        case let .parts(parts):
            return parts.compactMap { part in
                part.type == "text" ? part.text : nil
            }.joined(separator: "\n")
        }
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let str = try? container.decode(String.self) {
            self = .text(str)
        } else {
            self = .parts(try container.decode([OpenAIMessageContentPart].self))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case let .text(str): try container.encode(str)
        case let .parts(parts): try container.encode(parts)
        }
    }
}

public struct OpenAIMessageContentPart: Sendable, Equatable, Codable {
    public var type: String
    public var text: String?
    public var imageUrl: OpenAIImageURL?

    public init(type: String, text: String? = nil, imageUrl: OpenAIImageURL? = nil) {
        self.type = type
        self.text = text
        self.imageUrl = imageUrl
    }

    private enum CodingKeys: String, CodingKey {
        case type
        case text
        case imageUrl = "image_url"
    }
}

public struct OpenAIImageURL: Sendable, Equatable, Codable {
    public var url: String
    public var detail: String?

    public init(url: String, detail: String? = nil) {
        self.url = url
        self.detail = detail
    }
}

public struct OpenAITool: Sendable, Equatable, Codable {
    public var type: String
    public var function: OpenAIFunctionDefinition

    public init(type: String = "function", function: OpenAIFunctionDefinition) {
        self.type = type
        self.function = function
    }
}

public struct OpenAIFunctionDefinition: Sendable, Equatable, Codable {
    public var name: String
    public var description: String?
    public var parameters: [String: OpenAIJSONValue]?
    public var strict: Bool?

    public init(
        name: String,
        description: String? = nil,
        parameters: [String: OpenAIJSONValue]? = nil,
        strict: Bool? = nil
    ) {
        self.name = name
        self.description = description
        self.parameters = parameters
        self.strict = strict
    }
}

public enum OpenAIToolChoice: Sendable, Equatable, Codable {
    case none
    case auto
    case required
    case function(name: String)

    private struct FunctionObject: Codable {
        struct Named: Codable {
            let name: String
        }
        let type: String
        let function: Named
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let str = try? container.decode(String.self) {
            switch str.lowercased() {
            case "none": self = .none
            case "required": self = .required
            default: self = .auto
            }
        } else {
            let obj = try container.decode(FunctionObject.self)
            self = .function(name: obj.function.name)
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .none:
            try container.encode("none")
        case .auto:
            try container.encode("auto")
        case .required:
            try container.encode("required")
        case let .function(name):
            try container.encode(FunctionObject(type: "function", function: .init(name: name)))
        }
    }
}

public struct OpenAIToolCall: Sendable, Equatable, Codable {
    public var index: Int?
    public var id: String?
    public var type: String?
    public var function: OpenAIFunctionCall

    public init(
        index: Int? = nil,
        id: String? = nil,
        type: String? = "function",
        function: OpenAIFunctionCall
    ) {
        self.index = index
        self.id = id
        self.type = type
        self.function = function
    }
}

public struct OpenAIFunctionCall: Sendable, Equatable, Codable {
    public var name: String?
    public var arguments: String

    public init(name: String? = nil, arguments: String) {
        self.name = name
        self.arguments = arguments
    }
}

public struct OpenAIUsage: Sendable, Equatable, Codable {
    public var promptTokens: Int
    public var completionTokens: Int
    public var totalTokens: Int

    public init(promptTokens: Int, completionTokens: Int, totalTokens: Int) {
        self.promptTokens = promptTokens
        self.completionTokens = completionTokens
        self.totalTokens = totalTokens
    }

    private enum CodingKeys: String, CodingKey {
        case promptTokens = "prompt_tokens"
        case completionTokens = "completion_tokens"
        case totalTokens = "total_tokens"
    }
}

// MARK: - OpenAI Streaming Chunk & Non-Streaming Response Types

public struct OpenAIChatCompletionChunk: Sendable, Equatable, Codable {
    public var id: String
    public var object: String
    public var created: Int
    public var model: String
    public var choices: [OpenAIChatCompletionChunkChoice]
    public var usage: OpenAIUsage?

    public init(
        id: String,
        object: String = "chat.completion.chunk",
        created: Int,
        model: String,
        choices: [OpenAIChatCompletionChunkChoice],
        usage: OpenAIUsage? = nil
    ) {
        self.id = id
        self.object = object
        self.created = created
        self.model = model
        self.choices = choices
        self.usage = usage
    }
}

public struct OpenAIChatCompletionChunkChoice: Sendable, Equatable, Codable {
    public var index: Int
    public var delta: OpenAIChatCompletionDelta
    public var finishReason: String?

    public init(index: Int = 0, delta: OpenAIChatCompletionDelta, finishReason: String? = nil) {
        self.index = index
        self.delta = delta
        self.finishReason = finishReason
    }

    private enum CodingKeys: String, CodingKey {
        case index
        case delta
        case finishReason = "finish_reason"
    }
}

public struct OpenAIChatCompletionDelta: Sendable, Equatable, Codable {
    public var role: String?
    public var content: String?
    public var reasoningContent: String?
    public var toolCalls: [OpenAIToolCall]?

    public init(
        role: String? = nil,
        content: String? = nil,
        reasoningContent: String? = nil,
        toolCalls: [OpenAIToolCall]? = nil
    ) {
        self.role = role
        self.content = content
        self.reasoningContent = reasoningContent
        self.toolCalls = toolCalls
    }

    private enum CodingKeys: String, CodingKey {
        case role
        case content
        case reasoningContent = "reasoning_content"
        case toolCalls = "tool_calls"
    }
}

public struct OpenAIChatCompletionResponse: Sendable, Equatable, Codable {
    public var id: String
    public var object: String
    public var created: Int
    public var model: String
    public var choices: [OpenAIChatCompletionChoice]
    public var usage: OpenAIUsage?

    public init(
        id: String,
        object: String = "chat.completion",
        created: Int,
        model: String,
        choices: [OpenAIChatCompletionChoice],
        usage: OpenAIUsage? = nil
    ) {
        self.id = id
        self.object = object
        self.created = created
        self.model = model
        self.choices = choices
        self.usage = usage
    }
}

public struct OpenAIChatCompletionChoice: Sendable, Equatable, Codable {
    public var index: Int
    public var message: OpenAIAssistantMessage
    public var finishReason: String?

    public init(index: Int = 0, message: OpenAIAssistantMessage, finishReason: String? = nil) {
        self.index = index
        self.message = message
        self.finishReason = finishReason
    }

    private enum CodingKeys: String, CodingKey {
        case index
        case message
        case finishReason = "finish_reason"
    }
}

public struct OpenAIAssistantMessage: Sendable, Equatable, Codable {
    public var role: String
    public var content: String?
    public var toolCalls: [OpenAIToolCall]?

    public init(role: String = "assistant", content: String? = nil, toolCalls: [OpenAIToolCall]? = nil) {
        self.role = role
        self.content = content
        self.toolCalls = toolCalls
    }

    private enum CodingKeys: String, CodingKey {
        case role
        case content
        case toolCalls = "tool_calls"
    }
}

// MARK: - Models & Error Envelopes

public struct OpenAIModelListResponse: Sendable, Equatable, Codable {
    public var object: String
    public var data: [OpenAIModelObject]

    public init(object: String = "list", data: [OpenAIModelObject]) {
        self.object = object
        self.data = data
    }
}

public struct OpenAIModelObject: Sendable, Equatable, Codable {
    public var id: String
    public var object: String
    public var created: Int
    public var ownedBy: String
    public var contextWindow: Int?
    public var supportsToolUse: Bool?
    public var supportsVision: Bool?

    public init(
        id: String,
        object: String = "model",
        created: Int,
        ownedBy: String = "apple",
        contextWindow: Int? = nil,
        supportsToolUse: Bool? = nil,
        supportsVision: Bool? = nil
    ) {
        self.id = id
        self.object = object
        self.created = created
        self.ownedBy = ownedBy
        self.contextWindow = contextWindow
        self.supportsToolUse = supportsToolUse
        self.supportsVision = supportsVision
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case object
        case created
        case ownedBy = "owned_by"
        case contextWindow = "context_window"
        case supportsToolUse = "supports_tool_use"
        case supportsVision = "supports_vision"
    }
}

public struct OpenAIErrorEnvelope: Sendable, Equatable, Codable {
    public var error: OpenAIErrorBody

    public init(error: OpenAIErrorBody) {
        self.error = error
    }

    public init(message: String, type: String, param: String? = nil, code: String? = nil) {
        self.error = OpenAIErrorBody(message: message, type: type, param: param, code: code)
    }
}

public struct OpenAIErrorBody: Sendable, Equatable, Codable {
    public var message: String
    public var type: String
    public var param: String?
    public var code: String?

    public init(message: String, type: String, param: String? = nil, code: String? = nil) {
        self.message = message
        self.type = type
        self.param = param
        self.code = code
    }
}

// MARK: - Streaming Events, Errors & Backend Protocol

/// Incremental events emitted by an `UnkernelAppleModelBackend` or `LocalModelRuntimeBackend`.
public enum OpenAIStreamEvent: Sendable, Equatable {
    case loadingWeights(progress: Double?)
    case prefilling
    case contentDelta(String)
    case reasoningDelta(String)
    case toolCallDelta(index: Int, id: String?, name: String?, argumentsDelta: String)
    case usage(OpenAIUsage)
    case finish(reason: String)
    case contextTrimmed(Int)
    case prepMetrics(prepMs: Int, toolsDropped: Int)
    case usageStats(promptTokens: Int, cachedPromptTokens: Int, completionTokens: Int)
    case statusPhase(LocalModelInferencePhase)
}

/// Structured errors mapped directly to HTTP status codes and OpenAI error envelopes.
public enum UnkernelLLMError: Error, LocalizedError, Sendable, Equatable {
    case modelUnavailable(String)
    case contextLengthExceeded(tokenCount: Int, contextSize: Int, message: String)
    case invalidRequest(String)
    case templateError(String)
    case insufficientMemory(String)
    case localModelError(String)
    case guardrailViolation(String)
    case rateLimited(String)
    case timeout(String)
    case lanUnconfigured
    case cloudUnconfigured(String)
    case upstreamError(status: Int, message: String)
    case internalError(String)

    public var httpStatus: Int {
        switch self {
        case .modelUnavailable, .lanUnconfigured, .cloudUnconfigured:
            return 503
        case .contextLengthExceeded, .invalidRequest, .guardrailViolation:
            return 400
        case .templateError, .insufficientMemory, .localModelError:
            return 422
        case .rateLimited:
            return 429
        case .timeout:
            return 504
        case let .upstreamError(status, _):
            return (400...599).contains(status) ? status : 502
        case .internalError:
            return 500
        }
    }

    public var errorDescription: String? {
        openAIErrorEnvelope.error.message
    }

    public var openAIErrorEnvelope: OpenAIErrorEnvelope {
        switch self {
        case let .modelUnavailable(message):
            return OpenAIErrorEnvelope(
                message: message,
                type: "service_unavailable_error",
                code: "model_unavailable"
            )
        case let .contextLengthExceeded(tokenCount, contextSize, message):
            let detail = message.isEmpty
                ? "This model's maximum context length is \(contextSize) tokens. However, your messages resulted in \(tokenCount) tokens."
                : message
            return OpenAIErrorEnvelope(
                message: detail,
                type: "invalid_request_error",
                param: "messages",
                code: "context_length_exceeded"
            )
        case let .invalidRequest(message):
            return OpenAIErrorEnvelope(
                message: message,
                type: "invalid_request_error",
                code: "invalid_request_error"
            )
        case let .templateError(message):
            return OpenAIErrorEnvelope(
                message: message,
                type: "invalid_request_error",
                param: "messages",
                code: "chat_template_error"
            )
        case let .insufficientMemory(message):
            return OpenAIErrorEnvelope(
                message: message,
                type: "insufficient_memory_error",
                code: "insufficient_memory"
            )
        case let .localModelError(message):
            return OpenAIErrorEnvelope(
                message: message,
                type: "invalid_request_error",
                code: "local_model_error"
            )
        case let .guardrailViolation(message):
            return OpenAIErrorEnvelope(
                message: message,
                type: "invalid_request_error",
                code: "content_filter"
            )
        case let .rateLimited(message):
            return OpenAIErrorEnvelope(
                message: message,
                type: "rate_limit_error",
                code: "rate_limit_exceeded"
            )
        case let .timeout(message):
            return OpenAIErrorEnvelope(
                message: message.isEmpty ? "On-device model generation timed out." : message,
                type: "server_error",
                code: "timeout"
            )
        case .lanUnconfigured:
            return OpenAIErrorEnvelope(
                message: "Local LAN model server is not configured. Set a local model server URL in Cobalt Settings.",
                type: "service_unavailable_error",
                code: "lan_unconfigured"
            )
        case let .cloudUnconfigured(message):
            let detail = message.isEmpty
                ? "Cloud LLM provider is not configured. Add a cloud provider API key in Cobalt Settings."
                : message
            return OpenAIErrorEnvelope(
                message: detail,
                type: "service_unavailable_error",
                code: "cloud_unconfigured"
            )
        case let .upstreamError(_, message):
            return OpenAIErrorEnvelope(
                message: message,
                type: "server_error",
                code: "upstream_error"
            )
        case let .internalError(message):
            return OpenAIErrorEnvelope(
                message: message,
                type: "server_error",
                code: "internal_error"
            )
        }
    }
}

/// Abstraction over Apple's on-device `FoundationModels` runtime (Rule 6 / unit-testability).
public protocol UnkernelAppleModelBackend: Sendable {
    func status() async -> UnkernelAppleModelStatus
    func streamCompletion(_ request: OpenAIChatCompletionRequest) -> AsyncThrowingStream<OpenAIStreamEvent, Error>
    func resetSession() async
}

public extension UnkernelAppleModelBackend {
    func resetSession() async {}
}
