import CobaltKit
import Foundation
#if canImport(Darwin)
import Darwin
#endif
#if canImport(MLX) && canImport(MLXLMCommon) && canImport(MLXLLM) && canImport(MLXVLM) && canImport(Tokenizers) && !targetEnvironment(simulator)
import MLX
import MLXLLM
import MLXLMCommon
import MLXVLM
import Tokenizers
#endif

/// Factory creating the concrete on-device MLX inference backend for the Cobalt app target.
enum LocalModelRuntimeFactory {
    static func makeDefault() -> any LocalModelRuntimeBackend {
        #if canImport(MLX) && canImport(MLXLMCommon) && canImport(MLXLLM) && canImport(MLXVLM) && canImport(Tokenizers) && !targetEnvironment(simulator)
        return MLXLocalModelBackend()
        #else
        return UnavailableLocalModelBackend()
        #endif
    }
}

#if canImport(MLX) && canImport(MLXLMCommon) && canImport(MLXLLM) && canImport(MLXVLM) && canImport(Tokenizers) && !targetEnvironment(simulator)

private struct SwiftTransformersTokenizerBridge: MLXLMCommon.Tokenizer {
    private let upstream: any Tokenizers.Tokenizer

    init(_ upstream: any Tokenizers.Tokenizer) {
        self.upstream = upstream
    }

    func encode(text: String, addSpecialTokens: Bool) -> [Int] {
        upstream.encode(text: text, addSpecialTokens: addSpecialTokens)
    }

    func decode(tokenIds: [Int], skipSpecialTokens: Bool) -> String {
        upstream.decode(tokens: tokenIds, skipSpecialTokens: skipSpecialTokens)
    }

    func convertTokenToId(_ token: String) -> Int? {
        upstream.convertTokenToId(token)
    }

    func convertIdToToken(_ id: Int) -> String? {
        upstream.convertIdToToken(id)
    }

    var bosToken: String? { upstream.bosToken }
    var eosToken: String? { upstream.eosToken }
    var unknownToken: String? { upstream.unknownToken }

