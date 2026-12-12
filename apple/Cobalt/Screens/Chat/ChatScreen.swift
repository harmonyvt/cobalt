import CobaltKit
import SwiftUI

// The chat tab (APP-API-CONTRACT section 27): the threads with Claude about the library, newest first, each with its title,
// the start of the last message and when it changed. "new chat" makes an empty thread and opens it; a row opens its thread
// (a push on the tab's own stack, `ChatThreadScreen`, on every device: the conversation is never the screen pane;
// apple/CONTRACT-PANE.md section 5); swipe or the context menu rename and delete (delete asks first). The list is
// `model.chat` (a refresh on appear and a pull keep it honest). What the AI made opens in the pane from the thread.

struct ChatScreen: View {
    let model: AppModel
    let tier: Tier

    @Environment(\.shell) private var shell
    @Environment(\.lifecycle) private var lifecycle
    #if os(iOS)
    @Environment(\.phoneHeaderOwnsActivity) private var phoneHeaderOwnsActivity
    #endif
    @State private var controller: ChatController
    @State private var filter: ChatHubFilter = .all
    @State private var showingLocalFx = false

    init(model: AppModel, tier: Tier) {
        self.model = model
        self.tier = tier
        _controller = State(initialValue: ChatController(model: model))
    }

    private var store: ChatStore { model.chat }
    private var canOpenLocalFx: Bool { model.unkernel.snapshot.isSupported || model.isPreview }
    private var cloudModelBadge: String { ChatIdentityPalette.cloudModelLabel(from: model.capabilities.chatInfo) }

    /// Option A Unified Chat Hub: opens Local Linux `fx` in-place on the Chat stack without tab teleporting.
    private func openLocalFxChat() {
        Breadcrumbs.add("unkernel.entry", ["from": .string("chat_hub_fx")])
        showingLocalFx = true
    }

    private func openLocalShell() {
        Breadcrumbs.add("unkernel.entry", ["from": .string("chat_shell")])
        model.unkernel.desiredTerminalSection = "shell"
        model.selectedTab = .terminal
    }

    private enum Phase { case loading, failed(ChatStore.ChatFailure), empty, list }

