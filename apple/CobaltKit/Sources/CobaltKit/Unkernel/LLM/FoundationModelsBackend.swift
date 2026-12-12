import Foundation
#if canImport(FoundationModels) && !os(tvOS)
import FoundationModels
#endif
#if canImport(ImageIO)
import ImageIO
#endif

// MARK: - Fallback Backend & Factory

/// Always-unavailable backend used on platforms/OS versions without `FoundationModels` 27.0+,
/// or when Apple Intelligence is not available.
public struct UnavailableAppleModelBackend: UnkernelAppleModelBackend {
    public let reason: String

    public init(reason: String = "Apple FoundationModels requires iOS 27.0 or macOS 27.0.") {
        self.reason = reason
    }

    public func status() async -> UnkernelAppleModelStatus {
        .unavailable(reason: reason)
    }

    public func streamCompletion(_ request: OpenAIChatCompletionRequest) -> AsyncThrowingStream<OpenAIStreamEvent, Error> {
        let message = reason
        return AsyncThrowingStream { continuation in
            continuation.finish(throwing: UnkernelLLMError.modelUnavailable(message))
        }
    }
}

/// Constructs the platform-appropriate default `UnkernelAppleModelBackend`.
public enum UnkernelAppleModelBackendFactory {
    public static func makeDefault() -> any UnkernelAppleModelBackend {
        #if canImport(FoundationModels) && !os(tvOS)
        if #available(iOS 27.0, macOS 27.0, *) {
            return FoundationModelsBackend()
        }
        #endif
        return UnavailableAppleModelBackend()
    }
}

// MARK: - FoundationModels 27.0+ Implementation

#if canImport(FoundationModels) && !os(tvOS)

/// Converts OpenAI tool / response JSON Schemas into Apple `DynamicGenerationSchema` and `GenerationSchema`.
@available(iOS 26.0, macOS 26.0, *)
public enum OpenAIJSONSchemaConverter {
    /// Builds a compiled `GenerationSchema` from an OpenAI function parameter JSON Schema dictionary.
    public static func makeGenerationSchema(
        name: String,
        description: String? = nil,
        parameters: [String: OpenAIJSONValue]?
    ) throws -> GenerationSchema {
        var allocator = UniqueNameAllocator()
        let rootName = allocator.allocate(sanitizedName(name, fallback: "ToolArguments"))
        let defs = extractDefinitions(from: parameters)
        let dynamicRoot = buildRootObjectSchema(
            name: rootName,
            description: description,
            schema: parameters ?? [:],
            definitions: defs,
            allocator: &allocator,
            visitingRefs: []
        )
        return try GenerationSchema(root: dynamicRoot, dependencies: [])
    }

    /// Builds a `DynamicGenerationSchema` for an OpenAI JSON Schema node.
    public static func makeDynamicSchema(
        name: String,
        description: String? = nil,
        schema: [String: OpenAIJSONValue]
    ) -> DynamicGenerationSchema {
        var allocator = UniqueNameAllocator()
        let rootName = allocator.allocate(sanitizedName(name, fallback: "Schema"))
        let defs = extractDefinitions(from: schema)
        return buildSchemaNode(
            preferredName: rootName,
            fallbackDescription: description,
            schema: schema,
            definitions: defs,
            allocator: &allocator,
            visitingRefs: []
        )
    }

    /// Converts an array of OpenAI tool definitions into `Transcript.ToolDefinition` values.
    public static func makeToolDefinitions(from tools: [OpenAITool]) throws -> [Transcript.ToolDefinition] {
        try tools.map { tool in
            let schema = try makeGenerationSchema(
                name: tool.function.name,
                description: tool.function.description,
                parameters: tool.function.parameters
            )
            return Transcript.ToolDefinition(
                name: tool.function.name,
                description: tool.function.description ?? "",
                parameters: schema
            )
        }
    }

    /// Converts OpenAI tool definitions into compact `Transcript.ToolDefinition` values with verbose
    /// property descriptions stripped and top-level descriptions shortened, preserving exact parameter
    /// names, types, enums, and required constraints for tight on-device context budgets (e.g. 4,096 tokens).
    public static func makeCompactToolDefinitions(from tools: [OpenAITool]) throws -> [Transcript.ToolDefinition] {
        try tools.map { tool in
            let strippedParams = tool.function.parameters.map(stripDescriptions)
            let shortDesc = compactToolDescription(tool.function.description)
            let schema = try makeGenerationSchema(
                name: tool.function.name,
                description: nil,
                parameters: strippedParams
            )
            return Transcript.ToolDefinition(
                name: tool.function.name,
                description: shortDesc,
                parameters: schema
            )
        }
    }

    private static func compactToolDescription(_ raw: String?) -> String {
        guard let raw else { return "" }
        let singleLine = raw
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first(where: { !$0.isEmpty }) ?? ""
        if singleLine.count <= 80 {
            return singleLine
        }
        return String(singleLine.prefix(77)) + "..."
    }

    private static func stripDescriptions(from dict: [String: OpenAIJSONValue]) -> [String: OpenAIJSONValue] {
        var out: [String: OpenAIJSONValue] = [:]
        out.reserveCapacity(dict.count)
        for (key, value) in dict {
            if key == "description" || key == "title" || key == "examples" || key == "$comment" {
                continue
            }
            out[key] = stripDescriptionsValue(value)
        }
        return out
    }

    private static func stripDescriptionsValue(_ value: OpenAIJSONValue) -> OpenAIJSONValue {
        switch value {
        case let .object(obj):
            return .object(stripDescriptions(from: obj))
        case let .array(arr):
            return .array(arr.map(stripDescriptionsValue))
        default:
            return value
        }
    }

    // MARK: Internal Schema Translation

    private struct UniqueNameAllocator {
        private var used: Set<String> = []

        mutating func allocate(_ base: String) -> String {
            if used.insert(base).inserted {
                return base
            }
            var suffix = 2
            while true {
                let candidate = "\(base)_\(suffix)"
                if used.insert(candidate).inserted {
                    return candidate
                }
                suffix += 1
            }
        }
    }

    private static func sanitizedName(_ raw: String, fallback: String) -> String {
        let filtered = raw.unicodeScalars.map { scalar -> Character in
            if CharacterSet.alphanumerics.contains(scalar) || scalar == "_" {
                return Character(scalar)
            }
            return "_"
        }
        var result = String(filtered)
        while result.contains("__") {
            result = result.replacingOccurrences(of: "__", with: "_")
        }
        result = result.trimmingCharacters(in: CharacterSet(charactersIn: "_"))
        if result.isEmpty {
            return fallback
        }
        if let first = result.unicodeScalars.first, CharacterSet.decimalDigits.contains(first) {
            return "T_\(result)"
        }
        return result
    }

    private static func extractDefinitions(from root: [String: OpenAIJSONValue]?) -> [String: [String: OpenAIJSONValue]] {
        guard let root else { return [:] }
        var defs: [String: [String: OpenAIJSONValue]] = [:]
        for containerKey in ["$defs", "definitions"] {
            if let table = root[containerKey]?.objectValue {
                for (key, value) in table {
                    if let obj = value.objectValue {
                        defs[key] = obj
                    }
                }
            }
        }
        return defs
    }

    private static func resolveRef(
        _ ref: String,
        definitions: [String: [String: OpenAIJSONValue]]
    ) -> [String: OpenAIJSONValue]? {
        for prefix in ["#/$defs/", "#/definitions/"] {
            if ref.hasPrefix(prefix) {
                let key = String(ref.dropFirst(prefix.count))
                return definitions[key]
            }
        }
        return nil
    }

