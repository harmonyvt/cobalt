import Foundation

/// Translates between OpenAI Chat Completions (`/v1/chat/completions`, `/v1/models`)
/// and Anthropic's native Messages API (`/v1/messages`, `/v1/models`) including tool calls,
/// vision image blocks, error envelopes, and streaming SSE.
public enum AnthropicMessagesAdapter: Sendable {
    public static let apiVersion = "2023-06-01"
    public static let defaultMaxTokens = 8_192

    // MARK: - Request Translation (OpenAI -> Anthropic)

    /// Converts an `OpenAIChatCompletionRequest` into an Anthropic `/v1/messages` JSON body.
    public static func translateRequest(
        _ request: OpenAIChatCompletionRequest,
        fallbackModel: String = ""
    ) throws -> Data {
        let model = request.model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? fallbackModel
            : request.model.trimmingCharacters(in: .whitespacesAndNewlines)

        guard !model.isEmpty else {
            throw UnkernelLLMError.invalidRequest("Missing model name for Anthropic request.")
        }

        var systemParts: [String] = []
        var translatedMessages: [(role: String, blocks: [OpenAIJSONValue])] = []

        func appendMessage(role: String, blocks: [OpenAIJSONValue]) {
            guard !blocks.isEmpty else { return }
            if let last = translatedMessages.last, last.role == role {
                var merged = last.blocks
                merged.append(contentsOf: blocks)
                translatedMessages[translatedMessages.count - 1] = (role: role, blocks: merged)
            } else {
                translatedMessages.append((role: role, blocks: blocks))
            }
        }

        for msg in request.messages {
            let lowerRole = msg.role.lowercased()
            switch lowerRole {
            case "system", "developer":
                let text = msg.content?.combinedText.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if !text.isEmpty {
                    systemParts.append(text)
                }

            case "user":
                let blocks = translateUserContent(msg.content)
                appendMessage(role: "user", blocks: blocks)

            case "assistant":
                var blocks: [OpenAIJSONValue] = []
                if let text = msg.content?.combinedText, !text.isEmpty {
                    blocks.append(.object([
                        "type": .string("text"),
                        "text": .string(text),
                    ]))
                }
                if let toolCalls = msg.toolCalls {
                    for (idx, call) in toolCalls.enumerated() {
                        let callID = (call.id?.isEmpty == false) ? call.id! : "toolu_fallback_\(idx)"
                        let toolName = (call.function.name?.isEmpty == false) ? call.function.name! : "tool"
                        let parsedInput = parseToolArgumentsObject(call.function.arguments)
                        blocks.append(.object([
                            "type": .string("tool_use"),
                            "id": .string(callID),
                            "name": .string(toolName),
                            "input": .object(parsedInput),
                        ]))
                    }
                }
                appendMessage(role: "assistant", blocks: blocks)

            case "tool":
                let toolUseID = msg.toolCallId ?? ""
                let text = msg.content?.combinedText ?? ""
                let block: OpenAIJSONValue = .object([
                    "type": .string("tool_result"),
                    "tool_use_id": .string(toolUseID),
                    "content": .string(text),
                ])
                appendMessage(role: "user", blocks: [block])

            default:
                let blocks = translateUserContent(msg.content)
                appendMessage(role: "user", blocks: blocks)
            }
        }

        var body: [String: OpenAIJSONValue] = [
            "model": .string(model),
            "max_tokens": .int(max(1, request.effectiveMaxTokens ?? defaultMaxTokens)),
            "stream": .bool(request.stream == true),
            "messages": .array(translatedMessages.map { entry in
                .object([
                    "role": .string(entry.role),
                    "content": .array(entry.blocks),
                ])
            }),
        ]

        if !systemParts.isEmpty {
            body["system"] = .string(systemParts.joined(separator: "\n\n"))
        }

        if let temperature = request.temperature {
            body["temperature"] = .double(temperature)
        } else if let topP = request.topP {
            body["top_p"] = .double(topP)
        }

        if let stop = request.stop, !stop.values.isEmpty {
            body["stop_sequences"] = .array(stop.values.map(OpenAIJSONValue.string))
        }

        if let tools = request.tools, !tools.isEmpty {
            let translatedTools: [OpenAIJSONValue] = tools.map { tool in
                var inputSchema = tool.function.parameters ?? [:]
                if inputSchema["type"] == nil {
                    inputSchema["type"] = .string("object")
                }
                if inputSchema["properties"] == nil {
                    inputSchema["properties"] = .object([:])
                }
                var dict: [String: OpenAIJSONValue] = [
                    "name": .string(tool.function.name),
                    "input_schema": .object(inputSchema),
                ]
                if let desc = tool.function.description, !desc.isEmpty {
                    dict["description"] = .string(desc)
                }
                return .object(dict)
            }
            body["tools"] = .array(translatedTools)

            if let choice = request.toolChoice {
                switch choice {
                case .auto:
                    body["tool_choice"] = .object(["type": .string("auto")])
                case .required:
                    body["tool_choice"] = .object(["type": .string("any")])
                case .none:
                    body["tool_choice"] = .object(["type": .string("none")])
                case let .function(name):
                    body["tool_choice"] = .object([
                        "type": .string("tool"),
                        "name": .string(name),
                    ])
                }
            }
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        return try encoder.encode(OpenAIJSONValue.object(body))
    }

    private static func translateUserContent(_ content: OpenAIMessageContent?) -> [OpenAIJSONValue] {
        guard let content else { return [] }
        switch content {
        case let .text(str):
            return [.object(["type": .string("text"), "text": .string(str)])]
        case let .parts(parts):
            var blocks: [OpenAIJSONValue] = []
            for part in parts {
                if part.type == "text", let text = part.text {
                    blocks.append(.object([
                        "type": .string("text"),
                        "text": .string(text),
                    ]))
                } else if part.type == "image_url", let imageURL = part.imageUrl?.url {
                    if let parsed = parseDataURL(imageURL) {
                        blocks.append(.object([
                            "type": .string("image"),
                            "source": .object([
                                "type": .string("base64"),
                                "media_type": .string(parsed.mediaType),
                                "data": .string(parsed.base64Data),
                            ]),
                        ]))
                    } else if imageURL.lowercased().hasPrefix("https://") {
                        blocks.append(.object([
                            "type": .string("image"),
                            "source": .object([
                                "type": .string("url"),
                                "url": .string(imageURL),
                            ]),
                        ]))
                    }
                }
            }
            return blocks
        }
    }

    private static func parseDataURL(_ raw: String) -> (mediaType: String, base64Data: String)? {
        guard raw.lowercased().hasPrefix("data:"),
              let commaIndex = raw.firstIndex(of: ",")
        else { return nil }
        let header = String(raw[raw.index(raw.startIndex, offsetBy: 5)..<commaIndex])
        guard header.lowercased().contains(";base64") else { return nil }
        let mediaType = header.split(separator: ";").first.map(String.init) ?? "image/png"
        let base64 = String(raw[raw.index(after: commaIndex)...])
        guard !base64.isEmpty else { return nil }
        return (mediaType, base64)
    }

    private static func parseToolArgumentsObject(_ rawJSON: String) -> [String: OpenAIJSONValue] {
        let trimmed = rawJSON.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let data = trimmed.data(using: .utf8),
              let decoded = try? JSONDecoder().decode(OpenAIJSONValue.self, from: data),
              case let .object(dict) = decoded
        else {
            return [:]
        }
        return dict
    }

    // MARK: - Non-Streaming Response Translation (Anthropic -> OpenAI)

    /// Converts an Anthropic `/v1/messages` JSON response into `OpenAIChatCompletionResponse`.
    public static func translateResponse(
        _ data: Data,
        fallbackModel: String,
        created: Int = Int(Date().timeIntervalSince1970)
    ) throws -> OpenAIChatCompletionResponse {
        let rootValue = try JSONDecoder().decode(OpenAIJSONValue.self, from: data)
        guard case let .object(root) = rootValue else {
            throw UnkernelLLMError.upstreamError(status: 502, message: "Anthropic response was not a JSON object.")
        }

        let id = root["id"]?.stringValue ?? "chatcmpl-\(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(24))"
        let model = root["model"]?.stringValue ?? fallbackModel

        var textParts: [String] = []
        var toolCalls: [OpenAIToolCall] = []

        if let contentBlocks = root["content"]?.arrayValue {
            for block in contentBlocks {
                guard let obj = block.objectValue, let type = obj["type"]?.stringValue else { continue }
                switch type {
                case "text":
                    if let text = obj["text"]?.stringValue, !text.isEmpty {
                        textParts.append(text)
                    }
                case "tool_use":
                    let callID = obj["id"]?.stringValue ?? "call_\(toolCalls.count)"
                    let name = obj["name"]?.stringValue ?? "tool"
                    let inputVal = obj["input"] ?? .object([:])
                    toolCalls.append(
                        OpenAIToolCall(
                            index: nil,
                            id: callID,
                            type: "function",
                            function: OpenAIFunctionCall(name: name, arguments: inputVal.compactJSONString())
                        )
                    )
                default:
                    break
                }
            }
        }

        let finishReason = mapStopReason(root["stop_reason"]?.stringValue, hasToolCalls: !toolCalls.isEmpty)
        let usage: OpenAIUsage?
        if let usageObj = root["usage"]?.objectValue {
            let inputTokens = usageObj["input_tokens"]?.intValue ?? 0
            let outputTokens = usageObj["output_tokens"]?.intValue ?? 0
            usage = OpenAIUsage(
                promptTokens: inputTokens,
                completionTokens: outputTokens,
                totalTokens: inputTokens + outputTokens
            )
        } else {
            usage = nil
        }

        let combinedText = textParts.joined()
        let contentValue: String? = (combinedText.isEmpty && !toolCalls.isEmpty) ? nil : combinedText

        return OpenAIChatCompletionResponse(
            id: id,
            created: created,
            model: model,
            choices: [
                OpenAIChatCompletionChoice(
                    index: 0,
                    message: OpenAIAssistantMessage(
                        role: "assistant",
                        content: contentValue,
                        toolCalls: toolCalls.isEmpty ? nil : toolCalls
                    ),
                    finishReason: finishReason
                ),
            ],
            usage: usage
        )
    }

    // MARK: - Models List & Error Translation

    /// Translates Anthropic `GET /v1/models` JSON into `OpenAIModelListResponse`.
    public static func translateModelsResponse(_ data: Data, now: Int = Int(Date().timeIntervalSince1970)) -> OpenAIModelListResponse {
        guard let decoded = try? JSONDecoder().decode(OpenAIJSONValue.self, from: data),
              let items = decoded.objectValue?["data"]?.arrayValue
        else {
            return OpenAIModelListResponse(data: UnkernelCloudProvider.anthropic.curatedModels.map { desc in
                OpenAIModelObject(
                    id: desc.id,
                    created: now,
                    ownedBy: "anthropic",
                    contextWindow: desc.contextWindow,
                    supportsToolUse: desc.supportsToolUse,
                    supportsVision: desc.supportsVision
                )
            })
        }

        let models: [OpenAIModelObject] = items.compactMap { item in
            guard let id = item.objectValue?["id"]?.stringValue, !id.isEmpty else { return nil }
            let meta = UnkernelCloudProvider.anthropic.metadata(for: id)
            return OpenAIModelObject(
                id: id,
                created: now,
                ownedBy: "anthropic",
                contextWindow: meta.contextWindow,
                supportsToolUse: meta.supportsToolUse,
                supportsVision: meta.supportsVision
            )
        }
        return OpenAIModelListResponse(data: models)
    }

    /// Translates an Anthropic error JSON body (`{"type":"error","error":{"type":"...","message":"..."}}`) into `OpenAIErrorEnvelope`.
    public static func translateErrorEnvelope(status: Int, data: Data) -> OpenAIErrorEnvelope {
        if let decoded = try? JSONDecoder().decode(OpenAIJSONValue.self, from: data),
           let errObj = decoded.objectValue?["error"]?.objectValue,
           let message = errObj["message"]?.stringValue,
           !message.isEmpty
        {
            let errType = errObj["type"]?.stringValue ?? "api_error"
            return OpenAIErrorEnvelope(message: message, type: errType, code: errType)
        }
        let raw = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let message = raw.isEmpty ? "Anthropic API returned HTTP \(status)." : String(raw.prefix(400))
        return OpenAIErrorEnvelope(message: message, type: "upstream_error", code: "http_\(status)")
    }

    public static func mapStopReason(_ raw: String?, hasToolCalls: Bool = false) -> String {
        switch raw {
        case "tool_use":
            return "tool_calls"
        case "max_tokens":
            return "length"
        case "end_turn", "stop_sequence":
            return hasToolCalls ? "tool_calls" : "stop"
        case nil:
            return hasToolCalls ? "tool_calls" : "stop"
        default:
            return raw ?? "stop"
        }
    }
}

// MARK: - Streaming SSE Translator (Anthropic SSE -> OpenAI SSE Chunks)

/// Stateful translator converting Anthropic Messages SSE event JSON payloads into OpenAI Chat Completions chunks.
public struct AnthropicSSETranslator: Sendable {
    public enum Output: Sendable, Equatable {
        case chunk(OpenAIChatCompletionChunk)
        case done
        case error(OpenAIErrorEnvelope)
    }

