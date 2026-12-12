import CobaltKit
import SwiftUI
#if os(iOS)
import UIKit
#endif

/// Rich native `fx acp` Chat UI inside `TerminalScreen`, unified with Capystore's `ChatThreadScreen`
/// visual language (folded `ChatActivityView`-style stepper, floating Liquid Glass composer over a
/// scroll-fade gradient, multi-thread history switcher, and actionable inline turn error recovery).
struct TerminalFxChatView: View {
    let model: AppModel
    var isTabletopFold: Bool = false
    @Binding var showThreadsSheet: Bool
    let onOpenInShell: () -> Void
    let onOpenInFiles: () -> Void
    var onOpenRuntime: () -> Void = {}
    var onSwitchModel: () -> Void = {}

    @Environment(\.shell) private var shell
    @FocusState private var composerFocused: Bool
    @State private var draft = ""
    @State private var sending = false
    @State private var bootStage: FxBootStage = .idle
    @State private var lastSentPrompt: String?
    @State private var turnStartErrorSeq: Int = 0
    @State private var localError: FxTurnErrorInfo?
    @State private var lastStreamScroll: ContinuousClock.Instant?

    private static let starterPrompts: [String] = [
        "check cobalt services",
        "list /mnt/io",
        "level latest video -14 lufs",
    ]

    private var store: UnkernelStore { model.unkernel }
    private var vmSnap: UnkernelSnapshot { store.snapshot }
    private var llmStatus: UnkernelLLMServerStatus { store.llmStatus }
    private var acp: UnkernelACPStore { store.acp }
    private var acpSnap: UnkernelACPSnapshot { acp.snapshot }

    private var needsRootfsSetup: Bool {
        vmSnap.isSupported && (vmSnap.state == .imageMissing || store.installedImageList.isEmpty)
    }

    private var isStreaming: Bool {
        acpSnap.state == .streaming || acpSnap.state == .starting || sending
    }