    private static func buildRootObjectSchema(
        name: String,
        description: String?,
        schema: [String: OpenAIJSONValue],
        definitions: [String: [String: OpenAIJSONValue]],
        allocator: inout UniqueNameAllocator,
        visitingRefs: Set<String>
    ) -> DynamicGenerationSchema {
        let desc = schema["description"]?.stringValue ?? description
        let rawProps = schema["properties"]?.objectValue ?? [:]
        let requiredSet = Set(schema["required"]?.arrayValue?.compactMap(\.stringValue) ?? [])

        let properties: [DynamicGenerationSchema.Property] = rawProps.keys.sorted().map { propName in
            let propSchema = rawProps[propName]?.objectValue ?? [:]
            let propDescription = propSchema["description"]?.stringValue
            let nullable = isNullableSchema(propSchema)
            let isOptional = !requiredSet.contains(propName) || nullable
            let childName = allocator.allocate(sanitizedName("\(name)_\(propName)", fallback: "\(name)_Prop"))
            let childDynamic = buildSchemaNode(
                preferredName: childName,
                fallbackDescription: propDescription,
                schema: propSchema,
                definitions: definitions,
                allocator: &allocator,
                visitingRefs: visitingRefs
            )
            return DynamicGenerationSchema.Property(
                name: propName,
                description: propDescription,
                schema: childDynamic,
                isOptional: isOptional
            )
        }

        return DynamicGenerationSchema(name: name, description: desc, properties: properties)
    }

    private static func buildSchemaNode(
        preferredName: String,
        fallbackDescription: String?,
        schema: [String: OpenAIJSONValue],
        definitions: [String: [String: OpenAIJSONValue]],
        allocator: inout UniqueNameAllocator,
        visitingRefs: Set<String>
    ) -> DynamicGenerationSchema {
        // Resolve local $ref when available (with cycle guard)
        if let ref = schema["$ref"]?.stringValue,
           !visitingRefs.contains(ref),
           let target = resolveRef(ref, definitions: definitions)
        {
            var nextVisited = visitingRefs
            nextVisited.insert(ref)
            return buildSchemaNode(
                preferredName: preferredName,
                fallbackDescription: schema["description"]?.stringValue ?? fallbackDescription,
                schema: target,
                definitions: definitions,
                allocator: &allocator,
                visitingRefs: nextVisited
            )
        }

        let desc = schema["description"]?.stringValue ?? fallbackDescription

        // Handle enum values first
        if let enumValues = schema["enum"]?.arrayValue, !enumValues.isEmpty {
            let stringChoices = enumValues.compactMap(\.stringValue)
            if stringChoices.count == enumValues.count {
                return DynamicGenerationSchema(type: String.self, guides: [.anyOf(stringChoices)])
            }
        }

        // Handle const value
        if let constString = schema["const"]?.stringValue {
            return DynamicGenerationSchema(type: String.self, guides: [.constant(constString)])
        }

        // Handle anyOf / oneOf unions (stripping null branches)
        for unionKey in ["anyOf", "oneOf"] {
            if let branches = schema[unionKey]?.arrayValue?.compactMap(\.objectValue), !branches.isEmpty {
                let nonNull = branches.filter { $0["type"]?.stringValue != "null" }
                if nonNull.count == 1, let single = nonNull.first {
                    return buildSchemaNode(
                        preferredName: preferredName,
                        fallbackDescription: desc,
                        schema: single,
                        definitions: definitions,
                        allocator: &allocator,
                        visitingRefs: visitingRefs
                    )
                }
                if nonNull.count > 1 {
                    let converted = nonNull.enumerated().map { idx, branch in
                        let branchName = allocator.allocate("\(preferredName)_Opt\(idx)")
                        return buildSchemaNode(
                            preferredName: branchName,
                            fallbackDescription: branch["description"]?.stringValue,
                            schema: branch,
                            definitions: definitions,
                            allocator: &allocator,
                            visitingRefs: visitingRefs
                        )
                    }
                    let unionName = allocator.allocate(preferredName)
                    return DynamicGenerationSchema(name: unionName, description: desc, anyOf: converted)
                }
            }
        }

        let primaryType = resolvePrimaryType(from: schema)
        switch primaryType {
        case "object":
            let objName = allocator.allocate(preferredName)
            return buildRootObjectSchema(
                name: objName,
                description: desc,
                schema: schema,
                definitions: definitions,
                allocator: &allocator,
                visitingRefs: visitingRefs
            )

        case "array":
            let itemObj = schema["items"]?.objectValue ?? ["type": .string("string")]
            let itemName = allocator.allocate("\(preferredName)_Item")
            let itemSchema = buildSchemaNode(
                preferredName: itemName,
                fallbackDescription: itemObj["description"]?.stringValue,
                schema: itemObj,
                definitions: definitions,
                allocator: &allocator,
                visitingRefs: visitingRefs
            )
            let minItems = schema["minItems"]?.intValue
            let maxItems = schema["maxItems"]?.intValue
            return DynamicGenerationSchema(
                arrayOf: itemSchema,
                minimumElements: minItems,
                maximumElements: maxItems
            )

        case "integer":
            var guides: [GenerationGuide<Int>] = []
            if let minVal = schema["minimum"]?.intValue {
                guides.append(.minimum(minVal))
            }
            if let maxVal = schema["maximum"]?.intValue {
                guides.append(.maximum(maxVal))
            }
            return DynamicGenerationSchema(type: Int.self, guides: guides)

        case "number":
            var guides: [GenerationGuide<Double>] = []
            if let minVal = schema["minimum"]?.doubleValue {
                guides.append(.minimum(minVal))
            }
            if let maxVal = schema["maximum"]?.doubleValue {
                guides.append(.maximum(maxVal))
            }
            return DynamicGenerationSchema(type: Double.self, guides: guides)

        case "boolean":
            return DynamicGenerationSchema(type: Bool.self)

        case "string":
            return DynamicGenerationSchema(type: String.self)

        default:
            if schema["properties"]?.objectValue != nil {
                let objName = allocator.allocate(preferredName)
                return buildRootObjectSchema(
                    name: objName,
                    description: desc,
                    schema: schema,
                    definitions: definitions,
                    allocator: &allocator,
                    visitingRefs: visitingRefs
                )
            }
            return DynamicGenerationSchema(type: String.self)
        }
    }

    private static func resolvePrimaryType(from schema: [String: OpenAIJSONValue]) -> String? {
        if let str = schema["type"]?.stringValue {
            return str.lowercased()
        }
        if let types = schema["type"]?.arrayValue?.compactMap(\.stringValue) {
            return types.first(where: { $0.lowercased() != "null" })?.lowercased()
        }
        return nil
    }

    private static func isNullableSchema(_ schema: [String: OpenAIJSONValue]) -> Bool {
        if let types = schema["type"]?.arrayValue?.compactMap(\.stringValue) {
            if types.contains(where: { $0.lowercased() == "null" }) {
                return true
            }
        }
        for unionKey in ["anyOf", "oneOf"] {
            if let branches = schema[unionKey]?.arrayValue?.compactMap(\.objectValue),
               branches.contains(where: { $0["type"]?.stringValue?.lowercased() == "null" })
            {
                return true
            }
        }
        return false
    }
}

// MARK: - Transcript Translation & Budget Guard

@available(iOS 27.0, macOS 27.0, *)
public enum OpenAITranscriptBuilder {
    /// Result of translating OpenAI messages into a budget-guarded `FoundationModels.Transcript`.
    public struct BuildResult: Sendable {
        public let transcript: Transcript
        public let toolDefinitions: [Transcript.ToolDefinition]
        public let estimatedInputTokens: Int
        public let trimmedEntryCount: Int
    }

    private static let shellToolNames: Set<String> = ["shell", "bash", "run_shell"]
    private static let writeToolNames: Set<String> = ["write", "write_file"]
    private static let brokenWebFetchToolName = "web_fetch"