    private var completionID: String
    private var model: String
    private let created: Int
    private var sentRole = false
    private var sentFinish = false
    private var inputTokens = 0
    private var outputTokens = 0
    private var hasUsage = false
    private var nextToolCallIndex = 0
    private var blockIndexToToolIndex: [Int: Int] = [:]

    public init(
        fallbackModel: String,
        completionID: String = "chatcmpl-\(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(24))",
        created: Int = Int(Date().timeIntervalSince1970)
    ) {
        self.completionID = completionID
        self.model = fallbackModel
        self.created = created
    }

    /// Consumes a single Anthropic SSE `data:` JSON string and returns 0 or more OpenAI streaming outputs.
    public mutating func consumeEventData(_ jsonText: String) -> [Output] {
        let trimmed = jsonText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let data = trimmed.data(using: .utf8),
              let decoded = try? JSONDecoder().decode(OpenAIJSONValue.self, from: data),
              let obj = decoded.objectValue,
              let eventType = obj["type"]?.stringValue
        else {
            return []
        }

        switch eventType {
        case "message_start":
            if let message = obj["message"]?.objectValue {
                if let id = message["id"]?.stringValue, !id.isEmpty {
                    completionID = id
                }
                if let msgModel = message["model"]?.stringValue, !msgModel.isEmpty {
                    model = msgModel
                }
                if let usage = message["usage"]?.objectValue,
                   let inTokens = usage["input_tokens"]?.intValue
                {
                    inputTokens = inTokens
                    hasUsage = true
                }
            }
            return []

        case "content_block_start":
            guard let block = obj["content_block"]?.objectValue,
                  let blockType = block["type"]?.stringValue
            else {
                return []
            }
            let blockIndex = obj["index"]?.intValue ?? 0

            switch blockType {
            case "tool_use":
                let toolIndex = nextToolCallIndex
                nextToolCallIndex += 1
                blockIndexToToolIndex[blockIndex] = toolIndex

                let callID = block["id"]?.stringValue ?? "call_\(toolIndex)"
                let name = block["name"]?.stringValue ?? "tool"
                let role = consumeRoleIfNeeded()
                let toolCall = OpenAIToolCall(
                    index: toolIndex,
                    id: callID,
                    type: "function",
                    function: OpenAIFunctionCall(name: name, arguments: "")
                )
                return [
                    .chunk(OpenAIChatCompletionChunk(
                        id: completionID,
                        created: created,
                        model: model,
                        choices: [
                            OpenAIChatCompletionChunkChoice(
                                index: 0,
                                delta: OpenAIChatCompletionDelta(role: role, toolCalls: [toolCall]),
                                finishReason: nil
                            ),
                        ]
                    )),
                ]

            case "text":
                if let initialText = block["text"]?.stringValue, !initialText.isEmpty {
                    let role = consumeRoleIfNeeded()
                    return [
                        .chunk(OpenAIChatCompletionChunk(
                            id: completionID,
                            created: created,
                            model: model,
                            choices: [
                                OpenAIChatCompletionChunkChoice(
                                    index: 0,
                                    delta: OpenAIChatCompletionDelta(role: role, content: initialText),
                                    finishReason: nil
                                ),
                            ]
                        )),
                    ]
                }
                return []

            default:
                return []
            }

        case "content_block_delta":
            guard let delta = obj["delta"]?.objectValue,
                  let deltaType = delta["type"]?.stringValue
            else {
                return []
            }
            let blockIndex = obj["index"]?.intValue ?? 0

            switch deltaType {
            case "text_delta":
                guard let text = delta["text"]?.stringValue, !text.isEmpty else { return [] }
                let role = consumeRoleIfNeeded()
                return [
                    .chunk(OpenAIChatCompletionChunk(
                        id: completionID,
                        created: created,
                        model: model,
                        choices: [
                            OpenAIChatCompletionChunkChoice(
                                index: 0,
                                delta: OpenAIChatCompletionDelta(role: role, content: text),
                                finishReason: nil
                            ),
                        ]
                    )),
                ]

            case "thinking_delta":
                guard let thinking = delta["thinking"]?.stringValue, !thinking.isEmpty else { return [] }
                let role = consumeRoleIfNeeded()
                return [
                    .chunk(OpenAIChatCompletionChunk(
                        id: completionID,
                        created: created,
                        model: model,
                        choices: [
                            OpenAIChatCompletionChunkChoice(
                                index: 0,
                                delta: OpenAIChatCompletionDelta(role: role, reasoningContent: thinking),
                                finishReason: nil
                            ),
                        ]
                    )),
                ]

            case "input_json_delta":
                guard let partialJSON = delta["partial_json"]?.stringValue, !partialJSON.isEmpty else { return [] }
                let toolIndex = blockIndexToToolIndex[blockIndex] ?? 0
                let role = consumeRoleIfNeeded()
                let toolCall = OpenAIToolCall(
                    index: toolIndex,
                    id: nil,
                    type: nil,
                    function: OpenAIFunctionCall(name: nil, arguments: partialJSON)
                )
                return [
                    .chunk(OpenAIChatCompletionChunk(
                        id: completionID,
                        created: created,
                        model: model,
                        choices: [
                            OpenAIChatCompletionChunkChoice(
                                index: 0,
                                delta: OpenAIChatCompletionDelta(role: role, toolCalls: [toolCall]),
                                finishReason: nil
                            ),
                        ]
                    )),
                ]

            default:
                return []
            }

        case "message_delta":
            if let usageObj = obj["usage"]?.objectValue,
               let outTokens = usageObj["output_tokens"]?.intValue
            {
                outputTokens = outTokens
                hasUsage = true
            }
            if let stopReason = obj["delta"]?.objectValue?["stop_reason"]?.stringValue {
                let mapped = AnthropicMessagesAdapter.mapStopReason(stopReason, hasToolCalls: nextToolCallIndex > 0)
                let usage = hasUsage
                    ? OpenAIUsage(promptTokens: inputTokens, completionTokens: outputTokens, totalTokens: inputTokens + outputTokens)
                    : nil
                sentFinish = true
                let role = consumeRoleIfNeeded()
                return [
                    .chunk(OpenAIChatCompletionChunk(
                        id: completionID,
                        created: created,
                        model: model,
                        choices: [
                            OpenAIChatCompletionChunkChoice(
                                index: 0,
                                delta: OpenAIChatCompletionDelta(role: role),
                                finishReason: mapped
                            ),
                        ],
                        usage: usage
                    )),
                ]
            }
            return []

        case "message_stop":
            var outputs: [Output] = []
            if !sentFinish {
                sentFinish = true
                let usage = hasUsage
                    ? OpenAIUsage(promptTokens: inputTokens, completionTokens: outputTokens, totalTokens: inputTokens + outputTokens)
                    : nil
                outputs.append(.chunk(OpenAIChatCompletionChunk(
                    id: completionID,
                    created: created,
                    model: model,
                    choices: [
                        OpenAIChatCompletionChunkChoice(
                            index: 0,
                            delta: OpenAIChatCompletionDelta(role: consumeRoleIfNeeded()),
                            finishReason: nextToolCallIndex > 0 ? "tool_calls" : "stop"
                        ),
                    ],
                    usage: usage
                )))
            }
            outputs.append(.done)
            return outputs

        case "error":
            if let errObj = obj["error"]?.objectValue {
                let message = errObj["message"]?.stringValue ?? "Anthropic stream error"
                let type = errObj["type"]?.stringValue ?? "api_error"
                return [.error(OpenAIErrorEnvelope(message: message, type: type, code: type))]
            }
            return [.error(OpenAIErrorEnvelope(message: "Anthropic stream error", type: "api_error", code: "api_error"))]

        default:
            return []
        }
    }

    /// Ensures a terminal finish chunk + `.done` are emitted if the upstream SSE closed without `message_stop`.
    public mutating func finishIfNeeded() -> [Output] {
        if sentFinish {
            return [.done]
        }
        sentFinish = true
        let usage = hasUsage
            ? OpenAIUsage(promptTokens: inputTokens, completionTokens: outputTokens, totalTokens: inputTokens + outputTokens)
            : nil
        return [
            .chunk(OpenAIChatCompletionChunk(
                id: completionID,
                created: created,
                model: model,
                choices: [
                    OpenAIChatCompletionChunkChoice(
                        index: 0,
                        delta: OpenAIChatCompletionDelta(role: consumeRoleIfNeeded()),
                        finishReason: nextToolCallIndex > 0 ? "tool_calls" : "stop"
                    ),
                ],
                usage: usage
            )),
            .done,
        ]
    }

    private mutating func consumeRoleIfNeeded() -> String? {
        if sentRole { return nil }
        sentRole = true
        return "assistant"
    }
}
