import CobaltKit
import SwiftUI

/// Rich native `fx acp` Chat UI inside `TerminalScreen`, styled after Capystore's OLED monochrome + Liquid Glass Chat.
///
/// Driven by `model.unkernel.acp` (`UnkernelACPStore`). Automatically boots/connects on send, renders streaming
/// thoughts, plans, tool chips with expandable command/output cards, inline `/mnt/io/*` media previews with
/// `.mediaMask()`, native ACP permission cards, and 1-tap `save to library` / `open in shell →` / `open in files`.
struct TerminalFxChatView: View {
    let model: AppModel
    let onOpenInShell: () -> Void
    let onOpenInFiles: () -> Void

    @Environment(\.shell) private var shell
    @FocusState private var composerFocused: Bool
    @State private var draft = ""
    @State private var sending = false
    @State private var localError: String?
    @State private var showModelSwitcher = false
    @State private var showModelPicker = false
    @State private var lastStreamScroll: ContinuousClock.Instant?

    private static let starterPrompts: [String] = [
        "check cobalt services",
        "list /mnt/io",
        "level latest video -14 lufs",
    ]

    private var store: UnkernelStore { model.unkernel }
    private var vmSnap: UnkernelSnapshot { store.snapshot }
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

    private var activeMLXPhase: LocalModelInferencePhase? {
        guard model.settings.unkernelLLMPreset == .onDeviceMLX else { return nil }
        let phase = store.llmStatus.mlxStatus.phase
        return phase == .idle ? nil : phase
    }

    private var displayedError: String? {
        let preset = model.settings.unkernelLLMPreset
        let llmErr: String? = (preset == .onDeviceMLX || preset == .appleLocal || preset == .macLan)
            ? store.llmStatus.lastError
            : nil
        if let local = localError, !local.isEmpty {
            if let llmErr, !llmErr.isEmpty,
               local.localizedCaseInsensitiveContains("timed out"),
               !local.localizedCaseInsensitiveContains(llmErr)
            {
                return llmErr
            }
            return local
        }
        if let acpErr = acpSnap.lastError, !acpErr.isEmpty {
            if let llmErr, !llmErr.isEmpty,
               acpErr.localizedCaseInsensitiveContains("timed out"),
               !acpErr.localizedCaseInsensitiveContains(llmErr)
            {
                return llmErr
            }
            return acpErr
        }
        if let llmErr, !llmErr.isEmpty,
           (store.llmStatus.mlxStatus.phase == .failed || isStreaming || !acpSnap.messages.isEmpty)
        {
            return llmErr
        }
        return nil
    }

    var body: some View {
        VStack(spacing: 0) {
            contextPillBar

            Divider().overlay(CobaltColor.hairline)

            if !vmSnap.isSupported {
                unsupportedView
            } else if needsRootfsSetup {
                setupGateView
            } else {
                chatContent
            }
        }
        .background(CobaltColor.bg)
        .task {
            acp.startObserving()
            model.localModels.startObserving()
            await store.refreshInstalledImages()
        }
        .sheet(isPresented: $showModelPicker) {
            LocalModelPickerView(model: model)
        }
    }

    // MARK: - Top Context Pill Bar

    private var contextPillBar: some View {
        let preset = model.settings.unkernelLLMPreset
        let llmStatus = store.llmStatus
        let llmBadge = TerminalLLMStatusFormatter.shortBadge(preset: preset, status: llmStatus)
        let llmReady = TerminalLLMStatusFormatter.isReady(preset: preset, status: llmStatus)
        let llmFailed = (preset == .onDeviceMLX && llmStatus.mlxStatus.phase == .failed)
            || ((preset == .onDeviceMLX || preset == .appleLocal) && llmStatus.lastError?.isEmpty == false)
        let dotColor: Color = llmFailed ? CobaltColor.errorText : (llmReady ? CobaltColor.success : CobaltColor.collection)

        return MediaGlassGroup(spacing: 6) {
            HStack(spacing: 6) {
                Button {
                    showModelSwitcher = true
                } label: {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(dotColor)
                            .frame(width: 6, height: 6)
                        Text(llmBadge)
                            .font(CobaltType.badge)
                            .foregroundStyle(CobaltColor.text)
                            .lineLimit(1)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 8, weight: .semibold))
                            .foregroundStyle(CobaltColor.caption)
                    }
                    .padding(.horizontal, 9)
                    .frame(minHeight: 28)
                    .mediaGlassCapsule(interactive: true)
                }
                .buttonStyle(.plain)
                .popover(isPresented: $showModelSwitcher) {
                    LocalModelQuickSwitcherPopover(
                        model: model,
                        onManageModels: { showModelPicker = true },
                        onDismiss: { showModelSwitcher = false }
                    )
                    .presentationCompactAdaptation(.popover)
                }
                .accessibilityIdentifier("terminal.fx.llmBadge")