    /// Selects tools exposed to Apple On-Device models, honoring `toolChoice`.
    ///
    /// When `toolChoice` does not explicitly pin a single function, drops `fx` v0.0.20's built-in
    /// `web_fetch` tool whenever a shell tool (`shell`, `bash`, `run_shell`) is available, because
    /// `fx`'s `web_fetch` fails with `unsupported content encoding` on Brotli/zstd responses while
    /// `shell` (`web-fetch` / `curl --compressed`) handles all modern encodings reliably.
    public static func selectOnDeviceTools(
        from requestedTools: [OpenAITool],
        toolChoice: OpenAIToolChoice?
    ) -> (tools: [OpenAITool], mode: GenerationOptions.ToolCallingMode?, droppedBrokenWebFetch: Bool) {
        switch toolChoice ?? .auto {
        case .none:
            return ([], .disallowed, false)
        case let .function(targetName):
            let matched = requestedTools.filter { $0.function.name == targetName }
            return (matched, matched.isEmpty ? nil : .required, false)
        case .required:
            let (filtered, dropped) = filterBrokenWebFetchIfShellAvailable(requestedTools)
            return (filtered, filtered.isEmpty ? nil : .required, dropped)
        case .auto:
            let (filtered, dropped) = filterBrokenWebFetchIfShellAvailable(requestedTools)
            return (filtered, filtered.isEmpty ? nil : .allowed, dropped)
        }
    }

    private static func filterBrokenWebFetchIfShellAvailable(
        _ tools: [OpenAITool]
    ) -> (tools: [OpenAITool], dropped: Bool) {
        let hasShell = tools.contains { shellToolNames.contains($0.function.name.lowercased()) }
        guard hasShell else { return (tools, false) }
        let kept = tools.filter { $0.function.name.lowercased() != brokenWebFetchToolName }
        return (kept, kept.count < tools.count)
    }

    /// Returns concise on-device Linux workspace instructions for tight context windows (`<= 8,192` tokens)
    /// when workspace tools (`shell` / `write`) are active, guiding small on-device models away from
    /// broken `web_fetch` retries and non-existent file `read` dead-ends.
    public static func onDeviceWorkspaceGuidance(
        for tools: [OpenAITool],
        contextSize: Int
    ) -> String? {
        guard contextSize > 0, contextSize <= 8192 else { return nil }
        let names = Set(tools.map { $0.function.name.lowercased() })
        let hasShell = !names.isDisjoint(with: shellToolNames)
        let hasWrite = !names.isDisjoint(with: writeToolNames)
        guard hasShell || hasWrite else { return nil }

        var lines: [String] = ["On-device Linux workspace rules:"]
        if hasShell {
            lines.append("- Fetch web pages via `shell` with `web-fetch \"<url>\"` (or `curl -fsSL --compressed --max-time 20 \"<url>\"` if `web-fetch` is unavailable). Never retry a failing `web_fetch` tool.")
        }
        if hasWrite {
            lines.append("- To create or save a new file, write directly to `/mnt/io/<filename>` using `write` (or `shell` redirection). Never call `read` on a file that does not exist yet.")
        } else if hasShell {
            lines.append("- To create or save a new file, write directly to `/mnt/io/<filename>` via `shell` redirection. Never read a file that does not exist yet.")
        }
        return lines.joined(separator: "\n")
    }

    /// Translates OpenAI messages and tool definitions into `[Transcript.Entry]`.
    public static func buildEntries(
        messages: [OpenAIMessage],
        toolDefinitions: [Transcript.ToolDefinition],
        pinnedInstructions: String? = nil,
        generationOptions: GenerationOptions = GenerationOptions()
    ) -> [Transcript.Entry] {
        var systemParts: [String] = []
        var conversationMessages: [OpenAIMessage] = []

        for message in messages {
            let role = message.role.lowercased()
            if role == "system" || role == "developer" {
                let text = message.content?.combinedText.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if !text.isEmpty {
                    systemParts.append(text)
                }
            } else {
                conversationMessages.append(message)
            }
        }

        if let pinned = pinnedInstructions?.trimmingCharacters(in: .whitespacesAndNewlines), !pinned.isEmpty {
            let alreadyPresent = systemParts.contains { $0.contains(pinned) }
            if !alreadyPresent {
                systemParts.append(pinned)
            }
        }

        var entries: [Transcript.Entry] = []
        if !systemParts.isEmpty || !toolDefinitions.isEmpty {
            let segments: [Transcript.Segment] = systemParts.isEmpty
                ? []
                : [.text(Transcript.TextSegment(content: systemParts.joined(separator: "\n\n")))]
            entries.append(
                .instructions(
                    Transcript.Instructions(
                        segments: segments,
                        toolDefinitions: toolDefinitions
                    )
                )
            )
        }

        var toolNameByCallID: [String: String] = [:]

        for message in conversationMessages {
            switch message.role.lowercased() {
            case "user":
                let segments = makeSegments(from: message.content)
                let finalSegments = segments.isEmpty ? [.text(Transcript.TextSegment(content: ""))] : segments
                entries.append(
                    .prompt(
                        Transcript.Prompt(
                            segments: finalSegments,
                            options: generationOptions
                        )
                    )
                )

            case "assistant":
                let text = message.content?.combinedText ?? ""
                if !text.isEmpty {
                    entries.append(
                        .response(
                            Transcript.Response(
                                segments: [.text(Transcript.TextSegment(content: text))]
                            )
                        )
                    )
                }
                if let calls = message.toolCalls, !calls.isEmpty {
                    let transcriptCalls: [Transcript.ToolCall] = calls.enumerated().map { idx, call in
                        let callID = call.id ?? "call_\(idx)"
                        let name = call.function.name ?? "tool"
                        toolNameByCallID[callID] = name
                        let parsedArgs = (try? GeneratedContent(json: call.function.arguments))
                            ?? GeneratedContent(properties: [:])
                        return Transcript.ToolCall(
                            id: callID,
                            toolName: name,
                            arguments: parsedArgs
                        )
                    }
                    entries.append(.toolCalls(Transcript.ToolCalls(transcriptCalls)))
                }

            case "tool":
                let callID = message.toolCallId ?? UUID().uuidString
                let resolvedName = message.name ?? toolNameByCallID[callID] ?? "tool"
                let text = message.content?.combinedText ?? ""
                entries.append(
                    .toolOutput(
                        Transcript.ToolOutput(
                            id: callID,
                            toolName: resolvedName,
                            segments: [.text(Transcript.TextSegment(content: text))]
                        )
                    )
                )

            default:
                let text = message.content?.combinedText ?? ""
                if !text.isEmpty {
                    entries.append(
                        .prompt(
                            Transcript.Prompt(
                                segments: [.text(Transcript.TextSegment(content: text))],
                                options: generationOptions
                            )
                        )
                    )
                }
            }
        }

        return entries
    }

