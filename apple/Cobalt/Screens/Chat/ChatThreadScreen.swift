import CobaltKit
import SwiftUI

// One thread (APP-API-CONTRACT section 27.4): its messages in a list anchored to the bottom, the reply streaming into it
// (code steps collapsed, the shown files as thumbnails that open the post), and the composer. The list follows the reply
// while the owner is at the bottom and lets go the moment they scroll up. A shown file (a video, a render, a post the AI
// made) opens in the screen pane as `.post(id)` (`pane.open`; apple/CONTRACT-PANE.md section 5), on every device. The
// pane is not made to run for it: a chat job has no post until it finishes, so there is nothing for `pane.setRunning` to
// report here. A helper's own thread sits in a sheet over the pane, so there a shown file is pushed in the sheet. A thread whose chat started
// helpers (APP-API-CONTRACT 43.6) shows them as a strip under the header; a helper's own thread opens in a sheet with this
// same screen, read-only: its mail with the chat on top and a footer instead of the composer.
//
// Sticking to the bottom: `following` is the owner's choice, not a guess from where the list happens to be. It turns off
// only when they drag or flick the list and it settles away from the bottom, and back on when they settle at the bottom,
// send, answer a card or tap the arrow. While it is on and a reply is streaming (or the thread just opened and its pictures
// are still arriving), every change of the list's height (a step, a chip, a tool card, a thumbnail, the keyboard) puts the
// bottom back in view. It used to compare a token of the last message and ask "am I near the bottom?", which a tool card
// taller than the 72-point slack had already answered "no" by the time the token changed, so the list stopped following.

struct ChatThreadScreen: View {
    let model: AppModel
    let threadID: String
    let tier: Tier
    /// Set when this is a helper's own thread opened from its parent (the parent's id): read-only, in a sheet.
    var helperOf: String? = nil

    @Environment(\.shell) private var shell
    @Environment(\.dismiss) private var dismiss
    @Environment(\.hapticsEnabled) private var haptics
    @Environment(Pane.self) private var pane: Pane?
    @State private var controller: ChatController
    /// A helper's thread (a sheet over the pane): the pushed detail of a shown file.
    @State private var opened: OpenedMedia?
    /// The list's end is in view (within 72 points).
    @State private var atBottom = true
    /// The list keeps the bottom in view as it grows; off once the owner scrolls away (see the note at the top).
    @State private var following = true
    /// Until then the list keeps to the bottom even with no reply running: the thread's pictures load in after it opens.
    @State private var settleUntil = Date.distantPast
    @State private var sent = 0
    /// Counts the confirm cards answered yes / no, for their haptics.
    @State private var confirmedYes = 0
    @State private var confirmedNo = 0
    @FocusState private var composerFocused: Bool
    /// The "share as web page" sheet is open (APP-API-CONTRACT 46).
    @State private var sharing = false

    init(model: AppModel, threadID: String, tier: Tier, helperOf: String? = nil) {
        self.model = model
        self.threadID = threadID
        self.tier = tier
        self.helperOf = helperOf
        _controller = State(initialValue: ChatController(model: model))
    }

    private var store: ChatStore { model.chat }
    private var content: ChatThreadContent? { store.content(of: threadID) }
    private var busy: Bool { store.isBusy(threadID) }
    private var title: String { content?.thread.title ?? store.thread(threadID)?.title ?? Copy.Chat.title }
    /// A helper's thread (43.1): only its parent writes to it.
    private var readOnly: Bool { helperOf != nil || content?.isAgentThread == true }
    /// "make video" (APP-API-CONTRACT 45): the server makes chat videos and the thread has something to show.
    private var canMakeVideo: Bool { model.canMakeChatVideos && !readOnly && content?.messages.isEmpty == false }
    private var canOpenLocalFx: Bool { !readOnly && (model.unkernel.snapshot.isSupported || model.isPreview) }

    private func openLocalTerminal(section: String) {
        Breadcrumbs.add("unkernel.entry", ["from": .string("chat_thread_\(section)")])
        model.unkernel.desiredTerminalSection = section
        model.selectedTab = .terminal
    }