    private var phase: Phase {
        if !store.threads.isEmpty { return .list }
        switch store.state {
        case .idle, .loading: return .loading
        case .failed(let failure): return .failed(failure)
        case .loaded: return .empty
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            if canOpenLocalFx {
                hubFilterStrip
            }
            content
        }
            .background(CobaltColor.bg)
            .navigationTitle(Copy.Chat.title)
            .toolbar {
                #if os(iOS)
                if phoneHeaderOwnsActivity {
                    ToolbarItem(placement: .topBarLeading) {
                        Button(Copy.Chat.newChat, systemImage: Symbol.chatNew) { controller.newChat(shell: shell) }
                            .labelStyle(.iconOnly)
                            .disabled(controller.making)
                            .accessibilityIdentifier("chat.newChat.toolbar")
                    }
                    .duoVisibilityPriority(.high)
                    if canOpenLocalFx {
                        ToolbarItem(placement: .topBarLeading) {
                            DuoToolbarButton(title: "local fx", systemImage: Symbol.PhoneNav.terminal) {
                                openLocalFxChat()
                            }
                            .help("open local linux fx chat")
                            .accessibilityIdentifier("chat.localFx.toolbar")
                        }
                        .duoVisibilityPriority(.automatic)
                    }
                } else {
                    QueueToolbarItem(model: model)
                    if canOpenLocalFx {
                        ToolbarItem(placement: .primaryAction) {
                            DuoToolbarButton(title: "local fx", systemImage: Symbol.PhoneNav.terminal) {
                                openLocalFxChat()
                            }
                            .help("open local linux fx chat")
                            .accessibilityIdentifier("chat.localFx.toolbar")
                        }
                        .duoVisibilityPriority(.automatic)
                    }
                    ToolbarItem(placement: .primaryAction) {
                        Button(Copy.Chat.newChat, systemImage: Symbol.chatNew) { controller.newChat(shell: shell) }
                            .labelStyle(.iconOnly)
                            .disabled(controller.making)
                    }
                    .duoVisibilityPriority(.high)
                }
                #else
                if canOpenLocalFx {
                    ToolbarItem(placement: .primaryAction) {
                        DuoToolbarButton(title: "local fx", systemImage: Symbol.PhoneNav.terminal) {
                            openLocalFxChat()
                        }
                        .help("open local linux fx chat")
                        .accessibilityIdentifier("chat.localFx.toolbar")
                    }
                    .duoVisibilityPriority(.automatic)
                }
                ToolbarItem(placement: .primaryAction) {
                    Button(Copy.Chat.newChat, systemImage: Symbol.chatNew) { controller.newChat(shell: shell) }
                        .labelStyle(.iconOnly)
                        .disabled(controller.making)
                        .keyboardShortcut("n", modifiers: .command)
                        .help(Copy.Chat.newChat)
                }
                #endif
            }
            #if os(macOS)
            .background {
                Button(Copy.Chat.refresh) { Task { await store.refresh() } }
                    .disabled(store.state == .loading)
                    .keyboardShortcut("r", modifiers: .command)
                    .frame(width: 0, height: 0)
                    .opacity(0)
                    .accessibilityHidden(true)
            }
            .onChange(of: model.selectedTab) { _, tab in
                if tab == .chat { Task { await store.refresh() } }
            }
            .onChange(of: lifecycle.phase) { old, phase in
                if phase == .active, old != .active, model.selectedTab == .chat {
                    Task { await store.refresh() }
                }
            }
            .task(id: model.selectedTab == .chat && lifecycle.isForeground && !model.isPreview) {
                guard model.selectedTab == .chat, lifecycle.isForeground, !model.isPreview else { return }
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(30))
                    guard !Task.isCancelled else { break }
                    await store.refresh()
                }
            }
            #endif
            .task { await store.refresh() }
            // a thread is pushed on the tab's own stack, whatever the width; the pane stays free for what the AI made
            .navigationDestination(item: openedThread) { route in
                ChatThreadScreen(model: model, threadID: route.id, tier: tier)
                    #if os(iOS)
                    .environment(\.phoneHeaderOwnsActivity, false)
                    #endif
            }
            .navigationDestination(isPresented: $showingLocalFx) {
                LocalFxChatScreen(model: model, tier: tier)
                    #if os(iOS)
                    .environment(\.phoneHeaderOwnsActivity, false)
                    #endif
            }
            .chatPresentations(controller)
    }

    private var hubFilterStrip: some View {
        HStack(spacing: 6) {
            ForEach(ChatHubFilter.allCases) { choice in
                let selected = filter == choice
                let tint: Color = switch choice {
                case .all: CobaltColor.text
                case .cloud: ChatIdentityPalette.cloudRuntime
                case .local: ChatIdentityPalette.localRuntime
                }
                Button {
                    withAnimation(Motion.card) { filter = choice }
                } label: {
                    HStack(spacing: 4) {
                        if let symbol = choice.symbol {
                            Image(systemName: symbol)
                                .font(.system(size: 10.5, weight: .semibold))
                        }
                        Text(choice.title)
                            .font(CobaltType.badge)
                            .lineLimit(1)
                    }
                    .foregroundStyle(selected ? tint : CobaltColor.caption)
                    .padding(.horizontal, 11)
                    .frame(minHeight: 30)
                    .background(
                        selected
                            ? (choice == .all ? CobaltColor.elevated : tint.opacity(0.15))
                            : CobaltColor.surface,
                        in: Capsule()
                    )
                    .overlay(
                        Capsule()
                            .strokeBorder(
                                selected
                                    ? (choice == .all ? CobaltColor.border.opacity(0.6) : tint.opacity(0.38))
                                    : CobaltColor.hairline,
                                lineWidth: 0.75
                            )
                    )
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("chat.hub.filter.\(choice.rawValue)")
            }
            Spacer(minLength: 4)
        }
        .padding(.horizontal, 16)
        .padding(.top, 6)
        .padding(.bottom, 6)
    }

    private var openedThread: Binding<ChatRoute?> {
        Binding(get: { store.openThreadID.map(ChatRoute.init) }, set: { store.openThreadID = $0?.id })
    }

    @ViewBuilder
    private var content: some View {
        if canOpenLocalFx && filter == .local {
            localOnlyList
        } else {
            switch phase {
            case .loading:
                VStack(spacing: 10) {
                    ProgressView()
                    Text(Copy.Chat.loading).font(CobaltType.caption).foregroundStyle(CobaltColor.caption)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .accessibilityElement(children: .combine)
            case .failed(let failure):
                ContentUnavailableView {
                    Label(Copy.Chat.failedTitle, systemImage: Symbol.error).font(CobaltType.body)
                } description: {
                    Text(Copy.Chat.failedBody(failure)).font(CobaltType.caption)
                } actions: {
                    HStack(spacing: 10) {
                        Button(Copy.Chat.retry, systemImage: Symbol.retry) { Task { await store.refresh() } }
                            .buttonStyle(.cobaltSecondary(fullWidth: false))
                        if canOpenLocalFx {
                            Button("local fx", systemImage: Symbol.PhoneNav.terminal) { openLocalFxChat() }
                                .buttonStyle(.cobaltSecondary(fullWidth: false))
                                .accessibilityIdentifier("chat.localFx.failed")
                        }
                    }
                }
            case .empty:
                ScrollView {
                    VStack(spacing: 12) {
                        if canOpenLocalFx && filter == .all {
                            localFxCardRow
                                .padding(.horizontal, 16)
                                .padding(.top, 8)
                        }
                        ContentUnavailableView {
                            Label(Copy.Chat.emptyTitle, systemImage: Symbol.chatEmpty).font(CobaltType.body)
                        } description: {
                            Text(Copy.Chat.emptyBody).font(CobaltType.caption)
                        } actions: {
                            HStack(spacing: 10) {
                                Button(Copy.Chat.newChat, systemImage: Symbol.chatNew) { controller.newChat(shell: shell) }
                                    .buttonStyle(.cobaltSecondary(fullWidth: false))
                                    .disabled(controller.making)
                                if canOpenLocalFx {
                                    Button("local fx", systemImage: Symbol.PhoneNav.terminal) { openLocalFxChat() }
                                        .buttonStyle(.cobaltSecondary(fullWidth: false))
                                        .accessibilityIdentifier("chat.localFx.empty")
                                }
                            }
                        }
                        .padding(.top, 40)
                        .frame(maxWidth: .infinity)
                    }
                }
                .refreshable { await store.refresh() }
            case .list:
                list
            }
        }
    }

    private var localFxCardRow: LocalFxChatRow {
        let preset = model.settings.unkernelLLMPreset
        let status = model.unkernel.llmStatus
        let hasError = TerminalLLMStatusFormatter.hasError(status: status)
        let lastMessage = model.unkernel.acp.snapshot.messages.last?.text.trimmingCharacters(in: .whitespacesAndNewlines)
        return LocalFxChatRow(
            modelBadge: TerminalLLMStatusFormatter.toolbarBadge(preset: preset, status: status),
            livePhase: TerminalLLMStatusFormatter.livePhaseBadge(status: status),
            brainTint: ChatIdentityPalette.brainTint(for: preset, hasError: hasError),
            hasError: hasError,
            vmRamMB: model.unkernel.snapshot.ramMB,
            statusLine: (lastMessage?.isEmpty == false ? lastMessage! : UnkernelNavStatus.statusLine(for: model.unkernel)),
            isActive: model.unkernel.acp.snapshot.isActive,
            onOpenChat: openLocalFxChat,
            onOpenShell: openLocalShell
        )
    }

    private var localOnlyList: some View {
        List {
            hubSectionHeader(
                title: "on-device linux agent",
                badge: model.unkernel.snapshot.ramMB > 0 ? "\(model.unkernel.snapshot.ramMB)m vm" : "alpine vm",
                badgeTint: ChatIdentityPalette.localRuntime
            )
            localFxCardRow
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
    }

    private var list: some View {
        List {
            if canOpenLocalFx && filter == .all {
                hubSectionHeader(
                    title: "on-device linux agent",
                    badge: model.unkernel.snapshot.ramMB > 0 ? "\(model.unkernel.snapshot.ramMB)m vm" : "alpine vm",
                    badgeTint: ChatIdentityPalette.localRuntime
                )
                localFxCardRow
            }
            if filter == .all || filter == .cloud {
                hubSectionHeader(
                    title: "cloud library threads",
                    badge: cloudModelBadge,
                    badgeSymbol: "cloud.fill",
                    badgeTint: ChatIdentityPalette.cloudRuntime
                )
            }
            if case .failed = store.state {
                Text(Copy.Chat.staleLine)
                    .font(CobaltType.captionSmall)
                    .foregroundStyle(CobaltColor.errorText)
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
            }
            if filter == .all || filter == .cloud {
                ForEach(store.threads) { thread in
                    ChatThreadRow(thread: thread, controller: controller, modelLabel: cloudModelBadge)
                }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .motion(Motion.rows, value: store.threads.map(\.id))
        .refreshable { await store.refresh() }
    }

    private func hubSectionHeader(
        title: String,
        badge: String,
        badgeSymbol: String? = nil,
        badgeTint: Color
    ) -> some View {
        HStack(spacing: 6) {
            Text(title)
                .font(CobaltType.badge)
                .foregroundStyle(CobaltColor.caption)
                .textCase(.uppercase)
            Spacer(minLength: 4)
            HStack(spacing: 4) {
                if let badgeSymbol {
                    Image(systemName: badgeSymbol)
                        .font(.system(size: 9.5, weight: .semibold))
                }
                Text(badge)
                    .font(CobaltType.badge)
                    .monospacedDigit()
                    .lineLimit(1)
            }
            .foregroundStyle(badgeTint)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(badgeTint.opacity(0.14), in: Capsule())
        }
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
        .listRowInsets(EdgeInsets(top: 10, leading: 16, bottom: 2, trailing: 16))
    }
}

// MARK: - a row

/// A thread's row with everything a list gives it: rename and delete by swipe (iPhone, iPad) and by the context menu.
struct ChatThreadRow: View {
    let thread: ChatThread
    let controller: ChatController
    var modelLabel: String = "claude"

    @Environment(\.dynamicTypeSize) private var typeSize

    private var busy: Bool { controller.deletingIDs.contains(thread.id) }

    var body: some View {
        let when = Format.when(thread.updatedAt, now: Date())
        Button {
            controller.store.openThreadID = thread.id
        } label: {
            HStack(alignment: .top, spacing: 11) {
                Image(systemName: "cloud.fill")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(ChatIdentityPalette.cloudRuntime)
                    .frame(width: 34, height: 34)
                    .background(
                        ChatIdentityPalette.cloudRuntime.opacity(0.14),
                        in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                    )
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(thread.title)
                            .font(CobaltType.bodySemibold)
                            .foregroundStyle(CobaltColor.text)
                            .lineLimit(typeSize.isAccessibilitySize ? nil : 1)
                        Spacer(minLength: 4)
                        Text(when)
                            .font(CobaltType.captionSmall)
                            .foregroundStyle(CobaltColor.caption)
                            .lineLimit(1)
                    }
                    Text(thread.preview.isEmpty ? Copy.Chat.noMessages : thread.preview)
                        .font(CobaltType.caption)
                        .foregroundStyle(CobaltColor.caption)
                        .lineLimit(typeSize.isAccessibilitySize ? nil : 2)
                        .multilineTextAlignment(.leading)

                    HStack(spacing: 5) {
                        HStack(spacing: 3) {
                            Image(systemName: "cloud.fill")
                                .font(.system(size: 8.5, weight: .semibold))
                            Text("cloud")
                                .font(CobaltType.badge)
                        }
                        .foregroundStyle(ChatIdentityPalette.cloudRuntime)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(ChatIdentityPalette.cloudRuntime.opacity(0.13), in: Capsule())

                        Text(modelLabel)
                            .font(CobaltType.badge)
                            .foregroundStyle(CobaltColor.caption)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(CobaltColor.surface, in: Capsule())
                    }
                    .padding(.top, 1)
                }
            }
            .padding(11)
            .frame(minHeight: Metrics.hit)
            .background(CobaltColor.row, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(CobaltColor.hairline, lineWidth: 0.75)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
        .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
        .opacity(busy ? 0.4 : 1)
        .disabled(busy)
        .animation(Motion.fade, value: busy)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Copy.Chat.rowA11y(title: thread.title, preview: thread.preview, when: when))
        .accessibilityAddTraits(.isButton)
        #if os(iOS)
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button(Copy.Chat.delete, systemImage: Symbol.chatDelete, role: .destructive) { controller.deleting = thread }
            Button(Copy.Chat.rename, systemImage: Symbol.chatRename) { controller.renaming = thread }
                .tint(CobaltColor.focus)
        }
        #endif
        .contextMenu {
            Button(Copy.Chat.rename, systemImage: Symbol.chatRename) { controller.renaming = thread }
            Divider()
            Button(Copy.Chat.delete, systemImage: Symbol.chatDelete, role: .destructive) { controller.deleting = thread }
        }
    }
}

/// Pinned Option A entry card for on-device `fx acp` Linux chat:
/// clearly pairs Local Linux VM runtime identity (`CobaltColor.success`) with its active Brain pill
/// (On-Device / Mac LAN / BYOK Cloud) and opens `LocalFxChatScreen` in-place on the Chat stack.
private struct LocalFxChatRow: View {
    let modelBadge: String
    let livePhase: String?
    let brainTint: Color
    let hasError: Bool
    let vmRamMB: Int
    let statusLine: String
    let isActive: Bool
    let onOpenChat: () -> Void
    let onOpenShell: () -> Void

    private var runtimeTint: Color {
        hasError ? CobaltColor.errorText : ChatIdentityPalette.localRuntime
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Button(action: onOpenChat) {
                HStack(alignment: .top, spacing: 11) {
                    Image(systemName: Symbol.PhoneNav.terminal)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(runtimeTint)
                        .frame(width: 34, height: 34)
                        .background(
                            runtimeTint.opacity(0.14),
                            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                        )
                        .accessibilityHidden(true)

                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            Text("local fx · alpine linux")
                                .font(CobaltType.bodySemibold)
                                .foregroundStyle(CobaltColor.text)
                                .lineLimit(1)
                            Spacer(minLength: 4)
                            if isActive {
                                Text("active")
                                    .font(CobaltType.captionSmall)
                                    .foregroundStyle(ChatIdentityPalette.localRuntime)
                            }
                        }

                        Text(statusLine)
                            .font(CobaltType.caption)
                            .foregroundStyle(CobaltColor.caption)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)

                        HStack(spacing: 5) {
                            Text("local vm")
                                .font(CobaltType.badge)
                                .foregroundStyle(ChatIdentityPalette.localRuntime)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(ChatIdentityPalette.localRuntime.opacity(0.14), in: Capsule())

                            HStack(spacing: 4) {
                                Circle()
                                    .fill(brainTint)
                                    .frame(width: 5, height: 5)
                                Text(livePhase ?? modelBadge)
                                    .font(CobaltType.badge)
                                    .foregroundStyle(brainTint)
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(brainTint.opacity(0.14), in: Capsule())
                        }
                        .padding(.top, 1)
                    }
                }
                .frame(minHeight: Metrics.hit)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button(action: onOpenShell) {
                Text("shell")
                    .font(CobaltType.badge)
                    .foregroundStyle(CobaltColor.text)
                    .padding(.horizontal, 9)
                    .frame(minHeight: 28)
                    .glassEffect(.regular.interactive(), in: .capsule)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("open linux shell")
            .accessibilityIdentifier("chat.localFx.shell")
        }
        .padding(11)
        .background(
            LinearGradient(
                colors: [runtimeTint.opacity(0.09), CobaltColor.row],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            ),
            in: RoundedRectangle(cornerRadius: 16, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(runtimeTint.opacity(0.32), lineWidth: 0.9)
        )
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
        .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat.localFx.row")
    }
}
