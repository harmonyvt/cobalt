import CobaltKit
import SwiftUI

// MARK: - Option A Unified Chat Hub: 2-Axis Runtime × Brain Identity Chrome

/// Filter segments inside the Unified Chat Hub (`ChatScreen`).
enum ChatHubFilter: String, CaseIterable, Identifiable {
    case all
    case cloud
    case local

    var id: String { rawValue }

    var title: String {
        switch self {
        case .all: "all"
        case .cloud: "cloud"
        case .local: "local"
        }
    }

    var symbol: String? {
        switch self {
        case .all: nil
        case .cloud: "cloud.fill"
        case .local: Symbol.PhoneNav.terminal
        }
    }
}

/// Shared 2-axis semantic color palette separating Execution Runtime from Model/Brain host:
/// - Axis 1 (Runtime): Cloud Library (`CobaltColor.linkBlue`) vs Local Linux VM (`CobaltColor.success`).
/// - Axis 2 (Brain inside Local `fx`): On-Device AFM/MLX (`success`), Mac LAN (`collection`), BYOK Cloud (`collectionSet`).
enum ChatIdentityPalette {
    static var cloudRuntime: Color { CobaltColor.linkBlue }
    static var localRuntime: Color { CobaltColor.success }

    static func brainTint(for preset: UnkernelLLMProviderPreset, hasError: Bool = false) -> Color {
        if hasError { return CobaltColor.errorText }
        switch TerminalLLMStatusFormatter.brainKind(for: preset) {
        case .onDevice: return CobaltColor.success
        case .macLan: return CobaltColor.collection
        case .byokCloud: return CobaltColor.collectionSet
        }
    }

    static func cloudModelLabel(from info: CloudChatInfo?) -> String {
        info?.shortModelLabel ?? "claude"
    }
}

/// Slim tinted identity bar anchored at the top of `ChatThreadScreen` so Cloud Library threads
/// unmistakably announce both their runtime (`cloud library`) and server model (`haiku 5.5`).
struct CloudChatIdentityBanner: View {
    let chatInfo: CloudChatInfo?

    private var modelLabel: String {
        ChatIdentityPalette.cloudModelLabel(from: chatInfo)
    }

    var body: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "cloud.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(ChatIdentityPalette.cloudRuntime)
                Text("cloud library · capystore server")
                    .font(CobaltType.badge)
                    .foregroundStyle(ChatIdentityPalette.cloudRuntime)
                    .lineLimit(1)
            }

            Spacer(minLength: 6)

            Text(modelLabel)
                .font(CobaltType.badge)
                .foregroundStyle(ChatIdentityPalette.cloudRuntime)
                .lineLimit(1)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(ChatIdentityPalette.cloudRuntime.opacity(0.14), in: Capsule())
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(
            ChatIdentityPalette.cloudRuntime.opacity(0.10),
            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(ChatIdentityPalette.cloudRuntime.opacity(0.28), lineWidth: 0.75)
        )
        .padding(.horizontal, 14)
        .padding(.top, 6)
        .padding(.bottom, 4)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("cloud library chat on capystore server using \(modelLabel)")
        .accessibilityIdentifier("chat.thread.cloudBanner")
    }
}

/// Slim 2-axis identity bar anchored at the top of `LocalFxChatScreen`:
/// - Left: Local Alpine Linux VM runtime badge (`CobaltColor.success`)
/// - Right: 1-tap Brain Switcher pill colored by model host (On-Device / Mac LAN / BYOK Cloud)
struct LocalFxIdentityBanner: View {
    let model: AppModel
    @Binding var showModelSwitcher: Bool
    let onManageModels: () -> Void
    let onOpenRuntime: () -> Void
    let onConfigureCloud: () -> Void

    private var store: UnkernelStore { model.unkernel }
    private var llmStatus: UnkernelLLMServerStatus { store.llmStatus }
    private var preset: UnkernelLLMProviderPreset { model.settings.unkernelLLMPreset }

    private var hasError: Bool {
        TerminalLLMStatusFormatter.hasError(status: llmStatus)
    }

    private var brainTint: Color {
        ChatIdentityPalette.brainTint(for: preset, hasError: hasError)
    }

    private var brainLabel: String {
        TerminalLLMStatusFormatter.livePhaseBadge(status: llmStatus)
            ?? TerminalLLMStatusFormatter.toolbarBadge(preset: preset, status: llmStatus)
    }

