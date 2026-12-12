#if os(iOS)
import CobaltKit
import SwiftUI

/// The tools tab's list (apple 04-PHASE4 4.1): the secondary workspaces, grouped, each row pushing its screen onto the tab's
/// one navigation stack (`PhoneNavState.path`). A row shows only where the server has the screen.
struct ToolsScreen: View {
    let model: AppModel

    var body: some View {
        List {
            if ToolsDestination.links.isAvailable(model) {
                Section(Copy.PhoneNav.sectionShare) {
                    row(.links, title: Copy.PhoneNav.toolsLinks, note: Copy.PhoneNav.toolsLinksNote, symbol: Symbol.links)
                }
            }
            if ToolsDestination.editor.isAvailable(model) {
                Section(Copy.PhoneNav.sectionMake) {
                    row(.editor, title: Copy.PhoneNav.toolsEditor, note: Copy.PhoneNav.toolsEditorNote, symbol: Symbol.PhoneNav.editor)
                }
            }
            if ToolsDestination.booru.isAvailable(model) || ToolsDestination.names.isAvailable(model) {
                Section(Copy.PhoneNav.sectionFind) {
                    if ToolsDestination.booru.isAvailable(model) {
                        row(.booru, title: Copy.PhoneNav.toolsBooru, note: Copy.PhoneNav.toolsBooruNote, symbol: Symbol.Booru.tab)
                    }
                    if ToolsDestination.names.isAvailable(model) {
                        row(.names, title: Copy.PhoneNav.toolsNames, note: Copy.PhoneNav.toolsNamesNote, symbol: Symbol.Names.menu)
                    }
                }
            }
            if ToolsDestination.terminal.isAvailable(model) {
                Section(Copy.PhoneNav.sectionLinux) {
                    row(
                        .terminal,
                        title: Copy.PhoneNav.toolsTerminal,
                        note: UnkernelNavStatus.statusLine(for: model.unkernel),
                        symbol: Symbol.PhoneNav.terminal,
                        badge: UnkernelNavStatus.badgeCount(for: model.unkernel)
                    )
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(CobaltColor.bg)
        .navigationTitle(Copy.PhoneNav.tools)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { PhoneRootToolbar(model: model) }
        .task { if model.editor.isAvailable { await model.editor.refresh() } }
    }

    private func row(_ destination: ToolsDestination, title: String, note: String, symbol: String, badge: Int = 0) -> some View {
        NavigationLink(value: destination) {
            HStack(spacing: 12) {
                Image(systemName: symbol)
                    .font(.system(size: 17))
                    .foregroundStyle(CobaltColor.text)
                    .frame(width: 28)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(CobaltType.body).foregroundStyle(CobaltColor.text)
                    Text(note).font(CobaltType.caption).foregroundStyle(CobaltColor.caption)
                }
            }
            .padding(.vertical, 2)
        }
        .badge(badge)
        .listRowBackground(CobaltColor.row)
        .accessibilityIdentifier("tools.row.\(destination.rawValue)")
    }
}

/// The top-level chat tab root (`PhoneTabs` and `RegularFiveTabs`): chat and swarms under one segmented picker, matching
/// `LiveScreen`'s pattern. With only one of the two on the server it shows that screen alone, no picker. The bar is the
/// shell's (`PhoneRootToolbar`: pill, gear) for both halves; `ChatScreen`'s own `QueueToolbarItem` is silenced via
/// `phoneHeaderOwnsActivity` while its actions move to `.topBarLeading` so the gear stays rightmost.
struct AssistantsScreen<Content: View>: View {
    let model: AppModel
    @Environment(PhoneNavState.self) private var nav: PhoneNavState?
    /// The screen of a half (`AppShell.tabScreen`).
    @ViewBuilder let half: (AssistantSegment) -> Content

    private var halves: [AssistantSegment] {
        AssistantSegment.allCases.filter { $0.tab.isAvailable(with: model.capabilities) }
    }

    var body: some View {
        let available = halves
        let current = nav?.resolvedAssistants(for: model.capabilities) ?? (available.first ?? .chat)
        VStack(spacing: 0) {
            if available.count > 1 {
                PhoneSegmentBar(
                    label: Copy.PhoneNav.assistantSegments,
                    selection: Binding(get: { current }, set: { nav?.assistants = $0 }),
                    options: available.map { segment in
                        let waiting = model.swarms.waitingCount
                        switch segment {
                        case .chat: return .init(value: segment, title: Copy.PhoneNav.assistantChat)
                        case .swarms:
                            return .init(
                                value: segment,
                                title: waiting > 0 ? Copy.PhoneNav.swarmsWaiting(waiting) : Copy.PhoneNav.assistantSwarms,
                                a11y: waiting > 0 ? Copy.PhoneNav.swarmsWaitingA11y(waiting) : nil)
                        }
                    },
                    identifier: "chat.segments")
            }
            half(current)
                .id(current)
        }
        .background(CobaltColor.bg)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { PhoneRootToolbar(model: model) }
        .environment(\.phoneHeaderOwnsActivity, true)
    }
}
#endif