    var body: some View {
        Group {
            if let content {
                messages(content)
            } else {
                placeholder
            }
        }
        .background(CobaltColor.bg)
        .safeAreaInset(edge: .top, spacing: 0) {
            if !readOnly {
                CloudChatIdentityBanner(chatInfo: model.capabilities.chatInfo)
                    .frame(maxWidth: 760)
                    .frame(maxWidth: .infinity)
                    .background(CobaltColor.bg)
            }
        }
        .navigationTitle(title)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        // on iPhone a thread gets the whole screen, like Messages: the composer sits where the tab bar was
        .toolbar(tier == .compact ? .hidden : .automatic, for: .tabBar)
        #endif
        .duoToolbarCompression(.prefersToolbarItems)
        .toolbar {
            #if os(iOS)
            QueueToolbarItem(model: model)
            #endif
            if canOpenLocalFx {
                ToolbarItem(placement: .automatic) {
                    DuoToolbarButton(title: "local fx", systemImage: Symbol.PhoneNav.terminal) {
                        openLocalTerminal(section: "chat")
                    }
                    .help("switch to local fx chat in terminal")
                    .accessibilityIdentifier("chat.thread.localFx")
                }
                .duoVisibilityPriority(.low)
            }
            ToolbarItem(placement: .primaryAction) { menu }
                .duoVisibilityPriority(.high)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if let content, readOnly {
                ChatHelperFooter(model: model, content: content, parentID: helperOf ?? content.agent?.parent)
                    .frame(maxWidth: 760)
                    .frame(maxWidth: .infinity)
                    .background(.bar)
            } else if content != nil {
                ChatComposer(
                    model: model, threadID: threadID, content: content, busy: busy, focus: $composerFocused
                ) { send($0) }
                .frame(maxWidth: 760)
                .frame(maxWidth: .infinity)
                // no bar behind it: the field floats over the end of the list, which fades out under it
                .background {
                    LinearGradient(
                        colors: [CobaltColor.bg.opacity(0), CobaltColor.bg],
                        startPoint: .top, endPoint: UnitPoint(x: 0.5, y: 0.45))
                    .ignoresSafeArea(edges: .bottom)
                    .allowsHitTesting(false)
                }
            }
        }
        .modifier(ChatHelperChrome(model: model, threadID: threadID, shows: !readOnly && content != nil))
        .task(id: threadID) {
            await store.load(threadID)
            if !readOnly { await focusIfAsked() }
        }
        .onChange(of: store.composerFocus) { if !readOnly { Task { await focusIfAsked() } } }
        .navigationDestination(item: $opened) { target in
            MediaDetail(model: model, item: target.item, initial: target.initial)
        }
        .chatPresentations(controller) {
            store.openThreadID = nil
            dismiss()
        }
        .sheet(isPresented: $sharing) {
            ChatShareSheet(model: model, threadID: threadID) { sharing = false }
        }
        .haptic(.impact(weight: .light), trigger: sent, enabled: haptics)
        .modifier(ReplyHaptics(status: content?.messages.last?.status))
        .modifier(ConfirmHaptics(yes: confirmedYes, no: confirmedNo))
    }

    // MARK: the messages

    /// Follow growth now: on while the owner hasn't scrolled away and something is still adding to the list.
    private var keepsToBottom: Bool { following && (busy || Date.now < settleUntil) }

    /// Which reply started which helper: the agents card of a `started` call names them. A helper no card names (an
    /// older thread) sits on the newest reply.
    private func helperMap(_ content: ChatThreadContent) -> [String: [ChatAgent]] {
        let list = store.agents(of: threadID).agents
        guard !list.isEmpty, !readOnly else { return [:] }
        var startedIn: [String: String] = [:]
        for message in content.messages where message.role == .assistant {
            for call in message.steps.flatMap(\.calls) {
                guard case .agents(let card) = call.card, card.change == .started else { continue }
                for row in card.agents where startedIn[row.id] == nil { startedIn[row.id] = message.id }
            }
        }
        let newest = content.messages.last { $0.role == .assistant }?.id
        var out: [String: [ChatAgent]] = [:]
        for agent in list {
            if let id = startedIn[agent.id] ?? newest { out[id, default: []].append(agent) }
        }
        return out
    }

    private func askedHelpers() -> Set<String> {
        let list = store.agents(of: threadID)
        return Set(list.agents.map(\.id).filter { list.hasAsked($0) })
    }

