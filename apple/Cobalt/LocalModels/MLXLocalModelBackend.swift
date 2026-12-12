import CobaltKit
import Foundation
import Synchronization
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
/// pre-load guards, strict pre-prefill prompt token budget trimming (`<= maxKVSize`), and synchronous
/// cancellation + Metal GPU stream draining before backgrounding or weight eviction.
actor MLXLocalModelBackend: LocalModelRuntimeBackend {
    private static let defaultMetalCacheLimitBytes = 32 * 1024 * 1024 // 32 MB Jetsam-safe cache cap
    private static let defaultPrefillStepSize = 256 // Responsive cancellation granularity between prefill chunks

    private enum RequestContext {
        @TaskLocal static var taskID: UUID?
    }

    private struct ActiveWorkState {
        var executionAllowed: Bool = true
        var tasks: [UUID: Task<Void, Never>] = [:]
    }

    private struct PreparedGeneration: Sendable {
        let stream: AsyncStream<Generation>
        let task: Task<Void, Never>
        let trimmedEntries: Int
        let toolsDropped: Int
        let prepMs: Int
    }

    private let workState = Mutex<ActiveWorkState>(ActiveWorkState())

    private var activeModelID: String?
    private var activeDirectoryPath: String?
    private var activeContainer: ModelContainer?
    private var metalCacheLimitBytes: Int = MLXLocalModelBackend.defaultMetalCacheLimitBytes
    private var phase: LocalModelRuntimePhase = .unloaded
    private var lastTokensPerSecond: Double?
    private var lastPromptTokens: Int = 0
    private var lastCompletionTokens: Int = 0

    nonisolated var isRuntimeSupported: Bool { true }

    nonisolated var isExecutionAllowed: Bool {
        workState.withLock { $0.executionAllowed }
    }

    nonisolated func setExecutionAllowed(_ allowed: Bool) {
        let toCancel: [Task<Void, Never>] = workState.withLock { state in
            state.executionAllowed = allowed
            guard !allowed else { return [] }
            return Array(state.tasks.values)
        }
        for task in toCancel {
            task.cancel()
        }
    }

    nonisolated private func registerTrackedTask(_ id: UUID, task: Task<Void, Never>) -> Bool {
        let allowed: Bool = workState.withLock { state in
            state.tasks[id] = task
            return state.executionAllowed
        }
        if !allowed {
            task.cancel()
        }
        return allowed
    }

    nonisolated private func unregisterTrackedTask(_ id: UUID) {
        _ = workState.withLock { state in
            state.tasks.removeValue(forKey: id)
        }
    }

    func cancelActiveWorkAndDrain() async {
        MainThreadGuard.assertOffMain()
        let currentRequestID = RequestContext.taskID
        while true {
            let pending: [Task<Void, Never>] = workState.withLock { state in
                state.tasks.compactMap { id, task in
                    id == currentRequestID ? nil : task
                }
            }
            guard !pending.isEmpty else { break }
            for task in pending {
                task.cancel()
            }
            for task in pending {
                await task.value
            }
        }
        MLX.Stream.gpu.synchronize()
    }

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
        guard isExecutionAllowed else {
            throw UnkernelLLMError.localModelError(
                "On-device MLX inference is paused while Cobalt is in the background. Return to Cobalt to continue."
            )
        }
        try Task.checkCancellation()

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

        // Release any previously loaded model (draining active GPU work first) BEFORE allocating a new one.
        if activeContainer != nil {
            await unloadModel()
        }

        guard isExecutionAllowed else {
            throw UnkernelLLMError.localModelError(
                "On-device MLX inference is paused while Cobalt is in the background. Return to Cobalt to continue."
            )
        }
        try Task.checkCancellation()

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
                    MLX.Stream.gpu.synchronize()
                    MLX.Memory.clearCache()
                    phase = activeContainer != nil ? .resident : .unloaded
                    throw CancellationError()
                } catch {
                    try Task.checkCancellation()
                    guard isExecutionAllowed else {
                        MLX.Stream.gpu.synchronize()
                        MLX.Memory.clearCache()
                        phase = activeContainer != nil ? .resident : .unloaded
                        throw UnkernelLLMError.localModelError(
                            "On-device MLX inference is paused while Cobalt is in the background. Return to Cobalt to continue."
                        )
                    }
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
            MLX.Stream.gpu.synchronize()
            MLX.Memory.clearCache()
            phase = activeContainer != nil ? .resident : .unloaded
            throw CancellationError()
        } catch {
            phase = .error
            throw LocalModelPromptFormatter.classifyError(error, defaultToNonRetryableLocalError: true)
        }

        // If the app backgrounded or the task was cancelled while weights were loading, drain and discard cleanly.
        if Task.isCancelled || !isExecutionAllowed {
            MLX.Stream.gpu.synchronize()
            MLX.Memory.clearCache()
            phase = activeContainer != nil ? .resident : .unloaded
            if !isExecutionAllowed {
                throw UnkernelLLMError.localModelError(
                    "On-device MLX inference is paused while Cobalt is in the background. Return to Cobalt to continue."
                )
            }
            throw CancellationError()
        }

        activeModelID = descriptor.id
        activeDirectoryPath = directory.path
        activeContainer = container
        phase = .resident
    }

    func unloadModel() async {
        MainThreadGuard.assertOffMain()
        // Never release `activeContainer` or clear Metal buffers while prefill/decode kernels are still in flight.
        await cancelActiveWorkAndDrain()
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
        guard isExecutionAllowed else {
            return AsyncThrowingStream { continuation in
                continuation.finish(
                    throwing: UnkernelLLMError.localModelError(
                        "On-device MLX inference is paused while Cobalt is in the background. Return to Cobalt to continue."
                    )
                )
            }
        }

        return AsyncThrowingStream { continuation in
            let requestID = UUID()
            let task = Task {
                defer { self.unregisterTrackedTask(requestID) }
                await RequestContext.$taskID.withValue(requestID) {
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
            }
            _ = self.registerTrackedTask(requestID, task: task)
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
        guard isExecutionAllowed else {
            throw UnkernelLLMError.localModelError(
                "On-device MLX inference is paused while Cobalt is in the background. Return to Cobalt to continue."
            )
        }
        try Task.checkCancellation()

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
        try Task.checkCancellation()
        guard isExecutionAllowed else {
            throw UnkernelLLMError.localModelError(
                "On-device MLX inference is paused while Cobalt is in the background. Return to Cobalt to continue."
            )
        }

        continuation.yield(.prefilling)
        continuation.yield(.statusPhase(.preparingPrompt))

        let effectiveContextCap = min(descriptor.maxContextWindow, options.contextCap)
        let hasRequestedTools = !(request.tools ?? []).isEmpty && (request.toolChoice ?? .auto) != .none
        let disableThinking = options.disableThinkingForFx && (hasRequestedTools || descriptor.supportsThinking)
        var additionalContext: [String: any Sendable] = [:]
        if descriptor.supportsThinking {
            additionalContext["enable_thinking"] = !disableThinking
        }
        let immutableContext = additionalContext.isEmpty ? nil : additionalContext
        let effectiveTemp = Float(request.temperature ?? (disableThinking ? options.temperature : 1.0))
        let requestedMaxTokens = request.effectiveMaxTokens

        phase = .generating
        defer {
            if activeContainer != nil {
                phase = .resident
            } else {
                phase = .unloaded
            }
        }

        let prepared: PreparedGeneration
        do {
            prepared = try await container.perform { context in
                try Task.checkCancellation()
                guard self.isExecutionAllowed else {
                    throw UnkernelLLMError.localModelError(
                        "On-device MLX inference is paused while Cobalt is in the background. Return to Cobalt to continue."
                    )
                }

                let prepStart = ContinuousClock.now
                let trimmed = try LocalModelPromptFormatter.trimToBudget(
                    messages: request.messages,
                    tools: request.tools,
                    toolChoice: request.toolChoice,
                    contextCap: effectiveContextCap,
                    requestedMaxTokens: requestedMaxTokens,
                    tokenCounter: { templateMsgs, toolDicts in
                        if let tokens = try? context.tokenizer.applyChatTemplate(
                            messages: templateMsgs,
                            tools: toolDicts,
                            additionalContext: immutableContext
                        ) {
                            return tokens.count
                        }
                        let approxMsgs = templateMsgs.map { dict in
                            LocalModelNormalizedMessage(
                                role: (dict["role"] as? String) ?? "user",
                                content: (dict["content"] as? String) ?? ""
                            )
                        }
                        return LocalModelPromptFormatter.estimateTokens(messages: approxMsgs, tools: toolDicts)
                    }
                )

                try Task.checkCancellation()
                guard self.isExecutionAllowed else {
                    throw UnkernelLLMError.localModelError(
                        "On-device MLX inference is paused while Cobalt is in the background. Return to Cobalt to continue."
                    )
                }

                let userInput = UserInput(
                    messages: trimmed.templateMessages,
                    tools: trimmed.tools,
                    additionalContext: immutableContext
                )
                let lmInput = try await context.processor.prepare(input: userInput)
                let actualPromptTokens = lmInput.text.tokens.size
                if actualPromptTokens > effectiveContextCap {
                    throw UnkernelLLMError.contextLengthExceeded(
                        tokenCount: actualPromptTokens,
                        contextSize: effectiveContextCap,
                        message: "Prepared MLX prompt has \(actualPromptTokens) tokens, exceeding the context cap of \(effectiveContextCap)."
                    )
                }

                try Task.checkCancellation()
                guard self.isExecutionAllowed else {
                    throw UnkernelLLMError.localModelError(
                        "On-device MLX inference is paused while Cobalt is in the background. Return to Cobalt to continue."
                    )
                }

                let effectiveMaxTokens = LocalModelPromptFormatter.computeGenerationMaxTokens(
                    requestedMaxTokens: requestedMaxTokens,
                    promptTokens: actualPromptTokens,
                    contextCap: effectiveContextCap
                )
                let params = GenerateParameters(
                    maxTokens: effectiveMaxTokens,
                    maxKVSize: effectiveContextCap,
                    temperature: effectiveTemp,
                    prefill: PrefillParameters(stepSize: Self.defaultPrefillStepSize)
                )

                let reasoningPrimedInside = Self.promptPrimesReasoning(
                    input: lmInput,
                    configuration: context.configuration,
                    tokenizer: context.tokenizer
                )

                let elapsed = prepStart.duration(to: ContinuousClock.now)
                let prepMs = max(
                    0,
                    Int((Double(elapsed.components.seconds) * 1000.0 + Double(elapsed.components.attoseconds) / 1e15).rounded())
                )

                let stream: AsyncStream<Generation>
                let genTask: Task<Void, Never>
                if let diffusionModel = context.model as? any BlockDiffusionLanguageModel {
                    let iterator = try BlockDiffusionTokenIterator(
                        input: lmInput,
                        model: diffusionModel,
                        parameters: params
                    )
                    (stream, genTask) = MLXLMCommon.generateTask(
                        promptTokenCount: actualPromptTokens,
                        modelConfiguration: context.configuration,
                        tokenizer: context.tokenizer,
                        iterator: iterator,
                        tools: trimmed.tools,
                        toolCallPolicy: params.toolCallPolicy,
                        reasoningPrimedInside: reasoningPrimedInside
                    )
                } else {
                    let iterator = try TokenIterator(
                        input: lmInput,
                        model: context.model,
                        parameters: params
                    )
                    (stream, genTask) = MLXLMCommon.generateTask(
                        promptTokenCount: actualPromptTokens,
                        modelConfiguration: context.configuration,
                        tokenizer: context.tokenizer,
                        iterator: iterator,
                        tools: trimmed.tools,
                        toolCallPolicy: params.toolCallPolicy,
                        reasoningPrimedInside: reasoningPrimedInside
                    )
                }

                return PreparedGeneration(
                    stream: stream,
                    task: genTask,
                    trimmedEntries: trimmed.trimmedEntries,
                    toolsDropped: trimmed.toolsDropped,
                    prepMs: prepMs
                )
            }
        } catch is CancellationError {
            MLX.Stream.gpu.synchronize()
            throw CancellationError()
        } catch {
            MLX.Stream.gpu.synchronize()
            phase = activeContainer != nil ? .error : .unloaded
            throw LocalModelPromptFormatter.classifyError(error, defaultToNonRetryableLocalError: true)
        }

        let genTaskID = UUID()
        let allowed = registerTrackedTask(genTaskID, task: prepared.task)
        if !allowed || Task.isCancelled {
            prepared.task.cancel()
            await prepared.task.value
            unregisterTrackedTask(genTaskID)
            MLX.Stream.gpu.synchronize()
            if !isExecutionAllowed {
                throw UnkernelLLMError.localModelError(
                    "On-device MLX inference is paused while Cobalt is in the background. Return to Cobalt to continue."
                )
            }
            throw CancellationError()
        }

        if prepared.trimmedEntries > 0 {
            continuation.yield(.contextTrimmed(prepared.trimmedEntries))
        }
        continuation.yield(.prepMetrics(prepMs: prepared.prepMs, toolsDropped: prepared.toolsDropped))
        continuation.yield(.statusPhase(.generating))

        var toolIndex = 0
        var sawToolCall = false
        var wasCancelledOrBackgrounded = false

        for await event in prepared.stream {
            if Task.isCancelled || !isExecutionAllowed {
                wasCancelledOrBackgrounded = true
                prepared.task.cancel()
                break
            }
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

        // Always wait for the MLX generation worker (and its trailing `executionStream.synchronize()`)
        // to settle before returning or allowing container eviction.
        if wasCancelledOrBackgrounded || Task.isCancelled || !isExecutionAllowed {
            prepared.task.cancel()
        }
        await prepared.task.value
        unregisterTrackedTask(genTaskID)

        if wasCancelledOrBackgrounded || Task.isCancelled {
            throw CancellationError()
        }
        if !isExecutionAllowed {
            throw UnkernelLLMError.localModelError(
                "On-device MLX inference paused when Cobalt entered the background."
            )
        }

        continuation.yield(.finish(reason: sawToolCall ? "tool_calls" : "stop"))
    }

    private static func promptPrimesReasoning(
        input: LMInput,
        configuration: ModelConfiguration,
        tokenizer: any MLXLMCommon.Tokenizer
    ) -> Bool {
        guard let config = configuration.reasoningConfig else { return false }
        let tokens = input.text.tokens.flattened()
        guard tokens.size > 0 else { return false }
        let tailCount = min(64, tokens.size)
        let tailTokens = tokens[(tokens.size - tailCount)...].asArray(Int.self)
        return ReasoningEventEmitter.promptEndsInsideReasoning(
            promptTokens: tailTokens,
            config: config,
            tokenizer: tokenizer
        )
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
