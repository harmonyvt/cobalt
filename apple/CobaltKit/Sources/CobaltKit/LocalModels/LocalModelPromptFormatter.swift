import Foundation

// MARK: - Normalized Chat Message & Tool Call

/// Normalized tool call whose arguments are always decoded into a sanitized JSON object
/// (never left as a raw JSON string that breaks Qwen3.5 / Jinja `arguments|items` loops).
public struct LocalModelNormalizedToolCall: Sendable, Equatable {
    public let id: String
    public let type: String
    public let name: String
    public let arguments: [String: OpenAIJSONValue]

    public init(
        id: String,
        type: String = "function",
        name: String,
        arguments: [String: OpenAIJSONValue]
    ) {
        self.id = id
        self.type = type
        self.name = name
        self.arguments = arguments
    }

    public func toTemplateDictionary() -> [String: any Sendable] {
        [
            "id": id,
            "type": type,
            "function": [
                "name": name,
                "arguments": LocalModelPromptFormatter.sanitizeJSONObject(arguments),
            ] as [String: any Sendable],
        ]
    }
}

/// Normalized chat message safe for strict Hugging Face Jinja chat templates
/// (Qwen 3.5, Ternary Bonsai 2, LFM 3, Ministral 3, etc.).
public struct LocalModelNormalizedMessage: Sendable, Equatable {
    public let role: String
    public let content: String
    public let name: String?
    public let toolCallId: String?
    public let toolCalls: [LocalModelNormalizedToolCall]?

    public init(
        role: String,
        content: String,
        name: String? = nil,
        toolCallId: String? = nil,
        toolCalls: [LocalModelNormalizedToolCall]? = nil
    ) {
        self.role = role
        self.content = content
        self.name = name
        self.toolCallId = toolCallId
        self.toolCalls = toolCalls
    }

    public func toTemplateDictionary() -> [String: any Sendable] {
        var dict: [String: any Sendable] = [
            "role": role,
            "content": content,
        ]
        if let name, !name.isEmpty {
            dict["name"] = name
        }
        if let toolCallId, !toolCallId.isEmpty {
            dict["tool_call_id"] = toolCallId
        }
        if let toolCalls, !toolCalls.isEmpty {
            dict["tool_calls"] = toolCalls.map { $0.toTemplateDictionary() }
        }
        return dict
    }
}

// MARK: - Prompt Normalization, Tool Sanitization & Resilient Fallback

/// Pure, zero-dependency prompt normalizer, tool schema sanitizer, resilient fallback formatter,
/// and deterministic error classifier for downloaded on-device MLX models.
public enum LocalModelPromptFormatter: Sendable {

    // MARK: - Message Normalization

    /// Flattens OpenAI message content (plain string or multimodal parts array) to text.
    public static func flattenMessageContent(_ content: OpenAIMessageContent?) -> String {
        guard let content else { return "" }
        switch content {
        case let .text(str):
            return str
        case let .parts(parts):
            return parts.compactMap { part in
                if let text = part.text, !text.isEmpty {
                    return text
                }
                if part.imageUrl != nil {
                    return "[image attached]"
                }
                return nil
            }.joined(separator: "\n")
        }
    }