    private func messages(_ content: ChatThreadContent) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 18) {
                    if let parent = helperOf ?? content.agent?.parent {
                        ChatHelperMail(mail: store.agents(of: parent).mail(with: threadID))
                    }
                    if content.messages.isEmpty, !readOnly { emptyHint }
                    let helpers = helperMap(content)
                    let asked = askedHelpers()
                    ForEach(content.messages) { message in
                        ChatMessageView(
                            model: model, message: message, content: content, tier: tier, open: open,
                            retry: { send($0, attaching: false) }, canRetry: !busy,
                            answer: { answer($0, yes: $1) },
                            answering: message.confirm.map { store.answeringConfirms.contains($0.id) } ?? false,
                            helpers: helpers[message.id] ?? [], askedHelpers: helpers[message.id] == nil ? [] : asked,
                            isLast: message.id == content.messages.last?.id,
                            canMakeVideo: canMakeVideo && !busy,
                            makeVideo: { controller.video = ChatVideoRequest(threadID: threadID, from: $0) })
                            .equatable()
                            .id(message.id)
                    }
                    Color.clear.frame(height: 1).id(Self.bottom)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .frame(maxWidth: 760)
                .frame(maxWidth: .infinity)
            }
            // Short threads sit at the bottom. The start at the newest message is a `scrollTo` below, not an anchor: an
            // initial-offset anchor keeps re-applying until the first drag, so a collage loading more pinned the list to
            // its new bottom instead of leaving it where "show 30 more" was.
            .defaultScrollAnchor(.bottom, for: .alignment)
            .defaultScrollAnchor(.top, for: .sizeChanges)
            .defaultScrollAnchor(.top, for: .initialOffset)
            .onAppear {
                following = true
                settleUntil = .now.addingTimeInterval(1.5)
                DispatchQueue.main.async { proxy.scrollTo(Self.bottom, anchor: .bottom) }
            }
            .scrollDismissesKeyboard(.interactively)
            .onScrollGeometryChange(for: Bool.self) { geometry in
                geometry.contentOffset.y + geometry.containerSize.height >= geometry.contentSize.height - 72
            } action: { _, now in
                atBottom = now
            }
            // the owner's own scrolling decides `following`; the list's growth and our own scrollTo never do
            .onScrollPhaseChange { old, new in
                if new == .tracking || new == .interacting {
                    following = false
                } else if new == .idle, old == .interacting || old == .decelerating || old == .tracking {
                    following = atBottom
                }
            }
            .onScrollGeometryChange(for: CGSize.self) { geometry in
                CGSize(width: geometry.containerSize.height, height: geometry.contentSize.height)
            } action: { _, _ in
                if keepsToBottom { proxy.scrollTo(Self.bottom, anchor: .bottom) }
            }
            .onChange(of: sent) {
                following = true
                withAnimation(Motion.card) { proxy.scrollTo(Self.bottom, anchor: .bottom) }
            }
            .onChange(of: busy) {
                if busy {
                    // a reply that started (an answered card, a send from elsewhere) brings the list along if it was at the end
                    if atBottom { following = true }
                } else if following {
                    // the reply's last words, its posts and their pictures land as it finishes: keep to the bottom a moment more
                    settleUntil = .now.addingTimeInterval(1.5)
                    proxy.scrollTo(Self.bottom, anchor: .bottom)
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if !atBottom, busy {
                    Button {
                        following = true
                        withAnimation(Motion.card) { proxy.scrollTo(Self.bottom, anchor: .bottom) }
                    } label: {
                        Image(systemName: Symbol.chatLatest)
                            .font(.system(size: 30))
                            .symbolRenderingMode(.palette)
                            .foregroundStyle(CobaltColor.onText, CobaltColor.text)
                    }
                    .buttonStyle(.plain)
                    .padding(14)
                    .transition(.scale.combined(with: .opacity))
                    .accessibilityLabel(Copy.Chat.latest)
                }
            }
            .motion(Motion.card, value: atBottom)
        }
    }

    private static let bottom = "chat-bottom"

    private var emptyHint: some View {
        VStack(spacing: 6) {
            Image(systemName: Symbol.chatEmpty)
                .font(.system(size: 28))
                .foregroundStyle(CobaltColor.caption)
                .accessibilityHidden(true)
            Text(Copy.Chat.threadEmptyTitle).font(CobaltType.bodySemibold).foregroundStyle(CobaltColor.text)
            Text(Copy.Chat.threadEmptyBody)
                .font(CobaltType.caption)
                .foregroundStyle(CobaltColor.caption)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 60)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private var placeholder: some View {
        switch store.loadStates[threadID] {
        case .failed:
            ContentUnavailableView {
                Label(Copy.Chat.threadFailed, systemImage: Symbol.error).font(CobaltType.body)
            } actions: {
                Button(Copy.Chat.retry, systemImage: Symbol.retry) { Task { await store.load(threadID) } }
                    .buttonStyle(.cobaltSecondary(fullWidth: false))
            }
        case .gone:
            ContentUnavailableView {
                Label(Copy.Chat.threadGone, systemImage: Symbol.chatEmpty).font(CobaltType.body)
            }
        default:
            VStack(spacing: 10) {
                ProgressView()
                Text(Copy.Chat.threadLoading).font(CobaltType.caption).foregroundStyle(CobaltColor.caption)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityElement(children: .combine)
        }
    }

    // MARK: the menu

    @ViewBuilder
    private var menu: some View {
        if !readOnly, let thread = content?.thread ?? store.thread(threadID) {
            Menu {
                Button(Copy.Chat.rename, systemImage: Symbol.chatRename) { controller.renaming = thread }
                if canMakeVideo {
                    Button(Copy.Chat.makeVideo, systemImage: Symbol.chatVideo) {
                        controller.video = ChatVideoRequest(threadID: thread.id, from: nil)
                    }
                    .disabled(busy)
                }
                Button(Copy.ChatSharing.menu, systemImage: Symbol.chatShare) { sharing = true }
                    .disabled(content?.messages.isEmpty ?? true)
                if canOpenLocalFx {
                    Divider()
                    Button("open local fx chat", systemImage: "sparkles") {
                        openLocalTerminal(section: "chat")
                    }
                    Button("open linux shell", systemImage: Symbol.PhoneNav.terminal) {
                        openLocalTerminal(section: "shell")
                    }
                }
                Divider()
                Button(Copy.Chat.delete, systemImage: Symbol.chatDelete, role: .destructive) { controller.deleting = thread }
            } label: {
                Label(Copy.Chat.menu, systemImage: Symbol.chatMenu)
                    .labelStyle(.iconOnly)
            }
            .iconName(Copy.Chat.menu)
        }
    }

    // MARK: actions

    /// Sends the composer's text (with the attached posts) or, for "try again", the text a failed reply answered (nothing
    /// attached). A refusal before the stream shows as a status line; the composer keeps what was typed.
    private func send(_ text: String, attaching: Bool = true) {
        let ids = attaching ? store.draft(threadID).postIDs : []
        sent += 1
        Task {
            do {
                try await store.send(text: text, postIDs: ids, in: threadID)
            } catch {
                shell.showStatus(Copy.Chat.message(for: error))
            }
        }
    }

    /// A confirm card's "delete 3" / "make private" (yes) or "cancel" (no). The answer streams the reply on into the
    /// thread like a send; a card the server no longer has shows as a status line and the thread reloads.
    private func answer(_ card: ChatConfirm, yes: Bool) {
        if yes { confirmedYes += 1 } else { confirmedNo += 1 }
        following = true
        Task {
            do {
                try await store.answer(card, yes: yes, in: threadID)
            } catch {
                shell.showStatus(Copy.Chat.message(for: error))
            }
        }
    }

    /// A shown file opens in the screen pane. In a helper's sheet the pane is behind the sheet, so its detail is pushed
    /// there instead.
    private func open(_ post: LibraryPost) {
        if helperOf == nil, let pane {
            pane.open(.post(post.id))
        } else {
            let item = model.mediaItem(for: post)
            opened = OpenedMedia(item: item, initial: item.face.id)
        }
    }

    private func focusIfAsked() async {
        guard store.takeComposerFocus() else { return }
        // after the push has settled: focus asked for sooner is dropped
        try? await Task.sleep(for: .milliseconds(600))
        composerFocused = true
    }
}

/// A confirm card answered: a firm thud for the yes that changes the library, a soft tick for "cancel".
private struct ConfirmHaptics: ViewModifier {
    let yes: Int
    let no: Int

    func body(content: Content) -> some View {
        content
            .haptic(.impact(weight: .heavy), trigger: yes)
            .haptic(.impact(weight: .light), trigger: no)
    }
}

/// The reply finishing, or failing: felt as well as seen. Its own modifier so the screen's chain stays small enough
/// for the type checker.
private struct ReplyHaptics: ViewModifier {
    let status: ChatMessage.Status?

    func body(content: Content) -> some View {
        content
            .hapticChange(.success, trigger: status) { (old: ChatMessage.Status?, new: ChatMessage.Status?) in
                old == .running && new == .done
            }
            .hapticChange(.error, trigger: status) { (old: ChatMessage.Status?, new: ChatMessage.Status?) in
                old == .running && new == .error
            }
    }
}
