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

    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.lifecycle) private var lifecycle
    @Environment(\.shell) private var shell
    @State private var ctrlSticky = false
    @State private var showRuntimePopover = false
    @State private var confirmRestart = false
    @State private var controller = TerminalWebController()

    private var store: UnkernelStore { model.unkernel }
    private var snap: UnkernelSnapshot { store.snapshot }

    private var primaryPaneBinding: Binding<TerminalPrimaryPane> {
        Binding(
            get: { store.terminalPrimaryPane },
            set: { next in
                store.terminalPrimaryPane = next
                store.terminalCompactPane = next == .chat ? .chat : .shell
            }
        )
    }

    private var compactPaneBinding: Binding<TerminalCompactPane> {
        Binding(
            get: { store.terminalCompactPane },
            set: { next in
                store.terminalCompactPane = next
                if next == .chat {
                    store.terminalPrimaryPane = .chat
                } else if next == .shell {
                    store.terminalPrimaryPane = .shell
                }
            }
        )
    }

    private var inspectorPaneBinding: Binding<TerminalInspectorPane> {
        Binding(
            get: { store.terminalInspectorPane },
            set: { store.terminalInspectorPane = $0 }
        )
    }

    private var selectedSessionIdBinding: Binding<String?> {
        Binding(
            get: { store.selectedPTYSessionId },
            set: { store.selectedPTYSessionId = $0 }
        )
    }

    private var fontSizeBinding: Binding<Int> {
        Binding(
            get: { store.terminalFontSize },
            set: { store.terminalFontSize = $0 }
        )
    }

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
                    Picker("workspace", selection: primaryPaneBinding) {
                        Text("chat").tag(TerminalPrimaryPane.chat)
                        Text("shell").tag(TerminalPrimaryPane.shell)
                    }
                    .pickerStyle(.segmented)
                    .controlSize(.small)
                    .frame(maxWidth: 164)
                    .accessibilityIdentifier("terminal.mode.primary")
                } else {
                    Picker("mode", selection: compactPaneBinding) {
                        Text("chat").tag(TerminalCompactPane.chat)
                        Text("shell").tag(TerminalCompactPane.shell)
                        Text("activity").tag(TerminalCompactPane.activity)
                        Text("files").tag(TerminalCompactPane.files)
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
                        title: store.showTerminalInspector ? "hide inspector" : "show inspector",
                        systemImage: Symbol.inspector
                    ) {
                        withAnimation(Motion.card) {
                            store.showTerminalInspector.toggle()
                        }
                    }
                    .accessibilityIdentifier("terminal.inspector.toggle")
                }
                .duoVisibilityPriority(.high)
            }

            DuoOverflowToolbarMenu("more") {
                Button("smaller text (\(max(10, store.terminalFontSize - 1))pt)", systemImage: "textformat.size.smaller") {
                    store.terminalFontSize = max(10, store.terminalFontSize - 1)
                }
                .disabled(store.terminalFontSize <= 10)

                Button("larger text (\(min(18, store.terminalFontSize + 1))pt)", systemImage: "textformat.size.larger") {
                    store.terminalFontSize = min(18, store.terminalFontSize + 1)
                }
                .disabled(store.terminalFontSize >= 18)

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
                Task {
                    _ = try? await store.restart(
                        profile: model.settings.unkernelProfile,
                        memoryCapMB: model.settings.effectiveUnkernelMemoryCapMB
                    )
                }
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
            if model.selectedTab != .terminal {
                store.lastTrackedTerminalSection = nil
                Analytics.screen(model.selectedTab.rawValue)
            }
            Breadcrumbs.add("terminal.disappear")
        }
        .onChange(of: store.desiredTerminalSection) { _, _ in
            consumeDesiredSection()
        }
        .onChange(of: store.terminalCompactPane) { _, next in
            guard !isRegularLayout else { return }
            trackSection(next.rawValue)
        }
        .onChange(of: store.terminalPrimaryPane) { _, next in
            guard isRegularLayout else { return }
            trackSection(next.rawValue)
        }
        .onChange(of: store.terminalInspectorPane) { _, next in
            guard isRegularLayout else { return }
            let key = "\(store.terminalPrimaryPane.rawValue):\(next.rawValue)"
            guard store.lastTrackedTerminalSection != key else { return }
            store.lastTrackedTerminalSection = key
            Breadcrumbs.add("terminal.section", [
                "section": .string(store.terminalPrimaryPane.rawValue),
                "inspector": .string(next.rawValue),
            ])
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

                if let thermalPill = statusThermalPill {
                    Button {
                        openRuntimeInspector()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: thermalPill.symbol)
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(thermalPill.color)
                            Text(thermalPill.label)
                                .font(CobaltType.badge)
                                .foregroundStyle(CobaltColor.text)
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 8)
                        .frame(height: 26)
                        .mediaGlassCapsule(
                            interactive: true,
                            tint: thermalPill.color.opacity(0.22)
                        )
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("terminal.hud.thermal")
                }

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
        if store.showTerminalInspector {
            DuoSplit(ratio: 0.57, axes: [.horizontal, .vertical], spacing: 0) {
                primaryPaneContent
                    .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
            } secondary: {
                trailingInspectorPane
                    .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
                    .clipped()
            }
        } else {
            primaryPaneContent
        }
    }

    @ViewBuilder
    private var primaryPaneContent: some View {
        switch store.terminalPrimaryPane {
        case .chat:
            fxChatPane
        case .shell:
            shellPane
        }
    }

    private var trailingInspectorPane: some View {
        VStack(spacing: 0) {
            Picker("inspector", selection: inspectorPaneBinding) {
                Text("activity").tag(TerminalInspectorPane.activity)
                Text("files").tag(TerminalInspectorPane.files)
                Text("runtime").tag(TerminalInspectorPane.runtime)
            }
            .pickerStyle(.segmented)
            .controlSize(.small)
            .frame(minWidth: 0, maxWidth: .infinity)
            .padding(.horizontal, 10)
            .padding(.vertical, 8)

            Divider().overlay(CobaltColor.hairline)

            switch store.terminalInspectorPane {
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
        .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
        .background(CobaltColor.bg)
    }

    @ViewBuilder
    private var compactWorkspace: some View {
        switch store.terminalCompactPane {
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
            selectedSessionId: selectedSessionIdBinding,
            fontSize: fontSizeBinding,
            ctrlSticky: $ctrlSticky,
            controller: controller
        )
        #if os(iOS)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if store.selectedPTYSessionId != nil {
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
            store.terminalCompactPane = .chat
            store.terminalPrimaryPane = .chat
        case .shell:
            store.terminalCompactPane = .shell
            store.terminalPrimaryPane = .shell
        case .activity:
            store.terminalCompactPane = .activity
            store.terminalInspectorPane = .activity
            if isRegularLayout && !store.showTerminalInspector { store.showTerminalInspector = true }
        case .files:
            store.terminalCompactPane = .files
            store.terminalInspectorPane = .files
            if isRegularLayout && !store.showTerminalInspector { store.showTerminalInspector = true }
        case .runtime:
            if isRegularLayout {
                store.terminalInspectorPane = .runtime
                if !store.showTerminalInspector { store.showTerminalInspector = true }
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
        if isRegularLayout && store.showTerminalInspector {
            store.terminalInspectorPane = .runtime
        } else {
            showRuntimePopover = true
        }
    }

    private func requestRestart() {
        if hasActiveWork {
            confirmRestart = true
        } else {
            Breadcrumbs.add("terminal.restart_vm")
            Task {
                _ = try? await store.restart(
                    profile: model.settings.unkernelProfile,
                    memoryCapMB: model.settings.effectiveUnkernelMemoryCapMB
                )
            }
        }
    }

    private func trackActiveSection() {
        trackSection(isRegularLayout ? store.terminalPrimaryPane.rawValue : store.terminalCompactPane.rawValue)
    }

    private func trackSection(_ section: String) {
        let key = isRegularLayout ? "\(section):\(store.terminalInspectorPane.rawValue)" : section
        guard store.lastTrackedTerminalSection != key else { return }
        store.lastTrackedTerminalSection = key
        Analytics.screen("terminal.\(section)")
        if isRegularLayout {
            Breadcrumbs.add("terminal.section", [
                "section": .string(section),
                "inspector": .string(store.terminalInspectorPane.rawValue),
            ])
        } else {
            Breadcrumbs.add("terminal.section", ["section": .string(section)])
        }
    }

    @discardableResult
    private func saveFileToLibrary(_ hostURL: URL) -> Bool {
        let queued = model.importFile(hostURL) != nil
        if queued {
            shell.showStatus("queued for library")
        }
        return queued
    }

    private func sendTextToActiveSession(_ text: String) {
        if controller.webView != nil {
            controller.sendText(text)
        } else if let sid = store.selectedPTYSessionId {
            Task { try? await store.writePTY(sessionId: sid, text: text) }
        }
    }

    private func sendControlToActiveSession(_ sig: String) {
        if controller.webView != nil {
            controller.sendControl(sig)
        } else if let sid = store.selectedPTYSessionId {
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

    private var statusThermalPill: (label: String, symbol: String, color: Color)? {
        if lifecycle.memoryPressure {
            return ("tight ram", "memorychip", CobaltColor.errorText)
        }
        switch lifecycle.thermal {
        case .critical:
            return ("hot", "thermometer.high", CobaltColor.errorText)
        case .serious:
            return ("warm", "thermometer.medium", CobaltColor.collection)
        case .fair:
            return lifecycle.isLowPowerMode ? ("low pwr", "battery.25", CobaltColor.collection) : nil
        case .nominal:
            return lifecycle.isLowPowerMode ? ("low pwr", "battery.25", CobaltColor.collection) : nil
        @unknown default:
            return nil
        }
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