    private var trimmedDraft: String {
        draft.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Resolves the best actionable error to surface inline, preferring a real LLM failure over a generic ACP timeout.
    private var activeTurnError: FxTurnErrorInfo? {
        if let localError {
            return localError
        }
        if let acpErr = acpSnap.lastError, !acpErr.isEmpty {
            return buildTurnError(from: acpErr)
        }
        return nil
    }

    var body: some View {
        Group {
            if !vmSnap.isSupported {
                unsupportedView
            } else if needsRootfsSetup {
                setupGateView
            } else if isTabletopFold {
                tabletopChatLayout
            } else {
                standardChatLayout
            }
        }
        .background(CobaltColor.bg)
        #if os(iOS)
        .toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                if composerFocused {
                    Spacer()
                    Button("dismiss keyboard", systemImage: "keyboard.chevron.compact.down") {
                        dismissKeyboard()
                    }
                    .labelStyle(.iconOnly)
                    .accessibilityIdentifier("terminal.fx.keyboard.dismiss")
                }
            }
        }
        #endif
        .sheet(isPresented: $showThreadsSheet) {
            TerminalFxThreadsSheet(
                threads: acp.threads,
                activeThreadId: acp.activeThreadId,
                isStreaming: isStreaming,
                onSelect: { thread in
                    Task {
                        await acp.selectThread(id: thread.id)
                        await store.clearLLMError()
                    }
                },
                onCreateNew: {
                    Task { await startNewThread() }
                },
                onRename: { thread, newTitle in
                    Task {
                        _ = await acp.renameThread(id: thread.id, title: newTitle)
                    }
                },
                onDelete: { thread in
                    Task {
                        await acp.deleteThread(id: thread.id)
                    }
                }
            )
        }
        .task {
            acp.startObserving()
            acp.registerLifecycle()
            syncModelContext()
            await acp.loadThreadsIfNeeded()
            model.localModels.startObserving()
            await store.refreshInstalledImages()
        }
        .onChange(of: acp.activeThreadId) { _, _ in
            localError = nil
            lastSentPrompt = nil
            bootStage = .idle
        }
        .onChange(of: model.settings.unkernelLLMPreset) { _, _ in
            syncModelContext()
        }
        .onChange(of: llmStatus.mlxStatus.displayName) { _, _ in
            syncModelContext()
        }
        .onChange(of: llmStatus.turnTelemetry.errorSequence) { _, nextSeq in
            handleFreshLLMErrorIfNeeded(sequence: nextSeq)
        }
    }

    // MARK: - Setup & Unsupported Gates

    private var unsupportedView: some View {
        VStack(spacing: 10) {
            Image(systemName: "sparkles")
                .font(.system(size: 28))
                .foregroundStyle(CobaltColor.caption)
                .accessibilityHidden(true)
            Text("requires ios 27 or macos 27")
                .font(CobaltType.sheetTitle)
                .foregroundStyle(CobaltColor.text)
            Text("fx acp runs inside the on-device alpine linux vm using webkit jspi.")
                .font(CobaltType.caption)
                .foregroundStyle(CobaltColor.caption)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 300)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var setupGateView: some View {
        ScrollView {
            VStack(spacing: 16) {
                TerminalRootfsSetupCard(model: model)
            }
            .padding(20)
            .frame(maxWidth: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Layouts (Standard vs Duo Tabletop)

    private var standardChatLayout: some View {
        VStack(spacing: 0) {
            threadContextBar
            Divider().overlay(CobaltColor.hairline)
            transcriptScrollView
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    composerDock
                        .frame(maxWidth: 760)
                        .frame(maxWidth: .infinity)
                        .background {
                            LinearGradient(
                                colors: [CobaltColor.bg.opacity(0), CobaltColor.bg],
                                startPoint: .top,
                                endPoint: UnitPoint(x: 0.5, y: 0.45)
                            )
                            .ignoresSafeArea(edges: .bottom)
                            .allowsHitTesting(false)
                        }
                }
        }
    }

    /// Slim Liquid Glass thread bar allowing 1-tap switching across persisted local threads and `+` new thread.
    private var threadContextBar: some View {
        let title = acp.activeThread?.displayTitle ?? UnkernelFxThread.defaultTitle
        let count = acp.threads.count

        return HStack(spacing: 8) {
            Button {
                showThreadsSheet = true
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: Symbol.chat)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(CobaltColor.caption)
                    Text(title)
                        .font(CobaltType.captionSmall)
                        .foregroundStyle(CobaltColor.text)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if count > 1 {
                        Text("· \(count)")
                            .font(CobaltType.badge)
                            .monospacedDigit()
                            .foregroundStyle(CobaltColor.caption)
                            .lineLimit(1)
                    }
                    Image(systemName: "chevron.down")
                        .font(.system(size: 8, weight: .semibold))
                        .foregroundStyle(CobaltColor.caption)
                }
                .padding(.horizontal, 10)
                .frame(height: 30)
                .glassEffect(.regular.interactive(), in: .capsule)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("fx threads, \(title)")
            .accessibilityIdentifier("terminal.fx.threads.switcher")

            Spacer(minLength: 4)

            Button {
                Task { await startNewThread() }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "plus")
                        .font(.system(size: 11, weight: .semibold))
                    Text("new")
                        .font(CobaltType.badge)
                }
                .foregroundStyle(CobaltColor.text)
                .padding(.horizontal, 10)
                .frame(height: 30)
                .glassEffect(.regular.interactive(), in: .capsule)
            }
            .buttonStyle(.plain)
            .disabled(isStreaming)
            .opacity(isStreaming ? 0.45 : 1)
            .accessibilityLabel("new fx thread")
            .accessibilityIdentifier("terminal.fx.threads.newButton")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .frame(maxWidth: 760)
        .frame(maxWidth: .infinity)
    }

    private var tabletopChatLayout: some View {
        DuoSplit(ratio: 0.56, axes: .vertical, spacing: 0) {
            transcriptScrollView
        } secondary: {
            VStack(spacing: 8) {
                tabletopQuickControls
                Spacer(minLength: 0)
                composerDock
                    .frame(maxWidth: 760)
                    .frame(maxWidth: .infinity)
            }
            .padding(.top, 8)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(CobaltColor.surface)
        }
    }

    private var tabletopQuickControls: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                Button {
                    showThreadsSheet = true
                } label: {
                    Label(
                        acp.threads.count > 1 ? "threads · \(acp.threads.count)" : "threads",
                        systemImage: Symbol.chat
                    )
                    .font(CobaltType.badge)
                    .foregroundStyle(CobaltColor.text)
                    .padding(.horizontal, 10)
                    .frame(minHeight: 30)
                    .glassEffect(.regular.interactive(), in: .capsule)
                }
                .buttonStyle(.plain)

                Button {
                    Task { await startNewThread() }
                } label: {
                    Label("new", systemImage: "plus")
                        .font(CobaltType.badge)
                        .foregroundStyle(CobaltColor.text)
                        .padding(.horizontal, 10)
                        .frame(minHeight: 30)
                        .glassEffect(.regular.interactive(), in: .capsule)
                }
                .buttonStyle(.plain)
                .disabled(isStreaming)

                Button(action: onSwitchModel) {
                    Label(
                        TerminalLLMStatusFormatter.toolbarBadge(
                            preset: model.settings.unkernelLLMPreset,
                            status: llmStatus
                        ),
                        systemImage: "sparkles"
                    )
                    .font(CobaltType.badge)
                    .foregroundStyle(CobaltColor.text)
                    .padding(.horizontal, 10)
                    .frame(minHeight: 30)
                    .glassEffect(.regular.interactive(), in: .capsule)
                }
                .buttonStyle(.plain)

                Button(action: onOpenInShell) {
                    Label("shell", systemImage: "terminal")
                        .font(CobaltType.badge)
                        .foregroundStyle(CobaltColor.text)
                        .padding(.horizontal, 10)
                        .frame(minHeight: 30)
                        .glassEffect(.regular.interactive(), in: .capsule)
                }
                .buttonStyle(.plain)

                Button(action: onOpenRuntime) {
                    Label(vmSnap.ramMB > 0 ? "vm · \(vmSnap.ramMB)m" : "runtime", systemImage: "cpu")
                        .font(CobaltType.badge)
                        .monospacedDigit()
                        .foregroundStyle(CobaltColor.text)
                        .padding(.horizontal, 10)
                        .frame(minHeight: 30)
                        .glassEffect(.regular.interactive(), in: .capsule)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 12)
        }
    }

    private var transcriptScrollView: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 16) {
                    if acpSnap.messages.isEmpty && !isStreaming && activeTurnError == nil {
                        emptyWelcome
                    } else {
                        ForEach(acpSnap.messages) { message in
                            FxMessageRow(
                                message: message,
                                store: store,
                                llmStatus: llmStatus,
                                preset: model.settings.unkernelLLMPreset,
                                bootStage: bootStage,
                                isLatest: message.id == acpSnap.messages.last?.id,
                                onOpenInShell: onOpenInShell,
                                onOpenInFiles: onOpenInFiles,
                                onSaveToLibrary: { hostURL, mediaKind, bytes in
                                    saveToLibrary(hostURL, mediaKind: mediaKind, bytes: bytes)
                                }
                            )
                            .id(message.id)
                        }

                        if isStreaming, acpSnap.messages.last?.role != .assistant {
                            FxLiveTurnStepperCard(
                                vmState: vmSnap.state,
                                bootStage: bootStage,
                                llmStatus: llmStatus,
                                preset: model.settings.unkernelLLMPreset,
                                activeToolTitle: nil,
                                completedToolCount: 0,
                                isStreamingText: false
                            )
                            .id("fx-live-boot-stepper")
                        }
                    }

                    if let permission = acpSnap.pendingPermission {
                        FxPermissionCard(
                            request: permission,
                            onApprove: { optionId in
                                Task { await acp.approvePermission(optionId: optionId) }
                            },
                            onReject: {
                                Task { await acp.rejectPermission() }
                            }
                        )
                        .id("permission-\(permission.id)")
                    }

                    if let err = activeTurnError {
                        FxTurnErrorCard(
                            info: err,
                            canUnloadWeights: llmStatus.mlxStatus.loadedInMemory,
                            canRetry: !isStreaming,
                            onSwitchModel: onSwitchModel,
                            onUnloadAndReload: {
                                Task { await unloadAndRetry() }
                            },
                            onOpenRuntime: onOpenRuntime,
                            onRetry: {
                                Task { await retryLastOrReconnect() }
                            }
                        )
                        .id("fx-turn-error")
                    }

                    Color.clear
                        .frame(height: 4)
                        .id("fx-chat-bottom")
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .padding(.bottom, 16)
                .frame(maxWidth: 760)
                .frame(maxWidth: .infinity)
            }
            .scrollDismissesKeyboard(.interactively)
            .onChange(of: discreteScrollKey) { _, _ in
                lastStreamScroll = ContinuousClock.now
                withAnimation(Motion.card) {
                    proxy.scrollTo("fx-chat-bottom", anchor: .bottom)
                }
            }
            .onChange(of: streamScrollKey) { _, _ in
                let now = ContinuousClock.now
                if let last = lastStreamScroll, now - last < .milliseconds(250) {
                    return
                }
                lastStreamScroll = now
                proxy.scrollTo("fx-chat-bottom", anchor: .bottom)
            }
        }
    }

    private var discreteScrollKey: String {
        let last = acpSnap.messages.last
        return "\(acpSnap.messages.count)|\(last?.id ?? "")|\(last?.toolCalls.count ?? 0)|\(last?.plan.count ?? 0)|\(last?.artifactPaths.count ?? 0)|\(acpSnap.pendingPermission?.id ?? "")|\(activeTurnError?.message ?? "")|\(bootStage.rawValue)"
    }

    private var streamScrollKey: String {
        let last = acpSnap.messages.last
        return "\(last?.text.count ?? 0)|\(last?.thought.count ?? 0)|\(llmStatus.turnTelemetry.phase)"
    }

    private var emptyWelcome: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "terminal.fill")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(CobaltColor.text)
                Text("fx in local linux")
                    .font(CobaltType.sheetTitle)
                    .foregroundStyle(CobaltColor.text)
            }
            Text("ask fx to inspect /mnt/io, run ffmpeg or yt-dlp, or check local services. outputs saved to /mnt/io preview inline so you can save straight to library.")
                .font(CobaltType.caption)
                .foregroundStyle(CobaltColor.caption)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 20)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var composerDock: some View {
        VStack(spacing: 6) {
            if acpSnap.messages.isEmpty && !isStreaming {
                starterChipsStrip
            }
            composerBar
        }
    }

    private var starterChipsStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(Self.starterPrompts, id: \.self) { prompt in
                    Button {
                        Task { await send(prompt) }
                    } label: {
                        Text(prompt)
                            .font(CobaltType.captionSmall)
                            .foregroundStyle(CobaltColor.text)
                            .padding(.horizontal, 11)
                            .frame(minHeight: 32)
                            .glassEffect(.regular.interactive(), in: .capsule)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 4)
        }
    }

    /// Floating Liquid Glass composer pill matching `ChatComposer` geometry, accented in Local Linux Green.
    private var composerBar: some View {
        HStack(alignment: .bottom, spacing: 4) {
            Button(action: onOpenInShell) {
                Label("open in shell", systemImage: "terminal")
            }
            .buttonStyle(.cobaltIcon(.small, tint: ChatIdentityPalette.localRuntime))
            .accessibilityIdentifier("terminal.fx.openInShell")

            TextField("ask fx in local linux…", text: $draft, axis: .vertical)
                .lineLimit(1...6)
                .font(CobaltType.body)
                .foregroundStyle(CobaltColor.text)
                .focused($composerFocused)
                .textFieldStyle(.plain)
                .padding(.vertical, 6)
                .frame(minHeight: Metrics.hit)
                #if os(macOS)
                .onKeyPress(keys: [.return], phases: .down) { press in
                    if press.modifiers.contains(.shift) {
                        draft += "\n"
                    } else if !trimmedDraft.isEmpty && !isStreaming {
                        let text = trimmedDraft
                        draft = ""
                        Task { await send(text) }
                    }
                    return .handled
                }
                #endif
                .accessibilityLabel("ask fx in local linux")
                .accessibilityIdentifier("terminal.fx.composer")

            #if os(iOS)
            if composerFocused {
                Button(action: dismissKeyboard) {
                    Label("dismiss keyboard", systemImage: "keyboard.chevron.compact.down")
                }
                .buttonStyle(.cobaltIcon(.small))
                .accessibilityLabel("dismiss keyboard")
                .accessibilityIdentifier("terminal.fx.dismissKeyboard")
                .transition(.scale(scale: 0.85).combined(with: .opacity))
            }
            #endif

            if isStreaming {
                Button {
                    Task { await acp.cancelPrompt() }
                } label: {
                    Label("stop", systemImage: "stop.fill")
                }
                .buttonStyle(.cobaltIcon(.small, tint: CobaltColor.errorText, prominent: true))
                .accessibilityIdentifier("terminal.fx.stop")
            } else {
                Button {
                    let text = trimmedDraft
                    guard !text.isEmpty else { return }
                    draft = ""
                    Task { await send(text) }
                } label: {
                    Label("send", systemImage: Symbol.chatSendArrow)
                }
                .buttonStyle(.cobaltIcon(.small, tint: ChatIdentityPalette.localRuntime, prominent: true))
                .disabled(trimmedDraft.isEmpty)
                .keyboardShortcut(.return, modifiers: .command)
                .accessibilityIdentifier("terminal.fx.send")
            }
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 4)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 26, style: .continuous)
                .strokeBorder(ChatIdentityPalette.localRuntime.opacity(0.34), lineWidth: 0.9)
        )
        .padding(.horizontal, 12)
        .padding(.top, 6)
        .padding(.bottom, 8)
        #if os(iOS)
        .animation(Motion.card, value: composerFocused)
        #endif
    }

    // MARK: - Intents & Fast-Fail Error Resolution

    private func dismissKeyboard() {
        composerFocused = false
        #if os(iOS)
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        #endif
    }

    private func syncModelContext() {
        let preset = model.settings.unkernelLLMPreset
        let badge = TerminalLLMStatusFormatter.toolbarBadge(preset: preset, status: llmStatus)
        acp.updateModelContext(preset: preset, modelLabel: badge)
    }

    private func startNewThread() async {
        guard !isStreaming else { return }
        syncModelContext()
        localError = nil
        lastSentPrompt = nil
        await store.clearLLMError()
        if acpSnap.messages.isEmpty && activeTurnError == nil {
            composerFocused = true
            return
        }
        _ = await acp.createNewThread(cwd: "/mnt/io")
        composerFocused = true
    }

    private func send(_ prompt: String) async {
        guard !prompt.isEmpty, !sending else { return }
        sending = true
        syncModelContext()
        lastSentPrompt = prompt
        localError = nil
        turnStartErrorSeq = llmStatus.turnTelemetry.errorSequence
        defer {
            sending = false
            bootStage = .idle
        }

        do {
            if !store.snapshot.state.isReady {
                bootStage = .bootingVM
                _ = try await store.boot(
                    profile: model.settings.unkernelProfile,
                    allowLanEgress: model.settings.unkernelAllowLanEgress
                )
            }
            if acp.snapshot.state != .ready && acp.snapshot.state != .streaming && acp.snapshot.state != .waitingPermission {
                bootStage = .startingFx
                _ = try await acp.connect(cwd: acp.activeThread?.cwd ?? "/mnt/io")
            }
            bootStage = .sending
            _ = try await acp.sendPrompt(prompt)
        } catch is CancellationError {
            // Cancelled cleanly (either by user or fast-fail LLM error handler).
        } catch UnkernelACPError.cancelled {
            // Cancelled cleanly.
        } catch {
            if localError == nil {
                localError = buildTurnError(from: error.localizedDescription)
            }
        }
    }

    /// Detects an immediate HTTP 4xx/5xx failure from `UnkernelLLMServer` during an active turn
    /// so the user sees the real root cause (e.g. `jinja.templateexception`) within milliseconds
    /// instead of waiting for ACP's first-activity timeout.
    private func handleFreshLLMErrorIfNeeded(sequence: Int) {
        guard isStreaming, sequence > turnStartErrorSeq else { return }
        guard case let .failed(modelName, message, statusCode) = llmStatus.turnTelemetry.phase else { return }
        let preset = model.settings.unkernelLLMPreset
        let resolvedModel = modelName ?? TerminalLLMStatusFormatter.toolbarBadge(preset: preset, status: llmStatus)
        localError = FxTurnErrorInfo(
            headline: FxTurnErrorInfo.classifyHeadline(message: message, statusCode: statusCode),
            modelName: resolvedModel,
            port: llmStatus.port > 0 ? llmStatus.port : nil,
            message: message,
            failedStage: FxTurnErrorInfo.classifyStage(message: message),
            isTimeout: false
        )
        Task { await acp.cancelPrompt() }
    }

    private func buildTurnError(from rawError: String) -> FxTurnErrorInfo {
        let lower = rawError.lowercased()
        let isTimeout = lower.contains("timed out")
        let preset = model.settings.unkernelLLMPreset
        let modelName = TerminalLLMStatusFormatter.toolbarBadge(preset: preset, status: llmStatus)

        // If ACP timed out, check whether the local LLM server recorded the real root cause.
        if isTimeout, let llmErr = llmStatus.lastError, !llmErr.isEmpty {
            return FxTurnErrorInfo(
                headline: FxTurnErrorInfo.classifyHeadline(message: llmErr, statusCode: llmStatus.turnTelemetry.lastErrorStatusCode),
                modelName: modelName,
                port: llmStatus.port > 0 ? llmStatus.port : nil,
                message: llmErr,
                failedStage: FxTurnErrorInfo.classifyStage(message: llmErr),
                isTimeout: true
            )
        }

        return FxTurnErrorInfo(
            headline: FxTurnErrorInfo.classifyHeadline(message: rawError, statusCode: llmStatus.turnTelemetry.lastErrorStatusCode),
            modelName: modelName,
            port: llmStatus.port > 0 ? llmStatus.port : nil,
            message: rawError,
            failedStage: FxTurnErrorInfo.classifyStage(message: rawError),
            isTimeout: isTimeout
        )
    }

    private func retryLastOrReconnect() async {
        localError = nil
        await store.clearLLMError()
        if let prompt = lastSentPrompt ?? acpSnap.messages.last(where: { $0.role == .user })?.text, !prompt.isEmpty {
            await send(prompt)
            return
        }
        await reconnect()
    }

    private func unloadAndRetry() async {
        localError = nil
        await model.localModels.evictLoadedWeights()
        await store.clearLLMError()
        await store.refreshLLMStatus()
        if let prompt = lastSentPrompt ?? acpSnap.messages.last(where: { $0.role == .user })?.text, !prompt.isEmpty {
            await send(prompt)
        } else {
            shell.showStatus("weights unloaded")
        }
    }

    private func reconnect() async {
        localError = nil
        do {
            if !store.snapshot.state.isReady {
                bootStage = .bootingVM
                _ = try await store.boot(
                    profile: model.settings.unkernelProfile,
                    allowLanEgress: model.settings.unkernelAllowLanEgress
                )
            }
            bootStage = .startingFx
            _ = try await acp.connect(cwd: "/mnt/io")
            bootStage = .idle
        } catch {
            bootStage = .idle
            localError = buildTurnError(from: error.localizedDescription)
        }
    }

    private func saveToLibrary(_ hostURL: URL, mediaKind: TerminalMediaKind, bytes: Int64?) {
        let startedAt = ContinuousClock.now
        let queued = model.importFile(hostURL) != nil
        let d = startedAt.duration(to: .now)
        let elapsedMs = max(0, Int(d.components.seconds * 1000 + d.components.attoseconds / 1_000_000_000_000_000))
        Analytics.event("unkernel_file_action", values: [
            "action": .string("save_to_library"),
            "mount": .string(UnkernelMount.io.rawValue),
            "media_kind": .string(mediaKind.telemetryName),
            "bytes": .bytes(bytes ?? 0),
            "ms": .int(elapsedMs),
            "ok": .bool(queued),
            "source": .string("fx_chat"),
        ])
        if queued {
            shell.showStatus("queued for library")
        }
    }
}

