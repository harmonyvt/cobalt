import CobaltKit
import SwiftUI

/// Interactive on-device Linux workspace powered by Unkernel (rich `fx acp` chat + live xterm.js shell).
///
/// - `.compact` width: single-pane `.principal` switcher (`chat` | `shell` | `activity` | `files`),
///   hides TabView bar on iOS to reclaim ~83 pt, and floats `TerminalKeyBar` via `.safeAreaInset(edge: .bottom)`.
/// - `.regular` width (iPhone Duo / iPad / Mac): fold-aware `DuoSplit(ratio: 0.62)` with `chat | shell`
///   leading pane and collapsible `activity | files | runtime` trailing inspector.
struct TerminalScreen: View {
    let model: AppModel

    private enum CompactPane: String, CaseIterable {
        case chat, shell, activity, files
    }

    private enum PrimaryPane: String, CaseIterable {
        case chat, shell
    }

    private enum InspectorPane: String, CaseIterable {
        case activity, files, runtime
    }

    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.shell) private var shell
    @State private var compactPane: CompactPane = .shell
    @State private var primaryPane: PrimaryPane = .shell
    @State private var inspectorPane: InspectorPane = .activity
    @State private var showInspector = true
    @State private var selectedSessionId: String?
    @State private var fontSize: Int = 13
    @State private var ctrlSticky = false
    @State private var showRuntimePopover = false
    @State private var confirmRestart = false
    @State private var controller = TerminalWebController()

    private var store: UnkernelStore { model.unkernel }
    private var snap: UnkernelSnapshot { store.snapshot }

    private var isRegularLayout: Bool {
        #if os(macOS)
        return true
        #else
        return sizeClass == .regular
        #endif
    }

    private var isScreenAwakeActive: Bool {
        store.shouldKeepScreenAwake && model.settings.unkernelKeepScreenAwake
    }

    private var hasActiveWork: Bool {
        !snap.activePTYs.filter({ !$0.exited }).isEmpty
            || store.acp.snapshot.isActive
            || store.activities.contains(where: \.running)
    }

    var body: some View {
        VStack(spacing: 0) {
            statusStrip

            Divider().overlay(CobaltColor.hairline)

            if isRegularLayout {
                regularWorkspace
            } else {
                compactWorkspace
            }
        }
        .background(CobaltColor.bg)
        .navigationTitle("terminal")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .tabBar)
        #endif
        .duoToolbarCompression(.prefersToolbarItems)
        .toolbar {
            ToolbarItem(placement: .principal) {
                if isRegularLayout {
                    Picker("workspace", selection: $primaryPane) {
                        Text("chat").tag(PrimaryPane.chat)
                        Text("shell").tag(PrimaryPane.shell)
                    }
                    .pickerStyle(.segmented)
                    .controlSize(.small)
                    .frame(maxWidth: 164)
                    .accessibilityIdentifier("terminal.mode.primary")
                } else {
                    Picker("mode", selection: $compactPane) {
                        Text("chat").tag(CompactPane.chat)
                        Text("shell").tag(CompactPane.shell)
                        Text("activity").tag(CompactPane.activity)
                        Text("files").tag(CompactPane.files)
                    }
                    .pickerStyle(.segmented)
                    .controlSize(.small)
                    .frame(maxWidth: 260)
                    .accessibilityIdentifier("terminal.mode.compact")
                }
            }

            if isRegularLayout {
                ToolbarItem(placement: .primaryAction) {
                    DuoToolbarButton(
                        title: showInspector ? "hide inspector" : "show inspector",
                        systemImage: Symbol.inspector
                    ) {
                        withAnimation(Motion.card) {
                            showInspector.toggle()
                        }
                    }
                    .accessibilityIdentifier("terminal.inspector.toggle")
                }
                .duoVisibilityPriority(.high)
            }

            DuoOverflowToolbarMenu("more") {
                Button("smaller text (\(max(10, fontSize - 1))pt)", systemImage: "textformat.size.smaller") {
                    fontSize = max(10, fontSize - 1)
                }
                .disabled(fontSize <= 10)

                Button("larger text (\(min(18, fontSize + 1))pt)", systemImage: "textformat.size.larger") {
                    fontSize = min(18, fontSize + 1)
                }
                .disabled(fontSize >= 18)

                Divider()

                Button("runtime inspector", systemImage: "cpu") {
                    openRuntimeInspector()
                }

                Button("clear terminal", systemImage: "eraser") {
                    controller.clear()
                }

                Divider()

                Button("restart vm (reclaim ram)", systemImage: Symbol.retry, role: .destructive) {
                    requestRestart()
                }
            }
        }
        .popover(isPresented: $showRuntimePopover) {
            TerminalRuntimePopover(
                model: model,
                onDismiss: { showRuntimePopover = false }
            )
            .frame(minWidth: 320, idealWidth: 380, minHeight: 420, idealHeight: 540)
            #if os(iOS)
            .presentationDetents([.medium, .large])
            #endif
        }
        .confirmationDialog(
            "restart linux vm?",
            isPresented: $confirmRestart,
            titleVisibility: .visible
        ) {
            Button("restart vm (reclaim ram)", role: .destructive) {
                Breadcrumbs.add("terminal.restart_vm")
                Task { _ = try? await store.restart(profile: model.settings.unkernelProfile) }
            }
            Button("cancel", role: .cancel) {}
        } message: {
            Text("open shells, active fx chats, and running mcp commands will be interrupted to reclaim memory.")
        }
        .task {
            await store.refreshInstalledImages()
        }
        .onAppear {
            consumeDesiredSection()
            trackActiveSection()
        }
        .onDisappear {
            Analytics.screen(model.selectedTab.rawValue)
            Breadcrumbs.add("terminal.disappear")
        }
        .onChange(of: store.desiredTerminalSection) { _, _ in
            consumeDesiredSection()
        }
        .onChange(of: compactPane) { _, next in
            guard !isRegularLayout else { return }
            trackSection(next.rawValue)
        }
        .onChange(of: primaryPane) { _, next in
            guard isRegularLayout else { return }
            trackSection(next.rawValue)
        }
        .onChange(of: inspectorPane) { _, next in
            guard isRegularLayout else { return }
            Breadcrumbs.add("terminal.section", ["section": .string(next.rawValue)])
        }
    }

    // MARK: - Slim 34 pt Status Strip

    private var statusStrip: some View {
        MediaGlassGroup(spacing: 8) {
            HStack(spacing: 8) {
                // VM state pill -> opens Runtime Inspector (or focuses runtime tab when inspector is open)
                Button {
                    openRuntimeInspector()
                } label: {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(vmStateColor)
                            .frame(width: 6, height: 6)
                        Text(vmStateLabel)
                            .font(CobaltType.badge)
                            .monospacedDigit()
                            .foregroundStyle(CobaltColor.text)
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 9)
                    .frame(height: 26)
                    .mediaGlassCapsule(
                        interactive: true,
                        tint: snap.state == .imageMissing ? CobaltColor.collection.opacity(0.24) : nil
                    )
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("terminal.hud.vmState")

                // Single MCP status pill -> one-tap pause/resume kill switch
                Button {
                    let nextPaused = !snap.mcpPaused
                    Breadcrumbs.add("terminal.mcp_pause", ["paused": .bool(nextPaused)])
                    Task { await store.setMCPPaused(nextPaused) }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: snap.mcpPaused ? "pause.fill" : "bolt.horizontal.fill")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(mcpPillColor)
                        Text(mcpPillLabel)
                            .font(CobaltType.badge)
                            .foregroundStyle(CobaltColor.text)
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 9)
                    .frame(height: 26)
                    .mediaGlassCapsule(
                        interactive: true,
                        tint: snap.mcpPaused ? CobaltColor.collection.opacity(0.28) : nil
                    )
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("terminal.hud.mcpStatus")

                Spacer(minLength: 4)

                if isScreenAwakeActive {
                    HStack(spacing: 4) {
                        Image(systemName: "sun.max.fill")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(CobaltColor.collection)
                        Text("awake")
                            .font(CobaltType.badge)
                            .foregroundStyle(CobaltColor.text)
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 8)
                    .frame(height: 26)
                    .mediaGlassCapsule(
                        interactive: false,
                        tint: CobaltColor.collection.opacity(0.18)
                    )
                    .accessibilityIdentifier("terminal.hud.awake")
                }
            }
            .padding(.horizontal, 12)
            .frame(height: 34)
        }
        .background(CobaltColor.bg)
    }

    // MARK: - Workspaces

    @ViewBuilder
    private var regularWorkspace: some View {
        if showInspector {
            DuoSplit(ratio: 0.62, axes: [.horizontal, .vertical], spacing: 0) {
                primaryPaneContent
            } secondary: {
                trailingInspectorPane
            }
        } else {
            primaryPaneContent
        }
    }

    @ViewBuilder
    private var primaryPaneContent: some View {
        switch primaryPane {
        case .chat:
            fxChatPane
        case .shell:
            shellPane
        }
    }

    private var trailingInspectorPane: some View {
        VStack(spacing: 0) {
            Picker("inspector", selection: $inspectorPane) {
                Text("activity").tag(InspectorPane.activity)
                Text("files").tag(InspectorPane.files)
                Text("runtime").tag(InspectorPane.runtime)
            }
            .pickerStyle(.segmented)
            .controlSize(.small)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)

            Divider().overlay(CobaltColor.hairline)

            switch inspectorPane {
            case .activity:
                TerminalActivityView(events: store.activities) {
                    Task { await store.clearActivityHistory() }
                }
            case .files:
                TerminalFilesView(store: store) { hostURL in
                    saveFileToLibrary(hostURL)
                }
            case .runtime:
                TerminalRuntimePopover(model: model)
            }
        }
        .background(CobaltColor.bg)
    }

    @ViewBuilder
    private var compactWorkspace: some View {
        switch compactPane {
        case .chat:
            fxChatPane
        case .shell:
            shellPane
        case .activity:
            TerminalActivityView(events: store.activities) {
                Task { await store.clearActivityHistory() }
            }
        case .files:
            TerminalFilesView(store: store) { hostURL in
                saveFileToLibrary(hostURL)
            }
        }
    }

    private var fxChatPane: some View {
        TerminalFxChatView(
            model: model,
            onOpenInShell: {
                switchToSection(.shell)
            },
            onOpenInFiles: {
                switchToSection(.files)
            }
        )
    }

    private var shellPane: some View {
        TerminalXtermPane(
            model: model,
            selectedSessionId: $selectedSessionId,
            fontSize: $fontSize,
            ctrlSticky: $ctrlSticky,
            controller: controller
        )
        #if os(iOS)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if selectedSessionId != nil {
                TerminalKeyBar(
                    ctrlSticky: $ctrlSticky,
                    onSendText: { text in
                        sendTextToActiveSession(text)
                    },
                    onSendControl: { sig in
                        sendControlToActiveSession(sig)
                    },
                    onClear: {
                        controller.clear()
                    },
                    onPaste: {
                        Task {
                            let items = await Pasteboard.contentsOffMain()
                            let pasted = items.compactMap { item -> String? in
                                if case let .text(str) = item { return str }
                                if case let .link(url) = item { return url.absoluteString }
                                return nil
                            }.joined(separator: "\n")
                            if !pasted.isEmpty {
                                sendTextToActiveSession(pasted)
                            }
                        }
                    },
                    onDismissKeyboard: {
                        ctrlSticky = false
                        controller.blur()
                    }
                )
            }
        }
        #endif
    }

    // MARK: - Helpers

    private enum TargetSection {
        case chat, shell, activity, files, runtime
    }

    private func switchToSection(_ target: TargetSection) {
        switch target {
        case .chat:
            compactPane = .chat
            primaryPane = .chat
        case .shell:
            compactPane = .shell
            primaryPane = .shell
        case .activity:
            compactPane = .activity
            inspectorPane = .activity
            if isRegularLayout && !showInspector { showInspector = true }
        case .files:
            compactPane = .files
            inspectorPane = .files
            if isRegularLayout && !showInspector { showInspector = true }
        case .runtime:
            if isRegularLayout {
                inspectorPane = .runtime
                if !showInspector { showInspector = true }
            } else {
                showRuntimePopover = true
            }
        }
    }

    private func consumeDesiredSection() {
        guard let raw = store.desiredTerminalSection?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !raw.isEmpty
        else { return }
        switch raw {
        case "chat", "fx", "acp":
            switchToSection(.chat)
        case "shell", "terminal", "pty":
            switchToSection(.shell)
        case "activity":
            switchToSection(.activity)
        case "files":
            switchToSection(.files)
        case "runtime":
            switchToSection(.runtime)
        default:
            break
        }
        store.desiredTerminalSection = nil
    }

    private func openRuntimeInspector() {
        if isRegularLayout && showInspector {
            inspectorPane = .runtime
        } else {
            showRuntimePopover = true
        }
    }

    private func requestRestart() {
        if hasActiveWork {
            confirmRestart = true
        } else {
            Breadcrumbs.add("terminal.restart_vm")
            Task { _ = try? await store.restart(profile: model.settings.unkernelProfile) }
        }
    }

    private func trackActiveSection() {
        trackSection(isRegularLayout ? primaryPane.rawValue : compactPane.rawValue)
    }

    private func trackSection(_ section: String) {
        Analytics.screen("terminal.\(section)")
        Breadcrumbs.add("terminal.section", ["section": .string(section)])
    }

    private func saveFileToLibrary(_ hostURL: URL) {
        _ = model.importFile(hostURL)
        shell.showStatus("queued for library")
    }

    private func sendTextToActiveSession(_ text: String) {
        if controller.webView != nil {
            controller.sendText(text)
        } else if let sid = selectedSessionId {
            Task { try? await store.writePTY(sessionId: sid, text: text) }
        }
    }

    private func sendControlToActiveSession(_ sig: String) {
        if controller.webView != nil {
            controller.sendControl(sig)
        } else if let sid = selectedSessionId {
            switch sig.uppercased() {
            case "CTRL+C", "SIGINT":
                Task { try? await store.signalPTY(sessionId: sid, signal: .sigint) }
            case "CTRL+D", "EOF":
                Task { try? await store.signalPTY(sessionId: sid, signal: .eof) }
            case "SIGTERM":
                Task { try? await store.signalPTY(sessionId: sid, signal: .sigterm) }
            default:
                break
            }
        }
    }

    private var vmStateLabel: String {
        switch snap.state {
        case .running, .warm:
            return snap.ramMB > 0 ? "warm · \(snap.ramMB)m" : "warm"
        case .imageMissing:
            return "setup needed"
        case .booting:
            return "booting"
        case .cold:
            return "cold"
        case .suspended:
            return "sleeping"
        case .throttled:
            return "throttled"
        case .crashed:
            return "crashed"
        case .unsupported:
            return "unsupported"
        }
    }

    private var vmStateColor: Color {
        switch snap.state {
        case .running, .warm: CobaltColor.success
        case .booting, .imageMissing: CobaltColor.collection
        case .crashed, .throttled, .unsupported: CobaltColor.errorText
        case .cold, .suspended: CobaltColor.caption
        }
    }

    private var mcpPillLabel: String {
        if snap.mcpPaused { return "mcp paused" }
        let localOn = store.localMcpStatus.running
        let relayOn = store.relaySnapshot.state == .connected
        switch (localOn, relayOn) {
        case (true, true): return "mcp · both"
        case (true, false): return "mcp · local"
        case (false, true): return "mcp · relay"
        case (false, false): return "mcp · off"
        }
    }

    private var mcpPillColor: Color {
        if snap.mcpPaused { return CobaltColor.collection }
        let active = store.localMcpStatus.running || store.relaySnapshot.state == .connected
        return active ? CobaltColor.collectionSet : CobaltColor.caption
    }
}

#if DEBUG
#Preview("terminal · compact") {
    PreviewHost(.happy) { model in
        NavigationStack { TerminalScreen(model: model) }
    }
}

#Preview("terminal · regular", traits: .fixedLayout(width: 900, height: 680)) {
    PreviewHost(.happy) { model in
        NavigationStack { TerminalScreen(model: model) }
    }
}
#endif
