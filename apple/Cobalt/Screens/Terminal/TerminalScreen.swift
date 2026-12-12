import CobaltKit
import SwiftUI

/// Interactive on-device Linux workspace powered by Unkernel (rich `fx acp` chat + live xterm.js shell).
///
/// Option A ("Unified Twitch Glass HUD"):
/// - Collapses stacked status + context pill bars into one native Liquid Glass toolbar pill on `.regular`
///   widths (`● model · 512m ▾`) and a single slim glass HUD strip on `.compact` widths.
/// - Fold- and keyboard-aware on iPhone Duo:
///   - Unfolded Portrait: 56/44 split when reading; auto-stows the trailing inspector when the keyboard opens
///     in Chat so the transcript + composer span full width.
///   - Tabletop (horizontal crease): splits output/transcript above the crease and composer/keybar below.
///   - Compact: single-pane `.principal` switcher (`chat | shell | activity | files`) with sheet Runtime Inspector.
struct TerminalScreen: View {
    let model: AppModel

    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.lifecycle) private var lifecycle
    @Environment(\.shell) private var shell
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var ctrlSticky = false
    @State private var showRuntimePopover = false
    @State private var showModelSwitcher = false
    @State private var showModelPicker = false
    @State private var showFxThreads = false
    @State private var confirmRestart = false
    @State private var controller = TerminalWebController()
    @State private var containerSize: CGSize = .zero
    @State private var hostSize: CGSize = .zero
    @State private var inspectorWidth: CGFloat = 0
    @State private var reservedRegions: DuoReservedRegions = .empty

    private var store: UnkernelStore { model.unkernel }
    private var snap: UnkernelSnapshot { store.snapshot }
    private var llmStatus: UnkernelLLMServerStatus { store.llmStatus }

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

    /// Pure-SwiftUI keyboard detection matching `TwitchStreamPage` (zero NotificationCenter observers).
    private var keyboardOpen: Bool {
        #if os(iOS)
        return hostSize.height > 0 && containerSize.height > 0 && (hostSize.height - containerSize.height) >= 120
        #else
        return false
        #endif
    }

    private var activeFoldAxis: Axis? {
        guard let div = reservedRegions.activeDivision else { return nil }
        return div.width > div.height ? .vertical : .horizontal
    }

    private var isTabletopFold: Bool {
        activeFoldAxis == .vertical
    }

    /// True when the unified model + VM HUD pill fits cleanly inside the native `.principal` toolbar
    /// without needing a secondary strip below the navigation bar.
    private var showsInlineToolbarHUD: Bool {
        #if os(macOS)
        return true
        #else
        let resolvedWidth = containerSize.width > 0 ? containerSize.width : hostSize.width
        return isRegularLayout && resolvedWidth >= 500
        #endif
    }

    /// On Duo portrait unfolded (`< 820 pt`), auto-stow the right inspector while the keyboard is open in Chat
    /// so the user gets full-width reading and typing room without losing the 1-tap sidebar toggle.
    private var autoStowsInspectorForKeyboard: Bool {
        #if os(iOS)
        return keyboardOpen
            && containerSize.width > 0
            && containerSize.width < 820
            && store.terminalPrimaryPane == .chat
            && !isTabletopFold
        #else
        return false
        #endif
    }

    private var showsInspectorColumn: Bool {
        store.showTerminalInspector && !autoStowsInspectorForKeyboard && !isTabletopFold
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
            if !showsInlineToolbarHUD {
                compactUnifiedHUDStrip
                Divider().overlay(CobaltColor.hairline)
            }

            if isRegularLayout {
                regularWorkspace
            } else {
                compactWorkspace
            }
        }
        .background(CobaltColor.bg)
        .background {
            // Keyboard-ignored full host size probe (matches TwitchStreamPage pure-SwiftUI keyboard detection).
            Color.clear
                .ignoresSafeArea(.keyboard)
                .onGeometryChange(for: CGSize.self) { $0.size } action: { size in
                    if abs(size.width - hostSize.width) > 1 || abs(size.height - hostSize.height) > 1 {
                        hostSize = size
                    }
                }
        }
        .background {
            GeometryReader { proxy in
                let regions = DuoReservedRegions.readCompat(from: proxy)
                Color.clear
                    .onChange(of: regions, initial: true) { _, next in
                        if next != reservedRegions {
                            reservedRegions = next
                        }
                    }
            }
        }
        .onGeometryChange(for: CGSize.self) { $0.size } action: { size in
            if abs(size.width - containerSize.width) > 1 || abs(size.height - containerSize.height) > 1 {
                containerSize = size
            }
        }
        .animation(reduceMotion ? nil : Motion.card, value: autoStowsInspectorForKeyboard)
        .navigationTitle("terminal")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .tabBar)
        #endif
        .duoToolbarCompression(.prefersToolbarItems)
        .toolbar {
            ToolbarItem(placement: .principal) {
                if isRegularLayout {
                    HStack(spacing: 8) {
                        Picker("workspace", selection: primaryPaneBinding) {
                            Text("fx agent").tag(TerminalPrimaryPane.chat)
                            Text("shell").tag(TerminalPrimaryPane.shell)
                        }
                        .pickerStyle(.segmented)
                        .controlSize(.small)
                        .frame(maxWidth: 164)
                        .accessibilityIdentifier("terminal.mode.primary")

                        if showsInlineToolbarHUD {
                            unifiedToolbarHUDPill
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
                                    .glassEffect(.regular.tint(thermalPill.color.opacity(0.18)).interactive(), in: .capsule)
                                }
                                .buttonStyle(.plain)
                                .accessibilityIdentifier("terminal.hud.thermal")
                            }
                        }
                    }
                } else {
                    Picker("mode", selection: compactPaneBinding) {
                        Text("fx").tag(TerminalCompactPane.chat)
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
                if store.terminalPrimaryPane == .chat || (!isRegularLayout && store.terminalCompactPane == .chat) {
                    Button(
                        store.acp.threads.isEmpty ? "fx threads" : "fx threads (\(store.acp.threads.count))",
                        systemImage: Symbol.chat
                    ) {
                        showFxThreads = true
                    }

                    Button("new fx thread", systemImage: Symbol.chatNew) {
                        Task { await startNewFxThread() }
                    }
                    .disabled(store.acp.snapshot.isActive)

                    Button("switch local model", systemImage: "sparkles") {
                        showModelSwitcher = true
                    }

                    Divider()
                }

                Button(
                    snap.mcpPaused ? "resume mcp tools" : "pause mcp tools",
                    systemImage: snap.mcpPaused ? "play.fill" : "pause.fill"
                ) {
                    let nextPaused = !snap.mcpPaused
                    Breadcrumbs.add("terminal.mcp_pause", ["paused": .bool(nextPaused)])
                    Task { await store.setMCPPaused(nextPaused) }
                }

                if llmStatus.mlxStatus.loadedInMemory {
                    Button("unload local weights", systemImage: "eject.fill") {
                        Task {
                            await model.localModels.evictLoadedWeights()
                            await store.refreshLLMStatus()
                        }
                    }
                }

                Button("runtime inspector", systemImage: "cpu") {
                    openRuntimeInspector()
                }

                Divider()

                Button("smaller text (\(max(10, store.terminalFontSize - 1))pt)", systemImage: "textformat.size.smaller") {
                    store.terminalFontSize = max(10, store.terminalFontSize - 1)
                }
                .disabled(store.terminalFontSize <= 10)

                Button("larger text (\(min(18, store.terminalFontSize + 1))pt)", systemImage: "textformat.size.larger") {
                    store.terminalFontSize = min(18, store.terminalFontSize + 1)
                }
                .disabled(store.terminalFontSize >= 18)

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
        .sheet(isPresented: $showModelPicker) {
            LocalModelPickerView(model: model)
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

    // MARK: - Option A Unified Liquid Glass HUD Pill (Toolbar)

    private var unifiedToolbarHUDPill: some View {
        let preset = model.settings.unkernelLLMPreset
        let modelTitle = TerminalLLMStatusFormatter.toolbarBadge(preset: preset, status: llmStatus)
        let liveBadge = TerminalLLMStatusFormatter.livePhaseBadge(status: llmStatus)
        let dotColor = hudIndicatorColor(preset: preset)

        return Button(action: {
            showModelSwitcher = true
        }) {
            HStack(spacing: 5) {
                Circle()
                    .fill(dotColor)
                    .frame(width: 6, height: 6)

                Text(modelTitle)
                    .font(CobaltType.badge)
                    .foregroundStyle(CobaltColor.text)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: 132, alignment: .leading)

                Text("·")
                    .font(CobaltType.badge)
                    .foregroundStyle(CobaltColor.caption.opacity(0.6))

                if let liveBadge {
                    Text(liveBadge)
                        .font(CobaltType.badge)
                        .monospacedDigit()
                        .foregroundStyle(
                            TerminalLLMStatusFormatter.hasError(status: llmStatus)
                                ? CobaltColor.errorText
                                : CobaltColor.collection
                        )
                        .lineLimit(1)
                } else {
                    Text(vmCompactMetric)
                        .font(CobaltType.badge)
                        .monospacedDigit()
                        .foregroundStyle(CobaltColor.caption)
                        .lineLimit(1)
                }

                if isScreenAwakeActive {
                    Image(systemName: "sun.max.fill")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(CobaltColor.collection)
                        .accessibilityLabel("screen awake")
                }

                Image(systemName: "chevron.down")
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(CobaltColor.caption)
            }
            .padding(.horizontal, 10)
            .frame(height: 28)
            .glassEffect(.regular.interactive(), in: .capsule)
        }
        .buttonStyle(.plain)
        .popover(isPresented: $showModelSwitcher) {
            LocalModelQuickSwitcherPopover(
                model: model,
                onManageModels: { showModelPicker = true },
                onOpenRuntime: { openRuntimeInspector() },
                onConfigureCloud: { shell.openSettings() },
                onDismiss: { showModelSwitcher = false }
            )
            .presentationCompactAdaptation(.popover)
        }
        .accessibilityIdentifier("terminal.fx.llmBadge")
    }

    // MARK: - Single Slim HUD Strip (Compact iPhone / Narrow Windows Only)

    private var compactUnifiedHUDStrip: some View {
        let preset = model.settings.unkernelLLMPreset
        let modelTitle = TerminalLLMStatusFormatter.toolbarBadge(preset: preset, status: llmStatus)
        let dotColor = hudIndicatorColor(preset: preset)

        return HStack(spacing: 6) {
            // Model + live status switcher pill (native regular Liquid Glass — crisp in Light & Dark)
            Button {
                showModelSwitcher = true
            } label: {
                HStack(spacing: 5) {
                    Circle()
                        .fill(dotColor)
                        .frame(width: 6, height: 6)
                    Text(modelTitle)
                        .font(CobaltType.badge)
                        .foregroundStyle(CobaltColor.text)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 8, weight: .semibold))
                        .foregroundStyle(CobaltColor.caption)
                }
                .padding(.horizontal, 9)
                .frame(height: 26)
                .glassEffect(.regular.interactive(), in: .capsule)
            }
            .buttonStyle(.plain)
            .popover(isPresented: $showModelSwitcher) {
                LocalModelQuickSwitcherPopover(
                    model: model,
                    onManageModels: { showModelPicker = true },
                    onOpenRuntime: { openRuntimeInspector() },
                    onDismiss: { showModelSwitcher = false }
                )
                .presentationCompactAdaptation(.popover)
            }
            .accessibilityIdentifier("terminal.fx.llmBadge")

            Spacer(minLength: 4)

            // Compact VM pill -> Runtime Inspector
            Button {
                openRuntimeInspector()
            } label: {
                HStack(spacing: 5) {
                    Circle()
                        .fill(vmStateColor)
                        .frame(width: 6, height: 6)
                    Text(vmCompactMetric)
                        .font(CobaltType.badge)
                        .monospacedDigit()
                        .foregroundStyle(CobaltColor.text)
                        .lineLimit(1)
                }
                .padding(.horizontal, 9)
                .frame(height: 26)
                .glassEffect(.regular.interactive(), in: .capsule)
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("terminal.hud.vmState")

            // Compact MCP kill-switch pill
            Button {
                let nextPaused = !snap.mcpPaused
                Breadcrumbs.add("terminal.mcp_pause", ["paused": .bool(nextPaused)])
                Task { await store.setMCPPaused(nextPaused) }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: snap.mcpPaused ? "pause.fill" : "bolt.horizontal.fill")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(mcpPillColor)
                    Text(mcpCompactLabel)
                        .font(CobaltType.badge)
                        .foregroundStyle(CobaltColor.text)
                        .lineLimit(1)
                }
                .padding(.horizontal, 8)
                .frame(height: 26)
                .glassEffect(.regular.interactive(), in: .capsule)
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("terminal.hud.mcpStatus")
        }
        .padding(.horizontal, 12)
        .frame(height: 36)
        .background(CobaltColor.bg)
    }

    // MARK: - Workspaces

    @ViewBuilder
    private var regularWorkspace: some View {
        if showsInspectorColumn {
            let splitRatio: CGFloat = (containerSize.width > 0 && containerSize.width < 820) ? 0.56 : 0.62
            DuoSplit(ratio: splitRatio, axes: [.horizontal, .vertical], spacing: 0) {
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
        let useShortTabs = inspectorWidth > 0 && inspectorWidth < 310

        return VStack(spacing: 0) {
            Picker("inspector", selection: inspectorPaneBinding) {
                Text(useShortTabs ? "log" : "activity").tag(TerminalInspectorPane.activity)
                Text("files").tag(TerminalInspectorPane.files)
                Text(useShortTabs ? "vm" : "runtime").tag(TerminalInspectorPane.runtime)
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
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width in
            if abs(width - inspectorWidth) > 1 {
                inspectorWidth = width
            }
        }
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
            isTabletopFold: isTabletopFold,
            showThreadsSheet: $showFxThreads,
            onOpenInShell: {
                switchToSection(.shell)
            },
            onOpenInFiles: {
                switchToSection(.files)
            },
            onOpenRuntime: {
                openRuntimeInspector()
            },
            onSwitchModel: {
                showModelSwitcher = true
            }
        )
    }

    @ViewBuilder
    private var shellPane: some View {
        if isTabletopFold {
            // Half-Closed Tabletop: live xterm above the crease, touch key bar + quick controls below the crease.
            DuoSplit(ratio: 0.56, axes: .vertical, spacing: 0) {
                TerminalXtermPane(
                    model: model,
                    selectedSessionId: selectedSessionIdBinding,
                    fontSize: fontSizeBinding,
                    ctrlSticky: $ctrlSticky,
                    controller: controller
                )
            } secondary: {
                VStack(spacing: 8) {
                    Spacer(minLength: 0)
                    #if os(iOS)
                    if store.selectedPTYSessionId != nil {
                        TerminalKeyBar(
                            ctrlSticky: $ctrlSticky,
                            onSendText: { sendTextToActiveSession($0) },
                            onSendControl: { sendControlToActiveSession($0) },
                            onClear: { controller.clear() },
                            onPaste: pasteIntoActiveSession,
                            onDismissKeyboard: {
                                ctrlSticky = false
                                controller.blur()
                            }
                        )
                    }
                    #endif
                }
                .padding(.bottom, 8)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(CobaltColor.surface)
            }
        } else {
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
                        onPaste: pasteIntoActiveSession,
                        onDismissKeyboard: {
                            ctrlSticky = false
                            controller.blur()
                        }
                    )
                }
            }
            #endif
        }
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
            if isRegularLayout && showsInspectorColumn {
                store.terminalInspectorPane = .runtime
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
        if isRegularLayout && showsInspectorColumn {
            store.terminalInspectorPane = .runtime
        } else {
            showRuntimePopover = true
        }
    }

    private func startNewFxThread() async {
        let preset = model.settings.unkernelLLMPreset
        let badge = TerminalLLMStatusFormatter.toolbarBadge(preset: preset, status: llmStatus)
        store.acp.updateModelContext(preset: preset, modelLabel: badge)
        _ = await store.acp.createNewThread(cwd: "/mnt/io")
        await store.clearLLMError()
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

    private func pasteIntoActiveSession() {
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

    private func hudIndicatorColor(preset: UnkernelLLMProviderPreset) -> Color {
        if TerminalLLMStatusFormatter.hasError(status: llmStatus) || snap.state == .crashed || snap.state == .throttled {
            return CobaltColor.errorText
        }
        if llmStatus.turnTelemetry.phase.isInFlight || snap.state == .booting || snap.state == .imageMissing {
            return CobaltColor.collection
        }
        let llmReady = TerminalLLMStatusFormatter.isReady(preset: preset, status: llmStatus)
        guard llmReady && snap.state.isReady else { return CobaltColor.collection }
        return ChatIdentityPalette.brainTint(for: preset)
    }

    private var vmCompactMetric: String {
        switch snap.state {
        case .running, .warm:
            return snap.ramMB > 0 ? "\(snap.ramMB)m" : "warm"
        case .imageMissing:
            return "setup"
        case .booting:
            return "boot…"
        case .cold:
            return "cold"
        case .suspended:
            return "sleep"
        case .throttled:
            return "throttled"
        case .crashed:
            return "crashed"
        case .unsupported:
            return "n/a"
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

    private var mcpCompactLabel: String {
        if snap.mcpPaused { return "paused" }
        let localOn = store.localMcpStatus.running
        let relayOn = store.relaySnapshot.state == .connected
        switch (localOn, relayOn) {
        case (true, true): return "mcp+"
        case (true, false): return "mcp"
        case (false, true): return "relay"
        case (false, false): return "mcp off"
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