// MARK: - Turn Transparency Types

private enum FxBootStage: String, Equatable {
    case idle
    case bootingVM
    case startingFx
    case sending
}

private struct FxTurnErrorInfo: Equatable {
    enum Stage: String, Equatable {
        case vm
        case weights
        case promptTemplate
        case inference
        case connection
    }

    let headline: String
    let modelName: String
    let port: UInt16?
    let message: String
    let failedStage: Stage
    let isTimeout: Bool

    static func classifyStage(message: String) -> Stage {
        let lower = message.lowercased()
        if lower.contains("jinja") || lower.contains("template") {
            return .promptTemplate
        }
        if lower.contains("memory") || lower.contains("jetsam") || lower.contains("weights") || lower.contains("load") {
            return .weights
        }
        if lower.contains("vm") || lower.contains("unkernel") || lower.contains("rootfs") {
            return .vm
        }
        if lower.contains("timed out") || lower.contains("not connected") || lower.contains("exited") {
            return .connection
        }
        return .inference
    }

    static func classifyHeadline(message: String, statusCode: Int?) -> String {
        let lower = message.lowercased()
        if lower.contains("jinja") || lower.contains("template") {
            return "local llm failed · prompt template error"
        }
        if lower.contains("not enough free process memory") || lower.contains("jetsam") {
            return "local llm failed · low memory"
        }
        if lower.contains("context") && lower.contains("length") {
            return "local llm failed · context window full"
        }
        if lower.contains("timed out") {
            return "fx turn timed out · no model response"
        }
        if let statusCode, statusCode >= 400 {
            return "local llm error (http \(statusCode))"
        }
        return "local llm request failed"
    }
}

