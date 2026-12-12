import CobaltKit
import SwiftUI

/// Sheet listing saved Local AI (`fx acp`) threads, matching Capystore's `ChatScreen` visual language:
/// title, 2-line preview snippet, relative timestamp, model badge, swipe/context-menu rename & delete,
/// and 1-tap `+` new thread creation.
struct TerminalFxThreadsSheet: View {
    let threads: [UnkernelFxThread]
    let activeThreadId: String?
    let isStreaming: Bool
    let onSelect: (UnkernelFxThread) -> Void
    let onCreateNew: () -> Void
    let onRename: (UnkernelFxThread, String) -> Void
    let onDelete: (UnkernelFxThread) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var renaming: UnkernelFxThread?
    @State private var deleting: UnkernelFxThread?

    var body: some View {
        NavigationStack {
            Group {
                if threads.isEmpty {
                    emptyState
                } else {
                    threadList
                }
            }
            .background(CobaltColor.bg)
            .navigationTitle("fx threads")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .duoToolbarCompression(.prefersToolbarItems)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    DuoToolbarButton(title: "close", systemImage: Symbol.close) {
                        dismiss()
                    }
                    .accessibilityIdentifier("terminal.fx.threads.close")
                }
                .duoVisibilityPriority(.high)

                ToolbarItem(placement: .primaryAction) {
                    DuoToolbarButton(title: "new thread", systemImage: Symbol.chatNew) {
                        onCreateNew()
                        dismiss()
                    }
                    .disabled(isStreaming)
                    .accessibilityIdentifier("terminal.fx.threads.new")
                }
                .duoVisibilityPriority(.high)
            }
            .sheet(item: $renaming) { thread in
                TerminalFxThreadRenameSheet(thread: thread) { newTitle in
                    onRename(thread, newTitle)
                }
            }
            .confirmationDialog(
                "delete local fx thread?",
                isPresented: deletingPresented,
                titleVisibility: .visible,
                presenting: deleting
            ) { thread in
                Button("delete", role: .destructive) {
                    onDelete(thread)
                }
                Button("cancel", role: .cancel) {}
            } message: { thread in
                Text("\"\(thread.displayTitle)\" and its local message history will be removed.")
            }
        }
        #if os(macOS)
        .frame(minWidth: 360, idealWidth: 420, minHeight: 420, idealHeight: 540)
        #else
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        #endif
    }

    private var deletingPresented: Binding<Bool> {
        Binding(
            get: { deleting != nil },
            set: { if !$0 { deleting = nil } }
        )
    }

    private var emptyState: some View {
        ContentUnavailableView {
            Label("no fx threads yet", systemImage: Symbol.chatEmpty)
                .font(CobaltType.body)
        } description: {
            Text("your local linux conversations are saved on-device automatically so you can switch tasks or resume anytime.")
                .font(CobaltType.caption)
        } actions: {
            Button("new thread", systemImage: Symbol.chatNew) {
                onCreateNew()
                dismiss()
            }
            .buttonStyle(.cobaltSecondary(fullWidth: false))
            .disabled(isStreaming)
            .accessibilityIdentifier("terminal.fx.threads.emptyNew")
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var threadList: some View {
        List {
            ForEach(threads) { thread in
                TerminalFxThreadRow(
                    thread: thread,
                    isActive: thread.id == activeThreadId,
                    isDisabled: isStreaming && thread.id != activeThreadId,
                    onSelect: {
                        onSelect(thread)
                        dismiss()
                    },
                    onRename: { renaming = thread },
                    onDelete: { deleting = thread }
                )
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .motion(Motion.rows, value: threads.map(\.id))
        .accessibilityIdentifier("terminal.fx.threads.list")
    }
}

// MARK: - Thread Row

private struct TerminalFxThreadRow: View {
    let thread: UnkernelFxThread
    let isActive: Bool
    let isDisabled: Bool
    let onSelect: () -> Void
    let onRename: () -> Void
    let onDelete: () -> Void

    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let when = Format.when(thread.updatedAt, now: Date())
        let preview = thread.previewText

        Button(action: onSelect) {
            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        if isActive {
                            Circle()
                                .fill(CobaltColor.collection)
                                .frame(width: 6, height: 6)
                                .accessibilityHidden(true)
                        }

                        Text(thread.displayTitle)
                            .font(CobaltType.bodySemibold)
                            .foregroundStyle(CobaltColor.text)
                            .lineLimit(typeSize.isAccessibilitySize ? nil : 1)

                        if let modelBadge = thread.modelBadgeLabel {
                            Text(modelBadge)
                                .font(CobaltType.badge)
                                .foregroundStyle(CobaltColor.caption)
                                .lineLimit(1)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(CobaltColor.surface, in: Capsule())
                        }
                    }

                    Text(preview.isEmpty ? "no messages yet" : preview)
                        .font(CobaltType.caption)
                        .foregroundStyle(CobaltColor.caption)
                        .lineLimit(typeSize.isAccessibilitySize ? nil : 2)
                        .multilineTextAlignment(.leading)
                }

                Spacer(minLength: 4)

                VStack(alignment: .trailing, spacing: 4) {
                    Text(when)
                        .font(CobaltType.captionSmall)
                        .foregroundStyle(CobaltColor.caption)
                        .lineLimit(1)

                    if isActive {
                        Image(systemName: Symbol.checkmark)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(CobaltColor.collection)
                            .accessibilityHidden(true)
                    }
                }
            }
            .padding(.vertical, 6)
            .frame(minHeight: Metrics.hit)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .opacity(isDisabled ? 0.45 : 1)
        .listRowBackground(isActive ? CobaltColor.surface.opacity(0.6) : Color.clear)
        .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(thread.displayTitle), \(preview.isEmpty ? "no messages yet" : preview), \(when)")
        .accessibilityAddTraits(isActive ? [.isButton, .isSelected] : .isButton)
        .accessibilityIdentifier("terminal.fx.threads.row.\(thread.id)")
        #if os(iOS)
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button("delete", systemImage: Symbol.chatDelete, role: .destructive, action: onDelete)
            Button("rename", systemImage: Symbol.chatRename, action: onRename)
                .tint(CobaltColor.focus)
        }
        #endif
        .contextMenu {
            Button("rename", systemImage: Symbol.chatRename, action: onRename)
            Divider()
            Button("delete", systemImage: Symbol.chatDelete, role: .destructive, action: onDelete)
        }
    }
}