    /// Builds a `Transcript` guaranteed to fit within `contextSize - reserveResponseTokens`.
    /// Trims oldest prior-turn and active-turn tool outputs first, drops oldest middle turns and earlier
    /// active-turn tool steps (preserving the active user prompt and newest tool step with zero orphaned
    /// `toolCalls`/`toolOutput` entries), applies head+tail truncation to oversized newest tool outputs,
    /// then compacts verbose tool schemas / lower-priority tools / oversized system instructions when needed.
    /// When `tokenCounter` is provided, calibrates the in-memory estimator against an initial exact count
    /// and verifies with at most 2 bounded recalibration passes (<= 3 exact calls total).
    /// Throws `UnkernelLLMError.contextLengthExceeded` if the minimal prompt still exceeds the budget.
    public static func buildBudgetGuardedTranscript(
        messages: [OpenAIMessage],
        toolDefinitions: [Transcript.ToolDefinition],
        rawTools: [OpenAITool]? = nil,
        pinnedInstructions: String? = nil,
        contextSize: Int,
        reserveResponseTokens: Int,
        generationOptions: GenerationOptions = GenerationOptions(),
        tokenCounter: (@Sendable ([Transcript.Entry]) async -> Int)? = nil
    ) async throws -> BuildResult {
        let normalizedPinned = pinnedInstructions?.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectivePinned = (normalizedPinned?.isEmpty == false) ? normalizedPinned : nil
        let initialEntries = buildEntries(
            messages: messages,
            toolDefinitions: toolDefinitions,
            pinnedInstructions: effectivePinned,
            generationOptions: generationOptions
        )
        var activeTools = toolDefinitions

        guard contextSize > 0 else {
            let count = await measureTokens(initialEntries, counter: tokenCounter)
            return BuildResult(
                transcript: Transcript(entries: initialEntries),
                toolDefinitions: activeTools,
                estimatedInputTokens: count,
                trimmedEntryCount: 0
            )
        }

        let effectiveReserve = min(max(64, reserveResponseTokens), max(64, contextSize / 2))
        let maxInputTokens = max(128, contextSize - effectiveReserve)

        var entries = initialEntries
        var trimmed = 0
        var currentTokens = await measureTokens(entries, counter: tokenCounter)
        if currentTokens <= maxInputTokens {
            return BuildResult(
                transcript: Transcript(entries: entries),
                toolDefinitions: activeTools,
                estimatedInputTokens: currentTokens,
                trimmedEntryCount: 0
            )
        }

        let protectedStart = hasLeadingInstructions(entries) ? 1 : 0
        var compactedTools = false
        let maxPasses = tokenCounter != nil ? 2 : 1

        var scale = 1.0
        var targetTokens = maxInputTokens
        if tokenCounter != nil {
            let initialEst = max(1, estimateTokens(for: entries))
            scale = min(2.0, max(0.8, Double(currentTokens) / Double(initialEst)))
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
            let trimmedBeforePass = trimmed

            func workingCount(_ candidate: [Transcript.Entry]) -> Int {
                let est = estimateTokens(for: candidate)
                if tokenCounter == nil {
                    return est
                }
                return Int(ceil(Double(est) * currentScale))
            }

            var workingTokens = workingCount(entries)

            // Phase 1a: compact large tool outputs strictly before the last user prompt (oldest first)
            if workingTokens > currentTarget {
                let lastPromptIdx = tailProtectionStartIndex(in: entries, protectedStart: protectedStart)
                if protectedStart < lastPromptIdx {
                    for idx in protectedStart..<lastPromptIdx {
                        if workingTokens <= currentTarget { break }
                        if case let .toolOutput(output) = entries[idx] {
                            let originalText = extractText(from: output.segments)
                            if originalText.count > 160 {
                                let stub = "[truncated earlier tool output (\(originalText.count) chars)]"
                                entries[idx] = .toolOutput(
                                    Transcript.ToolOutput(
                                        id: output.id,
                                        toolName: output.toolName,
                                        segments: [.text(Transcript.TextSegment(content: stub))]
                                    )
                                )
                                trimmed += 1
                                workingTokens = workingCount(entries)
                            }
                        }
                    }
                }
            }

            // Phase 1b: compact large earlier active-turn tool outputs in (lastPromptIdx + 1)..<newestToolStepStart
            if workingTokens > currentTarget {
                let lastPromptIdx = tailProtectionStartIndex(in: entries, protectedStart: protectedStart)
                let newestStepStart = newestToolStepStartIndex(in: entries, after: lastPromptIdx)
                let activeStart = lastPromptIdx + 1
                if activeStart < newestStepStart {
                    for idx in activeStart..<newestStepStart {
                        if workingTokens <= currentTarget { break }
                        if case let .toolOutput(output) = entries[idx] {
                            let originalText = extractText(from: output.segments)
                            if originalText.count > 160 {
                                let stub = "[truncated earlier tool output (\(originalText.count) chars)]"
                                entries[idx] = .toolOutput(
                                    Transcript.ToolOutput(
                                        id: output.id,
                                        toolName: output.toolName,
                                        segments: [.text(Transcript.TextSegment(content: stub))]
                                    )
                                )
                                trimmed += 1
                                workingTokens = workingCount(entries)
                            }
                        }
                    }
                }
            }

            // Phase 2a: drop oldest middle conversation groups strictly before the last user prompt
            while workingTokens > currentTarget {
                let lastPromptIdx = tailProtectionStartIndex(in: entries, protectedStart: protectedStart)
                guard protectedStart < lastPromptIdx else {
                    break
                }
                let groupEnd = nextRemovableGroupEnd(in: entries, from: protectedStart, limit: lastPromptIdx)
                let removeCount = max(1, groupEnd - protectedStart)
                entries.removeSubrange(protectedStart..<(protectedStart + removeCount))
                trimmed += removeCount
                workingTokens = workingCount(entries)
            }

            // Phase 2b: drop oldest paired active-turn toolCalls+toolOutput groups (or intermediate response)
            // in (lastPromptIdx + 1)..<newestToolStepStart, preserving lastPromptIdx AND newestToolStepStart..<end
            while workingTokens > currentTarget {
                let lastPromptIdx = tailProtectionStartIndex(in: entries, protectedStart: protectedStart)
                let newestStepStart = newestToolStepStartIndex(in: entries, after: lastPromptIdx)
                let activeStart = lastPromptIdx + 1
                guard activeStart < newestStepStart else {
                    break
                }
                let groupEnd = nextRemovableGroupEnd(in: entries, from: activeStart, limit: newestStepStart)
                let removeCount = max(1, groupEnd - activeStart)
                entries.removeSubrange(activeStart..<(activeStart + removeCount))
                trimmed += removeCount
                workingTokens = workingCount(entries)
            }

            // Phase 2c: head+tail truncate oversized newest tool output (> 1,600 chars) before shedding tools
            if workingTokens > currentTarget {
                let lastPromptIdx = tailProtectionStartIndex(in: entries, protectedStart: protectedStart)
                let newestStepStart = newestToolStepStartIndex(in: entries, after: lastPromptIdx)
                if newestStepStart < entries.count {
                    for idx in newestStepStart..<entries.count {
                        if workingTokens <= currentTarget { break }
                        if case let .toolOutput(output) = entries[idx] {
                            let originalText = extractText(from: output.segments)
                            if originalText.count > 1600 {
                                let head = String(originalText.prefix(1000))
                                let tail = String(originalText.suffix(400))
                                let omitted = originalText.count - 1400
                                let truncated = "\(head)\n[... truncated \(omitted) chars ...]\n\(tail)"
                                entries[idx] = .toolOutput(
                                    Transcript.ToolOutput(
                                        id: output.id,
                                        toolName: output.toolName,
                                        segments: [.text(Transcript.TextSegment(content: truncated))]
                                    )
                                )
                                trimmed += 1
                                workingTokens = workingCount(entries)
                            }
                        }
                    }
                }
            }

            // Phase 3a: compact verbose tool schemas (preserving tool names, types, enums, and required params)
            if workingTokens > currentTarget,
               !compactedTools,
               hasLeadingInstructions(entries),
               let rawTools,
               !rawTools.isEmpty,
               let compacted = try? OpenAIJSONSchemaConverter.makeCompactToolDefinitions(from: rawTools)
            {
                compactedTools = true
                activeTools = compacted
                updateLeadingInstructions(&entries, toolDefinitions: activeTools)
                trimmed += 1
                workingTokens = workingCount(entries)
            }

            // Phase 3b: shed lower-priority auxiliary tools first (keeping core workspace tools longest)
            if workingTokens > currentTarget, hasLeadingInstructions(entries), !activeTools.isEmpty {
                while workingTokens > currentTarget, !activeTools.isEmpty {
                    let dropIdx = lowestPriorityToolIndex(in: activeTools)
                    activeTools.remove(at: dropIdx)
                    updateLeadingInstructions(&entries, toolDefinitions: activeTools)
                    trimmed += 1
                    workingTokens = workingCount(entries)
                }
            }

            // Phase 3c: compact oversized system instructions (e.g. `fx`'s 12 KB prompt on a 4,096-token iPhone)
            // while keeping the user prompt and trailing active turn completely untouched.
            if workingTokens > currentTarget,
               case let .instructions(inst) = entries.first
            {
                let fullText = extractText(from: inst.segments)
                if !fullText.isEmpty {
                    let nonInstructionEntries = Array(entries.dropFirst())
                    let baseTokens = workingCount(nonInstructionEntries)
                    let remainingTokenBudget = currentTarget - baseTokens - 24
                    if remainingTokenBudget >= 48 {
                        var targetChars = min(fullText.count, max(120, Int(Double(remainingTokenBudget) * 3.0)))
                        var attempts = 0
                        while workingTokens > currentTarget, targetChars >= 80, attempts < 6 {
                            let shortened = compactSystemInstructions(
                                fullText,
                                maxChars: targetChars,
                                pinnedTail: effectivePinned
                            )
                            entries[0] = .instructions(
                                Transcript.Instructions(
                                    segments: [.text(Transcript.TextSegment(content: shortened))],
                                    toolDefinitions: activeTools
                                )
                            )
                            trimmed += 1
                            workingTokens = workingCount(entries)
                            if workingTokens <= currentTarget {
                                break
                            }
                            let ratio = Double(max(48, currentTarget - baseTokens - 16)) / Double(max(1, workingTokens - baseTokens))
                            let nextChars = Int(Double(targetChars) * max(0.35, min(0.8, ratio * 0.9)))
                            if nextChars >= targetChars {
                                targetChars = max(0, targetChars - 160)
                            } else {
                                targetChars = nextChars
                            }
                            attempts += 1
                        }
                    }

                    // Last-resort fallback: if even minimal system instructions exceed the remaining window,
                    // drop the leading instructions entry when no tools remain so the user prompt can still fit.
                    if workingTokens > currentTarget, activeTools.isEmpty {
                        let withoutInstructions = Array(entries.dropFirst())
                        let withoutTokens = workingCount(withoutInstructions)
                        if withoutTokens <= currentTarget {
                            entries = withoutInstructions
                            trimmed += 1
                            workingTokens = withoutTokens
                        }
                    }
                }
            }

            if tokenCounter == nil {
                currentTokens = workingTokens
                break
            }

            if trimmed == trimmedBeforePass {
                break
            }

            // Exact verification pass against `model.tokenCount(for:)`
            currentTokens = await measureTokens(entries, counter: tokenCounter)
            if currentTokens <= maxInputTokens {
                break
            }

            // Recalibrate estimator scale for at most one additional pass
            let postEst = max(1, estimateTokens(for: entries))
            scale = min(2.0, max(0.8, Double(currentTokens) / Double(postEst)))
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
                contextSize: contextSize,
                message: "Prompt requires ~\(currentTokens) tokens, which exceeds the on-device context budget of \(maxInputTokens) input tokens (total context window: \(contextSize))."
            )
        }