// MARK: - Live Turn Stepper Card (Unified with ChatActivityView)

private struct FxLiveTurnStepperCard: View, Equatable {
    let vmState: UnkernelVMState
    let bootStage: FxBootStage
    let llmStatus: UnkernelLLMServerStatus
    let preset: UnkernelLLMProviderPreset
    let activeToolTitle: String?
    let completedToolCount: Int
    let isStreamingText: Bool

    private var phase: UnkernelLLMTurnPhase { llmStatus.turnTelemetry.phase }

    private var title: String {
        if let tool = activeToolTitle, !tool.isEmpty {
            return "running \(tool.lowercased())…"
        }
        if bootStage == .bootingVM || vmState == .booting {
            return "booting local linux vm…"
        }
        if bootStage == .startingFx {
            return "connecting fx agent…"
        }
        switch phase {
        case let .loadingWeights(_, progress):
            if let progress {
                return "loading model weights (\(Int((progress * 100).rounded()))%)…"
            }
            return "loading model weights…"
        case .prefilling:
            return "thinking…"
        case let .streaming(_, tps):
            if let tps, tps > 0 {
                return String(format: "streaming · %.1f tok/s", tps)
            }
            return "streaming reply…"
        case .idle, .failed:
            return isStreamingText ? "streaming reply…" : "waiting on fx…"
        }
    }