                if let agentName = acpSnap.agentName, !agentName.isEmpty {
                    Text(agentName.lowercased())
                        .font(CobaltType.badge)
                        .foregroundStyle(CobaltColor.caption)
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                Button {
                    Task { await resetConversation() }
                } label: {
                    Label("reset", systemImage: Symbol.reset)
                        .font(CobaltType.badge)
                        .foregroundStyle(CobaltColor.text)
                        .padding(.horizontal, 9)
                        .frame(minHeight: 28)
                        .mediaGlassCapsule(interactive: true)
                }
                .buttonStyle(.plain)
                .disabled(isStreaming || (acpSnap.messages.isEmpty && acpSnap.state == .idle))
                .accessibilityIdentifier("terminal.fx.reset")

                Button(action: onOpenInShell) {
                    HStack(spacing: 4) {
                        Text("open in shell")
                            .font(CobaltType.badge)
                        Image(systemName: "arrow.right")
                            .font(.system(size: 9, weight: .semibold))
                    }
                    .foregroundStyle(CobaltColor.text)
                    .padding(.horizontal, 9)
                    .frame(minHeight: 28)
                    .mediaGlassCapsule(interactive: true)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("terminal.fx.openInShell")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
        }
        .background(CobaltColor.bg)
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

    // MARK: - Chat Content + Composer

    private var chatContent: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    if acpSnap.messages.isEmpty {
                        emptyWelcome
                    } else {
                        ForEach(acpSnap.messages) { message in
                            FxMessageRow(
                                message: message,
                                livePhaseLabel: message.isStreaming ? activeMLXPhase?.displayLabel : nil,
                                store: store,
                                onOpenInShell: onOpenInShell,
                                onOpenInFiles: onOpenInFiles,
                                onSaveToLibrary: { hostURL, mediaKind, bytes in
                                    saveToLibrary(hostURL, mediaKind: mediaKind, bytes: bytes)
                                }
                            )
                            .id(message.id)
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

                    if let err = displayedError, !err.isEmpty {
                        errorBanner(err)
                    }

                    Color.clear
                        .frame(height: 4)
                        .id("fx-chat-bottom")
                }
                .padding(.horizontal, 14)
                .padding(.top, 12)
                .padding(.bottom, 16)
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
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 6) {
                if acpSnap.messages.isEmpty && !isStreaming {
                    starterChipsStrip
                }
                composerBar
            }
            .background(CobaltColor.bg.opacity(0.92))
        }
    }

    private var discreteScrollKey: String {
        let last = acpSnap.messages.last
        return "\(acpSnap.messages.count)|\(last?.id ?? "")|\(last?.toolCalls.count ?? 0)|\(last?.plan.count ?? 0)|\(last?.artifactPaths.count ?? 0)|\(acpSnap.pendingPermission?.id ?? "")"
    }

    private var streamScrollKey: String {
        let last = acpSnap.messages.last
        return "\(last?.text.count ?? 0)|\(last?.thought.count ?? 0)"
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
                            .mediaGlassCapsule(interactive: true, tint: Color.white.opacity(0.06))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 4)
        }
    }

    private var composerBar: some View {
        HStack(alignment: .bottom, spacing: 6) {
            TextField("ask fx in local linux...", text: $draft, axis: .vertical)
                .lineLimit(1...6)
                .font(CobaltType.body)
                .foregroundStyle(CobaltColor.text)
                .focused($composerFocused)
                .textFieldStyle(.plain)
                .padding(.leading, 12)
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
                .buttonStyle(.cobaltIcon(.small, prominent: true))
                .disabled(trimmedDraft.isEmpty)
                .keyboardShortcut(.return, modifiers: .command)
                .accessibilityIdentifier("terminal.fx.send")
            }
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 4)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
        .padding(.horizontal, 12)
        .padding(.top, 4)
        .padding(.bottom, 8)
    }

    private func errorBanner(_ message: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: Symbol.error)
                .foregroundStyle(CobaltColor.errorText)
                .accessibilityHidden(true)
            Text(message.lowercased())
                .font(CobaltType.captionSmall)
                .foregroundStyle(CobaltColor.errorText)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            Button {
                localError = nil
                Task { await reconnect() }
            } label: {
                Label("retry", systemImage: Symbol.retry)
                    .labelStyle(.iconOnly)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(CobaltColor.errorText)
                    .frame(minWidth: 32, minHeight: 32)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(CobaltColor.errorText.opacity(0.1), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    // MARK: - Intents

    private func send(_ prompt: String) async {
        guard !prompt.isEmpty, !sending else { return }
        sending = true
        localError = nil
        await store.clearLLMError()
        defer { sending = false }

        do {
            if !store.snapshot.state.isReady {
                _ = try await store.boot(
                    profile: model.settings.unkernelProfile,
                    allowLanEgress: model.settings.unkernelAllowLanEgress
                )
            }
            if acp.snapshot.state != .ready && acp.snapshot.state != .streaming && acp.snapshot.state != .waitingPermission {
                _ = try await acp.connect(cwd: "/mnt/io")
            }
            _ = try await acp.sendPrompt(prompt)
        } catch is CancellationError {
            // Cancelled cleanly.
        } catch UnkernelACPError.cancelled {
            // Cancelled cleanly.
        } catch {
            localError = error.localizedDescription.lowercased()
        }
    }

    private func reconnect() async {
        localError = nil
        await store.clearLLMError()
        do {
            if !store.snapshot.state.isReady {
                _ = try await store.boot(
                    profile: model.settings.unkernelProfile,
                    allowLanEgress: model.settings.unkernelAllowLanEgress
                )
            }
            _ = try await acp.connect(cwd: "/mnt/io")
        } catch {
            localError = error.localizedDescription.lowercased()
        }
    }

    private func resetConversation() async {
        localError = nil
        await store.clearLLMError()
        do {
            if acp.snapshot.state == .idle || acp.snapshot.state == .closed || acp.snapshot.state == .errored {
                await acp.disconnect()
            } else {
                _ = try await acp.resetSession()
            }
        } catch {
            localError = error.localizedDescription.lowercased()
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

// MARK: - Message Row

private struct FxMessageRow: View, Equatable {
    let message: UnkernelACPMessage
    let livePhaseLabel: String?
    let store: UnkernelStore
    let onOpenInShell: () -> Void
    let onOpenInFiles: () -> Void
    let onSaveToLibrary: (URL, TerminalMediaKind, Int64?) -> Void

    @Environment(\.shell) private var shell
    @State private var showThought = false

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.message == rhs.message && lhs.livePhaseLabel == rhs.livePhaseLabel
    }

    private var allArtifactPaths: [String] {
        var paths = message.artifactPaths
        for call in message.toolCalls {
            paths = UnkernelACPArtifactExtractor.merge(paths, adding: call.artifactPaths)
        }
        return paths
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
            if !message.thought.isEmpty {
                thoughtDisclosure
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
            } else if message.isStreaming && !message.toolCalls.contains(where: { $0.status == .inProgress }) {
                HStack(spacing: 8) {
                    ChatWorkingDots()
                    if let livePhaseLabel, !livePhaseLabel.isEmpty {
                        Text(livePhaseLabel)
                            .font(CobaltType.badge)
                            .foregroundStyle(CobaltColor.caption)
                            .transition(.opacity)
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

    private var thoughtDisclosure: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                withAnimation(Motion.card) { showThought.toggle() }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "brain")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(CobaltColor.caption)
                    Text(showThought ? "hide thought" : "thought")
                        .font(CobaltType.badge)
                        .foregroundStyle(CobaltColor.caption)
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(CobaltColor.caption)
                        .rotationEffect(.degrees(showThought ? 90 : 0))
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if showThought {
                Text(message.thought)
                    .font(CobaltType.captionSmall)
                    .foregroundStyle(CobaltColor.caption)
                    .textSelection(.enabled)
                    .padding(.horizontal, 10)
                    .padding(.bottom, 8)
                    .transition(.opacity)
            }
        }
        .background(CobaltColor.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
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
        .background(CobaltColor.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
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
                            .mediaGlassCircle(interactive: true)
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