    var body: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: Symbol.PhoneNav.terminal)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(ChatIdentityPalette.localRuntime)
                Text("local linux vm · /mnt/io")
                    .font(CobaltType.badge)
                    .foregroundStyle(ChatIdentityPalette.localRuntime)
                    .lineLimit(1)
            }

            Spacer(minLength: 6)

            Button {
                showModelSwitcher = true
            } label: {
                HStack(spacing: 5) {
                    Circle()
                        .fill(brainTint)
                        .frame(width: 6, height: 6)
                    Text(brainLabel)
                        .font(CobaltType.badge)
                        .foregroundStyle(brainTint)
                        .lineLimit(1)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 8, weight: .semibold))
                        .foregroundStyle(brainTint.opacity(0.8))
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(brainTint.opacity(0.14), in: Capsule())
                .overlay(
                    Capsule()
                        .strokeBorder(brainTint.opacity(0.32), lineWidth: 0.75)
                )
            }
            .buttonStyle(.plain)
            .popover(isPresented: $showModelSwitcher) {
                LocalModelQuickSwitcherPopover(
                    model: model,
                    onManageModels: onManageModels,
                    onOpenRuntime: onOpenRuntime,
                    onConfigureCloud: onConfigureCloud,
                    onDismiss: { showModelSwitcher = false }
                )
                .presentationCompactAdaptation(.popover)
            }
            .accessibilityLabel("switch model for local fx, current \(brainLabel)")
            .accessibilityIdentifier("chat.localFx.brainSwitcher")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(
            ChatIdentityPalette.localRuntime.opacity(0.10),
            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(ChatIdentityPalette.localRuntime.opacity(0.28), lineWidth: 0.75)
        )
        .padding(.horizontal, 14)
        .padding(.top, 6)
        .padding(.bottom, 4)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat.localFx.banner")
    }
}

/// Option A in-place Local Linux `fx` conversation screen pushed directly onto the Chat tab's `NavigationStack`,
/// keeping Cloud Library Chat and Local Linux `fx` unified under one hub without tab teleporting.
struct LocalFxChatScreen: View {
    let model: AppModel
    let tier: Tier

    @Environment(\.shell) private var shell
    @State private var showModelSwitcher = false
    @State private var showModelPicker = false
    @State private var showRuntimePopover = false
    @State private var showFxThreads = false

    private var store: UnkernelStore { model.unkernel }
    private var llmStatus: UnkernelLLMServerStatus { store.llmStatus }
    private var acpSnap: UnkernelACPSnapshot { store.acp.snapshot }

    private func openTerminal(section: String) {
        Breadcrumbs.add("unkernel.entry", ["from": .string("chat_hub_\(section)")])
        store.desiredTerminalSection = section
        model.selectedTab = .terminal
    }

    var body: some View {
        TerminalFxChatView(
            model: model,
            showThreadsSheet: $showFxThreads,
            onOpenInShell: { openTerminal(section: "shell") },
            onOpenInFiles: { openTerminal(section: "files") },
            onOpenRuntime: { showRuntimePopover = true },
            onSwitchModel: { showModelSwitcher = true }
        )
        .safeAreaInset(edge: .top, spacing: 0) {
            LocalFxIdentityBanner(
                model: model,
                showModelSwitcher: $showModelSwitcher,
                onManageModels: { showModelPicker = true },
                onOpenRuntime: { showRuntimePopover = true },
                onConfigureCloud: { shell.openSettings() }
            )
            .frame(maxWidth: 760)
            .frame(maxWidth: .infinity)
            .background(CobaltColor.bg)
        }
        .navigationTitle(store.acp.activeThread?.displayTitle ?? "local fx")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(tier == .compact ? .hidden : .automatic, for: .tabBar)
        #endif
        .duoToolbarCompression(.prefersToolbarItems)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                DuoToolbarButton(title: "threads", systemImage: "bubble.left.and.bubble.right") {
                    showFxThreads = true
                }
                .help("local fx threads")
                .accessibilityIdentifier("chat.localFx.threads")
            }
            .duoVisibilityPriority(.high)

            ToolbarItem(placement: .primaryAction) {
                DuoToolbarButton(title: "shell", systemImage: Symbol.PhoneNav.terminal) {
                    openTerminal(section: "shell")
                }
                .help("open linux shell in terminal")
                .accessibilityIdentifier("chat.localFx.openShell")
            }
            .duoVisibilityPriority(.automatic)

            DuoOverflowToolbarMenu("more") {
                Button("new fx thread", systemImage: Symbol.chatNew) {
                    Task { await store.acp.createNewThread() }
                }
                .disabled(acpSnap.isActive)

                Button("fx threads", systemImage: "bubble.left.and.bubble.right") {
                    showFxThreads = true
                }

                Button("reset current thread", systemImage: Symbol.reset) {
                    Task { _ = try? await store.acp.resetSession() }
                }
                .disabled(acpSnap.isActive || (acpSnap.messages.isEmpty && acpSnap.state == .idle))

                Button("switch model", systemImage: "sparkles") {
                    showModelSwitcher = true
                }

                Button("runtime inspector", systemImage: "cpu") {
                    showRuntimePopover = true
                }

                Divider()

                Button("open linux shell", systemImage: Symbol.PhoneNav.terminal) {
                    openTerminal(section: "shell")
                }

                Button("open /mnt/io files", systemImage: "folder") {
                    openTerminal(section: "files")
                }

                if llmStatus.mlxStatus.loadedInMemory {
                    Divider()
                    Button("unload local weights", systemImage: "eject.fill") {
                        Task {
                            await model.localModels.evictLoadedWeights()
                            await store.refreshLLMStatus()
                        }
                    }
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
        .onAppear {
            Breadcrumbs.add("unkernel.entry", ["from": .string("chat_hub_fx_inplace")])
        }
    }
}