        return BuildResult(
            transcript: Transcript(entries: entries),
            toolDefinitions: activeTools,
            estimatedInputTokens: currentTokens,
            trimmedEntryCount: trimmed
        )
    }

    private static func updateLeadingInstructions(
        _ entries: inout [Transcript.Entry],
        toolDefinitions: [Transcript.ToolDefinition]
    ) {
        guard case let .instructions(existing) = entries.first else { return }
        entries[0] = .instructions(
            Transcript.Instructions(
                segments: existing.segments,
                toolDefinitions: toolDefinitions
            )
        )
    }

    /// Selects the lowest-priority tool to drop first when compacting for tight context windows.
    /// Auxiliary / heavy meta-tools (`subagent`, `toolbox`, `ask_user_question`, `read_tool_result`, `web_fetch`)
    /// are dropped before core local workspace tools (`shell`, `read_file`, `write_file`, `edit_file`, `glob_files`, `grep_files`).
    private static func lowestPriorityToolIndex(in tools: [Transcript.ToolDefinition]) -> Int {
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
        var bestIdx = tools.count - 1
        var lowestScore = Int.max
        for (idx, tool) in tools.enumerated() {
            let score = priority(for: tool.name)
            if score < lowestScore {
                lowestScore = score
                bestIdx = idx
            }
        }
        return bestIdx
    }

    private static func compactSystemInstructions(
        _ text: String,
        maxChars: Int,
        pinnedTail: String? = nil
    ) -> String {
        guard text.count > maxChars, maxChars > 40 else { return text }
        let suffix = "\n[system instructions shortened for on-device context window]"

        if let pinned = pinnedTail?.trimmingCharacters(in: .whitespacesAndNewlines), !pinned.isEmpty {
            let tailBlock = "\n\n" + pinned
            let bodyText: String
            if text.hasSuffix(tailBlock) {
                bodyText = String(text.dropLast(tailBlock.count))
            } else if text.hasSuffix(pinned) {
                bodyText = String(text.dropLast(pinned.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                bodyText = text
            }

            let reserved = suffix.count + tailBlock.count
            if maxChars <= reserved + 32 {
                return String(pinned.prefix(maxChars))
            }
            let keepBodyChars = max(32, maxChars - reserved)
            let prefix = String(bodyText.prefix(keepBodyChars))
            if let lastNewline = prefix.lastIndex(of: "\n"),
               prefix.distance(from: prefix.startIndex, to: lastNewline) > keepBodyChars / 2
            {
                return String(prefix[..<lastNewline]) + suffix + tailBlock
            }
            return prefix + suffix + tailBlock
        }

        let keepChars = max(32, maxChars - suffix.count)
        let prefix = String(text.prefix(keepChars))
        if let lastNewline = prefix.lastIndex(of: "\n"),
           prefix.distance(from: prefix.startIndex, to: lastNewline) > keepChars / 2
        {
            return String(prefix[..<lastNewline]) + suffix
        }
        return prefix + suffix
    }

    /// Deterministic fallback token estimator (safe off-main, no model XPC needed).
    public static func estimateTokens(for entries: [Transcript.Entry]) -> Int {
        var totalChars = 0
        var overhead = 0
        for entry in entries {
            overhead += 6
            switch entry {
            case let .instructions(inst):
                totalChars += extractText(from: inst.segments).count
                for tool in inst.toolDefinitions {
                    totalChars += tool.name.count + tool.description.count + tool.parameters.debugDescription.count
                    overhead += 12
                }
            case let .prompt(prompt):
                totalChars += extractText(from: prompt.segments).count
            case let .response(response):
                totalChars += extractText(from: response.segments).count
            case let .toolCalls(calls):
                for call in calls {
                    totalChars += call.toolName.count + call.arguments.jsonString.count
                    overhead += 8
                }
            case let .toolOutput(output):
                totalChars += output.toolName.count + extractText(from: output.segments).count
            case let .reasoning(reasoning):
                totalChars += extractText(from: reasoning.segments).count
            default:
                overhead += 8
            }
        }
        return overhead + Int(ceil(Double(totalChars) / 3.5))
    }

    private static func measureTokens(
        _ entries: [Transcript.Entry],
        counter: (@Sendable ([Transcript.Entry]) async -> Int)?
    ) async -> Int {
        if let counter {
            return await counter(entries)
        }
        return estimateTokens(for: entries)
    }

    private static func hasLeadingInstructions(_ entries: [Transcript.Entry]) -> Bool {
        if case .instructions = entries.first {
            return true
        }
        return false
    }

    /// Preserves the last user prompt (and any trailing toolCalls/toolOutput belonging to the active turn).
    private static func tailProtectionStartIndex(in entries: [Transcript.Entry], protectedStart: Int) -> Int {
        guard entries.count > protectedStart else { return entries.count }
        for idx in stride(from: entries.count - 1, through: protectedStart, by: -1) {
            if case .prompt = entries[idx] {
                return idx
            }
        }
        return max(protectedStart, entries.count - 1)
    }

    /// Returns the index of the last `.toolCalls` entry after `lastPromptIdx`, or `entries.count` if none.
    private static func newestToolStepStartIndex(in entries: [Transcript.Entry], after lastPromptIdx: Int) -> Int {
        guard lastPromptIdx + 1 < entries.count else { return entries.count }
        for idx in stride(from: entries.count - 1, through: lastPromptIdx + 1, by: -1) {
            if case .toolCalls = entries[idx] {
                return idx
            }
        }
        return entries.count
    }

    /// Ensures paired `toolCalls` + subsequent `toolOutput` entries are dropped together.
    private static func nextRemovableGroupEnd(in entries: [Transcript.Entry], from start: Int, limit: Int) -> Int {
        guard start < limit else { return start }
        if case .toolCalls = entries[start] {
            var end = start + 1
            while end < limit {
                if case .toolOutput = entries[end] {
                    end += 1
                } else {
                    break
                }
            }
            return end
        }
        return start + 1
    }

    private static func extractText(from segments: [Transcript.Segment]) -> String {
        segments.compactMap { segment in
            switch segment {
            case let .text(text): text.content
            case let .structure(structured): structured.content.jsonString
            default: nil
            }
        }.joined(separator: "\n")
    }

    private static func makeSegments(from content: OpenAIMessageContent?) -> [Transcript.Segment] {
        guard let content else { return [] }
        switch content {
        case let .text(str):
            return [.text(Transcript.TextSegment(content: str))]
        case let .parts(parts):
            var segments: [Transcript.Segment] = []
            for part in parts {
                switch part.type {
                case "text":
                    if let text = part.text {
                        segments.append(.text(Transcript.TextSegment(content: text)))
                    }
                case "image_url":
                    if let urlStr = part.imageUrl?.url, let attachment = decodeImageAttachment(from: urlStr) {
                        segments.append(.attachment(Transcript.AttachmentSegment(content: .image(attachment))))
                    }
                default:
                    break
                }
            }
            return segments
        }
    }

    private static func decodeImageAttachment(from urlString: String) -> Transcript.ImageAttachment? {
        #if canImport(ImageIO)
        guard urlString.hasPrefix("data:image/"),
              let commaIdx = urlString.firstIndex(of: ",")
        else {
            return nil
        }
        let meta = urlString[..<commaIdx]
        guard meta.contains(";base64") else { return nil }
        let base64 = String(urlString[urlString.index(after: commaIdx)...])
        guard let data = Data(base64Encoded: base64),
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil)
        else {
            return nil
        }
        return Transcript.ImageAttachment(cgImage)
        #else
        return nil
        #endif
    }
}