// MARK: - Rename Sheet

private struct TerminalFxThreadRenameSheet: View {
    let thread: UnkernelFxThread
    let onSave: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var name: String
    @FocusState private var focused: Bool

    init(thread: UnkernelFxThread, onSave: @escaping (String) -> Void) {
        self.thread = thread
        self.onSave = onSave
        _name = State(initialValue: thread.displayTitle)
    }

    private var cleaned: String? { UnkernelFxThread.cleanTitle(name) }
    private var canSave: Bool { cleaned != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 12) {
                Text("rename thread")
                    .font(Font.cobalt(16, .semibold, relativeTo: .headline))
                    .foregroundStyle(CobaltColor.text)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                CloseButton(cancels: true) { dismiss() }
            }

            HStack(spacing: 6) {
                TextField("thread name", text: $name)
                    .focused($focused)
                    .submitLabel(.done)
                    .onSubmit { if canSave { commit() } }
                    .font(CobaltType.body)
                    .foregroundStyle(CobaltColor.text)
                    .accessibilityLabel("thread name")

                if !name.isEmpty {
                    Button {
                        name = ""
                        focused = true
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 17))
                            .foregroundStyle(CobaltColor.caption)
                            .frame(width: Metrics.hit, height: Metrics.hit)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("clear thread name")
                }
            }
            .padding(.leading, 12)
            .padding(.trailing, name.isEmpty ? 12 : 0)
            .frame(minHeight: Metrics.hit)
            .background(CobaltColor.elevated, in: RoundedRectangle(cornerRadius: Metrics.radius, style: .continuous))
            .onChange(of: name) { _, now in
                if now.count > 80 {
                    name = String(now.prefix(80))
                }
            }

            Button("save") { commit() }
                .buttonStyle(.cobaltPrimary())
                .keyboardShortcut(.defaultAction)
                .disabled(!canSave)
        }
        .padding(.horizontal, 16)
        .padding(.top, 20)
        .padding(.bottom, 12)
        #if os(macOS)
        .frame(width: 420)
        #else
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .presentationDetents(typeSize.isAccessibilitySize ? [.height(260), .large] : [.height(200)])
        .presentationDragIndicator(.visible)
        #endif
        .background(CobaltColor.bg)
        .task {
            try? await Task.sleep(for: .milliseconds(400))
            focused = true
        }
    }

    private func commit() {
        guard let cleaned else { return }
        onSave(cleaned)
        dismiss()
    }
}
