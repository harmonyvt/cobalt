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

/// Budget-guarded prompt preparation output ready for `MLXLMCommon.UserInput`.
public struct LocalModelTrimmedPrompt: Sendable {
    public let messages: [LocalModelNormalizedMessage]
    public let templateMessages: [[String: any Sendable]]
    public let tools: [[String: any Sendable]]?
    public let estimatedPromptTokens: Int
    public let maxInputTokens: Int
    public let reservedGenerationTokens: Int
    public let trimmedEntries: Int
    public let toolsDropped: Int
    public let compactedToolSchemas: Bool

    public init(
        messages: [LocalModelNormalizedMessage],
        templateMessages: [[String: any Sendable]],
        tools: [[String: any Sendable]]?,
        estimatedPromptTokens: Int,
        maxInputTokens: Int,
        reservedGenerationTokens: Int,
        trimmedEntries: Int,
        toolsDropped: Int,
        compactedToolSchemas: Bool
    ) {
        self.messages = messages
        self.templateMessages = templateMessages
        self.tools = tools
        self.estimatedPromptTokens = estimatedPromptTokens
        self.maxInputTokens = maxInputTokens
        self.reservedGenerationTokens = reservedGenerationTokens
        self.trimmedEntries = trimmedEntries
        self.toolsDropped = toolsDropped
        self.compactedToolSchemas = compactedToolSchemas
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

    // MARK: - On-Device Context Budget & Prompt Trimming

    private static let shellToolNames: Set<String> = ["shell", "bash", "run_shell"]
    private static let brokenWebFetchToolName = "web_fetch"

    /// Filters requested tools according to `toolChoice` and drops `fx` v0.0.20's broken `web_fetch`
    /// when a shell tool is available (since `shell` handles Brotli/zstd reliably via `web-fetch`/`curl`).
    public static func selectTools(
        from requestedTools: [OpenAITool]?,
        toolChoice: OpenAIToolChoice?
    ) -> (tools: [OpenAITool], droppedBrokenWebFetch: Bool) {
        guard let requestedTools, !requestedTools.isEmpty else {
            return ([], false)
        }
        switch toolChoice ?? .auto {
        case .none:
            return ([], false)
        case let .function(targetName):
            let matched = requestedTools.filter { $0.function.name == targetName }
            return (matched, false)
        case .required, .auto:
            let hasShell = requestedTools.contains { shellToolNames.contains($0.function.name.lowercased()) }
            guard hasShell else { return (requestedTools, false) }
            let kept = requestedTools.filter { $0.function.name.lowercased() != brokenWebFetchToolName }
            return (kept, kept.count < requestedTools.count)
        }
    }

    /// Strips verbose JSON Schema metadata (`description`, `title`, `examples`, `$comment`) and
    /// shortens top-level tool descriptions to one concise line, preserving exact parameter names,
    /// types, enums, and `required` constraints for tight on-device context budgets.
    public static func compactTools(_ tools: [OpenAITool]) -> [OpenAITool] {
        tools.map { tool in
            var copy = tool
            copy.function.description = compactToolDescription(tool.function.description)
            copy.function.parameters = tool.function.parameters.map(stripVerboseSchemaMetadata)
            return copy
        }
    }

    /// Computes a safe generation `maxTokens` ceiling so `promptTokens + maxTokens <= contextCap`.
    public static func computeGenerationMaxTokens(
        requestedMaxTokens: Int?,
        promptTokens: Int,
        contextCap: Int
    ) -> Int {
        let requested = max(64, requestedMaxTokens ?? 2_048)
        guard contextCap > 0 else { return requested }
        let headroom = max(64, contextCap - max(0, promptTokens))
        return min(requested, headroom)
    }

    /// Deterministic char-based token estimator for normalized messages + sanitized tool definitions.
    public static func estimateTokens(
        messages: [LocalModelNormalizedMessage],
        tools: [[String: any Sendable]]?
    ) -> Int {
        var totalChars = 0
        var overhead = 8

        if let tools, !tools.isEmpty {
            overhead += 32
            for tool in tools {
                overhead += 14
                if let json = compactJSONString(tool) {
                    totalChars += json.count
                }
            }
        }

        for msg in messages {
            overhead += 8
            totalChars += msg.role.count + msg.content.count
            if let name = msg.name {
                totalChars += name.count
            }
            if let calls = msg.toolCalls {
                for call in calls {
                    overhead += 12
                    totalChars += call.name.count + OpenAIJSONValue.object(call.arguments).compactJSONString().count
                }
            }
        }

        return overhead + Int(ceil(Double(totalChars) / 3.5))
    }

    /// Enforces a strict on-device input token budget (`contextCap - reserveGenerationTokens`) before
    /// prompt preparation and KV-cache allocation so `MLXLMCommon.generate` / `RotatingKVCache` never
    /// receives a prompt exceeding `maxKVSize`.
    ///
    /// Trimming order (least lossy -> most aggressive):
    /// 1. Filter `toolChoice` + drop `web_fetch` when `shell` is available.
    /// 2. Compact large prior-turn & earlier active-turn tool outputs (`> 200` chars).
    /// 3. Drop oldest prior conversation turn groups, then oldest paired active-turn tool steps
    ///    (never orphaning `tool` messages and always preserving the latest qualifying `user` message
    ///    and newest tool step).
    /// 4. Head+tail truncate oversized newest tool outputs (`> 1,600` chars).
    /// 5. Compact verbose tool JSON schemas (preserving parameter names, types, enums, required).
    /// 6. Shed lowest-priority auxiliary tools (`subagent`, `toolbox`, `ask_user_question`,
    ///    `read_tool_result`, `web_search`) before core workspace tools (`shell`, `write`, `read`).
    /// 7. Shorten leading `system` instructions (or drop as last resort when no tools remain).
    /// 8. Head+tail truncate oversized remaining tool/user/assistant messages if still over budget.
    ///
    /// When `tokenCounter` is supplied (e.g. exact `context.tokenizer.applyChatTemplate` token count),
    /// calibrates the in-memory estimator against exact counts and runs up to 3 bounded passes so the
    /// final prompt is guaranteed to fit `maxInputTokens`. Throws `UnkernelLLMError.contextLengthExceeded`
    /// only if even the minimal prompt still exceeds the budget.
    public static func trimToBudget(
        messages: [OpenAIMessage],
        tools: [OpenAITool]?,
        toolChoice: OpenAIToolChoice? = nil,
        contextCap: Int,
        requestedMaxTokens: Int? = nil,
        tokenCounter: (([[String: any Sendable]], [[String: any Sendable]]?) -> Int)? = nil
    ) throws -> LocalModelTrimmedPrompt {
        var normalized = normalizeMessages(messages)
        let selection = selectTools(from: tools, toolChoice: toolChoice)
        var activeRawTools = selection.tools
        var activeSanitizedTools = sanitizeTools(activeRawTools)
        var compactedTools = false
        var toolsDropped = selection.droppedBrokenWebFetch ? 1 : 0
        var trimmedEntries = 0

        func measureExact(_ msgs: [LocalModelNormalizedMessage], _ toolDicts: [[String: any Sendable]]?) -> Int {
            if let tokenCounter {
                return tokenCounter(msgs.map { $0.toTemplateDictionary() }, toolDicts)
            }
            return estimateTokens(messages: msgs, tools: toolDicts)
        }

        guard contextCap > 0 else {
            let count = measureExact(normalized, activeSanitizedTools)
            return LocalModelTrimmedPrompt(
                messages: normalized,
                templateMessages: normalized.map { $0.toTemplateDictionary() },
                tools: activeSanitizedTools,
                estimatedPromptTokens: count,
                maxInputTokens: count,
                reservedGenerationTokens: max(64, requestedMaxTokens ?? 1_024),
                trimmedEntries: trimmedEntries,
                toolsDropped: toolsDropped,
                compactedToolSchemas: compactedTools
            )
        }

        let defaultReserve = min(2_048, max(256, contextCap / 4))
        let effectiveReserve: Int
        if let requestedMaxTokens, requestedMaxTokens > 0 {
            effectiveReserve = min(max(256, requestedMaxTokens), max(256, contextCap / 4))
        } else {
            effectiveReserve = defaultReserve
        }
        let maxInputTokens = max(256, contextCap - effectiveReserve)

        var currentTokens = measureExact(normalized, activeSanitizedTools)
        if currentTokens <= maxInputTokens {
            return LocalModelTrimmedPrompt(
                messages: normalized,
                templateMessages: normalized.map { $0.toTemplateDictionary() },
                tools: activeSanitizedTools,
                estimatedPromptTokens: currentTokens,
                maxInputTokens: maxInputTokens,
                reservedGenerationTokens: effectiveReserve,
                trimmedEntries: trimmedEntries,
                toolsDropped: toolsDropped,
                compactedToolSchemas: compactedTools
            )
        }

        let maxPasses = tokenCounter != nil ? 3 : 1
        var scale = 1.0
        var targetTokens = maxInputTokens

        if tokenCounter != nil {
            let initialEst = max(1, estimateTokens(messages: normalized, tools: activeSanitizedTools))
            scale = min(2.5, max(0.8, Double(currentTokens) / Double(initialEst)))
            let calibratedInitial = Int(ceil(Double(initialEst) * scale))
            if calibratedInitial <= maxInputTokens {
                targetTokens = max(
                    128,
                    Int(Double(calibratedInitial) * Double(maxInputTokens) / Double(max(1, currentTokens))) - 16
                )
            }
        }

        for _ in 0..<maxPasses {
            let currentScale = scale
            let currentTarget = targetTokens
            let trimmedBeforePass = trimmedEntries
            let toolsDroppedBeforePass = toolsDropped

            func workingCount(
                _ candidateMsgs: [LocalModelNormalizedMessage],
                _ candidateTools: [[String: any Sendable]]?
            ) -> Int {
                let est = estimateTokens(messages: candidateMsgs, tools: candidateTools)
                if tokenCounter == nil { return est }
                return Int(ceil(Double(est) * currentScale))
            }

            var workingTokens = workingCount(normalized, activeSanitizedTools)
            let protectedStart = (normalized.first?.role == "system") ? 1 : 0

            // Phase 1a: compact large tool outputs strictly before the last qualifying user prompt
            if workingTokens > currentTarget {
                let lastUserIdx = lastQualifyingUserIndex(in: normalized, from: protectedStart)
                if protectedStart < lastUserIdx {
                    for idx in protectedStart..<lastUserIdx {
                        if workingTokens <= currentTarget { break }
                        if normalized[idx].role == "tool", normalized[idx].content.count > 200 {
                            let stub = "[truncated earlier tool output (\(normalized[idx].content.count) chars)]"
                            normalized[idx] = replacingContent(normalized[idx], with: stub)
                            trimmedEntries += 1
                            workingTokens = workingCount(normalized, activeSanitizedTools)
                        }
                    }
                }
            }

            // Phase 1b: compact large earlier active-turn tool outputs before the newest tool step
            if workingTokens > currentTarget {
                let lastUserIdx = lastQualifyingUserIndex(in: normalized, from: protectedStart)
                let newestStepStart = newestToolStepStartIndex(in: normalized, after: lastUserIdx)
                let activeStart = lastUserIdx + 1
                if activeStart < newestStepStart {
                    for idx in activeStart..<newestStepStart {
                        if workingTokens <= currentTarget { break }
                        if normalized[idx].role == "tool", normalized[idx].content.count > 200 {
                            let stub = "[truncated earlier tool output (\(normalized[idx].content.count) chars)]"
                            normalized[idx] = replacingContent(normalized[idx], with: stub)
                            trimmedEntries += 1
                            workingTokens = workingCount(normalized, activeSanitizedTools)
                        }
                    }
                }
            }

            // Phase 2a: drop oldest conversation groups strictly before the last qualifying user prompt
            while workingTokens > currentTarget {
                let lastUserIdx = lastQualifyingUserIndex(in: normalized, from: protectedStart)
                guard protectedStart < lastUserIdx else { break }
                let groupEnd = nextRemovableMessageGroupEnd(in: normalized, from: protectedStart, limit: lastUserIdx)
                let removeCount = max(1, groupEnd - protectedStart)
                normalized.removeSubrange(protectedStart..<(protectedStart + removeCount))
                trimmedEntries += removeCount
                workingTokens = workingCount(normalized, activeSanitizedTools)
            }

            // Phase 2b: drop oldest paired active-turn tool steps before the newest tool step
            while workingTokens > currentTarget {
                let lastUserIdx = lastQualifyingUserIndex(in: normalized, from: protectedStart)
                let newestStepStart = newestToolStepStartIndex(in: normalized, after: lastUserIdx)
                let activeStart = lastUserIdx + 1
                guard activeStart < newestStepStart else { break }
                let groupEnd = nextRemovableMessageGroupEnd(in: normalized, from: activeStart, limit: newestStepStart)
                let removeCount = max(1, groupEnd - activeStart)
                normalized.removeSubrange(activeStart..<(activeStart + removeCount))
                trimmedEntries += removeCount
                workingTokens = workingCount(normalized, activeSanitizedTools)
            }

            // Phase 2c: head+tail truncate oversized newest tool outputs (> 1,600 chars)
            if workingTokens > currentTarget {
                let lastUserIdx = lastQualifyingUserIndex(in: normalized, from: protectedStart)
                let newestStepStart = newestToolStepStartIndex(in: normalized, after: lastUserIdx)
                if newestStepStart < normalized.count {
                    for idx in newestStepStart..<normalized.count {
                        if workingTokens <= currentTarget { break }
                        if normalized[idx].role == "tool", normalized[idx].content.count > 1_600 {
                            let truncated = headTailTruncate(normalized[idx].content, headChars: 1_000, tailChars: 400)
                            normalized[idx] = replacingContent(normalized[idx], with: truncated)
                            trimmedEntries += 1
                            workingTokens = workingCount(normalized, activeSanitizedTools)
                        }
                    }
                }
            }

            // Phase 3a: compact verbose tool schemas (preserving tool names, parameter names, types, enums, required)
            if workingTokens > currentTarget, !compactedTools, !activeRawTools.isEmpty {
                compactedTools = true
                activeRawTools = compactTools(activeRawTools)
                activeSanitizedTools = sanitizeTools(activeRawTools)
                trimmedEntries += 1
                workingTokens = workingCount(normalized, activeSanitizedTools)
            }

            // Phase 3b: shed lower-priority auxiliary tools (priority < 50) first so core workspace tools
            // (`shell`, `write`, `read`, `edit`, `glob_files`, `grep_files`) survive when system prompt is bloated.
            while workingTokens > currentTarget,
                  let dropIdx = lowestPriorityToolIndex(in: activeRawTools, maxPriority: 49)
            {
                activeRawTools.remove(at: dropIdx)
                activeSanitizedTools = sanitizeTools(activeRawTools)
                toolsDropped += 1
                trimmedEntries += 1
                workingTokens = workingCount(normalized, activeSanitizedTools)
            }

            // Phase 3c: shorten oversized leading system prompt while preserving core workspace tools
            if workingTokens > currentTarget,
               let first = normalized.first,
               first.role == "system",
               !first.content.isEmpty
            {
                let nonSystem = Array(normalized.dropFirst())
                let baseTokens = workingCount(nonSystem, activeSanitizedTools)
                let remainingBudget = currentTarget - baseTokens - 24
                if remainingBudget >= 48 {
                    let fullSystem = first.content
                    var targetChars = min(fullSystem.count, max(120, Int(Double(remainingBudget) * 3.0)))
                    var attempts = 0
                    while workingTokens > currentTarget, targetChars >= 80, attempts < 6 {
                        let shortened = compactSystemText(fullSystem, maxChars: targetChars)
                        if shortened != normalized[0].content {
                            normalized[0] = replacingContent(normalized[0], with: shortened)
                            trimmedEntries += 1
                        }
                        workingTokens = workingCount(normalized, activeSanitizedTools)
                        if workingTokens <= currentTarget { break }
                        let ratio = Double(max(48, currentTarget - baseTokens - 16)) / Double(max(1, workingTokens - baseTokens))
                        let nextChars = Int(Double(targetChars) * max(0.35, min(0.8, ratio * 0.9)))
                        targetChars = (nextChars >= targetChars) ? max(0, targetChars - 160) : nextChars
                        attempts += 1
                    }
                }
            }

            // Phase 3d: if STILL over budget after shortening system instructions, shed remaining core tools
            while workingTokens > currentTarget,
                  let dropIdx = lowestPriorityToolIndex(in: activeRawTools, maxPriority: Int.max)
            {
                activeRawTools.remove(at: dropIdx)
                activeSanitizedTools = sanitizeTools(activeRawTools)
                toolsDropped += 1
                trimmedEntries += 1
                workingTokens = workingCount(normalized, activeSanitizedTools)
            }

            // Last-resort system drop when no tools remain and system alone overflows
            if workingTokens > currentTarget,
               normalized.first?.role == "system",
               (activeSanitizedTools ?? []).isEmpty
            {
                let withoutSystem = Array(normalized.dropFirst())
                if !withoutSystem.isEmpty, workingCount(withoutSystem, activeSanitizedTools) <= currentTarget {
                    normalized = withoutSystem
                    trimmedEntries += 1
                    workingTokens = workingCount(normalized, activeSanitizedTools)
                }
            }

            // Phase 3d: shrink oversized remaining tool / user / assistant messages as final guard
            if workingTokens > currentTarget {
                let startIdx = (normalized.first?.role == "system") ? 1 : 0
                for idx in startIdx..<normalized.count {
                    if workingTokens <= currentTarget { break }
                    let current = normalized[idx]
                    let threshold = current.role == "tool" ? 400 : 600
                    if current.content.count > threshold {
                        let excessTokens = max(1, workingTokens - currentTarget)
                        let shrinkChars = Int(ceil(Double(excessTokens) * 3.5)) + 128
                        let desiredChars = max(240, current.content.count - shrinkChars)
                        let headChars = max(120, (desiredChars * 2) / 3)
                        let tailChars = max(60, desiredChars - headChars)
                        if headChars + tailChars < current.content.count {
                            let truncated = headTailTruncate(current.content, headChars: headChars, tailChars: tailChars)
                            normalized[idx] = replacingContent(current, with: truncated)
                            trimmedEntries += 1
                            workingTokens = workingCount(normalized, activeSanitizedTools)
                        }
                    }
                }
            }

            // Guarantee at least one qualifying user message survives every trimming path.
            ensureQualifyingUserQuery(&normalized)

            if tokenCounter == nil {
                currentTokens = workingTokens
                break
            }

            currentTokens = measureExact(normalized, activeSanitizedTools)
            if currentTokens <= maxInputTokens {
                break
            }

            if trimmedEntries == trimmedBeforePass && toolsDropped == toolsDroppedBeforePass {
                break
            }

            let postEst = max(1, estimateTokens(messages: normalized, tools: activeSanitizedTools))
            scale = min(2.5, max(0.8, Double(currentTokens) / Double(postEst)))
            let calibratedPost = Int(ceil(Double(postEst) * scale))
            if calibratedPost <= maxInputTokens {
                targetTokens = max(
                    128,
                    Int(Double(calibratedPost) * Double(maxInputTokens) / Double(max(1, currentTokens))) - 16
                )
            } else {
                targetTokens = maxInputTokens
            }
        }

        if currentTokens > maxInputTokens {
            throw UnkernelLLMError.contextLengthExceeded(
                tokenCount: currentTokens,
                contextSize: contextCap,
                message: "Prompt requires \(currentTokens) tokens, which exceeds the on-device MLX context budget of \(maxInputTokens) input tokens (context cap: \(contextCap))."
            )
        }

        return LocalModelTrimmedPrompt(
            messages: normalized,
            templateMessages: normalized.map { $0.toTemplateDictionary() },
            tools: activeSanitizedTools,
            estimatedPromptTokens: currentTokens,
            maxInputTokens: maxInputTokens,
            reservedGenerationTokens: effectiveReserve,
            trimmedEntries: trimmedEntries,
            toolsDropped: toolsDropped,
            compactedToolSchemas: compactedTools
        )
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

    private static func compactToolDescription(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let singleLine = raw
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first(where: { !$0.isEmpty }) ?? ""
        if singleLine.isEmpty { return nil }
        if singleLine.count <= 80 { return singleLine }
        return String(singleLine.prefix(77)) + "..."
    }

    private static func stripVerboseSchemaMetadata(from dict: [String: OpenAIJSONValue]) -> [String: OpenAIJSONValue] {
        var out: [String: OpenAIJSONValue] = [:]
        out.reserveCapacity(dict.count)
        for (key, value) in dict {
            if key == "description" || key == "title" || key == "examples" || key == "$comment" {
                continue
            }
            out[key] = stripVerboseSchemaValue(value)
        }
        return out
    }

    private static func stripVerboseSchemaValue(_ value: OpenAIJSONValue) -> OpenAIJSONValue {
        switch value {
        case let .object(obj):
            return .object(stripVerboseSchemaMetadata(from: obj))
        case let .array(arr):
            return .array(arr.map(stripVerboseSchemaValue))
        default:
            return value
        }
    }

    private static func isQualifyingUserMessage(_ msg: LocalModelNormalizedMessage) -> Bool {
        guard msg.role == "user" else { return false }
        let trimmed = msg.content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        return !(trimmed.hasPrefix("<tool_response>") && trimmed.hasSuffix("</tool_response>"))
    }

    private static func lastQualifyingUserIndex(
        in messages: [LocalModelNormalizedMessage],
        from protectedStart: Int
    ) -> Int {
        guard messages.count > protectedStart else { return messages.count }
        for idx in stride(from: messages.count - 1, through: protectedStart, by: -1) {
            if isQualifyingUserMessage(messages[idx]) {
                return idx
            }
        }
        return max(protectedStart, messages.count - 1)
    }

    private static func newestToolStepStartIndex(
        in messages: [LocalModelNormalizedMessage],
        after lastUserIdx: Int
    ) -> Int {
        guard lastUserIdx + 1 < messages.count else { return messages.count }
        for idx in stride(from: messages.count - 1, through: lastUserIdx + 1, by: -1) {
            if messages[idx].role == "assistant", !(messages[idx].toolCalls ?? []).isEmpty {
                return idx
            }
        }
        return messages.count
    }

    private static func nextRemovableMessageGroupEnd(
        in messages: [LocalModelNormalizedMessage],
        from start: Int,
        limit: Int
    ) -> Int {
        guard start < limit else { return start }
        if messages[start].role == "assistant", !(messages[start].toolCalls ?? []).isEmpty {
            var end = start + 1
            while end < limit, messages[end].role == "tool" {
                end += 1
            }
            return end
        }
        return start + 1
    }

    private static func replacingContent(
        _ msg: LocalModelNormalizedMessage,
        with newContent: String
    ) -> LocalModelNormalizedMessage {
        LocalModelNormalizedMessage(
            role: msg.role,
            content: newContent,
            name: msg.name,
            toolCallId: msg.toolCallId,
            toolCalls: msg.toolCalls
        )
    }

    private static func headTailTruncate(_ text: String, headChars: Int, tailChars: Int) -> String {
        guard text.count > headChars + tailChars + 32 else { return text }
        let head = String(text.prefix(headChars))
        let tail = String(text.suffix(tailChars))
        let omitted = max(0, text.count - headChars - tailChars)
        return "\(head)\n[... truncated \(omitted) chars ...]\n\(tail)"
    }

    private static func lowestPriorityToolIndex(in tools: [OpenAITool], maxPriority: Int) -> Int? {
        func priority(for name: String) -> Int {
            switch name.lowercased() {
            case "shell", "bash", "run_shell": return 100
            case "write_file", "write": return 95
            case "read_file", "read": return 90
            case "edit_file", "edit": return 80
            case "glob_files", "find", "list_files": return 70
            case "grep_files", "grep": return 65
            case "web_search": return 25
            case "read_tool_result": return 20
            case "ask_user_question": return 15
            case "toolbox": return 10
            case "subagent": return 5
            case "web_fetch": return 1
            default: return 40
            }
        }
        var bestIdx: Int?
        var lowestScore = Int.max
        for (idx, tool) in tools.enumerated() {
            let score = priority(for: tool.function.name)
            guard score <= maxPriority else { continue }
            if score < lowestScore {
                lowestScore = score
                bestIdx = idx
            }
        }
        return bestIdx
    }

    private static func compactSystemText(_ text: String, maxChars: Int) -> String {
        guard text.count > maxChars, maxChars > 40 else { return text }
        let suffix = "\n[system instructions shortened for on-device context window]"
        let keepChars = max(32, maxChars - suffix.count)
        let prefix = String(text.prefix(keepChars))
        if let lastNewline = prefix.lastIndex(of: "\n"),
           prefix.distance(from: prefix.startIndex, to: lastNewline) > keepChars / 2
        {
            return String(prefix[..<lastNewline]) + suffix
        }
        return prefix + suffix
    }

    private static func ensureQualifyingUserQuery(_ messages: inout [LocalModelNormalizedMessage]) {
        if messages.contains(where: isQualifyingUserMessage) {
            return
        }
        let insertIdx = (messages.first?.role == "system") ? 1 : 0
        messages.insert(LocalModelNormalizedMessage(role: "user", content: "Continue."), at: insertIdx)
    }
}
