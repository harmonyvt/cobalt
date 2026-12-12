import Foundation

/// Off-main actor driving an **Agent Client Protocol (`fx acp`)** process inside Unkernel over NDJSON stdio.
///
/// Handles JSON-RPC 2.0 request/response correlation (`initialize`, `session/new`, `session/prompt`, `session/cancel`),
/// incoming `session/update` notifications (`agent_message_chunk`, `agent_thought_chunk`, `tool_call`,
/// `tool_call_update`, `plan`, `available_commands_update`, `notice`), incoming agent→client
/// `session/request_permission` approval requests, `/mnt/io/*` media artifact extraction, and
/// Terminal activity mirroring (`caller: .chat`).
public actor UnkernelACPClient {
    private enum JSONRPCID: Sendable, Equatable {
        case int(Int)
        case string(String)

        var jsonObject: Any {
            switch self {
            case let .int(v): v
            case let .string(v): v
            }
        }

        var stringKey: String {
            switch self {
            case let .int(v): String(v)
            case let .string(v): v
            }
        }

        static func parse(_ raw: Any?) -> JSONRPCID? {
            if let s = raw as? String { return .string(s) }
            if let n = raw as? NSNumber {
                if CFGetTypeID(n) == CFBooleanGetTypeID() { return nil }
                return .int(n.intValue)
            }
            return nil
        }
    }

    private static let maxActivityTailBytes = 4096

    public let engine: UnkernelEngine
    private let llmServer: UnkernelLLMServer?
    public let defaultCommand: String
    public let defaultArgs: [String]
    public let defaultCwd: String

    private let requestTimeoutSeconds: Double
    private let promptTimeoutSeconds: Double
    private let firstActivityTimeoutSeconds: Double
    private var cancelForceTimeoutSeconds: Double = 3
    private let now: @Sendable () -> Date

    private var snapshot: UnkernelACPSnapshot = .initial
    private var lastPublishedSnapshot: UnkernelACPSnapshot?
    private var snapshotContinuations: [UUID: AsyncStream<UnkernelACPSnapshot>.Continuation] = [:]

    private var pipeSessionId: String?
    private var lastCwd: String
    private var lastEnv: [String: String]?
    private var eventLoopTask: Task<Void, Never>?
    private var firstActivityWatchdogTask: Task<Void, Never>?

    private var nextRequestID = 0
    private var pendingRequests: [String: CheckedContinuation<Data, Error>] = [:]
    private var pendingPermissionRawIDs: [String: JSONRPCID] = [:]
    private var activePromptRequestID: String?
    private var activeAssistantMessageID: String?
    private var activeTurnID: String?
    private var activeTurnStartedAt: ContinuousClock.Instant?
    private var activeTurnFirstTokenMs: Int?
    private var activeTurnFirstActivityMs: Int?
    private var activeTurnStderrCount = 0
    private var activeTurnCancelRequested = false
    private var llmPreset: UnkernelLLMProviderPreset = .appleLocal
    private var toolCallStartTimes: [String: Date] = [:]
    private var mirroredToolCallIDs: Set<String> = []
    private var recentStderrLines: [String] = []
    private var supportsLoadSession = false
    private var desiredResumeSessionId: String?
    private var needsContextHydration = false

    public init(
        engine: UnkernelEngine,
        llmServer: UnkernelLLMServer? = nil,
        defaultCommand: String = "/usr/local/bin/fx",
        defaultArgs: [String] = ["acp"],
        defaultCwd: String = "/mnt/io",
        requestTimeoutSeconds: Double = 30,
        promptTimeoutSeconds: Double = 600,
        firstActivityTimeoutSeconds: Double = 60,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.engine = engine
        self.llmServer = llmServer
        self.defaultCommand = defaultCommand
        self.defaultArgs = defaultArgs
        self.defaultCwd = defaultCwd
        self.lastCwd = defaultCwd
        self.requestTimeoutSeconds = requestTimeoutSeconds
        self.promptTimeoutSeconds = promptTimeoutSeconds
        self.firstActivityTimeoutSeconds = firstActivityTimeoutSeconds
        self.now = now
    }

    internal func setCancelForceTimeoutForTesting(_ seconds: Double) {
        cancelForceTimeoutSeconds = seconds
    }

    deinit {
        eventLoopTask?.cancel()
        firstActivityWatchdogTask?.cancel()
    }

    // MARK: - Snapshots (ARCHITECTURE.md Rule 2)

    public func currentSnapshot() -> UnkernelACPSnapshot {
        snapshot
    }

    /// Equality-gated stream of immutable `UnkernelACPSnapshot` values (`bufferingNewest(1)`).
    public func snapshots() -> AsyncStream<UnkernelACPSnapshot> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<UnkernelACPSnapshot>.makeStream(bufferingPolicy: .bufferingNewest(1))
        snapshotContinuations[id] = continuation
        continuation.yield(snapshot)
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeSnapshotSubscriber(id) }
        }
        return stream
    }

    /// Updates the active LLM preset reported on `unkernel_fx_chat` telemetry events.
    public func setLLMPreset(_ preset: UnkernelLLMProviderPreset) {
        llmPreset = preset
    }

    /// Returns the active working directory associated with the current thread/session.
    public func currentCwd() -> String {
        lastCwd
    }

    /// Restores a saved thread's transcript and session metadata without booting the VM.
    ///
    /// If the client is already connected to the same live `acpSessionId`, keeps the connection intact;
    /// otherwise tears down any prior session pipe and prepares either native `session/load` resume or
    /// compact prior-turn context hydration on the next `sendPrompt`.
    @discardableResult
    public func restoreThread(
        messages: [UnkernelACPMessage],
        acpSessionId: String?,
        cwd: String = "/mnt/io",
        lastError: String? = nil
    ) async -> UnkernelACPSnapshot {
        MainThreadGuard.assertOffMain()

        let normalizedCwd = cwd.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? defaultCwd : cwd
        let sanitizedMessages = messages.map { msg -> UnkernelACPMessage in
            var copy = msg
            copy.isStreaming = false
            return copy
        }

        if activePromptRequestID != nil {
            await cancelPrompt()
        }

        if let acpSessionId, !acpSessionId.isEmpty,
           snapshot.acpSessionId == acpSessionId,
           pipeSessionId != nil,
           snapshot.state == .ready
        {
            lastCwd = normalizedCwd
            snapshot.messages = sanitizedMessages
            snapshot.lastError = lastError
            snapshot.pendingPermission = nil
            desiredResumeSessionId = nil
            needsContextHydration = false
            publishSnapshot()
            return snapshot
        }

        await teardownPipeWithoutPublishing()

        lastCwd = normalizedCwd
        snapshot.messages = sanitizedMessages
        snapshot.acpSessionId = nil
        snapshot.pendingPermission = nil
        snapshot.lastError = lastError
        activeAssistantMessageID = nil
        activePromptRequestID = nil
        toolCallStartTimes.removeAll()
        mirroredToolCallIDs.removeAll()
        desiredResumeSessionId = (acpSessionId?.isEmpty == false) ? acpSessionId : nil
        needsContextHydration = !sanitizedMessages.isEmpty
        setState(.idle)
        publishSnapshot()
        return snapshot
    }

    /// Resets in-memory conversation state for a brand new empty thread without booting the VM.
    @discardableResult
    public func prepareForNewThread(cwd: String? = nil) async -> UnkernelACPSnapshot {
        MainThreadGuard.assertOffMain()

        if activePromptRequestID != nil {
            await cancelPrompt()
        }

        await teardownPipeWithoutPublishing()

        if let cwd, !cwd.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            lastCwd = cwd
        }
        snapshot.messages.removeAll()
        snapshot.acpSessionId = nil
        snapshot.pendingPermission = nil
        snapshot.lastError = nil
        activeAssistantMessageID = nil
        activePromptRequestID = nil
        toolCallStartTimes.removeAll()
        mirroredToolCallIDs.removeAll()
        desiredResumeSessionId = nil
        needsContextHydration = false
        setState(.idle)
        publishSnapshot()
        return snapshot
    }

    private func teardownPipeWithoutPublishing() async {
        let closingPipe = pipeSessionId
        pipeSessionId = nil
        eventLoopTask?.cancel()
        eventLoopTask = nil
        firstActivityWatchdogTask?.cancel()
        firstActivityWatchdogTask = nil
        failAllPendingRequests(with: UnkernelACPError.cancelled)
        pendingPermissionRawIDs.removeAll()
        activePromptRequestID = nil
        finishActiveAssistantMessage()
        if let closingPipe {
            try? await engine.closeACP(sessionId: closingPipe)
        }
    }

    // MARK: - Lifecycle & Protocol Intents

    /// Spawns the guest ACP process (`fx acp`) and performs the ACP `v1` `initialize` → `session/new` handshake.
    @discardableResult
    public func connect(
        cwd: String? = nil,
        env: [String: String]? = nil
    ) async throws -> UnkernelACPSnapshot {
        MainThreadGuard.assertOffMain()

        let targetCwd = (cwd?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? cwd!
            : defaultCwd
        lastCwd = targetCwd
        if let env {
            lastEnv = env
        }

        if pipeSessionId != nil,
           snapshot.acpSessionId != nil,
           snapshot.state == .ready || snapshot.state == .streaming || snapshot.state == .waitingPermission
        {
            return snapshot
        }

        // Clean up any stale pipe before opening a fresh one.
        if let stalePipe = pipeSessionId {
            pipeSessionId = nil
            try? await engine.closeACP(sessionId: stalePipe)
        }
        eventLoopTask?.cancel()
        eventLoopTask = nil
        firstActivityWatchdogTask?.cancel()
        firstActivityWatchdogTask = nil
        failAllPendingRequests(with: UnkernelACPError.cancelled)
        pendingPermissionRawIDs.removeAll()
        recentStderrLines.removeAll()

        setState(.starting)
        snapshot.lastError = nil
        snapshot.pendingPermission = nil
        publishSnapshot()

        let newPipeID = "acp-\(UUID().uuidString.prefix(8).lowercased())"
        let connectStartedAt = ContinuousClock.now

        // Subscribe BEFORE spawning so zero early NDJSON frames can be missed.
        let eventStream = await engine.acpEventStream()
        pipeSessionId = newPipeID
        startEventLoop(stream: eventStream, expectedPipeID: newPipeID)

        do {
            let resumedViaSessionLoad = try await EngineClock.measure("unkernel.acp.connect") { () async throws -> Bool in
                let info = try await self.engine.openACP(
                    sessionId: newPipeID,
                    cmd: self.defaultCommand,
                    args: self.defaultArgs,
                    cwd: targetCwd,
                    env: self.lastEnv,
                    caller: .chat
                )
                self.pipeSessionId = info.sessionId

                // 1. JSON-RPC `initialize`
                let initData = try await self.sendRequest(
                    method: "initialize",
                    params: [
                        "protocolVersion": 1,
                        "clientCapabilities": [
                            "fs": [
                                "readTextFile": false,
                                "writeTextFile": false,
                            ],
                            "terminal": false,
                        ],
                        "clientInfo": [
                            "name": "CobaltKit",
                            "version": "1.0.0",
                        ],
                    ],
                    timeoutSeconds: self.requestTimeoutSeconds
                )
                self.applyInitializeResult(initData)

                // 2. Try native `session/load` if the agent advertises support and we have a saved sessionId.
                if self.supportsLoadSession,
                   let resumeId = self.desiredResumeSessionId,
                   !resumeId.isEmpty
                {
                    do {
                        let loadData = try await self.sendRequest(
                            method: "session/load",
                            params: [
                                "sessionId": resumeId,
                                "cwd": targetCwd,
                                "mcpServers": [Any](),
                            ],
                            timeoutSeconds: self.requestTimeoutSeconds
                        )
                        if let parsed = try? Self.parseSessionID(from: loadData) {
                            self.snapshot.acpSessionId = parsed
                        } else {
                            self.snapshot.acpSessionId = resumeId
                        }
                        self.desiredResumeSessionId = nil
                        self.needsContextHydration = false
                        return true
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        // Agent rejected or lost the session (e.g. VM restarted): fall through to `session/new`
                        // and rely on compact prior-turn context hydration on the next prompt.
                    }
                }

                // 3. JSON-RPC `session/new`
                let sessionData = try await self.sendRequest(
                    method: "session/new",
                    params: [
                        "cwd": targetCwd,
                        "mcpServers": [Any](),
                    ],
                    timeoutSeconds: self.requestTimeoutSeconds
                )
                try self.applyNewSessionResult(sessionData)
                self.desiredResumeSessionId = nil
                if !self.snapshot.messages.isEmpty {
                    self.needsContextHydration = true
                }
                return false
            }
            _ = resumedViaSessionLoad

            setState(.ready)
            snapshot.lastError = nil
            publishSnapshot()
            UnkernelTelemetry.capture("unkernel_fx_chat", [
                "event": .string("session_started"),
                "llm_preset": .string(llmPreset.telemetryValue),
                "ms": .int(UnkernelTelemetry.elapsedMs(since: connectStartedAt)),
                "ok": .bool(true),
            ])
            return snapshot
        } catch {
            if let failedPipe = pipeSessionId {
                pipeSessionId = nil
                try? await engine.closeACP(sessionId: failedPipe)
            }
            eventLoopTask?.cancel()
            eventLoopTask = nil
            failAllPendingRequests(with: error)
            setState(.errored)
            snapshot.lastError = error.localizedDescription
            publishSnapshot()
            UnkernelTelemetry.capture("unkernel_fx_chat", [
                "event": .string("session_failed"),
                "llm_preset": .string(llmPreset.telemetryValue),
                "ms": .int(UnkernelTelemetry.elapsedMs(since: connectStartedAt)),
                "ok": .bool(false),
                "error_code": .string(UnkernelTelemetry.errorCode(error)),
            ])
            throw error
        }
    }

    /// Sends a user prompt (`session/prompt`) and streams updates into `snapshot` until the turn finishes.
    @discardableResult
    public func sendPrompt(_ text: String) async throws -> UnkernelACPSnapshot {
        MainThreadGuard.assertOffMain()
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return snapshot }

        if snapshot.state == .streaming || snapshot.state == .waitingPermission {
            throw UnkernelACPError.alreadyStreaming
        }

        if pipeSessionId == nil || snapshot.acpSessionId == nil || snapshot.state == .closed || snapshot.state == .idle {
            try await connect(cwd: lastCwd, env: lastEnv)
        } else if snapshot.state == .errored {
            if pipeSessionId == nil || snapshot.acpSessionId == nil {
                try await connect(cwd: lastCwd, env: lastEnv)
            }
        }

        guard let acpSessionId = snapshot.acpSessionId else {
            throw UnkernelACPError.notConnected
        }

        let priorMessages = snapshot.messages
        let wirePromptText: String
        if needsContextHydration && !priorMessages.isEmpty {
            wirePromptText = Self.buildContinuationPrompt(userPrompt: cleaned, priorMessages: priorMessages)
        } else {
            wirePromptText = cleaned
        }

        let userMsg = UnkernelACPMessage(
            id: "user-\(UUID().uuidString.prefix(8).lowercased())",
            role: .user,
            text: cleaned,
            artifactPaths: UnkernelACPArtifactExtractor.extract(from: cleaned),
            createdAt: now(),
            isStreaming: false
        )
        let assistantID = "asst-\(UUID().uuidString.prefix(8).lowercased())"
        let assistantMsg = UnkernelACPMessage(
            id: assistantID,
            role: .assistant,
            text: "",
            thought: "",
            toolCalls: [],
            plan: [],
            artifactPaths: [],
            createdAt: now(),
            isStreaming: true
        )

        activeAssistantMessageID = assistantID
        snapshot.messages.append(userMsg)
        snapshot.messages.append(assistantMsg)
        snapshot.lastError = nil
        snapshot.pendingPermission = nil
        setState(.streaming)
        publishSnapshot()

        let requestID = allocateRequestID()
        let requestKey = String(requestID)
        activePromptRequestID = requestKey
        let turnStartedAt = ContinuousClock.now
        let turnID = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8).lowercased())
        activeTurnID = turnID
        activeTurnStartedAt = turnStartedAt
        activeTurnFirstTokenMs = nil
        activeTurnFirstActivityMs = nil
        activeTurnStderrCount = 0
        activeTurnCancelRequested = false

        let effectiveFirstActivityTimeout = min(firstActivityTimeoutSeconds, promptTimeoutSeconds)
        firstActivityWatchdogTask?.cancel()
        if effectiveFirstActivityTimeout > 0 {
            firstActivityWatchdogTask = Task { [weak self] in
                do {
                    try await Task.sleep(for: .seconds(effectiveFirstActivityTimeout))
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }
                await self?.handleFirstActivityTimeout(requestID: requestKey)
            }
        } else {
            firstActivityWatchdogTask = nil
        }

        do {
            let resultData = try await EngineClock.measure("unkernel.acp_turn") {
                try await self.sendRequest(
                    id: requestID,
                    method: "session/prompt",
                    params: [
                        "sessionId": acpSessionId,
                        "prompt": [
                            ["type": "text", "text": wirePromptText],
                        ],
                    ],
                    timeoutSeconds: self.promptTimeoutSeconds
                )
            }

            firstActivityWatchdogTask?.cancel()
            firstActivityWatchdogTask = nil

            let cancelledByStopReason = Self.isCancelledStopReason(resultData)
            let wasCancelled = activeTurnCancelRequested || cancelledByStopReason
            let ttftMs = activeTurnFirstTokenMs
            let firstActivityMs = activeTurnFirstActivityMs
            let stderrCount = activeTurnStderrCount
            let finishedTurnID = activeTurnID
            activeTurnID = nil
            activeTurnStartedAt = nil
            activeTurnFirstTokenMs = nil
            activeTurnFirstActivityMs = nil
            activeTurnStderrCount = 0
            activeTurnCancelRequested = false

            finishActiveAssistantMessage()
            activePromptRequestID = nil
            needsContextHydration = false
            snapshot.pendingPermission = nil
            pendingPermissionRawIDs.removeAll()
            if pipeSessionId != nil && snapshot.state != .closed {
                setState(.ready)
            }
            publishSnapshot()
            emitTurnTelemetry(
                event: wasCancelled ? "turn_cancelled" : "turn_completed",
                assistantID: assistantID,
                ok: !wasCancelled,
                ms: UnkernelTelemetry.elapsedMs(since: turnStartedAt),
                ttftMs: ttftMs,
                firstActivityMs: firstActivityMs,
                stderrCount: stderrCount,
                turnID: finishedTurnID,
                error: wasCancelled ? UnkernelACPError.cancelled : nil
            )
            return snapshot
        } catch {
            firstActivityWatchdogTask?.cancel()
            firstActivityWatchdogTask = nil

            let ttftMs = activeTurnFirstTokenMs
            let firstActivityMs = activeTurnFirstActivityMs
            let stderrCount = activeTurnStderrCount
            let finishedTurnID = activeTurnID
            let isNonZeroProcessExit: Bool
            if case let UnkernelACPError.processExited(code, _) = error, code != 0 {
                isNonZeroProcessExit = true
            } else {
                isNonZeroProcessExit = false
            }
            let wasCancelled = !isNonZeroProcessExit && (
                activeTurnCancelRequested
                    || (error as? UnkernelACPError == .cancelled)
                    || (error is CancellationError)
            )
            activeTurnID = nil
            activeTurnStartedAt = nil
            activeTurnFirstTokenMs = nil
            activeTurnFirstActivityMs = nil
            activeTurnStderrCount = 0
            activeTurnCancelRequested = false

            finishActiveAssistantMessage()
            activePromptRequestID = nil
            snapshot.pendingPermission = nil
            pendingPermissionRawIDs.removeAll()

            if let acpErr = error as? UnkernelACPError, acpErr == .cancelled {
                if pipeSessionId != nil {
                    setState(.ready)
                } else {
                    setState(.closed)
                }
            } else {
                let rawDescription = error.localizedDescription
                if let llmErr = await llmServer?.currentLastError(),
                   !llmErr.isEmpty,
                   !rawDescription.localizedCaseInsensitiveContains(llmErr)
                {
                    snapshot.lastError = "\(rawDescription) — \(llmErr)"
                } else {
                    snapshot.lastError = rawDescription
                }
                setState(.errored)
            }
            publishSnapshot()
            emitTurnTelemetry(
                event: wasCancelled ? "turn_cancelled" : "turn_failed",
                assistantID: assistantID,
                ok: false,
                ms: UnkernelTelemetry.elapsedMs(since: turnStartedAt),
                ttftMs: ttftMs,
                firstActivityMs: firstActivityMs,
                stderrCount: stderrCount,
                turnID: finishedTurnID,
                error: error
            )
            throw error
        }
    }

    private func emitTurnTelemetry(
        event: String,
        assistantID: String,
        ok: Bool,
        ms: Int,
        ttftMs: Int?,
        firstActivityMs: Int?,
        stderrCount: Int,
        turnID: String?,
        error: (any Error)?
    ) {
        let msg = snapshot.messages.last(where: { $0.id == assistantID })
        let toolCallsCount = msg?.toolCalls.count ?? 0
        let toolErrorsCount = msg?.toolCalls.filter { $0.status == .failed }.count ?? 0
        let planStepsCount = msg?.plan.count ?? 0
        var artifactPaths = msg?.artifactPaths ?? []
        for call in msg?.toolCalls ?? [] {
            artifactPaths = UnkernelACPArtifactExtractor.merge(artifactPaths, adding: call.artifactPaths)
        }
        var values: [String: TelemetryValue] = [
            "event": .string(event),
            "llm_preset": .string(llmPreset.telemetryValue),
            "ok": .bool(ok),
            "ms": .int(ms),
            "tool_calls": .int(toolCallsCount),
            "tool_errors": .int(toolErrorsCount),
            "plan_steps": .int(planStepsCount),
            "artifacts_count": .int(artifactPaths.count),
            "stderr_count": .int(stderrCount),
        ]
        if let ttftMs {
            values["ttft_ms"] = .int(ttftMs)
        }
        if let firstActivityMs {
            values["first_activity_ms"] = .int(firstActivityMs)
        }
        if let turnID {
            values["turn_id"] = .string(turnID)
        }
        if let error {
            values["error_code"] = .string(UnkernelTelemetry.errorCode(error))
            if case let UnkernelACPError.processExited(exitCode, _) = error {
                values["exit_code"] = .int(Int(exitCode))
            }
        }
        UnkernelTelemetry.capture("unkernel_fx_chat", values)
    }

    private func noteActiveTurnActivity() {
        firstActivityWatchdogTask?.cancel()
        firstActivityWatchdogTask = nil
        if activeTurnFirstActivityMs == nil, let startedAt = activeTurnStartedAt {
            activeTurnFirstActivityMs = UnkernelTelemetry.elapsedMs(since: startedAt)
        }
    }

    private func handleFirstActivityTimeout(requestID: String) async {
        guard activePromptRequestID == requestID,
              activeTurnFirstActivityMs == nil,
              let cont = pendingRequests.removeValue(forKey: requestID)
        else {
            return
        }
        firstActivityWatchdogTask = nil
        let stalePipe = pipeSessionId
        pipeSessionId = nil
        snapshot.acpSessionId = nil
        eventLoopTask?.cancel()
        eventLoopTask = nil
        let timeoutDetail: String
        if let llmErr = await llmServer?.currentLastError(), !llmErr.isEmpty {
            timeoutDetail = "session/prompt (\(llmErr))"
        } else {
            timeoutDetail = "session/prompt (no initial activity)"
        }
        cont.resume(throwing: UnkernelACPError.timeout(timeoutDetail))
        if let stalePipe {
            try? await engine.closeACP(sessionId: stalePipe)
        }
    }

    private static func isCancelledStopReason(_ data: Data) -> Bool {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let reason = json["stopReason"] as? String
        else {
            return false
        }
        return reason.lowercased() == "cancelled" || reason.lowercased() == "canceled"
    }

    /// Cancels the currently streaming prompt by sending a JSON-RPC `session/cancel` notification.
    public func cancelPrompt() async {
        MainThreadGuard.assertOffMain()
        guard let pipeID = pipeSessionId, let acpSessionId = snapshot.acpSessionId else {
            return
        }
        activeTurnCancelRequested = true

        // If waiting on a permission prompt, resolve it as cancelled first so the agent unblocks.
        if let pending = snapshot.pendingPermission {
            let rawID = pendingPermissionRawIDs.removeValue(forKey: pending.id) ?? .string(pending.id)
            snapshot.pendingPermission = nil
            let replyFrame: [String: Any] = [
                "jsonrpc": "2.0",
                "id": rawID.jsonObject,
                "result": [
                    "outcome": [
                        "outcome": "cancelled",
                    ],
                ],
            ]
            try? await sendRawJSONObject(replyFrame, pipeID: pipeID)
        }

        let notification: [String: Any] = [
            "jsonrpc": "2.0",
            "method": "session/cancel",
            "params": [
                "sessionId": acpSessionId,
            ],
        ]
        try? await sendRawJSONObject(notification, pipeID: pipeID)

        if snapshot.state == .waitingPermission {
            setState(.streaming)
        }
        publishSnapshot()

        // Guard against an unresponsive guest process leaving the Stop button stuck forever:
        // if `session/prompt` has not settled within 3s of `session/cancel`, force-cancel the waiter
        // and recycle the wedged ACP pipe.
        if let pendingPromptID = activePromptRequestID {
            let graceSeconds = cancelForceTimeoutSeconds
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(graceSeconds))
                await self?.forceCancelPendingPromptIfStillActive(requestID: pendingPromptID)
            }
        }
    }

    private func forceCancelPendingPromptIfStillActive(requestID: String) async {
        guard activePromptRequestID == requestID,
              let cont = pendingRequests.removeValue(forKey: requestID)
        else {
            return
        }
        firstActivityWatchdogTask?.cancel()
        firstActivityWatchdogTask = nil
        let stalePipe = pipeSessionId
        pipeSessionId = nil
        snapshot.acpSessionId = nil
        eventLoopTask?.cancel()
        eventLoopTask = nil
        cont.resume(throwing: UnkernelACPError.cancelled)
        if let stalePipe {
            try? await engine.closeACP(sessionId: stalePipe)
        }
    }

    /// Approves the pending `session/request_permission` prompt with the selected `optionId`.
    public func approvePermission(optionId: String) async {
        MainThreadGuard.assertOffMain()
        guard let pipeID = pipeSessionId, let pending = snapshot.pendingPermission else {
            return
        }

        let matchedOption = pending.options.first(where: { $0.id == optionId })
        let lowerKind = matchedOption?.kind.lowercased() ?? ""
        let decision = (lowerKind.contains("reject") || lowerKind.contains("deny")) ? "rejected" : "approved"

        let rawID = pendingPermissionRawIDs.removeValue(forKey: pending.id) ?? .string(pending.id)
        snapshot.pendingPermission = nil
        if activePromptRequestID != nil {
            setState(.streaming)
        } else {
            setState(.ready)
        }
        publishSnapshot()

        var decideValues: [String: TelemetryValue] = [
            "event": .string("permission_decided"),
            "llm_preset": .string(llmPreset.telemetryValue),
            "decision": .string(decision),
        ]
        if let turnID = activeTurnID {
            decideValues["turn_id"] = .string(turnID)
        }
        UnkernelTelemetry.capture("unkernel_fx_chat", decideValues)

        let reply: [String: Any] = [
            "jsonrpc": "2.0",
            "id": rawID.jsonObject,
            "result": [
                "outcome": [
                    "outcome": "selected",
                    "optionId": optionId,
                ],
            ],
        ]
        try? await sendRawJSONObject(reply, pipeID: pipeID)
    }

    /// Rejects/cancels the pending `session/request_permission` prompt.
    public func rejectPermission() async {
        MainThreadGuard.assertOffMain()
        guard let pipeID = pipeSessionId, let pending = snapshot.pendingPermission else {
            return
        }

        let rawID = pendingPermissionRawIDs.removeValue(forKey: pending.id) ?? .string(pending.id)
        snapshot.pendingPermission = nil
        if activePromptRequestID != nil {
            setState(.streaming)
        } else {
            setState(.ready)
        }
        publishSnapshot()

        var rejectValues: [String: TelemetryValue] = [
            "event": .string("permission_decided"),
            "llm_preset": .string(llmPreset.telemetryValue),
            "decision": .string("rejected"),
        ]
        if let turnID = activeTurnID {
            rejectValues["turn_id"] = .string(turnID)
        }
        UnkernelTelemetry.capture("unkernel_fx_chat", rejectValues)

        let reply: [String: Any] = [
            "jsonrpc": "2.0",
            "id": rawID.jsonObject,
            "result": [
                "outcome": [
                    "outcome": "cancelled",
                ],
            ],
        ]
        try? await sendRawJSONObject(reply, pipeID: pipeID)
    }

    /// Clears chat history and starts a fresh ACP session (`session/new`), reconnecting the pipe if closed.
    @discardableResult
    public func resetSession() async throws -> UnkernelACPSnapshot {
        MainThreadGuard.assertOffMain()

        UnkernelTelemetry.capture("unkernel_fx_chat", [
            "event": .string("session_reset"),
            "llm_preset": .string(llmPreset.telemetryValue),
        ])

        if activePromptRequestID != nil {
            await cancelPrompt()
        }

        snapshot.messages.removeAll()
        snapshot.pendingPermission = nil
        snapshot.lastError = nil
        activeAssistantMessageID = nil
        activePromptRequestID = nil
        firstActivityWatchdogTask?.cancel()
        firstActivityWatchdogTask = nil
        pendingPermissionRawIDs.removeAll()
        toolCallStartTimes.removeAll()
        mirroredToolCallIDs.removeAll()
        desiredResumeSessionId = nil
        needsContextHydration = false

        if pipeSessionId == nil || snapshot.state == .closed || snapshot.state == .idle || snapshot.state == .errored {
            publishSnapshot()
            return try await connect(cwd: lastCwd, env: lastEnv)
        }

        setState(.starting)
        publishSnapshot()

        do {
            let sessionResultData = try await sendRequest(
                method: "session/new",
                params: [
                    "cwd": lastCwd,
                    "mcpServers": [Any](),
                ],
                timeoutSeconds: requestTimeoutSeconds
            )
            try applyNewSessionResult(sessionResultData)
            setState(.ready)
            publishSnapshot()
            return snapshot
        } catch {
            setState(.errored)
            snapshot.lastError = error.localizedDescription
            publishSnapshot()
            throw error
        }
    }

    /// Tears down the guest ACP process and transitions to `.closed`.
    public func disconnect() async {
        MainThreadGuard.assertOffMain()

        let closingPipe = pipeSessionId
        pipeSessionId = nil
        eventLoopTask?.cancel()
        eventLoopTask = nil
        firstActivityWatchdogTask?.cancel()
        firstActivityWatchdogTask = nil

        failAllPendingRequests(with: UnkernelACPError.cancelled)
        pendingPermissionRawIDs.removeAll()
        activePromptRequestID = nil
        finishActiveAssistantMessage()

        if let closingPipe {
            try? await engine.closeACP(sessionId: closingPipe)
        }

        if !snapshot.messages.isEmpty {
            desiredResumeSessionId = snapshot.acpSessionId
            needsContextHydration = true
        }
        snapshot.acpSessionId = nil
        snapshot.pendingPermission = nil
        setState(.closed)
        publishSnapshot()
    }

    // MARK: - Event Loop & Incoming NDJSON Handling

    private func startEventLoop(stream: AsyncStream<UnkernelACPEvent>, expectedPipeID: String) {
        eventLoopTask?.cancel()
        eventLoopTask = Task { [weak self] in
            for await event in stream {
                guard let self, !Task.isCancelled else { break }
                await self.handleEngineACPEvent(event, expectedPipeID: expectedPipeID)
            }
        }
    }

    private func handleEngineACPEvent(_ event: UnkernelACPEvent, expectedPipeID: String) async {
        guard pipeSessionId == expectedPipeID else { return }
        switch event {
        case let .message(sessionId, line):
            guard sessionId == expectedPipeID else { return }
            await handleIncomingNDJSONLine(line, pipeID: expectedPipeID)

        case let .stderr(sessionId, line):
            guard sessionId == expectedPipeID else { return }
            if activeTurnStartedAt != nil {
                activeTurnStderrCount += 1
            }
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                recentStderrLines.append(trimmed)
                if recentStderrLines.count > 20 {
                    recentStderrLines.removeFirst(recentStderrLines.count - 20)
                }
            }

        case let .exit(sessionId, exitCode):
            guard sessionId == expectedPipeID else { return }
            pipeSessionId = nil
            eventLoopTask?.cancel()
            eventLoopTask = nil
            firstActivityWatchdogTask?.cancel()
            firstActivityWatchdogTask = nil
            finishActiveAssistantMessage()
            activePromptRequestID = nil
            snapshot.pendingPermission = nil
            pendingPermissionRawIDs.removeAll()
            if !snapshot.messages.isEmpty {
                desiredResumeSessionId = snapshot.acpSessionId
                needsContextHydration = true
            }
            snapshot.acpSessionId = nil

            let stderrSummary = recentStderrLines.isEmpty ? nil : recentStderrLines.suffix(4).joined(separator: "\n")
            let exitError = UnkernelACPError.processExited(exitCode: exitCode, stderr: stderrSummary)
            failAllPendingRequests(with: exitError)

            if exitCode == 0 {
                setState(.closed)
            } else {
                snapshot.lastError = exitError.localizedDescription
                setState(.errored)
            }
            publishSnapshot()
        }
    }

    private func handleIncomingNDJSONLine(_ line: String, pipeID: String) async {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let rawData = trimmed.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: rawData) as? [String: Any]
        else {
            return
        }

        let method = json["method"] as? String
        let id = JSONRPCID.parse(json["id"])

        // 1. Response to one of our outgoing JSON-RPC requests
        if method == nil, let id {
            resolvePendingRequest(id: id, envelope: json)
            return
        }

        // 2. Agent -> Client JSON-RPC Request (has both `method` and `id`)
        if let method, let id {
            await handleIncomingAgentRequest(id: id, method: method, params: json["params"] as? [String: Any] ?? [:], pipeID: pipeID)
            return
        }

        // 3. Agent -> Client Notification (has `method`, no `id`)
        if let method {
            await handleIncomingNotification(method: method, params: json["params"] as? [String: Any] ?? [:])
        }
    }

    private func resolvePendingRequest(id: JSONRPCID, envelope: [String: Any]) {
        guard let cont = pendingRequests.removeValue(forKey: id.stringKey) else {
            return
        }

        if let errDict = envelope["error"] as? [String: Any] {
            let code = (errDict["code"] as? Int) ?? -32000
            let message = (errDict["message"] as? String) ?? "Unknown ACP error"
            cont.resume(throwing: UnkernelACPError.rpcError(code: code, message: message))
            return
        }

        if let resultObj = envelope["result"], !(resultObj is NSNull),
           JSONSerialization.isValidJSONObject(resultObj),
           let data = try? JSONSerialization.data(withJSONObject: resultObj)
        {
            cont.resume(returning: data)
        } else {
            cont.resume(returning: Data("{}".utf8))
        }
    }

    private func handleIncomingAgentRequest(
        id: JSONRPCID,
        method: String,
        params: [String: Any],
        pipeID: String
    ) async {
        switch method {
        case "session/request_permission":
            noteActiveTurnActivity()
            let toolCallDict = params["toolCall"] as? [String: Any]
            let toolCallId = (toolCallDict?["toolCallId"] as? String)
                ?? (toolCallDict?["id"] as? String)
                ?? (params["toolCallId"] as? String)
            let title = (toolCallDict?["title"] as? String)
                ?? (params["title"] as? String)
                ?? "Permission required"
            let command = Self.extractCommand(
                from: toolCallDict?["rawInput"]
                    ?? toolCallDict?["input"]
                    ?? params["rawInput"]
                    ?? params["command"]
            )

            let rawOptions = (params["options"] as? [[String: Any]]) ?? []
            var parsedOptions: [UnkernelACPPermissionOption] = []
            for (idx, opt) in rawOptions.enumerated() {
                let optId = (opt["optionId"] as? String)
                    ?? (opt["id"] as? String)
                    ?? "option-\(idx)"
                let name = (opt["name"] as? String)
                    ?? (opt["label"] as? String)
                    ?? (opt["title"] as? String)
                    ?? optId
                let kind = (opt["kind"] as? String) ?? "allow_once"
                parsedOptions.append(UnkernelACPPermissionOption(id: optId, name: name, kind: kind))
            }

            if parsedOptions.isEmpty {
                parsedOptions = [
                    UnkernelACPPermissionOption(id: "allow_once", name: "Allow once", kind: "allow_once"),
                    UnkernelACPPermissionOption(id: "reject_once", name: "Reject", kind: "reject_once"),
                ]
            }

            // Ensure referenced tool call exists on the active assistant message if not already recorded.
            if let toolCallId {
                let msgIdx = ensureActiveAssistantMessageIndex()
                if !snapshot.messages[msgIdx].toolCalls.contains(where: { $0.id == toolCallId }) {
                    let kind = (toolCallDict?["kind"] as? String) ?? "other"
                    let paths = Self.extractPaths(from: [title, command])
                    let tc = UnkernelACPToolCall(
                        id: toolCallId,
                        title: title,
                        kind: kind,
                        status: .pending,
                        command: command,
                        output: "",
                        elapsedMs: nil,
                        artifactPaths: paths
                    )
                    toolCallStartTimes[toolCallId] = toolCallStartTimes[toolCallId] ?? now()
                    snapshot.messages[msgIdx].toolCalls.append(tc)
                    snapshot.messages[msgIdx].artifactPaths = UnkernelACPArtifactExtractor.merge(
                        snapshot.messages[msgIdx].artifactPaths,
                        adding: paths
                    )
                }
            }

            let requestKey = id.stringKey
            pendingPermissionRawIDs[requestKey] = id
            snapshot.pendingPermission = UnkernelACPPermissionRequest(
                id: requestKey,
                toolCallId: toolCallId,
                title: title,
                command: command,
                options: parsedOptions
            )
            setState(.waitingPermission)
            publishSnapshot()
            var promptValues: [String: TelemetryValue] = [
                "event": .string("permission_prompted"),
                "llm_preset": .string(llmPreset.telemetryValue),
                "options_count": .int(parsedOptions.count),
            ]
            if let turnID = activeTurnID {
                promptValues["turn_id"] = .string(turnID)
            }
            UnkernelTelemetry.capture("unkernel_fx_chat", promptValues)

        default:
            let notFound: [String: Any] = [
                "jsonrpc": "2.0",
                "id": id.jsonObject,
                "error": [
                    "code": -32601,
                    "message": "Unsupported client method: \(method)",
                ],
            ]
            try? await sendRawJSONObject(notFound, pipeID: pipeID)
        }
    }

    private func handleIncomingNotification(method: String, params: [String: Any]) async {
        guard method == "session/update" else { return }
        let update = (params["update"] as? [String: Any]) ?? params
        let kind = (update["sessionUpdate"] as? String)
            ?? (update["type"] as? String)
            ?? (update["kind"] as? String)
            ?? ""

        switch kind {
        case "agent_message_chunk":
            guard let chunk = Self.extractText(update["content"])
                ?? (update["text"] as? String)
                ?? (update["delta"] as? String),
                !chunk.isEmpty
            else { return }
            noteActiveTurnActivity()
            if activeTurnFirstTokenMs == nil, let startedAt = activeTurnStartedAt {
                activeTurnFirstTokenMs = UnkernelTelemetry.elapsedMs(since: startedAt)
            }
            let idx = ensureActiveAssistantMessageIndex()
            snapshot.messages[idx].text += chunk
            let paths = UnkernelACPArtifactExtractor.extract(from: snapshot.messages[idx].text)
            snapshot.messages[idx].artifactPaths = UnkernelACPArtifactExtractor.merge(
                snapshot.messages[idx].artifactPaths,
                adding: paths
            )
            publishSnapshot()

        case "agent_thought_chunk":
            guard let chunk = Self.extractText(update["content"])
                ?? (update["text"] as? String)
                ?? (update["delta"] as? String),
                !chunk.isEmpty
            else { return }
            noteActiveTurnActivity()
            if activeTurnFirstTokenMs == nil, let startedAt = activeTurnStartedAt {
                activeTurnFirstTokenMs = UnkernelTelemetry.elapsedMs(since: startedAt)
            }
            let idx = ensureActiveAssistantMessageIndex()
            snapshot.messages[idx].thought += chunk
            publishSnapshot()

        case "tool_call":
            noteActiveTurnActivity()
            await applyToolCallUpdate(update, isInitial: true)

        case "tool_call_update":
            noteActiveTurnActivity()
            await applyToolCallUpdate(update, isInitial: false)

        case "plan":
            noteActiveTurnActivity()
            let rawEntries = (update["entries"] as? [[String: Any]])
                ?? (update["steps"] as? [[String: Any]])
                ?? (update["plan"] as? [[String: Any]])
                ?? []
            let steps: [UnkernelACPPlanStep] = rawEntries.enumerated().map { index, entry in
                let stepID = (entry["id"] as? String) ?? "step-\(index + 1)"
                let content = (entry["content"] as? String)
                    ?? (entry["title"] as? String)
                    ?? (entry["text"] as? String)
                    ?? ""
                let status = Self.parsePlanStatus(entry["status"] as? String)
                return UnkernelACPPlanStep(id: stepID, content: content, status: status)
            }
            let idx = ensureActiveAssistantMessageIndex()
            snapshot.messages[idx].plan = steps
            publishSnapshot()

        case "available_commands_update":
            let parsed = Self.parseAvailableCommands(update["availableCommands"] ?? update["commands"])
            if parsed != snapshot.availableCommands {
                snapshot.availableCommands = parsed
                publishSnapshot()
            }

        case "notice":
            guard let text = Self.extractText(update["content"])
                ?? (update["text"] as? String)
                ?? (update["message"] as? String),
                !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else { return }
            noteActiveTurnActivity()
            let notice = UnkernelACPMessage(
                id: "notice-\(UUID().uuidString.prefix(8).lowercased())",
                role: .notice,
                text: text,
                artifactPaths: UnkernelACPArtifactExtractor.extract(from: text),
                createdAt: now(),
                isStreaming: false
            )
            snapshot.messages.append(notice)
            publishSnapshot()

        default:
            break
        }
    }

    private func applyToolCallUpdate(_ update: [String: Any], isInitial: Bool) async {
        let toolCallId = (update["toolCallId"] as? String)
            ?? (update["id"] as? String)
            ?? "tc-\(UUID().uuidString.prefix(8).lowercased())"

        let msgIdx = ensureActiveAssistantMessageIndex()
        let existingIdx = snapshot.messages[msgIdx].toolCalls.firstIndex(where: { $0.id == toolCallId })

        let incomingTitle = (update["title"] as? String) ?? (update["name"] as? String)
        let incomingKind = update["kind"] as? String
        let incomingStatus = Self.parseToolStatus(update["status"] as? String)
        let incomingCommand = Self.extractCommand(from: update["rawInput"] ?? update["input"] ?? update["command"])
        let incomingRawOutput = Self.extractOutput(from: update["rawOutput"] ?? update["output"])
        let incomingContentOutput = Self.extractOutput(from: update["content"])
        let incomingElapsedMs = (update["elapsedMs"] as? Int)
            ?? (update["durationMs"] as? Int)
            ?? (update["elapsedMs"] as? Double).map { Int($0.rounded()) }
            ?? (update["durationMs"] as? Double).map { Int($0.rounded()) }
        let locationPaths = Self.extractLocationPaths(from: update["locations"])

        if toolCallStartTimes[toolCallId] == nil {
            toolCallStartTimes[toolCallId] = now()
        }

        var toolCall: UnkernelACPToolCall
        if let existingIdx {
            toolCall = snapshot.messages[msgIdx].toolCalls[existingIdx]
            if let incomingTitle, !incomingTitle.isEmpty {
                toolCall.title = incomingTitle
            }
            if let incomingKind, !incomingKind.isEmpty {
                toolCall.kind = incomingKind
            }
            if let incomingStatus {
                toolCall.status = incomingStatus
            }
            if let incomingCommand, !incomingCommand.isEmpty {
                toolCall.command = incomingCommand
            }
            let nextOutput = Self.mergeToolOutput(
                existing: toolCall.output,
                rawOutput: incomingRawOutput,
                contentOutput: incomingContentOutput
            )
            toolCall.output = nextOutput
        } else {
            let initialOutput = Self.mergeToolOutput(
                existing: "",
                rawOutput: incomingRawOutput,
                contentOutput: incomingContentOutput
            )
            toolCall = UnkernelACPToolCall(
                id: toolCallId,
                title: (incomingTitle?.isEmpty == false ? incomingTitle! : "Tool"),
                kind: (incomingKind?.isEmpty == false ? incomingKind! : "other"),
                status: incomingStatus ?? (isInitial ? .pending : .inProgress),
                command: incomingCommand,
                output: initialOutput,
                elapsedMs: incomingElapsedMs,
                artifactPaths: []
            )
        }

        if let incomingElapsedMs {
            toolCall.elapsedMs = incomingElapsedMs
        } else if (toolCall.status == .completed || toolCall.status == .failed), toolCall.elapsedMs == nil {
            if let started = toolCallStartTimes[toolCallId] {
                toolCall.elapsedMs = max(0, Int((now().timeIntervalSince(started) * 1000).rounded()))
            }
        }

        let discoveredPaths = UnkernelACPArtifactExtractor.merge(
            Self.extractPaths(from: [toolCall.title, toolCall.command, toolCall.output]),
            adding: locationPaths
        )
        toolCall.artifactPaths = UnkernelACPArtifactExtractor.merge(toolCall.artifactPaths, adding: discoveredPaths)

        if let existingIdx {
            snapshot.messages[msgIdx].toolCalls[existingIdx] = toolCall
        } else {
            snapshot.messages[msgIdx].toolCalls.append(toolCall)
        }
        snapshot.messages[msgIdx].artifactPaths = UnkernelACPArtifactExtractor.merge(
            snapshot.messages[msgIdx].artifactPaths,
            adding: toolCall.artifactPaths
        )
        publishSnapshot()

        // Mirror completed/failed tool calls into `UnkernelEngine` activity feed (`caller: .chat`).
        if (toolCall.status == .completed || toolCall.status == .failed),
           mirroredToolCallIDs.insert(toolCall.id).inserted
        {
            let startedAt = toolCallStartTimes[toolCall.id] ?? now()
            let elapsed = toolCall.elapsedMs ?? max(0, Int((now().timeIntervalSince(startedAt) * 1000).rounded()))
            let tail = Self.tailBytes(toolCall.output)
            let activity = UnkernelActivityEvent(
                caller: .chat,
                tool: "acp:\(toolCall.kind)",
                command: toolCall.command ?? toolCall.title,
                startedAt: startedAt,
                elapsedMs: elapsed,
                exitCode: toolCall.status == .completed ? 0 : 1,
                stdoutTail: toolCall.status == .completed ? tail : "",
                stderrTail: toolCall.status == .failed ? tail : "",
                running: false
            )
            await engine.recordActivity(activity)
        }
    }

    // MARK: - Handshake Result Parsing

    private func applyInitializeResult(_ data: Data) {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        let agentInfo = (obj["agentInfo"] as? [String: Any])
            ?? (obj["serverInfo"] as? [String: Any])
        let infoName = agentInfo?["name"] as? String
        let topName = obj["agentName"] as? String
        let infoVersion = agentInfo?["version"] as? String
        let topVersion = obj["agentVersion"] as? String
        snapshot.agentName = infoName ?? topName ?? snapshot.agentName ?? "fx"
        snapshot.agentVersion = infoVersion ?? topVersion ?? snapshot.agentVersion

        let capabilities = (obj["agentCapabilities"] as? [String: Any])
            ?? (obj["capabilities"] as? [String: Any])
        supportsLoadSession = (capabilities?["loadSession"] as? Bool)
            ?? (capabilities?["load_session"] as? Bool)
            ?? false
    }

    private func applyNewSessionResult(_ data: Data) throws {
        snapshot.acpSessionId = try Self.parseSessionID(from: data)
    }

    private static func parseSessionID(from data: Data) throws -> String {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw UnkernelACPError.invalidResponse("session/new returned non-object result")
        }
        guard let sid = (obj["sessionId"] as? String)
            ?? (obj["session_id"] as? String)
            ?? (obj["id"] as? String),
            !sid.isEmpty
        else {
            throw UnkernelACPError.invalidResponse("session/new response missing sessionId")
        }
        return sid
    }

    /// Builds a bounded, structured prior-turn context recap prepended to the next prompt when continuing
    /// a saved thread in a fresh ACP session (when `session/load` is unavailable or expired).
    public nonisolated static func buildContinuationPrompt(
        userPrompt: String,
        priorMessages: [UnkernelACPMessage],
        maxContextChars: Int = 4000,
        maxPerMessageChars: Int = 600
    ) -> String {
        var entries: [String] = []
        for message in priorMessages {
            let roleLabel: String
            switch message.role {
            case .user: roleLabel = "User"
            case .assistant: roleLabel = "Assistant"
            case .notice: continue
            }

            var parts: [String] = []
            let trimmedText = message.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedText.isEmpty {
                parts.append(compactSnippet(trimmedText, limit: maxPerMessageChars))
            }
            if !message.toolCalls.isEmpty {
                let toolSummaries = message.toolCalls.prefix(4).map { call -> String in
                    let label = call.command ?? call.title
                    return "\(compactSnippet(label, limit: 120)) [\(call.status.rawValue)]"
                }
                parts.append("Tools: \(toolSummaries.joined(separator: "; "))")
            }
            if !message.artifactPaths.isEmpty {
                parts.append("Artifacts: \(message.artifactPaths.joined(separator: ", "))")
            }
            guard !parts.isEmpty else { continue }
            entries.append("\(roleLabel): \(parts.joined(separator: " | "))")
        }

        guard !entries.isEmpty else { return userPrompt }

        // Keep the most recent turns within the character budget so small on-device context windows stay safe.
        var selectedReversed: [String] = []
        var usedChars = 0
        for entry in entries.reversed() {
            let addition = entry.count + (selectedReversed.isEmpty ? 0 : 1)
            if usedChars + addition > maxContextChars {
                if selectedReversed.isEmpty {
                    selectedReversed.append(compactSnippet(entry, limit: maxContextChars))
                }
                break
            }
            selectedReversed.append(entry)
            usedChars += addition
        }

        let transcriptBlock = selectedReversed.reversed().joined(separator: "\n")
        return """
        [Prior conversation context from this thread]
        \(transcriptBlock)
        [End prior context — reply directly to the latest user message below]

        \(userPrompt)
        """
    }

    private nonisolated static func compactSnippet(_ text: String, limit: Int) -> String {
        let collapsed = text.components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard limit > 1, collapsed.count > limit else { return collapsed }
        return String(collapsed.prefix(limit - 1)).trimmingCharacters(in: .whitespacesAndNewlines) + "…"
    }

    // MARK: - JSON-RPC 2.0 Transport Helpers

    private func allocateRequestID() -> Int {
        nextRequestID += 1
        return nextRequestID
    }

    private func sendRequest(
        id explicitID: Int? = nil,
        method: String,
        params: [String: Any],
        timeoutSeconds: Double
    ) async throws -> Data {
        guard let pipeID = pipeSessionId else {
            throw UnkernelACPError.notConnected
        }
        let reqID = explicitID ?? allocateRequestID()
        let key = String(reqID)
        let frame: [String: Any] = [
            "jsonrpc": "2.0",
            "id": reqID,
            "method": method,
            "params": params,
        ]
        let line = try Self.encodeJSONLine(frame)

        let timeoutTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(timeoutSeconds))
            await self?.timeoutRequest(key: key, method: method)
        }
        defer { timeoutTask.cancel() }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Data, Error>) in
                self.pendingRequests[key] = cont
                Task { [weak self] in
                    guard let self else { return }
                    do {
                        try await self.engine.sendACP(sessionId: pipeID, line: line)
                    } catch {
                        await self.failRequest(key: key, error: error)
                    }
                }
            }
        } onCancel: {
            Task { [weak self] in
                await self?.failRequest(key: key, error: UnkernelACPError.cancelled)
            }
        }
    }

    private func sendRawJSONObject(_ object: [String: Any], pipeID: String) async throws {
        let line = try Self.encodeJSONLine(object)
        try await engine.sendACP(sessionId: pipeID, line: line)
    }

    private static func encodeJSONLine(_ object: [String: Any]) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: object, options: [])
        guard let line = String(data: data, encoding: .utf8) else {
            throw UnkernelACPError.invalidResponse("Failed to UTF-8 encode JSON-RPC frame")
        }
        return line
    }

    private func timeoutRequest(key: String, method: String) {
        guard let cont = pendingRequests.removeValue(forKey: key) else { return }
        cont.resume(throwing: UnkernelACPError.timeout(method))
    }

    private func failRequest(key: String, error: Error) {
        guard let cont = pendingRequests.removeValue(forKey: key) else { return }
        cont.resume(throwing: error)
    }

    private func failAllPendingRequests(with error: Error) {
        let pending = pendingRequests
        pendingRequests.removeAll()
        for (_, cont) in pending {
            cont.resume(throwing: error)
        }
    }

    // MARK: - Snapshot & Message Helpers

    private func setState(_ state: UnkernelACPConnectionState) {
        snapshot.state = state
        snapshot.isActive = state.isActive
    }

    private func ensureActiveAssistantMessageIndex() -> Int {
        if let activeID = activeAssistantMessageID,
           let idx = snapshot.messages.lastIndex(where: { $0.id == activeID })
        {
            return idx
        }
        if let idx = snapshot.messages.lastIndex(where: { $0.role == .assistant && $0.isStreaming }) {
            activeAssistantMessageID = snapshot.messages[idx].id
            return idx
        }
        let id = "asst-\(UUID().uuidString.prefix(8).lowercased())"
        let msg = UnkernelACPMessage(
            id: id,
            role: .assistant,
            text: "",
            thought: "",
            toolCalls: [],
            plan: [],
            artifactPaths: [],
            createdAt: now(),
            isStreaming: true
        )
        snapshot.messages.append(msg)
        activeAssistantMessageID = id
        return snapshot.messages.count - 1
    }

    private func finishActiveAssistantMessage() {
        if let activeID = activeAssistantMessageID,
           let idx = snapshot.messages.lastIndex(where: { $0.id == activeID })
        {
            snapshot.messages[idx].isStreaming = false
        }
        for i in snapshot.messages.indices where snapshot.messages[i].isStreaming {
            snapshot.messages[i].isStreaming = false
        }
        activeAssistantMessageID = nil
    }

    private func publishSnapshot() {
        snapshot.isActive = snapshot.state.isActive
        guard lastPublishedSnapshot != snapshot else { return }
        lastPublishedSnapshot = snapshot
        for cont in snapshotContinuations.values {
            cont.yield(snapshot)
        }
    }

    private func removeSnapshotSubscriber(_ id: UUID) {
        snapshotContinuations.removeValue(forKey: id)
    }

    // MARK: - Resilient ACP Field Extraction Helpers

    private static func extractText(_ value: Any?) -> String? {
        guard let value, !(value is NSNull) else { return nil }
        if let str = value as? String {
            return str
        }
        if let dict = value as? [String: Any] {
            if let text = dict["text"] as? String {
                return text
            }
            if let nested = dict["content"] {
                return extractText(nested)
            }
            if let stdout = dict["stdout"] as? String {
                if let stderr = dict["stderr"] as? String, !stderr.isEmpty {
                    return stdout.isEmpty ? stderr : "\(stdout)\n\(stderr)"
                }
                return stdout
            }
            if let output = dict["output"] as? String {
                return output
            }
            if let message = dict["message"] as? String {
                return message
            }
            return nil
        }
        if let array = value as? [Any] {
            let parts = array.compactMap { extractText($0) }.filter { !$0.isEmpty }
            return parts.isEmpty ? nil : parts.joined(separator: "\n")
        }
        return nil
    }

    private static func extractCommand(from value: Any?) -> String? {
        guard let value, !(value is NSNull) else { return nil }
        if let str = value as? String {
            let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        if let array = value as? [String] {
            let joined = array.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            return joined.isEmpty ? nil : joined
        }
        if let dict = value as? [String: Any] {
            for key in ["command", "cmd", "script", "shell"] {
                if let str = dict[key] as? String {
                    let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        if let args = dict["args"] as? [String], !args.isEmpty {
                            return ([trimmed] + args).joined(separator: " ")
                        }
                        return trimmed
                    }
                } else if let arr = dict[key] as? [String], !arr.isEmpty {
                    return arr.joined(separator: " ")
                }
            }
            if let path = dict["path"] as? String, !path.isEmpty {
                return path
            }
            if let file = dict["file"] as? String, !file.isEmpty {
                return file
            }
            if JSONSerialization.isValidJSONObject(dict),
               let data = try? JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys]),
               let jsonStr = String(data: data, encoding: .utf8),
               jsonStr != "{}"
            {
                return jsonStr
            }
        }
        return nil
    }

    private static func extractOutput(from value: Any?) -> String? {
        guard let value, !(value is NSNull) else { return nil }
        if let text = extractText(value), !text.isEmpty {
            return text
        }
        if JSONSerialization.isValidJSONObject(value),
           let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]),
           let jsonStr = String(data: data, encoding: .utf8),
           jsonStr != "{}", jsonStr != "[]"
        {
            return jsonStr
        }
        return nil
    }

    private static func mergeToolOutput(existing: String, rawOutput: String?, contentOutput: String?) -> String {
        var result = existing
        for candidate in [contentOutput, rawOutput].compactMap({ $0 }) where !candidate.isEmpty {
            if result.isEmpty {
                result = candidate
            } else if result == candidate || result.hasSuffix(candidate) {
                continue
            } else if candidate.hasPrefix(result) {
                result = candidate
            } else {
                result += "\n" + candidate
            }
        }
        return result
    }

    private static func extractPaths(from candidates: [String?]) -> [String] {
        var out: [String] = []
        for candidate in candidates {
            guard let text = candidate, !text.isEmpty else { continue }
            out = UnkernelACPArtifactExtractor.merge(out, adding: UnkernelACPArtifactExtractor.extract(from: text))
        }
        return out
    }

    private static func extractLocationPaths(from value: Any?) -> [String] {
        guard let items = value as? [[String: Any]] else { return [] }
        var out: [String] = []
        for item in items {
            if let path = item["path"] as? String {
                out = UnkernelACPArtifactExtractor.merge(out, adding: UnkernelACPArtifactExtractor.extract(from: path))
            }
        }
        return out
    }

    private static func parseToolStatus(_ raw: String?) -> UnkernelACPToolCall.Status? {
        guard let normalized = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !normalized.isEmpty
        else { return nil }
        switch normalized {
        case "pending", "queued":
            return .pending
        case "in_progress", "inprogress", "running", "started":
            return .inProgress
        case "completed", "done", "success", "succeeded":
            return .completed
        case "failed", "error", "cancelled", "canceled":
            return .failed
        default:
            return nil
        }
    }

    private static func parsePlanStatus(_ raw: String?) -> UnkernelACPPlanStep.Status {
        guard let normalized = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else {
            return .pending
        }
        switch normalized {
        case "in_progress", "inprogress", "running":
            return .inProgress
        case "completed", "done":
            return .completed
        case "failed", "error", "cancelled", "canceled":
            return .failed
        default:
            return .pending
        }
    }

    private static func parseAvailableCommands(_ value: Any?) -> [String] {
        guard let array = value as? [Any] else { return [] }
        var seen: Set<String> = []
        var out: [String] = []
        for item in array {
            let rawName: String?
            if let str = item as? String {
                rawName = str
            } else if let dict = item as? [String: Any] {
                rawName = (dict["name"] as? String) ?? (dict["command"] as? String)
            } else {
                rawName = nil
            }
            guard let trimmed = rawName?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
                continue
            }
            if seen.insert(trimmed).inserted {
                out.append(trimmed)
            }
        }
        return out
    }

    private static func tailBytes(_ string: String) -> String {
        guard string.utf8.count > maxActivityTailBytes else { return string }
        let suffix = Array(string.utf8.suffix(maxActivityTailBytes))
        return String(decoding: suffix, as: UTF8.self)
    }
}