    /// Normalizes arbitrary OpenAI chat messages so strict Jinja chat templates (notably Qwen 3.5 /
    /// Ternary Bonsai 2) never trigger `raise_exception(...)`:
    /// - Merges any `developer` and all `system` messages (even repeated or mid-conversation) into
    ///   a single leading `system` message.
    /// - Maps legacy `function` → `tool`, `model` → `assistant`, and unknown roles → `user`.
    /// - Parses assistant `tool_calls[].function.arguments` JSON strings into sanitized dictionaries
    ///   so Jinja `arguments|items` iterates cleanly without dropping parameters.
    /// - Guarantees at least one non-tool-response `user` query exists so Qwen 3.5's reverse scan
    ///   never raises `No user query found in messages.`
    public static func normalizeMessages(_ messages: [OpenAIMessage]) -> [LocalModelNormalizedMessage] {
        var systemParts: [String] = []
        var body: [LocalModelNormalizedMessage] = []

        for msg in messages {
            let rawRole = msg.role.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let flattened = flattenMessageContent(msg.content)

            switch rawRole {
            case "system", "developer":
                let trimmed = flattened.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    systemParts.append(trimmed)
                }

            case "user":
                body.append(
                    LocalModelNormalizedMessage(
                        role: "user",
                        content: flattened,
                        name: nonEmpty(msg.name)
                    )
                )

            case "assistant", "model":
                let normalizedCalls = normalizeToolCalls(msg.toolCalls)
                body.append(
                    LocalModelNormalizedMessage(
                        role: "assistant",
                        content: flattened,
                        name: nonEmpty(msg.name),
                        toolCalls: normalizedCalls
                    )
                )

            case "tool", "function":
                body.append(
                    LocalModelNormalizedMessage(
                        role: "tool",
                        content: flattened,
                        name: nonEmpty(msg.name),
                        toolCallId: nonEmpty(msg.toolCallId)
                    )
                )

            default:
                let trimmed = flattened.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                let labeled = rawRole.isEmpty ? trimmed : "[\(rawRole)] \(trimmed)"
                body.append(
                    LocalModelNormalizedMessage(
                        role: "user",
                        content: labeled
                    )
                )
            }
        }

        // Qwen 3.5 / Ternary Bonsai 2 raises `No user query found in messages.` unless at least one
        // `user` message exists whose trimmed content is NOT wrapped in `<tool_response>...</tool_response>`.
        let hasQualifyingUserQuery = body.contains { msg in
            guard msg.role == "user" else { return false }
            let trimmed = msg.content.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { return false }
            return !(trimmed.hasPrefix("<tool_response>") && trimmed.hasSuffix("</tool_response>"))
        }

        if !hasQualifyingUserQuery {
            if let firstUserIdx = body.firstIndex(where: { $0.role == "user" }) {
                let existing = body[firstUserIdx]
                let trimmed = existing.content.trimmingCharacters(in: .whitespacesAndNewlines)
                let replacement = trimmed.isEmpty ? "Continue." : "User context:\n\(trimmed)"
                body[firstUserIdx] = LocalModelNormalizedMessage(
                    role: "user",
                    content: replacement,
                    name: existing.name
                )
            } else {
                body.insert(
                    LocalModelNormalizedMessage(role: "user", content: "Continue."),
                    at: 0
                )
            }
        }

