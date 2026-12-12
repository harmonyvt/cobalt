import Foundation
import Testing
@testable import CobaltKit

#if canImport(FoundationModels)
import FoundationModels
#endif

@Suite("UnkernelLLM Schema, Transcript & FoundationModels Tests")
struct UnkernelLLMSchemaAndTranscriptTests {
    // MARK: - fx's Real 6-Tool OpenAI JSON Schemas

    private static let fxTools: [OpenAITool] = [
        OpenAITool(
            function: OpenAIFunctionDefinition(
                name: "shell",
                description: "Execute a shell command inside the workspace.",
                parameters: [
                    "type": .string("object"),
                    "properties": .object([
                        "command": .object([
                            "type": .string("string"),
                            "description": .string("The shell command to run."),
                        ]),
                        "cwd": .object([
                            "type": .string("string"),
                            "description": .string("Optional working directory."),
                        ]),
                        "timeout_ms": .object([
                            "type": .string("integer"),
                            "description": .string("Maximum command timeout in milliseconds."),
                            "minimum": .int(100),
                            "maximum": .int(300_000),
                        ]),
                    ]),
                    "required": .array([.string("command")]),
                ]
            )
        ),
        OpenAITool(
            function: OpenAIFunctionDefinition(
                name: "read",
                description: "Read file contents from disk with optional line range.",
                parameters: [
                    "type": .string("object"),
                    "properties": .object([
                        "path": .object([
                            "type": .string("string"),
                            "description": .string("Path to the file to read."),
                        ]),
                        "offset": .object([
                            "type": .string("integer"),
                            "description": .string("1-based starting line number."),
                            "minimum": .int(1),
                        ]),
                        "limit": .object([
                            "type": .string("integer"),
                            "description": .string("Maximum number of lines to return."),
                            "minimum": .int(1),
                        ]),
                    ]),
                    "required": .array([.string("path")]),
                ]
            )
        ),
        OpenAITool(
            function: OpenAIFunctionDefinition(
                name: "write",
                description: "Create or overwrite a file with UTF-8 content.",
                parameters: [
                    "type": .string("object"),
                    "properties": .object([
                        "path": .object([
                            "type": .string("string"),
                            "description": .string("Destination file path."),
                        ]),
                        "content": .object([
                            "type": .string("string"),
                            "description": .string("Full content to write to the file."),
                        ]),
                    ]),
                    "required": .array([.string("path"), .string("content")]),
                ]
            )
        ),
        OpenAITool(
            function: OpenAIFunctionDefinition(
                name: "edit",
                description: "Perform an exact text replacement inside an existing file.",
                parameters: [
                    "type": .string("object"),
                    "properties": .object([
                        "path": .object([
                            "type": .string("string"),
                            "description": .string("Target file path."),
                        ]),
                        "old_string": .object([
                            "type": .string("string"),
                            "description": .string("Exact substring to replace."),
                        ]),
                        "new_string": .object([
                            "type": .string("string"),
                            "description": .string("Replacement text."),
                        ]),
                        "replace_all": .object([
                            "type": .string("boolean"),
                            "description": .string("Replace every occurrence when true."),
                        ]),
                    ]),
                    "required": .array([.string("path"), .string("old_string"), .string("new_string")]),
                ]
            )
        ),
        OpenAITool(
            function: OpenAIFunctionDefinition(
                name: "grep",
                description: "Search file contents with a regular expression.",
                parameters: [
                    "type": .string("object"),
                    "properties": .object([
                        "pattern": .object([
                            "type": .string("string"),
                            "description": .string("Regex pattern to match."),
                        ]),
                        "path": .object([
                            "type": .string("string"),
                            "description": .string("Directory or file to search."),
                        ]),
                        "glob": .object([
                            "type": .string("string"),
                            "description": .string("Optional file glob filter."),
                        ]),
                        "case_sensitive": .object([
                            "type": .string("boolean"),
                            "description": .string("Whether matching is case sensitive."),
                        ]),
                        "output_mode": .object([
                            "type": .string("string"),
                            "enum": .array([.string("content"), .string("files_with_matches"), .string("count")]),
                        ]),
                    ]),
                    "required": .array([.string("pattern")]),
                ]
            )
        ),
        OpenAITool(
            function: OpenAIFunctionDefinition(
                name: "find",
                description: "Find files matching glob patterns.",
                parameters: [
                    "type": .string("object"),
                    "properties": .object([
                        "pattern": .object([
                            "type": .string("string"),
                            "description": .string("Glob pattern such as **/*.swift."),
                        ]),
                        "path": .object([
                            "type": .string("string"),
                            "description": .string("Root directory to search."),
                        ]),
                        "exclude": .object([
                            "type": .string("array"),
                            "items": .object(["type": .string("string")]),
                            "description": .string("Optional glob patterns to exclude."),
                        ]),
                        "max_results": .object([
                            "type": .string("integer"),
                            "minimum": .int(1),
                            "maximum": .int(1000),
                        ]),
                    ]),
                    "required": .array([.string("pattern")]),
                ]
            )
        ),
    ]