// MARK: - GenerationChannel Event Decoder

@available(iOS 27.0, macOS 27.0, *)
public enum FoundationModelsChannelEventDecoder {
    public enum DecodedEvent: Sendable, Equatable {
        case responseAppendText(entryID: String?, segmentID: String?, text: String)
        case responseReplaceText(entryID: String?, segmentID: String?, text: String)
        case reasoningAppendText(entryID: String?, segmentID: String?, text: String)
        case toolCallArguments(entryID: String?, id: String, name: String, argumentsDelta: String)
        case toolCallRemoved(entryID: String?, id: String)
        case usage(inputTokens: Int, cachedInputTokens: Int, outputTokens: Int)
        case ignored
    }

    /// Decodes a `LanguageModelExecutorGenerationChannel.Event` into a typed `DecodedEvent`.
    /// Payload structs (`Response`, `TextFragment`, `TextSegmentReplacement`, `ToolCalls`, `ToolCall`,
    /// `ArgumentsFragment`, `Usage`) are public SDK types; `Mirror` is used solely to unwrap the
    /// opaque ABI-resilient `kind` discriminator on `Event` and `Action`.
    public static func decode(_ event: LanguageModelExecutorGenerationChannel.Event) -> DecodedEvent {
        guard let eventPayload = unwrapSingleChildPayload(event) else {
            return .ignored
        }

        if let response = eventPayload.value as? LanguageModelExecutorGenerationChannel.Response {
            return decodeResponseAction(entryID: response.entryID, action: response.action)
        }
        if let toolCalls = eventPayload.value as? LanguageModelExecutorGenerationChannel.ToolCalls {
            return decodeToolCallsAction(entryID: toolCalls.entryID, action: toolCalls.action)
        }
        if let reasoning = eventPayload.value as? LanguageModelExecutorGenerationChannel.Reasoning {
            return decodeReasoningAction(entryID: reasoning.entryID, action: reasoning.action)
        }
        return .ignored
    }

    private static func decodeResponseAction(
        entryID: String?,
        action: LanguageModelExecutorGenerationChannel.Response.Action
    ) -> DecodedEvent {
        guard let payload = unwrapSingleChildPayload(action) else { return .ignored }
        if let fragment = payload.value as? LanguageModelExecutorGenerationChannel.TextFragment {
            return .responseAppendText(entryID: entryID, segmentID: fragment.segmentID, text: fragment.content)
        }
        if let replacement = payload.value as? LanguageModelExecutorGenerationChannel.TextSegmentReplacement {
            return .responseReplaceText(entryID: entryID, segmentID: replacement.segmentID, text: replacement.content)
        }
        if let usage = payload.value as? LanguageModelExecutorGenerationChannel.Usage {
            return .usage(
                inputTokens: usage.input.totalTokenCount,
                cachedInputTokens: usage.input.cachedTokenCount,
                outputTokens: usage.output.totalTokenCount
            )
        }
        return .ignored
    }

    private static func decodeToolCallsAction(
        entryID: String?,
        action: LanguageModelExecutorGenerationChannel.ToolCalls.Action
    ) -> DecodedEvent {
        guard let payload = unwrapSingleChildPayload(action) else { return .ignored }
        if let toolCall = payload.value as? LanguageModelExecutorGenerationChannel.ToolCalls.ToolCall {
            guard let callActionPayload = unwrapSingleChildPayload(toolCall.action) else { return .ignored }
            if let args = callActionPayload.value as? LanguageModelExecutorGenerationChannel.ToolCalls.ToolCall.ArgumentsFragment {
                return .toolCallArguments(
                    entryID: entryID,
                    id: toolCall.id,
                    name: toolCall.name,
                    argumentsDelta: args.content
                )
            }
            return .ignored
        }
        if payload.label == "removeToolCall", let removedID = payload.value as? String {
            return .toolCallRemoved(entryID: entryID, id: removedID)
        }
        if let usage = payload.value as? LanguageModelExecutorGenerationChannel.Usage {
            return .usage(
                inputTokens: usage.input.totalTokenCount,
                cachedInputTokens: usage.input.cachedTokenCount,
                outputTokens: usage.output.totalTokenCount
            )
        }
        return .ignored
    }

    private static func decodeReasoningAction(
        entryID: String?,
        action: LanguageModelExecutorGenerationChannel.Reasoning.Action
    ) -> DecodedEvent {
        guard let payload = unwrapSingleChildPayload(action) else { return .ignored }
        if let fragment = payload.value as? LanguageModelExecutorGenerationChannel.TextFragment {
            return .reasoningAppendText(entryID: entryID, segmentID: fragment.segmentID, text: fragment.content)
        }
        if let usage = payload.value as? LanguageModelExecutorGenerationChannel.Usage {
            return .usage(
                inputTokens: usage.input.totalTokenCount,
                cachedInputTokens: usage.input.cachedTokenCount,
                outputTokens: usage.output.totalTokenCount
            )
        }
        return .ignored
    }

    private static func unwrapSingleChildPayload(_ value: Any) -> (label: String?, value: Any)? {
        // Outer struct (e.g. Event / Action) has a single stored property `kind` (an enum).
        let structMirror = Mirror(reflecting: value)
        guard let kindChild = structMirror.children.first else { return nil }
        let enumMirror = Mirror(reflecting: kindChild.value)
        guard let caseChild = enumMirror.children.first else { return nil }
        return (caseChild.label, caseChild.value)
    }
}

// MARK: - FoundationModelsBackend Actor