        var result: [LocalModelNormalizedMessage] = []
        if !systemParts.isEmpty {
            result.append(
                LocalModelNormalizedMessage(
                    role: "system",
                    content: systemParts.joined(separator: "\n\n")
                )
            )
        }
        result.append(contentsOf: body)
        return result
    }

    /// Convenience helper returning template-ready `[String: any Sendable]` dictionaries.
    public static func templateMessages(from messages: [OpenAIMessage]) -> [[String: any Sendable]] {
        normalizeMessages(messages).map { $0.toTemplateDictionary() }
    }

    /// Secondary normalizer for chat templates that enforce strict `user`/`assistant` alternation
    /// (such as Mistral/Llama variants) after an optional leading `system` message.
    public static func normalizeForStrictAlternation(
        _ messages: [[String: any Sendable]]
    ) -> [[String: any Sendable]] {
        var systemParts: [String] = []
        var turns: [(role: String, content: String)] = []

        for msg in messages {
            let role = (msg["role"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased() ?? "user"
            let content = (msg["content"] as? String) ?? ""

            switch role {
            case "system", "developer":
                let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    systemParts.append(trimmed)
                }

            case "tool", "function":
                let toolText = "<tool_response>\n\(content)\n</tool_response>"
                appendMergingRole(&turns, role: "user", content: toolText)

            case "assistant", "model":
                var combined = content
                if let calls = msg["tool_calls"] as? [[String: any Sendable]], !calls.isEmpty {
                    let rendered = renderToolCallsXML(calls)
                    combined = combined.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        ? rendered
                        : "\(combined)\n\n\(rendered)"
                }
                appendMergingRole(&turns, role: "assistant", content: combined)

            default:
                appendMergingRole(&turns, role: "user", content: content)
            }
        }

        // Strict alternation templates require the first non-system message to be `user`.
        if turns.first?.role != "user" {
            turns.insert((role: "user", content: "Continue."), at: 0)
        }

        var output: [[String: any Sendable]] = []
        if !systemParts.isEmpty {
            output.append([
                "role": "system",
                "content": systemParts.joined(separator: "\n\n"),
            ])
        }
        for turn in turns {
            output.append([
                "role": turn.role,
                "content": turn.content,
            ])
        }
        return output
    }

    // MARK: - Tool Schema Sanitization

    /// Converts OpenAI tool definitions into `swift-jinja`-safe dictionaries with zero `NSNull`
    /// values, zero `Optional` wrappers, and finite numeric primitives only.
    public static func sanitizeTools(_ tools: [OpenAITool]?) -> [[String: any Sendable]]? {
        guard let tools, !tools.isEmpty else { return nil }
        var out: [[String: any Sendable]] = []
        out.reserveCapacity(tools.count)

        for tool in tools {
            let name = tool.function.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { continue }
            var fn: [String: any Sendable] = ["name": name]
            if let desc = tool.function.description, !desc.isEmpty {
                fn["description"] = desc
            }
            if let params = tool.function.parameters {
                fn["parameters"] = sanitizeJSONObject(params)
            }
            let toolType = tool.type.trimmingCharacters(in: .whitespacesAndNewlines)
            out.append([
                "type": toolType.isEmpty ? "function" : toolType,
                "function": fn,
            ])
        }

        return out.isEmpty ? nil : out
    }

    /// Recursively converts `[String: OpenAIJSONValue]` into a `Sendable` dictionary, stripping
    /// `.null` entries so `swift-jinja`'s `Value(any:)` never fails on `NSNull`.
    public static func sanitizeJSONObject(_ dict: [String: OpenAIJSONValue]) -> [String: any Sendable] {
        var result: [String: any Sendable] = [:]
        result.reserveCapacity(dict.count)
        for (key, value) in dict {
            if let sanitized = sanitizeJSONValue(value) {
                result[key] = sanitized
            }
        }
        return result
    }

    /// Converts a single `OpenAIJSONValue` to a `swift-jinja`-safe `Sendable` value, returning `nil` for `.null`.
    public static func sanitizeJSONValue(_ value: OpenAIJSONValue) -> (any Sendable)? {
        switch value {
        case .null:
            return nil
        case let .bool(b):
            return b
        case let .int(i):
            return i
        case let .double(d):
            return d.isFinite ? d : 0.0
        case let .string(s):
            return s
        case let .array(arr):
            return arr.compactMap(sanitizeJSONValue)
        case let .object(dict):
            return sanitizeJSONObject(dict)
        }
    }

    // MARK: - Resilient Fallback Formatter

    /// Renders a deterministic prompt string when a model's `chat_template.jinja` fails or is missing.
    ///
    /// When `supportsChatML` is true (tokenizer has `<|im_start|>` and `<|im_end|>` special tokens,
    /// as on Qwen 3.5 / Ternary Bonsai 2 / LFM), produces the native Qwen 3.5 ChatML wire format
    /// including `<tools>`, `<tool_call>`, `<tool_response>`, and `<think>` control tags.
    /// Otherwise emits a clean plain-text transcript.
    public static func formatFallbackPrompt(
        messages: [[String: any Sendable]],
        tools: [[String: any Sendable]]?,
        additionalContext: [String: any Sendable]?,
        supportsChatML: Bool
    ) -> String {
        if supportsChatML {
            return formatChatMLFallback(
                messages: messages,
                tools: tools,
                additionalContext: additionalContext
            )
        }
        return formatPlainTextFallback(messages: messages, tools: tools)
    }

    private static func formatChatMLFallback(
        messages: [[String: any Sendable]],
        tools: [[String: any Sendable]]?,
        additionalContext: [String: any Sendable]?
    ) -> String {
        var out = ""
        let hasTools = (tools?.isEmpty == false)

        var leadingSystemContent: String?
        var bodyStartIndex = 0
        if let first = messages.first,
           let role = (first["role"] as? String)?.lowercased(),
           role == "system" || role == "developer"
        {
            leadingSystemContent = ((first["content"] as? String) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            bodyStartIndex = 1
        }

        // Gather any extra non-leading system/developer messages defensively.
        var extraSystemParts: [String] = []
        var nonSystemMessages: [[String: any Sendable]] = []
        for msg in messages.dropFirst(bodyStartIndex) {
            let role = (msg["role"] as? String)?.lowercased() ?? "user"
            if role == "system" || role == "developer" {
                let text = ((msg["content"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty { extraSystemParts.append(text) }
            } else {
                nonSystemMessages.append(msg)
            }
        }

        let mergedSystem: String = {
            var parts: [String] = []
            if let leadingSystemContent, !leadingSystemContent.isEmpty {
                parts.append(leadingSystemContent)
            }
            parts.append(contentsOf: extraSystemParts)
            return parts.joined(separator: "\n\n")
        }()

        if hasTools, let tools {
            out += "<|im_start|>system\n"
            out += "# Tools\n\nYou have access to the following functions:\n\n<tools>"
            for tool in tools {
                if let json = compactJSONString(tool) {
                    out += "\n\(json)"
                }
            }
            out += "\n</tools>"
            out += "\n\nIf you choose to call a function ONLY reply in the following format with NO suffix:\n\n"
            out += "<tool_call>\n<function=example_function_name>\n<parameter=example_parameter_1>\nvalue_1\n</parameter>\n</function>\n</tool_call>"
            if !mergedSystem.isEmpty {
                out += "\n\n\(mergedSystem)"
            }
            out += "<|im_end|>\n"
        } else if !mergedSystem.isEmpty {
            out += "<|im_start|>system\n\(mergedSystem)<|im_end|>\n"
        }

        var idx = 0
        while idx < nonSystemMessages.count {
            let msg = nonSystemMessages[idx]
            let role = (msg["role"] as? String)?.lowercased() ?? "user"
            let content = ((msg["content"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

            switch role {
            case "user":
                out += "<|im_start|>user\n\(content)<|im_end|>\n"
                idx += 1

            case "assistant", "model":
                out += "<|im_start|>assistant\n\(content)"
                if let toolCalls = msg["tool_calls"] as? [[String: any Sendable]], !toolCalls.isEmpty {
                    let rendered = renderToolCallsXML(toolCalls)
                    if !content.isEmpty {
                        out += "\n\n"
                    }
                    out += rendered
                }
                out += "<|im_end|>\n"
                idx += 1

            case "tool", "function":
                out += "<|im_start|>user"
                while idx < nonSystemMessages.count {
                    let tRole = (nonSystemMessages[idx]["role"] as? String)?.lowercased() ?? ""
                    guard tRole == "tool" || tRole == "function" else { break }
                    let tContent = ((nonSystemMessages[idx]["content"] as? String) ?? "")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    out += "\n<tool_response>\n\(tContent)\n</tool_response>"
                    idx += 1
                }
                out += "<|im_end|>\n"

            default:
                out += "<|im_start|>user\n\(content)<|im_end|>\n"
                idx += 1
            }
        }

        out += "<|im_start|>assistant\n"
        if let enableThinking = additionalContext?["enable_thinking"] as? Bool {
            out += enableThinking ? "<think>\n" : "<think>\n\n</think>\n\n"
        }
        return out
    }

    private static func formatPlainTextFallback(
        messages: [[String: any Sendable]],
        tools: [[String: any Sendable]]?
    ) -> String {
        var sections: [String] = []
        if let tools, !tools.isEmpty {
            let renderedTools = tools.compactMap(compactJSONString).joined(separator: "\n")
            if !renderedTools.isEmpty {
                sections.append("Available tools:\n\(renderedTools)")
            }
        }
        for msg in messages {
            let role = ((msg["role"] as? String) ?? "user").capitalized
            let content = ((msg["content"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !content.isEmpty {
                sections.append("\(role):\n\(content)")
            }
        }
        sections.append("Assistant:")
        return sections.joined(separator: "\n\n") + "\n"
    }

    // MARK: - Deterministic Error Extraction & Classification

    /// Extracts a human-readable error message from Swift errors including `Jinja.TemplateException`
    /// (whose `message` property is internal and therefore omitted from `localizedDescription`).
    public static func extractReadableErrorMessage(_ error: Error) -> String {
        if let llmError = error as? UnkernelLLMError {
            return llmError.openAIErrorEnvelope.error.message
        }

        // Reflect `message` / `description` stored properties (e.g. `Jinja.TemplateException.message`).
        let typeName = String(reflecting: type(of: error))
        if typeName.localizedCaseInsensitiveContains("TemplateException")
            || typeName.localizedCaseInsensitiveContains("Jinja")
        {
            if let reflected = reflectErrorMessage(error), !reflected.isEmpty {
                return "Chat template error: \(reflected)"
            }
            let described = String(describing: error).trimmingCharacters(in: .whitespacesAndNewlines)
            if !described.isEmpty, !described.hasPrefix("TemplateException(") {
                return "Chat template error: \(described)"
            }
            return "Chat template error (\(type(of: error)))."
        }

        let localized = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        if !localized.isEmpty {
            return localized
        }
        return String(describing: error)
    }

    /// Maps local MLX / tokenizer / Jinja / OOM errors into structured `UnkernelLLMError` cases
    /// so deterministic failures return non-retryable HTTP `400`/`422` instead of retryable HTTP `500`.
    public static func classifyError(
        _ error: Error,
        defaultToNonRetryableLocalError: Bool = false
    ) -> UnkernelLLMError {
        if let llmError = error as? UnkernelLLMError {
            return llmError
        }

        let typeName = String(reflecting: type(of: error)).lowercased()
        let message = extractReadableErrorMessage(error)
        let lower = message.lowercased()

        if typeName.contains("jinja")
            || typeName.contains("templateexception")
            || typeName.contains("tokenizererror")
            || lower.contains("jinja")
            || lower.contains("templateexception")
            || lower.contains("chat template")
        {
            return .templateError(message)
        }

        if lower.contains("not enough free process memory")
            || lower.contains("insufficient memory")
            || lower.contains("out of memory")
            || lower.contains("memory limit")
            || lower.contains("jetsam")
            || lower.contains("enomem")
        {
            return .insufficientMemory(message)
        }

        if lower.contains("context length") || lower.contains("maximum context") || lower.contains("too many tokens") {
            return .contextLengthExceeded(tokenCount: 0, contextSize: 0, message: message)
        }

        if error is DecodingError {
            return .invalidRequest("Invalid model input: \(message)")
        }

        if defaultToNonRetryableLocalError {
            return .localModelError(message)
        }
        return .internalError(message)
    }

    // MARK: - Private Helpers

    private static func nonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    private static func normalizeToolCalls(_ toolCalls: [OpenAIToolCall]?) -> [LocalModelNormalizedToolCall]? {
        guard let toolCalls, !toolCalls.isEmpty else { return nil }
        return toolCalls.enumerated().map { idx, tc in
            let id = nonEmpty(tc.id) ?? "call_\(idx + 1)"
            let type = nonEmpty(tc.type) ?? "function"
            let name = nonEmpty(tc.function.name) ?? "tool"
            let args = parseToolArguments(tc.function.arguments)
            return LocalModelNormalizedToolCall(id: id, type: type, name: name, arguments: args)
        }
    }

    private static func parseToolArguments(_ raw: String) -> [String: OpenAIJSONValue] {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "{}" else { return [:] }
        if let data = trimmed.data(using: .utf8),
           let decoded = try? JSONDecoder().decode(OpenAIJSONValue.self, from: data),
           case let .object(dict) = decoded
        {
            return stripNulls(dict)
        }
        return ["raw": .string(trimmed)]
    }

    private static func stripNulls(_ dict: [String: OpenAIJSONValue]) -> [String: OpenAIJSONValue] {
        var out: [String: OpenAIJSONValue] = [:]
        out.reserveCapacity(dict.count)
        for (k, v) in dict {
            switch v {
            case .null:
                continue
            case let .object(nested):
                out[k] = .object(stripNulls(nested))
            case let .array(arr):
                out[k] = .array(stripNullsFromArray(arr))
            case let .double(d):
                out[k] = .double(d.isFinite ? d : 0.0)
            default:
                out[k] = v
            }
        }
        return out
    }

    private static func stripNullsFromArray(_ arr: [OpenAIJSONValue]) -> [OpenAIJSONValue] {
        arr.compactMap { item -> OpenAIJSONValue? in
            switch item {
            case .null:
                return nil
            case let .object(nested):
                return .object(stripNulls(nested))
            case let .array(nested):
                return .array(stripNullsFromArray(nested))
            case let .double(d):
                return .double(d.isFinite ? d : 0.0)
            default:
                return item
            }
        }
    }

    private static func appendMergingRole(
        _ turns: inout [(role: String, content: String)],
        role: String,
        content: String
    ) {
        if let last = turns.last, last.role == role {
            let merged: String
            if last.content.isEmpty {
                merged = content
            } else if content.isEmpty {
                merged = last.content
            } else {
                merged = "\(last.content)\n\n\(content)"
            }
            turns[turns.count - 1] = (role: role, content: merged)
        } else {
            turns.append((role: role, content: content))
        }
    }

    private static func renderToolCallsXML(_ calls: [[String: any Sendable]]) -> String {
        var blocks: [String] = []
        for call in calls {
            let fn = (call["function"] as? [String: any Sendable]) ?? call
            let name = (fn["name"] as? String) ?? "tool"
            var block = "<tool_call>\n<function=\(name)>\n"
            if let args = fn["arguments"] as? [String: any Sendable] {
                for key in args.keys.sorted() {
                    let val = args[key]
                    let renderedVal: String
                    if let s = val as? String {
                        renderedVal = s
                    } else if let obj = val, let json = compactJSONString(obj) {
                        renderedVal = json
                    } else if let obj = val {
                        renderedVal = String(describing: obj)
                    } else {
                        renderedVal = ""
                    }
                    block += "<parameter=\(key)>\n\(renderedVal)\n</parameter>\n"
                }
            } else if let rawArgs = fn["arguments"] as? String, !rawArgs.isEmpty {
                block += "<parameter=arguments>\n\(rawArgs)\n</parameter>\n"
            }
            block += "</function>\n</tool_call>"
            blocks.append(block)
        }
        return blocks.joined(separator: "\n")
    }

    private static func compactJSONString(_ value: Any) -> String? {
        guard JSONSerialization.isValidJSONObject(value),
              let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]),
              let str = String(data: data, encoding: .utf8)
        else {
            return nil
        }
        return str
    }

    private static func reflectErrorMessage(_ error: Error) -> String? {
        let mirror = Mirror(reflecting: error)
        for child in mirror.children where child.label == "message" {
            if let str = child.value as? String {
                return str
            }
            let innerMirror = Mirror(reflecting: child.value)
            if innerMirror.displayStyle == .optional,
               let unwrapped = innerMirror.children.first?.value as? String
            {
                return unwrapped
            }
        }
        return nil
    }
}