    #if canImport(FoundationModels)
    @Test func convertsAllSixFxToolSchemasToGenerationSchema() throws {
        guard #available(macOS 27.0, iOS 27.0, *) else { return }

        let definitions = try OpenAIJSONSchemaConverter.makeToolDefinitions(from: Self.fxTools)
        #expect(definitions.count == 6)
        #expect(definitions.map(\.name) == ["shell", "read", "write", "edit", "grep", "find"])

        // Ensure every compiled GenerationSchema round-trips via Codable cleanly
        let encoder = JSONEncoder()
        for def in definitions {
            let encoded = try encoder.encode(def.parameters)
            #expect(!encoded.isEmpty)
        }
    }

    @Test func convertsNestedObjectsArraysEnumsRefsAndNullables() throws {
        guard #available(macOS 26.0, iOS 26.0, *) else { return }

        let complexParameters: [String: OpenAIJSONValue] = [
            "type": .string("object"),
            "$defs": .object([
                "Filter": .object([
                    "type": .string("object"),
                    "properties": .object([
                        "field": .object(["type": .string("string")]),
                        "op": .object([
                            "type": .string("string"),
                            "enum": .array([.string("eq"), .string("ne"), .string("contains")]),
                        ]),
                    ]),
                    "required": .array([.string("field"), .string("op")]),
                ]),
            ]),
            "properties": .object([
                "query": .object(["type": .string("string")]),
                "score": .object([
                    "type": .string("number"),
                    "minimum": .double(0.0),
                    "maximum": .double(1.0),
                ]),
                "nullable_tag": .object([
                    "type": .array([.string("string"), .string("null")]),
                ]),
                "filters": .object([
                    "type": .string("array"),
                    "minItems": .int(0),
                    "maxItems": .int(10),
                    "items": .object(["$ref": .string("#/$defs/Filter")]),
                ]),
                "nested": .object([
                    "type": .string("object"),
                    "properties": .object([
                        "enabled": .object(["type": .string("boolean")]),
                    ]),
                    "required": .array([.string("enabled")]),
                ]),
            ]),
            "required": .array([.string("query")]),
        ]

        let schema = try OpenAIJSONSchemaConverter.makeGenerationSchema(
            name: "search-complex.v2",
            description: "Complex search schema",
            parameters: complexParameters
        )
        let data = try JSONEncoder().encode(schema)
        #expect(!data.isEmpty)
    }