    private var subtitle: String {
        let model = TerminalLLMStatusFormatter.toolbarBadge(preset: preset, status: llmStatus)
        if completedToolCount > 0 {
            let noun = completedToolCount == 1 ? "tool call" : "tool calls"
            return "\(model) · \(completedToolCount) \(noun)"
        }
        if case .loadingWeights = phase {
            return "\(model) · preparing unified memory"
        }
        return model
    }

    private var vmDone: Bool {
        vmState.isReady && bootStage != .bootingVM
    }

    private var weightsDone: Bool {
        if preset != .onDeviceMLX { return vmDone }
        switch phase {
        case .prefilling, .streaming: return true
        case .loadingWeights: return false
        case .idle, .failed: return llmStatus.mlxStatus.loadedInMemory
        }
    }

    private var weightsActive: Bool {
        if case .loadingWeights = phase { return true }
        return false
    }

    private var thinkingActive: Bool {
        if activeToolTitle != nil { return false }
        if case .prefilling = phase { return true }
        return bootStage == .sending && !isStreamingText && !weightsActive
    }

    private var streamingActive: Bool {
        if case .streaming = phase { return true }
        return isStreamingText
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                ProgressView()
                    .controlSize(.mini)
                    .frame(width: 26, height: 26)
                    .background(CobaltColor.collection.opacity(0.16), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                        .font(Font.cobalt(13, .medium))
                        .foregroundStyle(CobaltColor.text)
                        .monospacedDigit()
                        .lineLimit(1)
                        .contentTransition(.opacity)
                    Text(subtitle)
                        .font(CobaltType.badge)
                        .foregroundStyle(CobaltColor.caption)
                        .lineLimit(1)
                        .contentTransition(.opacity)
                }
                Spacer(minLength: 4)
            }