    func applyChatTemplate(
        messages: [[String: any Sendable]],
        tools: [[String: any Sendable]]?,
        additionalContext: [String: any Sendable]?
    ) throws -> [Int] {
        do {
            return try upstream.applyChatTemplate(
                messages: messages,
                tools: tools,
                additionalContext: additionalContext
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch let primaryError {
            let reason = LocalModelPromptFormatter.extractReadableErrorMessage(primaryError)
            Telemetry.log(.warn, .app, "mlx chat template primary render failed; attempting resilient fallback", data: [
                "error": .string(reason),
                "messages_count": .int(messages.count),
                "tools_count": .int(tools?.count ?? 0),
            ])

            // Tier 2a: retry native template with strict user/assistant alternation (handles Mistral/Llama templates).
            if !(primaryError is Tokenizers.TokenizerError) {
                let strictMessages = LocalModelPromptFormatter.normalizeForStrictAlternation(messages)
                if let retried = try? upstream.applyChatTemplate(
                    messages: strictMessages,
                    tools: tools,
                    additionalContext: additionalContext
                ), !retried.isEmpty {
                    return retried
                }
            }

            // Tier 2b: deterministic ChatML / plain-text fallback so downloaded MLX models always respond.
            let supportsChatML = upstream.convertTokenToId("<|im_start|>") != nil
                && upstream.convertTokenToId("<|im_end|>") != nil
            let rendered = LocalModelPromptFormatter.formatFallbackPrompt(
                messages: messages,
                tools: tools,
                additionalContext: additionalContext,
                supportsChatML: supportsChatML
            )
            let tokens = upstream.encode(text: rendered, addSpecialTokens: !supportsChatML)
            if !tokens.isEmpty {
                return tokens
            }
            throw LocalModelPromptFormatter.classifyError(primaryError, defaultToNonRetryableLocalError: true)
        }
    }
}

private struct SwiftTransformersTokenizerLoader: MLXLMCommon.TokenizerLoader {
    func load(from directory: URL) async throws -> any MLXLMCommon.Tokenizer {
        let upstream = try await Tokenizers.AutoTokenizer.from(modelFolder: directory)
        return SwiftTransformersTokenizerBridge(upstream)
    }
}

/// Concrete `mlx-swift-lm` 3.33.0+ backend serving downloaded on-device MLX models (Ternary Bonsai 2,
/// Qwen 3.5, LFM 3 text, LFM 2.5 VL, Ministral 3, Gemma 4) over Metal.
///
/// Enforces single-model residency, low `MLX.Memory.cacheLimit` (32 MB), iOS `os_proc_available_memory()`
/// pre-load guards, and clamped `maxKVSize` to keep Cobalt safe under iOS Jetsam alongside Unkernel.
actor MLXLocalModelBackend: LocalModelRuntimeBackend {
    private static let defaultMetalCacheLimitBytes = 32 * 1024 * 1024 // 32 MB Jetsam-safe cache cap

    private var activeModelID: String?
    private var activeDirectoryPath: String?
    private var activeContainer: ModelContainer?
    private var metalCacheLimitBytes: Int = MLXLocalModelBackend.defaultMetalCacheLimitBytes
    private var phase: LocalModelRuntimePhase = .unloaded
    private var lastTokensPerSecond: Double?
    private var lastPromptTokens: Int = 0
    private var lastCompletionTokens: Int = 0

    nonisolated var isRuntimeSupported: Bool { true }

    func loadedModelID() async -> String? {
        activeModelID
    }

    func runtimeTelemetry() async -> LocalModelRuntimeTelemetry {
        LocalModelRuntimeTelemetry(
            phase: phase,
            metalActiveBytes: UInt64(max(0, MLX.Memory.activeMemory)),
            metalCacheBytes: UInt64(max(0, MLX.Memory.cacheMemory)),
            metalPeakBytes: UInt64(max(0, MLX.Memory.peakMemory)),
            metalCacheLimitBytes: UInt64(max(0, metalCacheLimitBytes)),
            lastTokensPerSecond: lastTokensPerSecond,
            lastPromptTokens: lastPromptTokens,
            lastCompletionTokens: lastCompletionTokens
        )
    }

    func setMetalCacheLimit(bytes: Int) async {
        let clamped = max(16 * 1024 * 1024, min(128 * 1024 * 1024, bytes))
        let lowered = clamped < metalCacheLimitBytes
        metalCacheLimitBytes = clamped
        MLX.Memory.cacheLimit = clamped
        if lowered {
            MLX.Memory.clearCache()
        }
    }

    func clearMetalCache() async {
        MLX.Memory.clearCache()
    }

    func loadModel(
        descriptor: LocalModelDescriptor,
        directory: URL,
        options: LocalModelInferenceOptions
    ) async throws {
        MainThreadGuard.assertOffMain()

        let requestedCacheLimit = max(16, min(128, options.metalCacheLimitMB)) * 1024 * 1024
        metalCacheLimitBytes = requestedCacheLimit
        MLX.Memory.cacheLimit = requestedCacheLimit

        if activeModelID == descriptor.id,
           activeDirectoryPath == directory.path,
           activeContainer != nil {
            if phase != .generating {
                phase = .resident
            }
            return
        }

        // Release any previously loaded model BEFORE allocating a new one.
        if activeContainer != nil {
            await unloadModel()
        }

        // iOS Jetsam pre-flight guard: refuse a load that exceeds live `os_proc_available_memory()`.
        #if os(iOS)
        let availableBytes = UInt64(os_proc_available_memory())
        let neededBytes = UInt64(max(0, descriptor.estimatedWeightsRAMBytes))
        if availableBytes > 0, neededBytes > 0, availableBytes < neededBytes {
            phase = .error
            let availGB = String(format: "%.2f", Double(availableBytes) / 1_073_741_824.0)
            let needGB = String(format: "%.2f", Double(neededBytes) / 1_073_741_824.0)
            throw UnkernelLLMError.insufficientMemory(
                "Not enough free process memory for \(descriptor.displayName) (\(availGB) GB available, needs ~\(needGB) GB). Switch to a smaller model or close Unkernel."
            )
        }
        #endif

        phase = .loading
        let tokenizerLoader: any MLXLMCommon.TokenizerLoader = SwiftTransformersTokenizerLoader()
        let container: ModelContainer
        do {
            if descriptor.isVLM {
                do {
                    container = try await VLMModelFactory.shared.loadContainer(
                        from: directory,
                        using: tokenizerLoader
                    )
                } catch is CancellationError {
                    phase = activeContainer != nil ? .resident : .unloaded
                    throw CancellationError()
                } catch {
                    // Fallback to LLM factory if a custom/text-only checkpoint lacks vision config.
                    container = try await LLMModelFactory.shared.loadContainer(
                        from: directory,
                        using: tokenizerLoader
                    )
                }
            } else {
                container = try await LLMModelFactory.shared.loadContainer(
                    from: directory,
                    using: tokenizerLoader
                )
            }
        } catch is CancellationError {
            phase = activeContainer != nil ? .resident : .unloaded
            throw CancellationError()
        } catch {
            phase = .error
            throw LocalModelPromptFormatter.classifyError(error, defaultToNonRetryableLocalError: true)
        }

        activeModelID = descriptor.id
        activeDirectoryPath = directory.path
        activeContainer = container
        phase = .resident
    }

    func unloadModel() async {
        activeContainer = nil
        activeModelID = nil
        activeDirectoryPath = nil
        lastTokensPerSecond = nil
        lastPromptTokens = 0
        lastCompletionTokens = 0
        phase = .unloaded
        MLX.Memory.clearCache()
    }

    nonisolated func streamCompletion(
        _ request: OpenAIChatCompletionRequest,
        descriptor: LocalModelDescriptor,
        directory: URL,
        options: LocalModelInferenceOptions
    ) -> AsyncThrowingStream<OpenAIStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    try await self.runStreamingCompletion(
                        request,
                        descriptor: descriptor,
                        directory: directory,
                        options: options,
                        continuation: continuation
                    )
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    private func runStreamingCompletion(
        _ request: OpenAIChatCompletionRequest,
        descriptor: LocalModelDescriptor,
        directory: URL,
        options: LocalModelInferenceOptions,
        continuation: AsyncThrowingStream<OpenAIStreamEvent, Error>.Continuation
    ) async throws {
        let needsLoad = activeModelID != descriptor.id
            || activeDirectoryPath != directory.path
            || activeContainer == nil
        if needsLoad {
            continuation.yield(.statusPhase(.loadingWeights))
            continuation.yield(.loadingWeights(progress: nil))
        }
        try await loadModel(descriptor: descriptor, directory: directory, options: options)
        guard let container = activeContainer else {
            throw UnkernelLLMError.localModelError("Failed to initialize MLX container for \(descriptor.displayName).")
        }
        continuation.yield(.prefilling)

        continuation.yield(.statusPhase(.preparingPrompt))

        let rawMessages = LocalModelPromptFormatter.templateMessages(from: request.messages)
        let toolSpecs = LocalModelPromptFormatter.sanitizeTools(request.tools)

        let hasTools = !(toolSpecs ?? []).isEmpty
        let disableThinking = options.disableThinkingForFx && (hasTools || descriptor.supportsThinking)
        var additionalContext: [String: any Sendable] = [:]
        if descriptor.supportsThinking {
            additionalContext["enable_thinking"] = !disableThinking
        }
        let immutableContext = additionalContext.isEmpty ? nil : additionalContext

        let effectiveTemp = Float(request.temperature ?? (disableThinking ? options.temperature : 1.0))
        let maxTokens = request.maxTokens ?? request.maxCompletionTokens ?? 2048
        let params = GenerateParameters(
            maxTokens: maxTokens,
            maxKVSize: options.contextCap,
            temperature: effectiveTemp
        )

        phase = .generating
        defer {
            if activeContainer != nil {
                phase = .resident
            } else {
                phase = .unloaded
            }
        }

        let stream: AsyncStream<Generation>
        do {
            stream = try await container.perform { context in
                let userInput = UserInput(
                    messages: rawMessages,
                    tools: toolSpecs,
                    additionalContext: immutableContext
                )
                let lmInput = try await context.processor.prepare(input: userInput)
                return try MLXLMCommon.generate(
                    input: lmInput,
                    parameters: params,
                    context: context
                )
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            phase = .error
            throw LocalModelPromptFormatter.classifyError(error, defaultToNonRetryableLocalError: true)
        }

        continuation.yield(.statusPhase(.generating))

        var toolIndex = 0
        var sawToolCall = false
        for await event in stream {
            if Task.isCancelled { throw CancellationError() }
            switch event {
            case let .chunk(text):
                if !text.isEmpty {
                    continuation.yield(.contentDelta(text))
                }
            case let .reasoning(text):
                if !text.isEmpty {
                    continuation.yield(.reasoningDelta(text))
                }
            case let .toolCall(call):
                sawToolCall = true
                let callID = call.id ?? "call_\(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(16))"
                let argsJSON = Self.encodeToolArguments(call.function.arguments)
                continuation.yield(
                    .toolCallDelta(
                        index: toolIndex,
                        id: callID,
                        name: call.function.name,
                        argumentsDelta: argsJSON
                    )
                )
                toolIndex += 1
            case let .info(info):
                lastPromptTokens = info.promptTokenCount
                lastCompletionTokens = info.generationTokenCount
                if info.tokensPerSecond.isFinite, info.tokensPerSecond > 0 {
                    lastTokensPerSecond = info.tokensPerSecond
                }
                continuation.yield(
                    .usage(
                        OpenAIUsage(
                            promptTokens: info.promptTokenCount,
                            completionTokens: info.generationTokenCount,
                            totalTokens: info.promptTokenCount + info.generationTokenCount
                        )
                    )
                )
            case .rejectedToolCall:
                break
            default:
                break
            }
        }

        continuation.yield(.finish(reason: sawToolCall ? "tool_calls" : "stop"))
    }

    private static func encodeToolArguments(_ args: [String: MLXLMCommon.JSONValue]) -> String {
        guard let data = try? JSONEncoder().encode(args),
              let str = String(data: data, encoding: .utf8)
        else {
            return "{}"
        }
        return str
    }
}

#endif