    @Test func transcriptBuilderTranslatesConversationAndTrimsOldMiddleTurns() async throws {
        guard #available(macOS 27.0, iOS 27.0, *) else { return }

        let toolDefs = try OpenAIJSONSchemaConverter.makeToolDefinitions(from: [Self.fxTools[0]])
        let bigOutput = String(repeating: "log line output 0123456789\n", count: 80)

        let messages: [OpenAIMessage] = [
            .system("You are a concise coding assistant."),
            .user("First turn question"),
            .assistant(nil, toolCalls: [
                OpenAIToolCall(
                    id: "call_old",
                    type: "function",
                    function: OpenAIFunctionCall(name: "shell", arguments: "{\"command\":\"ls -la\"}")
                ),
            ]),
            .tool(callId: "call_old", content: bigOutput),
            .assistant("First turn summary."),
            .user("Latest question that must be preserved!"),
        ]

        // Full build without tight budget preserves all 6 entries
        let entries = OpenAITranscriptBuilder.buildEntries(messages: messages, toolDefinitions: toolDefs)
        #expect(entries.count == 6)

        // Tight budget forces trimming of large middle tool output / old middle turn while preserving system + latest user prompt
        let guarded = try await OpenAITranscriptBuilder.buildBudgetGuardedTranscript(
            messages: messages,
            toolDefinitions: toolDefs,
            contextSize: 512,
            reserveResponseTokens: 128
        )
        #expect(guarded.trimmedEntryCount > 0)
        #expect(guarded.estimatedInputTokens <= 384)
        #expect(guarded.transcript.count >= 2)
        if case .instructions = guarded.transcript.first {
            // Instructions preserved
        } else {
            Issue.record("Expected leading instructions entry to be preserved")
        }
        if case let .prompt(lastPrompt) = guarded.transcript.last {
            #expect(lastPrompt.description.contains("Latest question that must be preserved!"))
        } else {
            Issue.record("Expected latest user prompt to be preserved")
        }
    }

    @Test func transcriptBuilderCompactsFx11ToolsAndBloatedSystemPromptFor4096IPhoneBudget() async throws {
        guard #available(macOS 27.0, iOS 27.0, *) else { return }

        // Simulate fx v0.0.20's real Turn 1 payload: ~12 KB system prompt + 11 tools (~7,000+ tokens)
        let extraMetaToolNames = ["subagent", "toolbox", "ask_user_question", "read_tool_result", "web_fetch"]
        var elevenTools = Self.fxTools
        for name in extraMetaToolNames {
            elevenTools.append(
                OpenAITool(
                    function: OpenAIFunctionDefinition(
                        name: name,
                        description: "Detailed multi-sentence guidance for \(name) explaining every edge case and invocation format in verbose prose.",
                        parameters: [
                            "type": .string("object"),
                            "properties": .object([
                                "input": .object([
                                    "type": .string("string"),
                                    "description": .string(String(repeating: "Detailed argument description for \(name). ", count: 12)),
                                ]),
                            ]),
                            "required": .array([.string("input")]),
                        ]
                    )
                )
            )
        }

        let bloatedSystem = String(repeating: "# Identity and workspace guidance line for fx v0.0.20.\n", count: 220)
        let messages: [OpenAIMessage] = [
            .system(bloatedSystem),
            .user("What are 7 fact about capybara"),
        ]
        let fullToolDefs = try OpenAIJSONSchemaConverter.makeToolDefinitions(from: elevenTools)

        let built = try await OpenAITranscriptBuilder.buildBudgetGuardedTranscript(
            messages: messages,
            toolDefinitions: fullToolDefs,
            rawTools: elevenTools,
            contextSize: 4096,
            reserveResponseTokens: 1024
        )

        #expect(built.trimmedEntryCount > 0)
        #expect(built.estimatedInputTokens <= 3072)
        // Core tools survive longer than auxiliary meta-tools when shedding under tight budgets
        let keptNames = Set(built.toolDefinitions.map(\.name))
        if !keptNames.isEmpty {
            #expect(keptNames.contains("shell"))
            #expect(!keptNames.contains("subagent"))
        }
        if case let .prompt(lastPrompt) = built.transcript.last {
            #expect(lastPrompt.description.contains("What are 7 fact about capybara"))
        } else {
            Issue.record("Expected user prompt preserved at tail of transcript")
        }
    }