            AboutFlow(spacing: 5) {
                stepChip("vm", state: vmDone ? .done : .active)
                if preset == .onDeviceMLX {
                    stepChip("weights", state: weightsActive ? .active : (weightsDone ? .done : .pending))
                }
                if let tool = activeToolTitle {
                    stepChip(tool.lowercased(), state: .active)
                } else {
                    stepChip("thinking", state: streamingActive ? .done : (thinkingActive ? .active : .pending))
                }
                if streamingActive {
                    stepChip("streaming", state: .active)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(CobaltColor.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(CobaltColor.hairline, lineWidth: 1)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("terminal.fx.liveStepper")
    }

    private enum ChipState { case pending, active, done }

    private func stepChip(_ label: String, state: ChipState) -> some View {
        let fg: Color = switch state {
        case .done: CobaltColor.success
        case .active: CobaltColor.collection
        case .pending: CobaltColor.caption
        }
        let icon: String = switch state {
        case .done: "checkmark"
        case .active: "circle.fill"
        case .pending: "circle"
        }
        return HStack(spacing: 4) {
            Image(systemName: icon)
                .font(.system(size: state == .done ? 8 : 6, weight: .bold))
            Text(label)
                .font(CobaltType.badge)
                .lineLimit(1)
        }
        .foregroundStyle(fg)
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(CobaltColor.row, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(fg.opacity(state == .pending ? 0.14 : 0.30), lineWidth: 1)
        }
    }
}

// MARK: - Actionable Inline Error Recovery Card

private struct FxTurnErrorCard: View, Equatable {
    let info: FxTurnErrorInfo
    let canUnloadWeights: Bool
    let canRetry: Bool
    let onSwitchModel: () -> Void
    let onUnloadAndReload: () -> Void
    let onOpenRuntime: () -> Void
    let onRetry: () -> Void

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.info == rhs.info
            && lhs.canUnloadWeights == rhs.canUnloadWeights
            && lhs.canRetry == rhs.canRetry
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 10) {
                Image(systemName: Symbol.chatActivityFailed)
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(CobaltColor.errorText)
                    .frame(width: 26, height: 26)
                    .background(CobaltColor.errorText.opacity(0.16), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 1) {
                    Text(info.headline)
                        .font(Font.cobalt(13, .medium))
                        .foregroundStyle(CobaltColor.errorText)
                        .lineLimit(2)
                    Text(info.modelName)
                        .font(CobaltType.badge)
                        .foregroundStyle(CobaltColor.caption)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
            }

            AboutFlow(spacing: 5) {
                errorStageChip("vm", failed: info.failedStage == .vm, done: info.failedStage != .vm)
                errorStageChip("weights", failed: info.failedStage == .weights, done: info.failedStage != .vm && info.failedStage != .weights)
                errorStageChip(
                    info.failedStage == .promptTemplate ? "prompt template" : (info.failedStage == .connection ? "fx session" : "inference"),
                    failed: info.failedStage == .promptTemplate || info.failedStage == .inference || info.failedStage == .connection,
                    done: false
                )
            }

            VStack(alignment: .leading, spacing: 2) {
                if let port = info.port {
                    Text("mlx :\(port)")
                        .font(CobaltType.badge)
                        .foregroundStyle(CobaltColor.errorText)
                        .monospacedDigit()
                }
                Text(info.message.lowercased())
                    .font(CobaltType.captionSmall)
                    .foregroundStyle(CobaltColor.text)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            .padding(9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(CobaltColor.row, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(CobaltColor.errorText.opacity(0.24), lineWidth: 1)
            }

            AboutFlow(spacing: 6) {
                Button(action: onSwitchModel) {
                    Label("switch model", systemImage: "sparkles")
                }
                .buttonStyle(.cobaltPrimary(fullWidth: false, compact: true))
                .accessibilityIdentifier("terminal.fx.error.switchModel")

                if canUnloadWeights {
                    Button(action: onUnloadAndReload) {
                        Label("reload weights", systemImage: "eject.fill")
                    }
                    .buttonStyle(.cobaltSecondary(fullWidth: false, compact: true))
                    .disabled(!canRetry)
                    .accessibilityIdentifier("terminal.fx.error.reloadWeights")
                }

                Button(action: onRetry) {
                    Label("retry", systemImage: Symbol.retry)
                }
                .buttonStyle(.cobaltSecondary(fullWidth: false, compact: true))
                .disabled(!canRetry)
                .accessibilityIdentifier("terminal.fx.error.retry")

                Button(action: onOpenRuntime) {
                    Label("runtime", systemImage: "cpu")
                }
                .buttonStyle(.cobaltSecondary(fullWidth: false, compact: true))
                .accessibilityIdentifier("terminal.fx.error.runtime")
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(CobaltColor.errorText.opacity(0.08), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(CobaltColor.errorText.opacity(0.26), lineWidth: 1)
        }
        .accessibilityIdentifier("terminal.fx.errorCard")
    }

    private func errorStageChip(_ label: String, failed: Bool, done: Bool) -> some View {
        let fg: Color = failed ? CobaltColor.errorText : (done ? CobaltColor.success : CobaltColor.caption)
        let icon = failed ? "xmark" : (done ? "checkmark" : "circle")
        return HStack(spacing: 4) {
            Image(systemName: icon)
                .font(.system(size: 8, weight: .bold))
            Text(label)
                .font(CobaltType.badge)
                .lineLimit(1)
        }
        .foregroundStyle(fg)
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(CobaltColor.row, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(fg.opacity(0.32), lineWidth: 1)
        }
    }
}

// MARK: - Message Row

private struct FxMessageRow: View, Equatable {
    let message: UnkernelACPMessage
    let store: UnkernelStore
    let llmStatus: UnkernelLLMServerStatus
    let preset: UnkernelLLMProviderPreset
    let bootStage: FxBootStage
    let isLatest: Bool
    let onOpenInShell: () -> Void
    let onOpenInFiles: () -> Void
    let onSaveToLibrary: (URL, TerminalMediaKind, Int64?) -> Void

    @Environment(\.shell) private var shell
    @State private var showActivity = false

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.message == rhs.message
            && lhs.isLatest == rhs.isLatest
            && lhs.preset == rhs.preset
            && lhs.bootStage == rhs.bootStage
            && (!lhs.isLatest || lhs.llmStatus.turnTelemetry == rhs.llmStatus.turnTelemetry)
    }

    private var allArtifactPaths: [String] {
        var paths = message.artifactPaths
        for call in message.toolCalls {
            paths = UnkernelACPArtifactExtractor.merge(paths, adding: call.artifactPaths)
        }
        return paths
    }

    private var hasActivityTrail: Bool {
        !message.thought.isEmpty || !message.plan.isEmpty || !message.toolCalls.isEmpty
    }

    private var activeToolTitle: String? {
        message.toolCalls.last(where: { $0.status == .inProgress })?.title
    }

    var body: some View {
        switch message.role {
        case .user:
            userBubble
        case .notice:
            noticeRow
        case .assistant:
            assistantTurn
        }
    }

    private var userBubble: some View {
        VStack(alignment: .trailing, spacing: 6) {
            Text(message.text)
                .font(CobaltType.body)
                .foregroundStyle(CobaltColor.text)
                .textSelection(.enabled)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(CobaltColor.elevated, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                .contextMenu {
                    Button("copy text", systemImage: Symbol.copy) {
                        Pasteboard.copy(message.text)
                        shell.showStatus(Copy.Media.copied)
                    }
                }
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .padding(.leading, 56)
    }

    private var noticeRow: some View {
        Text(message.text.lowercased())
            .font(CobaltType.badge)
            .foregroundStyle(CobaltColor.caption)
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(CobaltColor.surface, in: Capsule())
            .frame(maxWidth: .infinity, alignment: .center)
    }

    private var assistantTurn: some View {
        VStack(alignment: .leading, spacing: 10) {
            if message.isStreaming && isLatest {
                FxLiveTurnStepperCard(
                    vmState: store.snapshot.state,
                    bootStage: bootStage,
                    llmStatus: llmStatus,
                    preset: preset,
                    activeToolTitle: activeToolTitle,
                    completedToolCount: message.toolCalls.filter { $0.status == .completed }.count,
                    isStreamingText: !message.text.isEmpty
                )
            }

            if hasActivityTrail {
                foldedActivityCard
            }

            if !message.text.isEmpty {
                ChatMarkdownText(markdown: message.text)
                    .equatable()
                    .textSelection(.enabled)
                    .contextMenu {
                        Button("copy text", systemImage: Symbol.copy) {
                            Pasteboard.copy(message.text)
                            shell.showStatus(Copy.Media.copied)
                        }
                    }
            }

            if !allArtifactPaths.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(allArtifactPaths, id: \.self) { guestPath in
                        FxArtifactCard(
                            guestPath: guestPath,
                            store: store,
                            onSaveToLibrary: onSaveToLibrary,
                            onOpenInFiles: onOpenInFiles
                        )
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Folded activity card visually unified with Cloud Chat's `ChatActivityView`.
    private var foldedActivityCard: some View {
        let running = message.toolCalls.contains(where: { $0.status == .inProgress })
        let failed = message.toolCalls.contains(where: { $0.status == .failed })
        let tint: Color = running ? CobaltColor.collection : (failed ? CobaltColor.errorText : CobaltColor.success)

        let title: String = {
            if let live = activeToolTitle {
                return "running \(live.lowercased())…"
            }
            let toolCount = message.toolCalls.count
            if toolCount > 0 {
                let noun = toolCount == 1 ? "tool call" : "tool calls"
                return "\(toolCount) \(noun)"
            }
            if !message.plan.isEmpty {
                return "\(message.plan.count) plan steps"
            }
            return "thought"
        }()

        let subParts: [String] = {
            var parts: [String] = []
            if !message.plan.isEmpty && !message.toolCalls.isEmpty {
                parts.append("\(message.plan.count) steps")
            }
            if !message.thought.isEmpty {
                parts.append("thought")
            }
            let totalMs = message.toolCalls.compactMap(\.elapsedMs).reduce(0, +)
            if totalMs > 0 {
                parts.append(totalMs >= 1000 ? String(format: "%.1fs", Double(totalMs) / 1000.0) : "\(totalMs)ms")
            }
            return parts
        }()

        return VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(Motion.card) { showActivity.toggle() }
            } label: {
                HStack(spacing: 10) {
                    Group {
                        if running {
                            ProgressView().controlSize(.mini)
                        } else {
                            Image(systemName: failed ? Symbol.chatActivityFailed : Symbol.chatActivityDone)
                                .font(.system(size: 11, weight: .bold))
                                .foregroundStyle(tint)
                        }
                    }
                    .frame(width: 26, height: 26)
                    .background(tint.opacity(0.16), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .accessibilityHidden(true)

                    VStack(alignment: .leading, spacing: 1) {
                        Text(title)
                            .font(Font.cobalt(13, .medium))
                            .foregroundStyle(failed && !running ? CobaltColor.errorText : CobaltColor.text)
                            .lineLimit(1)
                        if !subParts.isEmpty {
                            Text(subParts.joined(separator: " · "))
                                .font(CobaltType.badge)
                                .foregroundStyle(CobaltColor.caption)
                                .lineLimit(1)
                        }
                    }

                    Spacer(minLength: 4)

                    Image(systemName: Symbol.chatDisclosure)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(CobaltColor.caption)
                        .rotationEffect(.degrees(showActivity ? 90 : 0))
                        .accessibilityHidden(true)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if showActivity {
                VStack(alignment: .leading, spacing: 10) {
                    if !message.thought.isEmpty {
                        Text(message.thought)
                            .font(CobaltType.captionSmall)
                            .foregroundStyle(CobaltColor.caption)
                            .textSelection(.enabled)
                    }

                    if !message.plan.isEmpty {
                        FxPlanStrip(steps: message.plan)
                    }

                    if !message.toolCalls.isEmpty {
                        FxToolCallTrail(
                            toolCalls: message.toolCalls,
                            onOpenInShell: onOpenInShell
                        )
                    }
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 12)
                .transition(.opacity)
            }
        }
        .background(CobaltColor.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }
}

// MARK: - Plan Checklist Strip

private struct FxPlanStrip: View, Equatable {
    let steps: [UnkernelACPPlanStep]

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("plan")
                .font(CobaltType.badge)
                .foregroundStyle(CobaltColor.caption)

            ForEach(steps) { step in
                HStack(alignment: .firstTextBaseline, spacing: 7) {
                    stepIcon(step.status)
                        .frame(width: 14)
                    Text(step.content)
                        .font(CobaltType.captionSmall)
                        .foregroundStyle(step.status == .completed ? CobaltColor.caption : CobaltColor.text)
                        .strikethrough(step.status == .completed, color: CobaltColor.caption)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(CobaltColor.row, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(CobaltColor.hairline, lineWidth: 1)
        }
    }

    @ViewBuilder
    private func stepIcon(_ status: UnkernelACPPlanStep.Status) -> some View {
        switch status {
        case .pending:
            Image(systemName: "circle")
                .font(.system(size: 10))
                .foregroundStyle(CobaltColor.caption)
        case .inProgress:
            ProgressView()
                .controlSize(.mini)
        case .completed:
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 11))
                .foregroundStyle(CobaltColor.success)
        case .failed:
            Image(systemName: "xmark.circle.fill")
                .font(.system(size: 11))
                .foregroundStyle(CobaltColor.errorText)
        }
    }
}

// MARK: - Tool Call Chips + Expandable Command/Output Card

private struct FxToolCallTrail: View, Equatable {
    let toolCalls: [UnkernelACPToolCall]
    let onOpenInShell: () -> Void

    @State private var expandedCallID: String?

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.toolCalls == rhs.toolCalls
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            AboutFlow(spacing: 5) {
                ForEach(toolCalls) { call in
                    let isExpanded = expandedCallID == call.id
                    Button {
                        withAnimation(Motion.card) {
                            expandedCallID = isExpanded ? nil : call.id
                        }
                    } label: {
                        HStack(spacing: 5) {
                            statusIndicator(call.status)
                            Text(call.title.lowercased())
                                .foregroundStyle(call.status == .failed ? CobaltColor.errorText : CobaltColor.text)
                                .lineLimit(1)
                            if let ms = call.elapsedMs {
                                Text(formatMs(ms))
                                    .foregroundStyle(CobaltColor.caption)
                                    .monospacedDigit()
                            }
                        }
                        .font(CobaltType.badge)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(CobaltColor.elevated, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .strokeBorder(isExpanded ? CobaltColor.border : Color.clear, lineWidth: 1)
                        }
                    }
                    .buttonStyle(.plain)
                }
            }

            if let active = toolCalls.first(where: { $0.id == expandedCallID }) {
                expandedCard(active)
                    .transition(.opacity)
            }
        }
    }

    @ViewBuilder
    private func statusIndicator(_ status: UnkernelACPToolCall.Status) -> some View {
        switch status {
        case .pending:
            Circle().fill(CobaltColor.caption).frame(width: 6, height: 6)
        case .inProgress:
            ProgressView().controlSize(.mini)
        case .completed:
            Circle().fill(CobaltColor.success).frame(width: 6, height: 6)
        case .failed:
            Circle().fill(CobaltColor.errorText).frame(width: 6, height: 6)
        }
    }

    private func expandedCard(_ call: UnkernelACPToolCall) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 4) {
                if let cmd = call.command, !cmd.isEmpty {
                    Text("\(Text("$ ").foregroundStyle(CobaltColor.success))\(cmd)")
                        .foregroundStyle(Color(hex: 0xe8e8ec))
                }
                if !call.output.isEmpty {
                    Text(call.output)
                        .foregroundStyle(Color(hex: 0xd4d4d4))
                } else if call.command == nil || call.command?.isEmpty == true {
                    Text("no output captured")
                        .foregroundStyle(CobaltColor.caption)
                }
            }
            .font(Font.cobalt(11))
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(9)
            .background(Color(hex: 0x0c0c0c), in: RoundedRectangle(cornerRadius: 9, style: .continuous))

            HStack(spacing: 8) {
                Text(call.status.rawValue.lowercased())
                    .font(CobaltType.badge)
                    .foregroundStyle(call.status == .failed ? CobaltColor.errorText : CobaltColor.caption)
                Spacer(minLength: 4)
                Button(action: onOpenInShell) {
                    HStack(spacing: 4) {
                        Text("open in shell")
                        Image(systemName: "arrow.right")
                            .font(.system(size: 9, weight: .semibold))
                    }
                    .font(CobaltType.badge)
                    .foregroundStyle(CobaltColor.text)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(CobaltColor.elevated, in: Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(10)
        .background(CobaltColor.row, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(CobaltColor.hairline, lineWidth: 1)
        }
    }

    private func formatMs(_ ms: Int) -> String {
        if ms >= 1000 {
            return String(format: "%.1fs", Double(ms) / 1000.0)
        }
        return "\(ms)ms"
    }
}

// MARK: - Inline /mnt/io/* Artifact Card

private struct FxArtifactCard: View {
    let guestPath: String
    let store: UnkernelStore
    let onSaveToLibrary: (URL, TerminalMediaKind, Int64?) -> Void
    let onOpenInFiles: () -> Void

    @State private var hostURL: URL?
    @State private var fileSize: Int64?

    private var filename: String {
        (guestPath as NSString).lastPathComponent
    }

    private var relativePath: String {
        if guestPath.hasPrefix("/mnt/io/") {
            return String(guestPath.dropFirst("/mnt/io".count))
        }
        return guestPath
    }

    private var mediaKind: TerminalMediaKind {
        TerminalMediaKind.of(filename: filename)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let hostURL {
                switch mediaKind {
                case .image:
                    StillImage(url: hostURL)
                        .frame(maxWidth: .infinity)
                        .frame(height: 180)
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .mediaMask()
                case .video:
                    TerminalMediaPlayerView(url: hostURL, isAudio: false)
                        .frame(maxWidth: .infinity)
                        .frame(height: 200)
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .mediaMask()
                case .audio:
                    TerminalMediaPlayerView(url: hostURL, isAudio: true)
                        .frame(maxWidth: .infinity)
                        .frame(height: 84)
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .mediaMask()
                case .other:
                    EmptyView()
                }
            }

            HStack(spacing: 8) {
                Image(systemName: iconName)
                    .font(.system(size: 13))
                    .foregroundStyle(CobaltColor.caption)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 1) {
                    Text(filename)
                        .font(CobaltType.captionSmall)
                        .foregroundStyle(CobaltColor.text)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(sizeSubtitle)
                        .font(CobaltType.badge)
                        .foregroundStyle(CobaltColor.caption)
                        .monospacedDigit()
                }

                Spacer(minLength: 4)

                if let hostURL {
                    ShareLink(item: hostURL) {
                        Label("share", systemImage: Symbol.share)
                            .labelStyle(.iconOnly)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(CobaltColor.text)
                            .frame(minWidth: 34, minHeight: 34)
                            .glassEffect(.regular.interactive(), in: .circle)
                    }
                    .buttonStyle(.plain)
                }
            }

            HStack(spacing: 8) {
                if let hostURL {
                    Button {
                        onSaveToLibrary(hostURL, mediaKind, fileSize)
                    } label: {
                        Label("save to library", systemImage: Symbol.saveAs)
                    }
                    .buttonStyle(.cobaltPrimary(fullWidth: false, compact: true))
                    .accessibilityIdentifier("terminal.fx.artifact.save")
                }

                Button(action: onOpenInFiles) {
                    Label("open in files", systemImage: "folder")
                }
                .buttonStyle(.cobaltSecondary(fullWidth: false, compact: true))
                .accessibilityIdentifier("terminal.fx.artifact.openFiles")
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(CobaltColor.row, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(CobaltColor.hairline, lineWidth: 1)
        }
        .task(id: guestPath) {
            let resolved = try? await store.hostFileURL(mount: .io, path: relativePath)
            hostURL = resolved
            if let stat = try? await store.statFile(mount: .io, path: relativePath) {
                fileSize = stat.size
            }
        }
    }

    private var sizeSubtitle: String {
        if let fileSize, fileSize > 0 {
            return "\(Copy.storage(fileSize)) · \(guestPath)"
        }
        return guestPath
    }

    private var iconName: String {
        switch mediaKind {
        case .video: Symbol.typeVideo
        case .audio: "waveform"
        case .image: Symbol.typeImage
        case .other: "doc"
        }
    }
}

// MARK: - Interactive ACP Permission Card

private struct FxPermissionCard: View, Equatable {
    let request: UnkernelACPPermissionRequest
    let onApprove: (String) -> Void
    let onReject: () -> Void

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.request == rhs.request
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: Symbol.chatConfirm)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(CobaltColor.collection)
                    .accessibilityHidden(true)

                Text("fx asks permission")
                    .font(CobaltType.bodySemibold)
                    .foregroundStyle(CobaltColor.text)
            }

            if !request.title.isEmpty {
                Text(request.title.lowercased())
                    .font(CobaltType.caption)
                    .foregroundStyle(CobaltColor.caption)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let cmd = request.command, !cmd.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    Text("$ \(cmd)")
                        .font(Font.cobalt(11.5))
                        .foregroundStyle(CobaltColor.text)
                        .textSelection(.enabled)
                        .padding(8)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.black, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }

            AboutFlow(spacing: 8) {
                if request.options.isEmpty {
                    Button {
                        onApprove("allow_once")
                    } label: {
                        Label("allow once", systemImage: Symbol.checkmark)
                    }
                    .buttonStyle(.cobaltPrimary(fullWidth: false, compact: true))

                    Button {
                        onApprove("allow_always")
                    } label: {
                        Label("always", systemImage: "checkmark.shield")
                    }
                    .buttonStyle(.cobaltSecondary(fullWidth: false, compact: true))

                    Button(role: .destructive, action: onReject) {
                        Label("deny", systemImage: Symbol.close)
                    }
                    .buttonStyle(.cobaltDestructive(fullWidth: false, compact: true))
                } else {
                    ForEach(request.options) { option in
                        let isReject = option.kind.lowercased().contains("reject")
                            || option.kind.lowercased().contains("deny")
                        if isReject {
                            Button(role: .destructive) {
                                onApprove(option.id)
                            } label: {
                                Label(option.name.lowercased(), systemImage: Symbol.close)
                            }
                            .buttonStyle(.cobaltDestructive(fullWidth: false, compact: true))
                        } else if option.kind.lowercased().contains("once") {
                            Button {
                                onApprove(option.id)
                            } label: {
                                Label(option.name.lowercased(), systemImage: Symbol.checkmark)
                            }
                            .buttonStyle(.cobaltPrimary(fullWidth: false, compact: true))
                        } else {
                            Button {
                                onApprove(option.id)
                            } label: {
                                Label(option.name.lowercased(), systemImage: "checkmark.shield")
                            }
                            .buttonStyle(.cobaltSecondary(fullWidth: false, compact: true))
                        }
                    }

                    if !request.options.contains(where: {
                        let k = $0.kind.lowercased()
                        return k.contains("reject") || k.contains("deny")
                    }) {
                        Button(role: .destructive, action: onReject) {
                            Label("deny", systemImage: Symbol.close)
                        }
                        .buttonStyle(.cobaltDestructive(fullWidth: false, compact: true))
                    }
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(CobaltColor.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(CobaltColor.collection.opacity(0.45), lineWidth: 1)
        }
        .accessibilityIdentifier("terminal.fx.permissionCard")
    }
}