/// On-device Apple Intelligence backend using iOS 27.0 / macOS 27.0 `SystemLanguageModel.Executor`.
/// Streams incremental text deltas and raw `tool_calls` WITHOUT executing tools in Swift.
@available(iOS 27.0, macOS 27.0, *)
public actor FoundationModelsBackend: UnkernelAppleModelBackend {
    private struct ToolDefinitionCacheEntry {
        let tools: [OpenAITool]
        let compact: Bool
        let definitions: [Transcript.ToolDefinition]
    }

    private static let maxToolDefinitionCacheEntries = 4

    private let model: SystemLanguageModel
    private let contextSizeOverride: Int?
    private var toolDefinitionCache: [ToolDefinitionCacheEntry] = []
    private var cachedExecutor: (config: SystemLanguageModel.Executor.Configuration, executor: SystemLanguageModel.Executor)?

    public init(
        model: SystemLanguageModel = .default,
        contextSizeOverride: Int? = nil
    ) {
        self.model = model
        self.contextSizeOverride = contextSizeOverride
    }

    public func resetSession() async {
        cachedExecutor = nil
    }

    public func status() async -> UnkernelAppleModelStatus {
        MainThreadGuard.assertOffMain()
        let availability = model.availability
        let available: Bool
        let reason: String?

        switch availability {
        case .available:
            available = true
            reason = nil
        case let .unavailable(unavailableReason):
            available = false
            switch unavailableReason {
            case .deviceNotEligible:
                reason = "This device does not support Apple Intelligence on-device models."
            case .appleIntelligenceNotEnabled:
                reason = "Apple Intelligence is disabled in System Settings."
            case .modelNotReady:
                reason = "Apple on-device model assets are still downloading or preparing."
            @unknown default:
                reason = "Apple on-device model is currently unavailable."
            }
        }

        let caps = model.capabilities
        let effectiveContextSize: Int
        if let override = contextSizeOverride, override > 0 {
            effectiveContextSize = min(override, model.contextSize > 0 ? model.contextSize : override)
        } else {
            effectiveContextSize = model.contextSize
        }
        return UnkernelAppleModelStatus(
            available: available,
            reason: reason,
            variantName: model.variant.displayName,
            contextSize: effectiveContextSize,
            supportsToolCalling: caps.contains(.toolCalling),
            supportsVision: caps.contains(.vision)
        )
    }

    public nonisolated func streamCompletion(
        _ request: OpenAIChatCompletionRequest
    ) -> AsyncThrowingStream<OpenAIStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            let worker = Task { [self] in
                await self.executeStreamingCompletion(request: request, continuation: continuation)
            }
            continuation.onTermination = { _ in
                worker.cancel()
            }
        }
    }

    // MARK: Private Execution Pipeline

    private func compiledToolDefinitions(
        for tools: [OpenAITool],
        compact: Bool
    ) throws -> [Transcript.ToolDefinition] {
        if let hitIndex = toolDefinitionCache.firstIndex(where: { $0.compact == compact && $0.tools == tools }) {
            let entry = toolDefinitionCache.remove(at: hitIndex)
            toolDefinitionCache.append(entry)
            return entry.definitions
        }
        let definitions = compact
            ? try OpenAIJSONSchemaConverter.makeCompactToolDefinitions(from: tools)
            : try OpenAIJSONSchemaConverter.makeToolDefinitions(from: tools)
        toolDefinitionCache.append(
            ToolDefinitionCacheEntry(tools: tools, compact: compact, definitions: definitions)
        )
        if toolDefinitionCache.count > Self.maxToolDefinitionCacheEntries {
            toolDefinitionCache.removeFirst(toolDefinitionCache.count - Self.maxToolDefinitionCacheEntries)
        }
        return definitions
    }

    private func resolveExecutor() -> SystemLanguageModel.Executor {
        let config = model.executorConfiguration
        if let cached = cachedExecutor, cached.config == config {
            return cached.executor
        }
        let executor = SystemLanguageModel.Executor(configuration: config)
        cachedExecutor = (config: config, executor: executor)
        return executor
    }

    private func executeStreamingCompletion(
        request: OpenAIChatCompletionRequest,
        continuation: AsyncThrowingStream<OpenAIStreamEvent, Error>.Continuation
    ) async {
        MainThreadGuard.assertOffMain()
        let prepStart = ContinuousClock.now

        do {
            let currentStatus = await status()
            guard currentStatus.available else {
                throw UnkernelLLMError.modelUnavailable(
                    currentStatus.reason ?? "Apple on-device model is not available."
                )
            }

            // 1. Convert OpenAI tools -> Transcript.ToolDefinition (with 4-entry LRU cache)
            let requestedTools = request.tools ?? []
            let selection = OpenAITranscriptBuilder.selectOnDeviceTools(
                from: requestedTools,
                toolChoice: request.toolChoice
            )
            let filteredTools = selection.tools
            let toolCallingMode = selection.mode

            let contextSize = max(0, currentStatus.contextSize)
            let startedCompact = contextSize > 0 && contextSize <= 8192 && filteredTools.count >= 4
            let pinnedWorkspaceGuidance = OpenAITranscriptBuilder.onDeviceWorkspaceGuidance(
                for: filteredTools,
                contextSize: contextSize
            )
            let toolDefs: [Transcript.ToolDefinition]
            do {
                toolDefs = try compiledToolDefinitions(for: filteredTools, compact: startedCompact)
            } catch {
                throw UnkernelLLMError.invalidRequest("Invalid tool schema: \(error.localizedDescription)")
            }

            // 2. Optional JSON Schema response_format
            let responseSchema: GenerationSchema?
            if let rf = request.responseFormat,
               rf.type == "json_schema",
               let jsonSchemaSpec = rf.jsonSchema
            {
                do {
                    responseSchema = try OpenAIJSONSchemaConverter.makeGenerationSchema(
                        name: jsonSchemaSpec.name,
                        description: jsonSchemaSpec.description,
                        parameters: jsonSchemaSpec.schema
                    )
                } catch {
                    throw UnkernelLLMError.invalidRequest("Invalid response_format json_schema: \(error.localizedDescription)")
                }
            } else {
                responseSchema = nil
            }

            // 3. Build GenerationOptions
            let samplingMode: GenerationOptions.SamplingMode?
            if let temp = request.temperature, temp == 0 {
                samplingMode = .greedy
            } else if let topP = request.topP, topP > 0, topP <= 1 {
                samplingMode = .random(probabilityThreshold: topP)
            } else {
                samplingMode = nil
            }

            let generationOptions = GenerationOptions(
                samplingMode: samplingMode,
                temperature: request.temperature,
                maximumResponseTokens: request.effectiveMaxTokens,
                toolCallingMode: toolCallingMode
            )

            // 4. Build budget-guarded Transcript using model.tokenCount(for:) with deterministic fallback
            let modelRef = self.model
            let defaultReserve = contextSize >= 8192 ? 2048 : 1024
            let reserveTokens = min(request.effectiveMaxTokens ?? defaultReserve, max(512, contextSize / 4))
            let built = try await OpenAITranscriptBuilder.buildBudgetGuardedTranscript(
                messages: request.messages,
                toolDefinitions: toolDefs,
                rawTools: startedCompact ? nil : filteredTools,
                pinnedInstructions: pinnedWorkspaceGuidance,
                contextSize: contextSize,
                reserveResponseTokens: reserveTokens,
                generationOptions: generationOptions,
                tokenCounter: { entries in
                    if let exact = try? await modelRef.tokenCount(for: entries) {
                        return exact
                    }
                    return OpenAITranscriptBuilder.estimateTokens(for: entries)
                }
            )
            if built.trimmedEntryCount > 0 {
                continuation.yield(.contextTrimmed(built.trimmedEntryCount))
            }
            let prepMs = UnkernelTelemetry.elapsedMs(since: prepStart)
            let toolsDropped = max(0, filteredTools.count - built.toolDefinitions.count)
            continuation.yield(.prepMetrics(prepMs: prepMs, toolsDropped: toolsDropped))

            // 5. Execute via cached SystemLanguageModel.Executor + LanguageModelExecutorGenerationChannel
            let effectiveToolCallingMode: GenerationOptions.ToolCallingMode? =
                built.toolDefinitions.isEmpty ? nil : toolCallingMode
            let effectiveGenerationOptions = GenerationOptions(
                samplingMode: samplingMode,
                temperature: request.temperature,
                maximumResponseTokens: request.effectiveMaxTokens,
                toolCallingMode: effectiveToolCallingMode
            )
            let executor = resolveExecutor()
            let execRequest = LanguageModelExecutorGenerationRequest(
                id: UUID(),
                transcript: built.transcript,
                enabledTools: built.toolDefinitions,
                schema: responseSchema,
                generationOptions: effectiveGenerationOptions,
                contextOptions: ContextOptions(),
                metadata: [:]
            )

            let channel = LanguageModelExecutorGenerationChannel()
            let sentinelEntryID = "__cobalt_stream_end_\(UUID().uuidString)__"
            let callIDPrefix = UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8).lowercased()

            let consumerTask = Task<StreamDrainSummary, Never> {
                var summary = StreamDrainSummary(estimatedPromptTokens: built.estimatedInputTokens)
                var textBySegment: [String: String] = [:]
                var toolCallMap: [String: ToolCallTracker] = [:]
                var nextToolIndex = 0

                do {
                    for try await event in channel {
                        let decoded = FoundationModelsChannelEventDecoder.decode(event)
                        switch decoded {
                        case let .responseAppendText(entryID, segmentID, text):
                            if entryID == sentinelEntryID {
                                return summary
                            }
                            guard !text.isEmpty else { continue }
                            let key = segmentID ?? "__default__"
                            textBySegment[key, default: ""] += text
                            summary.emittedCharacters += text.count
                            continuation.yield(.contentDelta(text))

                        case let .responseReplaceText(entryID, segmentID, fullText):
                            if entryID == sentinelEntryID {
                                return summary
                            }
                            let key = segmentID ?? "__default__"
                            let previous = textBySegment[key] ?? ""
                            textBySegment[key] = fullText
                            let delta: String
                            if fullText.hasPrefix(previous) {
                                delta = String(fullText.dropFirst(previous.count))
                            } else {
                                delta = fullText
                            }
                            if !delta.isEmpty {
                                summary.emittedCharacters += delta.count
                                continuation.yield(.contentDelta(delta))
                            }

                        case let .reasoningAppendText(_, _, text):
                            guard !text.isEmpty else { continue }
                            continuation.yield(.reasoningDelta(text))

                        case let .toolCallArguments(_, rawID, name, argumentsDelta):
                            let tracker: ToolCallTracker
                            let isFirstChunk: Bool
                            if let existing = toolCallMap[rawID] {
                                tracker = existing
                                isFirstChunk = false
                            } else {
                                let stableID = "call_\(callIDPrefix)_\(nextToolIndex)"
                                tracker = ToolCallTracker(index: nextToolIndex, stableID: stableID, name: name)
                                toolCallMap[rawID] = tracker
                                nextToolIndex += 1
                                isFirstChunk = true
                            }
                            summary.emittedToolCalls = true
                            summary.emittedCharacters += argumentsDelta.count
                            continuation.yield(
                                .toolCallDelta(
                                    index: tracker.index,
                                    id: isFirstChunk ? tracker.stableID : nil,
                                    name: isFirstChunk ? tracker.name : nil,
                                    argumentsDelta: argumentsDelta
                                )
                            )

                        case .toolCallRemoved:
                            break

                        case let .usage(inputTokens, cachedInputTokens, outputTokens):
                            summary.usage = OpenAIUsage(
                                promptTokens: inputTokens,
                                completionTokens: outputTokens,
                                totalTokens: inputTokens + outputTokens
                            )
                            summary.cachedPromptTokens = cachedInputTokens

                        case .ignored:
                            break
                        }
                    }
                } catch {
                    // Cancellation or channel termination
                }
                return summary
            }

            var producerError: Error?
            do {
                try await executor.respond(to: execRequest, model: model, streamingInto: channel)
            } catch {
                producerError = error
            }

            if producerError is CancellationError || Task.isCancelled {
                consumerTask.cancel()
                throw CancellationError()
            }

            // Guarantee FIFO drain of all buffered channel events before closing
            await channel.send(
                .response(entryID: sentinelEntryID, action: .appendText("", segmentID: nil, tokenCount: 0))
            )
            let summary = await consumerTask.value

            if let producerError {
                throw mapFoundationModelsError(producerError, contextSize: contextSize)
            }

            if let usage = summary.usage {
                continuation.yield(
                    .usageStats(
                        promptTokens: usage.promptTokens,
                        cachedPromptTokens: summary.cachedPromptTokens,
                        completionTokens: usage.completionTokens
                    )
                )
                continuation.yield(.usage(usage))
            } else {
                let estCompletion = max(1, Int(ceil(Double(summary.emittedCharacters) / 3.5)))
                let estUsage = OpenAIUsage(
                    promptTokens: summary.estimatedPromptTokens,
                    completionTokens: estCompletion,
                    totalTokens: summary.estimatedPromptTokens + estCompletion
                )
                continuation.yield(
                    .usageStats(
                        promptTokens: estUsage.promptTokens,
                        cachedPromptTokens: 0,
                        completionTokens: estUsage.completionTokens
                    )
                )
                continuation.yield(.usage(estUsage))
            }

            continuation.yield(.finish(reason: summary.emittedToolCalls ? "tool_calls" : "stop"))
            continuation.finish()
        } catch is CancellationError {
            continuation.finish(throwing: CancellationError())
        } catch let llmError as UnkernelLLMError {
            continuation.finish(throwing: llmError)
        } catch {
            continuation.finish(throwing: mapFoundationModelsError(error, contextSize: model.contextSize))
        }
    }

    private func mapFoundationModelsError(_ error: Error, contextSize: Int) -> UnkernelLLMError {
        if let llmError = error as? UnkernelLLMError {
            return llmError
        }
        if let fmError = error as? LanguageModelError {
            switch fmError {
            case let .contextSizeExceeded(ctx):
                return .contextLengthExceeded(
                    tokenCount: ctx.tokenCount,
                    contextSize: ctx.contextSize > 0 ? ctx.contextSize : contextSize,
                    message: ctx.debugDescription
                )
            case let .rateLimited(rl):
                return .rateLimited(rl.debugDescription)
            case let .guardrailViolation(gv):
                return .guardrailViolation(gv.debugDescription)
            case let .refusal(ref):
                return .guardrailViolation(ref.debugDescription)
            case let .unsupportedCapability(uc):
                return .invalidRequest(uc.debugDescription)
            case let .unsupportedTranscriptContent(utc):
                return .invalidRequest(utc.debugDescription)
            case let .unsupportedGenerationGuide(ugg):
                return .invalidRequest(ugg.debugDescription)
            case let .unsupportedLanguageOrLocale(ul):
                return .invalidRequest(ul.debugDescription)
            case let .timeout(to):
                return .timeout(to.debugDescription)
            @unknown default:
                return .internalError(fmError.localizedDescription)
            }
        }
        if let sysError = error as? SystemLanguageModel.Error {
            switch sysError {
            case let .assetsUnavailable(au):
                return .modelUnavailable(au.debugDescription)
            @unknown default:
                return .internalError(sysError.localizedDescription)
            }
        }
        return .internalError(error.localizedDescription)
    }

    private struct ToolCallTracker: Sendable {
        let index: Int
        let stableID: String
        let name: String
    }

    private struct StreamDrainSummary: Sendable {
        let estimatedPromptTokens: Int
        var emittedCharacters: Int = 0
        var emittedToolCalls: Bool = false
        var usage: OpenAIUsage?
        var cachedPromptTokens: Int = 0
    }
}

#endif