    @Test func transcriptBuilderThrowsContextLengthExceededWhenMinimalPromptExceedsBudget() async throws {
        guard #available(macOS 27.0, iOS 27.0, *) else { return }

        let hugePrompt = String(repeating: "token ", count: 1500)
        let messages: [OpenAIMessage] = [
            .system("System instructions."),
            .user(hugePrompt),
        ]

        await #expect(throws: UnkernelLLMError.self) {
            _ = try await OpenAITranscriptBuilder.buildBudgetGuardedTranscript(
                messages: messages,
                toolDefinitions: [],
                contextSize: 512,
                reserveResponseTokens: 128
            )
        }
    }

    @Test func channelEventDecoderExtractsResponseToolCallsReasoningAndUsage() {
        guard #available(macOS 27.0, iOS 27.0, *) else { return }

        let appendEv = LanguageModelExecutorGenerationChannel.Event.response(
            entryID: "e1",
            action: .appendText("Hello ", segmentID: "s1", tokenCount: 2)
        )
        #expect(
            FoundationModelsChannelEventDecoder.decode(appendEv)
                == .responseAppendText(entryID: "e1", segmentID: "s1", text: "Hello ")
        )

        let replaceEv = LanguageModelExecutorGenerationChannel.Event.response(
            entryID: "e1",
            action: .replaceTextSegment("Hello world", segmentID: "s1", tokenCount: 3)
        )
        #expect(
            FoundationModelsChannelEventDecoder.decode(replaceEv)
                == .responseReplaceText(entryID: "e1", segmentID: "s1", text: "Hello world")
        )

        let toolEv = LanguageModelExecutorGenerationChannel.Event.toolCalls(
            entryID: "e2",
            action: .toolCall(
                id: "fm_call_1",
                name: "read",
                action: .appendArguments("{\"path\":\"README.md\"}", tokenCount: 6)
            )
        )
        #expect(
            FoundationModelsChannelEventDecoder.decode(toolEv)
                == .toolCallArguments(entryID: "e2", id: "fm_call_1", name: "read", argumentsDelta: "{\"path\":\"README.md\"}")
        )

        let removeEv = LanguageModelExecutorGenerationChannel.Event.toolCalls(
            entryID: "e2",
            action: .removeToolCall(id: "fm_call_1")
        )
        #expect(
            FoundationModelsChannelEventDecoder.decode(removeEv)
                == .toolCallRemoved(entryID: "e2", id: "fm_call_1")
        )

        let usageEv = LanguageModelExecutorGenerationChannel.Event.response(
            entryID: "e1",
            action: .updateUsage(
                input: .init(totalTokenCount: 120, cachedTokenCount: 10),
                output: .init(totalTokenCount: 45, reasoningTokenCount: 0)
            )
        )
        #expect(
            FoundationModelsChannelEventDecoder.decode(usageEv)
                == .usage(inputTokens: 120, cachedInputTokens: 10, outputTokens: 45)
        )

        let reasoningEv = LanguageModelExecutorGenerationChannel.Event.reasoning(
            entryID: "e3",
            action: .appendText("checking files", segmentID: "r1", tokenCount: 2)
        )
        #expect(
            FoundationModelsChannelEventDecoder.decode(reasoningEv)
                == .reasoningAppendText(entryID: "e3", segmentID: "r1", text: "checking files")
        )
    }

    @Test func activeTurn13ToolLoopTrimsEarlierStepsWithoutOrphansAndPreservesCoreToolsAndNewestStep() async throws {
        guard #available(macOS 27.0, iOS 27.0, *) else { return }

        let toolDefs = try OpenAIJSONSchemaConverter.makeCompactToolDefinitions(from: Self.fxTools)
        var messages: [OpenAIMessage] = [
            .system("You are fx running inside Cobalt Linux. Use tools to inspect and edit files cleanly."),
            .user("Inspect all 13 modules and fix the failing test in module 13."),
        ]

        // Simulate Turn 1 with 13 sequential tool steps inside the active turn (no intervening user messages).
        for step in 1...13 {
            let callID = "call_turn1_\(step)"
            let toolName = step % 2 == 0 ? "read" : "shell"
            messages.append(
                .assistant(
                    step % 3 == 0 ? "Checking step \(step)..." : nil,
                    toolCalls: [
                        OpenAIToolCall(
                            id: callID,
                            type: "function",
                            function: OpenAIFunctionCall(name: toolName, arguments: "{\"step\":\(step)}")
                        ),
                    ]
                )
            )
            let outputPayload = "STEP_\(step)_MARKER " + String(repeating: "module \(step) diagnostic output line 0123456789\n", count: 40)
            messages.append(.tool(callId: callID, name: toolName, content: outputPayload))
        }

        let built = try await OpenAITranscriptBuilder.buildBudgetGuardedTranscript(
            messages: messages,
            toolDefinitions: toolDefs,
            rawTools: nil,
            contextSize: 8192,
            reserveResponseTokens: 2048
        )

        #expect(built.trimmedEntryCount > 0)
        #expect(built.estimatedInputTokens <= 6144)

        // Core tools must survive when active-turn history trimming fits the budget
        let keptToolNames = Set(built.toolDefinitions.map(\.name))
        #expect(keptToolNames.contains("shell"))
        #expect(keptToolNames.contains("read"))

        // Verify structure: leading instructions, preserved user prompt, preserved newest step (step 13),
        // and ZERO orphaned toolCalls or toolOutput entries.
        let entries = Array(built.transcript)
        #expect(entries.count >= 4)

        if case .instructions = entries[0] {
            // OK
        } else {
            Issue.record("Expected leading .instructions to survive")
        }

        let promptIndex = entries.firstIndex {
            if case let .prompt(p) = $0 {
                return p.description.contains("Inspect all 13 modules")
            }
            return false
        }
        #expect(promptIndex == 1)

        // Newest step (step 13) must survive at the tail
        var sawNewestToolOutput = false
        if case let .toolOutput(lastOutput) = entries.last {
            sawNewestToolOutput = lastOutput.description.contains("STEP_13_MARKER")
        }
        #expect(sawNewestToolOutput)

        // Validate pairing invariant: every .toolCalls is immediately followed by at least one .toolOutput,
        // and every .toolOutput is preceded by .toolCalls or .toolOutput (zero orphans).
        var expectedToolCallIDs: Set<String> = []
        var openToolGroup = false
        for (idx, entry) in entries.enumerated() {
            switch entry {
            case let .toolCalls(calls):
                #expect(!openToolGroup || expectedToolCallIDs.isEmpty)
                openToolGroup = true
                expectedToolCallIDs = Set(calls.map(\.id))
                // Must have a following .toolOutput
                #expect(idx + 1 < entries.count)
                if idx + 1 < entries.count {
                    if case .toolOutput = entries[idx + 1] {
                        // OK
                    } else {
                        Issue.record("Orphaned .toolCalls at index \(idx) not followed by .toolOutput")
                    }
                }
            case let .toolOutput(out):
                #expect(openToolGroup, "Orphaned .toolOutput at index \(idx) without preceding .toolCalls")
                expectedToolCallIDs.remove(out.id)
            default:
                #expect(expectedToolCallIDs.isEmpty, "Unmatched .toolCalls IDs before entry at index \(idx)")
                openToolGroup = false
            }
        }
        #expect(expectedToolCallIDs.isEmpty)
    }

    @Test func oversizedNewestToolOutputUsesHeadTailTruncationBeforeSheddingTools() async throws {
        guard #available(macOS 27.0, iOS 27.0, *) else { return }

        let toolDefs = try OpenAIJSONSchemaConverter.makeCompactToolDefinitions(from: Self.fxTools)
        let headMarker = "HEAD_BEGIN_MARKER_" + String(repeating: "A", count: 1000)
        let middleBulk = String(repeating: "MIDDLE_NOISE_1234567890_", count: 500)
        let tailMarker = String(repeating: "Z", count: 380) + "_TAIL_END_MARKER"
        let hugeNewestOutput = headMarker + middleBulk + tailMarker

        let messages: [OpenAIMessage] = [
            .system("Concise system prompt."),
            .user("Read the giant log file."),
            .assistant(nil, toolCalls: [
                OpenAIToolCall(
                    id: "call_big_1",
                    type: "function",
                    function: OpenAIFunctionCall(name: "read", arguments: "{\"path\":\"/mnt/io/big.log\"}")
                ),
            ]),
            .tool(callId: "call_big_1", name: "read", content: hugeNewestOutput),
        ]

        let built = try await OpenAITranscriptBuilder.buildBudgetGuardedTranscript(
            messages: messages,
            toolDefinitions: toolDefs,
            rawTools: nil,
            contextSize: 4096,
            reserveResponseTokens: 1024
        )

        #expect(built.trimmedEntryCount > 0)
        #expect(built.estimatedInputTokens <= 3072)
        // Tools should NOT have been shed because Phase 2c head+tail truncation fit the budget
        #expect(built.toolDefinitions.count == toolDefs.count)

        let lastEntry = try #require(built.transcript.last)
        guard case let .toolOutput(out) = lastEntry else {
            Issue.record("Expected trailing .toolOutput to be preserved")
            return
        }
        let text = out.description
        #expect(text.contains("HEAD_BEGIN_MARKER_"))
        #expect(text.contains("_TAIL_END_MARKER"))
        #expect(text.contains("[... truncated "))
    }

    @Test func calibratedTokenCounterPerformsAtMostThreeExactCallsAcrossHeavyTrimming() async throws {
        guard #available(macOS 27.0, iOS 27.0, *) else { return }

        actor CallCounter {
            var count = 0
            func record() -> Int {
                count += 1
                return count
            }
            func total() -> Int { count }
        }
        let counter = CallCounter()

        let toolDefs = try OpenAIJSONSchemaConverter.makeCompactToolDefinitions(from: Self.fxTools)
        var messages: [OpenAIMessage] = [
            .system("You are fx inside Cobalt Linux."),
            .user("Run multi-step diagnostics."),
        ]
        for step in 1...13 {
            let callID = "call_cal_\(step)"
            messages.append(
                .assistant(nil, toolCalls: [
                    OpenAIToolCall(
                        id: callID,
                        type: "function",
                        function: OpenAIFunctionCall(name: "shell", arguments: "{\"command\":\"echo \(step)\"}")
                    ),
                ])
            )
            messages.append(.tool(callId: callID, name: "shell", content: String(repeating: "step \(step) line 0123456789\n", count: 45)))
        }

        // Simulate real tokenizer returning ~1.25x the deterministic heuristic
        let built = try await OpenAITranscriptBuilder.buildBudgetGuardedTranscript(
            messages: messages,
            toolDefinitions: toolDefs,
            rawTools: nil,
            contextSize: 8192,
            reserveResponseTokens: 2048,
            tokenCounter: { entries in
                _ = await counter.record()
                let est = OpenAITranscriptBuilder.estimateTokens(for: entries)
                return Int(ceil(Double(est) * 1.25))
            }
        )

        let totalCalls = await counter.total()
        #expect(totalCalls >= 2)
        #expect(totalCalls <= 3)
        #expect(built.estimatedInputTokens <= 6144)
        #expect(built.trimmedEntryCount > 0)
    }

    @Test func selectOnDeviceToolsDropsWebFetchWhenShellPresentUnlessPinned() throws {
        guard #available(macOS 27.0, iOS 27.0, *) else { return }

        let webFetchTool = OpenAITool(
            function: OpenAIFunctionDefinition(
                name: "web_fetch",
                description: "Fetch a web page.",
                parameters: [
                    "type": .string("object"),
                    "properties": .object(["url": .object(["type": .string("string")])]),
                    "required": .array([.string("url")]),
                ]
            )
        )
        let toolsWithWebFetch = Self.fxTools + [webFetchTool]

        // .auto with shell available -> drops broken web_fetch while keeping all 6 core workspace tools
        let autoSelection = OpenAITranscriptBuilder.selectOnDeviceTools(
            from: toolsWithWebFetch,
            toolChoice: .auto
        )
        #expect(autoSelection.droppedBrokenWebFetch == true)
        #expect(autoSelection.mode == .allowed)
        #expect(autoSelection.tools.map(\.function.name) == ["shell", "read", "write", "edit", "grep", "find"])

        // .required with shell available -> also drops broken web_fetch
        let reqSelection = OpenAITranscriptBuilder.selectOnDeviceTools(
            from: toolsWithWebFetch,
            toolChoice: .required
        )
        #expect(reqSelection.droppedBrokenWebFetch == true)
        #expect(reqSelection.mode == .required)
        #expect(!reqSelection.tools.contains { $0.function.name == "web_fetch" })

        // Explicit .function(name: "web_fetch") -> honored verbatim
        let pinnedSelection = OpenAITranscriptBuilder.selectOnDeviceTools(
            from: toolsWithWebFetch,
            toolChoice: .function(name: "web_fetch")
        )
        #expect(pinnedSelection.droppedBrokenWebFetch == false)
        #expect(pinnedSelection.mode == .required)
        #expect(pinnedSelection.tools.map(\.function.name) == ["web_fetch"])

        // Without any shell tool -> preserves web_fetch
        let noShellSelection = OpenAITranscriptBuilder.selectOnDeviceTools(
            from: [webFetchTool],
            toolChoice: .auto
        )
        #expect(noShellSelection.droppedBrokenWebFetch == false)
        #expect(noShellSelection.tools.map(\.function.name) == ["web_fetch"])

        // OpenAIToolChoice.none -> disables tools
        let noneSelection = OpenAITranscriptBuilder.selectOnDeviceTools(
            from: toolsWithWebFetch,
            toolChoice: OpenAIToolChoice.none
        )
        #expect(noneSelection.tools.isEmpty)
        #expect(noneSelection.mode == .disallowed)
    }

    @Test func onDeviceWorkspaceGuidanceSurvivesTight4096CompactionAndGuidesWebFetchAndWrite() async throws {
        guard #available(macOS 27.0, iOS 27.0, *) else { return }

        // Emitted for tight 4k / 8k budgets when workspace tools exist; omitted for large contexts or toolless chat
        let guidance8k = try #require(
            OpenAITranscriptBuilder.onDeviceWorkspaceGuidance(for: Self.fxTools, contextSize: 8192)
        )
        #expect(guidance8k.contains("web-fetch"))
        #expect(guidance8k.contains("curl -fsSL --compressed"))
        #expect(guidance8k.contains("/mnt/io/<filename>"))
        #expect(guidance8k.contains("Never call `read` on a file that does not exist yet"))
        #expect(OpenAITranscriptBuilder.onDeviceWorkspaceGuidance(for: Self.fxTools, contextSize: 32_768) == nil)
        #expect(OpenAITranscriptBuilder.onDeviceWorkspaceGuidance(for: [], contextSize: 8192) == nil)

        // Simulate fx's bloated 12 KB system prompt under a tight 4,096-token budget:
        // Phase 3c shortens the boilerplate while keeping the pinned on-device workspace rules intact.
        let bloatedSystem = String(repeating: "# Boilerplate fx v0.0.20 prompt line.\n", count: 240)
        let messages: [OpenAIMessage] = [
            .system(bloatedSystem),
            .user("What are 7 fact about capybara write them in a file please"),
        ]
        let compactDefs = try OpenAIJSONSchemaConverter.makeCompactToolDefinitions(from: Self.fxTools)
        let built = try await OpenAITranscriptBuilder.buildBudgetGuardedTranscript(
            messages: messages,
            toolDefinitions: compactDefs,
            rawTools: nil,
            pinnedInstructions: guidance8k,
            contextSize: 4096,
            reserveResponseTokens: 1024
        )

        #expect(built.estimatedInputTokens <= 3072)
        #expect(built.trimmedEntryCount > 0)
        let keptNames = Set(built.toolDefinitions.map(\.name))
        if !keptNames.isEmpty {
            #expect(keptNames.contains("shell"))
            #expect(keptNames.contains("write"))
        }

        guard case let .instructions(inst) = built.transcript.first else {
            Issue.record("Expected leading instructions entry to survive")
            return
        }
        let instText = inst.description
        #expect(instText.contains("web-fetch"))
        #expect(instText.contains("curl -fsSL --compressed"))
        #expect(instText.contains("/mnt/io/<filename>"))
    }

    @Test func liveFoundationModelsBackendStatusCheck() async {
        guard #available(macOS 27.0, iOS 27.0, *) else { return }

        let backend = FoundationModelsBackend()
        let status = await backend.status()

        #expect(!status.variantName.isEmpty)
        if status.available {
            #expect(status.contextSize > 0)
            #expect(status.reason == nil)
        } else {
            #expect(status.reason != nil)
            #expect(!(status.reason ?? "").isEmpty)
        }
    }
    #endif
}
