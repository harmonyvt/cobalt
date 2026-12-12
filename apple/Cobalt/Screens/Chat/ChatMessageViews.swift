import CobaltKit
import SwiftUI

// What a thread's messages are drawn with (APP-API-CONTRACT section 27.4): the owner's words in a right-aligned bubble
// (the files they attached small above it), Claude's reply full width as Markdown with its code steps collapsed above and
// the files it showed as a strip of thumbnails below, and the one row a failed reply gets.

// MARK: - Markdown

/// A reply's Markdown: blocks found by `ChatMarkdown` (paragraphs, lists, headings, quotes, code), each block's text
/// drawn as inline Markdown (bold, italic, `code`, links).
struct ChatMarkdownText: View, Equatable {
    let markdown: String
    var font: Font = CobaltType.body

    nonisolated static func == (a: Self, b: Self) -> Bool { a.markdown == b.markdown && a.font == b.font }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(ChatMarkdownCache.blocks(markdown).enumerated()), id: \.offset) { _, block in
                blockView(block)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func blockView(_ block: ChatBlock) -> some View {
        switch block {
        case .paragraph(let text):
            Text(Self.inline(text)).font(font).foregroundStyle(CobaltColor.text)
        case .heading(let level, let text):
            Text(Self.inline(text))
                .font(Font.cobalt(level <= 1 ? 17 : 15, .semibold, relativeTo: .headline))
                .foregroundStyle(CobaltColor.text)
                .padding(.top, 4)
                .accessibilityAddTraits(.isHeader)
        case .list(let items):
            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(item.marker)
                            .font(font)
                            .foregroundStyle(CobaltColor.caption)
                            .frame(minWidth: 18, alignment: .trailing)
                            .accessibilityHidden(true)
                        Text(Self.inline(item.text)).font(font).foregroundStyle(CobaltColor.text)
                    }
                    .padding(.leading, CGFloat(item.level) * 18)
                }
            }
        case .quote(let text):
            HStack(spacing: 10) {
                Rectangle().fill(CobaltColor.border).frame(width: 2)
                Text(Self.inline(text)).font(font).foregroundStyle(CobaltColor.caption)
            }
            .fixedSize(horizontal: false, vertical: true)
        case .code(_, let text):
            ScrollView(.horizontal, showsIndicators: false) {
                Text(text)
                    .font(CobaltType.captionSmall)
                    .foregroundStyle(CobaltColor.text)
                    .fixedSize(horizontal: true, vertical: true)
                    .textSelection(.enabled)
                    .padding(10)
            }
            .background(CobaltColor.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        case .rule:
            Divider()
        }
    }

    /// Inline Markdown with line breaks kept; text that is not valid Markdown stays as typed. Parsed once per text: a
    /// streaming reply only parses the blocks that changed since the last update.
    static func inline(_ text: String) -> AttributedString {
        ChatMarkdownCache.inline(text) { parse(text) }
    }

    private static func parse(_ text: String) -> AttributedString {
        var options = AttributedString.MarkdownParsingOptions()
        options.interpretedSyntax = .inlineOnlyPreservingWhitespace
        options.failurePolicy = .returnPartiallyParsedIfPossible
        guard var parsed = try? AttributedString(markdown: text, options: options) else { return AttributedString(text) }
        for run in parsed.runs where run.inlinePresentationIntent?.contains(.code) == true {
            parsed[run.range].backgroundColor = CobaltColor.elevated
        }
        return parsed
    }
}

/// Parsed Markdown by text. A reply re-renders many times while it streams, and every message re-renders when its
/// thread changes: without this each pass re-split the whole reply and re-ran `AttributedString(markdown:)` per block.
@MainActor
enum ChatMarkdownCache {
    private static var blockCache: [String: [ChatBlock]] = [:]
    private static var inlineCache: [String: AttributedString] = [:]
    private static let limit = 400

    static func blocks(_ markdown: String) -> [ChatBlock] {
        if let hit = blockCache[markdown] { return hit }
        let blocks = ChatMarkdown.blocks(markdown)
        if blockCache.count >= limit { blockCache.removeAll(keepingCapacity: true) }
        blockCache[markdown] = blocks
        return blocks
    }

    static func inline(_ text: String, parse: () -> AttributedString) -> AttributedString {
        if let hit = inlineCache[text] { return hit }
        let parsed = parse()
        if inlineCache.count >= limit * 4 { inlineCache.removeAll(keepingCapacity: true) }
        inlineCache[text] = parsed
        return parsed
    }
}

// MARK: - one message

/// A message of the thread with everything that hangs off it.
struct ChatMessageView: View, Equatable {
    let model: AppModel
    let message: ChatMessage
    let content: ChatThreadContent
    var tier: Tier = .compact
    /// A shown post was tapped.
    let open: (LibraryPost) -> Void
    /// "try again" on a failed reply, with the text it answered.
    let retry: (String) -> Void
    let canRetry: Bool
    /// A confirm card's button: the card and the owner's answer.
    var answer: (ChatConfirm, Bool) -> Void = { _, _ in }
    /// The card's answer is on its way.
    var answering = false
    /// The helpers this reply started (APP-API-CONTRACT 43.6), live from the thread's agent list.
    var helpers: [ChatAgent] = []
    var askedHelpers: Set<String> = []
    /// The thread's newest message: a finished reply there gets its copy / ask-again icons.
    var isLast = false
    /// "make video from here" is offered (APP-API-CONTRACT 45: `features.chat_video`, no reply running).
    var canMakeVideo = false
    /// "make video from here": this message's id.
    var makeVideo: (String) -> Void = { _ in }

    @Environment(\.shell) private var shell

    /// While a reply streams, the thread re-renders about 20 times a second: every message but the one that changed
    /// skips its body (closures are the screen's own and do the same thing every pass, so they are not compared).
    nonisolated static func == (a: Self, b: Self) -> Bool {
        guard a.message == b.message, a.tier == b.tier, a.canRetry == b.canRetry, a.answering == b.answering,
              a.helpers == b.helpers, a.askedHelpers == b.askedHelpers, a.isLast == b.isLast,
              a.canMakeVideo == b.canMakeVideo,
              a.content.thread.id == b.content.thread.id, a.content.posts == b.content.posts else { return false }
        // only a failed reply shows (and retries) the words it answered
        return a.message.status != .error || a.content.prompt(before: a.message) == b.content.prompt(before: b.message)
    }

    var body: some View {
        switch message.role {
        case .user: userBubble
        case .assistant: reply
        }
    }

    // MARK: the owner

    private var userBubble: some View {
        VStack(alignment: .trailing, spacing: 6) {
            if !message.postIDs.isEmpty {
                ChatPostStrip(model: model, ids: message.postIDs, posts: content.posts, side: 44, showsTitles: false, open: open)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
            Text(message.text)
                .font(CobaltType.body)
                .foregroundStyle(CobaltColor.text)
                .textSelection(.enabled)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(CobaltColor.elevated, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                .contextMenu { copyButton }
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .padding(.leading, 56)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Copy.Chat.messageA11y(role: .user, text: message.text))
    }

    // MARK: Claude

    private var reply: some View {
        // a confirm step is drawn as the card below, not in the activity row
        let steps = message.steps.filter { $0.kind != "confirm" }
        return VStack(alignment: .leading, spacing: 10) {
            if !helpers.isEmpty { ChatReplyHelpers(helpers: helpers, asked: askedHelpers) }
            // every step, chip and tool card folded into one line (APP-API-CONTRACT 38, chat-ui mockup)
            if !steps.isEmpty {
                ChatActivityView(model: model, steps: steps, posts: content.posts, open: open)
            }
            if !message.text.isEmpty {
                ChatMarkdownText(markdown: message.text)
                    .equatable()
                    .textSelection(.enabled)
                    .contextMenu { copyButton }
            } else if message.status == .running, !message.steps.contains(where: { $0.status == .running }) {
                ChatWorkingDots()
            }
            if !message.postIDs.isEmpty {
                // the posts the reply picked lead: tall tiles with their titles
                ChatPostStrip(
                    model: model, ids: message.postIDs, posts: content.posts, side: 118, showsTitles: true, height: 150,
                    open: open)
            }
            if let collage = message.collage {
                ChatCollageView(
                    model: model, threadID: content.thread.id, messageID: message.id, collage: collage, tier: tier, open: open)
            }
            if let ranked = message.ranked, !ranked.hits.isEmpty {
                ChatRankedView(model: model, ranked: ranked, posts: content.posts, open: open)
            }
            if let card = message.confirm {
                ChatConfirmCard(card: card, answering: answering) { answer(card, $0) }
            }
            if message.status == .error { failure }
            if isLast, message.status == .done, !message.text.isEmpty { actions }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Copy.Chat.messageA11y(role: .assistant, text: message.text))
    }

    /// Under the newest finished reply: copy its words, ask the same thing again.
    private var actions: some View {
        let prompt = content.prompt(before: message)
        return HStack(spacing: 2) {
            Button {
                Pasteboard.copy(message.text)
                shell.showStatus(Copy.Media.copied)
            } label: {
                Label(Copy.ChatActivity.copy, systemImage: Symbol.chatCopyReply)
            }
            .buttonStyle(.cobaltIcon(.small))
            if let prompt {
                Button {
                    retry(prompt.text)
                } label: {
                    Label(Copy.ChatActivity.again, systemImage: Symbol.chatAskAgain)
                }
                .buttonStyle(.cobaltIcon(.small))
                .disabled(!canRetry)
            }
        }
        .padding(.leading, -5)
    }

    private var failure: some View {
        let interrupted = message.error == ChatError.interrupted.code
        let prompt = content.prompt(before: message)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Image(systemName: Symbol.chatActivityFailed)
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(CobaltColor.errorText)
                    .frame(width: 26, height: 26)
                    .background(CobaltColor.errorText.opacity(0.16), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .accessibilityHidden(true)

                Text(interrupted ? Copy.Chat.replyInterrupted : Copy.Chat.replyFailed)
                    .font(Font.cobalt(13, .medium))
                    .foregroundStyle(CobaltColor.errorText)
                    .fixedSize(horizontal: false, vertical: true)

                Spacer(minLength: 4)
            }

            if let prompt {
                HStack(spacing: 8) {
                    Button {
                        retry(prompt.text)
                    } label: {
                        Label(Copy.Chat.tryAgain, systemImage: Symbol.retry)
                    }
                    .buttonStyle(.cobaltSecondary(fullWidth: false, compact: true))
                    .disabled(!canRetry)
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(CobaltColor.errorText.opacity(0.08), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(CobaltColor.errorText.opacity(0.26), lineWidth: 1)
        }
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder
    private var copyButton: some View {
        Button(Copy.Chat.copyText, systemImage: Symbol.copy) {
            Pasteboard.copy(message.text)
            shell.showStatus(Copy.Media.copied)
        }
        // a message the server has not numbered yet (`local-…`) cannot start a video
        if canMakeVideo, !message.id.hasPrefix("local-") {
            Button(Copy.Chat.makeVideoFromHere, systemImage: Symbol.chatVideo) { makeVideo(message.id) }
        }
    }
}

// MARK: - a confirm card

/// A call the chat makes only after the owner's yes (APP-API-CONTRACT 33.7): the summary, what it touches (posts, files,
/// size, links that stop working), and a red "delete 3" / "make private" beside "cancel". Answered or timed out, the
/// buttons give way to a quiet status line. The card ticks over to "timed out" on its own when its 15 minutes run out.
struct ChatConfirmCard: View {
    let card: ChatConfirm
    let answering: Bool
    let answer: (Bool) -> Void

    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            content(open: card.isOpen(at: context.date))
        }
    }

    private func content(open: Bool) -> some View {
        let effect = Copy.Chat.confirmEffect(card.effect)
        let titles = card.effect.titles.count > 1 ? Copy.Chat.confirmTitles(card.effect.titles) : ""
        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: Symbol.chatConfirm)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(open ? Color.red : CobaltColor.caption)
                    .accessibilityHidden(true)
                Text(card.summary)
                    .font(CobaltType.bodySemibold)
                    .foregroundStyle(CobaltColor.text)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !effect.isEmpty {
                Text(effect)
                    .font(CobaltType.caption)
                    .foregroundStyle(CobaltColor.caption)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !titles.isEmpty {
                Text(titles)
                    .font(CobaltType.caption)
                    .foregroundStyle(CobaltColor.caption)
                    .lineLimit(2)
            }
            if open {
                buttons
            } else {
                status
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(CobaltColor.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(open ? Color.red.opacity(0.35) : CobaltColor.border, lineWidth: 1)
        }
        .animation(Motion.card, value: open)
        .animation(Motion.card, value: answering)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Copy.Chat.confirmA11y(summary: card.summary, effect: effect))
    }

    /// The worded yes ("delete 3") is the card's one word; "cancel" is an x beside it.
    private var buttons: some View {
        HStack(spacing: 10) {
            Button(role: .destructive) { answer(true) } label: {
                if answering {
                    Label(Copy.Chat.confirmAnswering, systemImage: Symbol.chatConfirm)
                } else {
                    Text(Copy.Chat.confirmButton(card.action))
                }
            }
            .buttonStyle(.cobaltDestructive(fullWidth: false, compact: true))
            Button(role: .cancel) { answer(false) } label: {
                Label(Copy.Chat.confirmCancel, systemImage: Symbol.close)
            }
            .buttonStyle(.cobaltIcon(.small))
        }
        .disabled(answering)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var status: some View {
        let (symbol, text): (String, String) = switch card.status {
        case .yes: (Symbol.chatConfirmDone, Copy.Chat.confirmDone)
        case .no: (Symbol.chatConfirmKept, Copy.Chat.confirmKept)
        case .waiting, .expired: (Symbol.chatConfirmKept, Copy.Chat.confirmExpired)
        }
        return Label(text, systemImage: symbol)
            .font(CobaltType.caption)
            .foregroundStyle(CobaltColor.caption)
            .contentTransition(.opacity)
    }
}

/// Three dots that pulse while a reply has nothing to show yet.
struct ChatWorkingDots: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 8) {
            if reduceMotion {
                Image(systemName: "ellipsis").foregroundStyle(CobaltColor.caption)
            } else {
                ProgressView().controlSize(.small)
            }
            Text(Copy.Chat.working)
                .font(CobaltType.caption)
                .foregroundStyle(CobaltColor.caption)
        }
        .frame(minHeight: 24)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.updatesFrequently)
    }
}

// MARK: - a code step

/// "ran code · 0.8 s", collapsed; "running code…" with a spinner while it runs; "code failed" when it errored. Open, it
/// shows the code, what it logged, what it returned and its error, in monospace.
struct ChatStepRow: View {
    let step: ChatStep
    /// Inside a reply's open activity trail: no box of its own.
    var flat = false

    @State private var expanded = false

    private var title: String {
        // a job handed to the server (33.14): no code, just how it is going
        if step.kind == "job" {
            switch step.status {
            case .running: return Copy.Chat.jobWaiting
            case .error: return Copy.Chat.jobFailed(step.job?.status)
            case .done: return Copy.Chat.jobDone
            }
        }
        switch step.status {
        case .running: return Copy.Chat.running
        case .error: return Copy.Chat.failedStep
        case .done: return Copy.Chat.ran(seconds: step.durationMS.map { Double($0) / 1000 })
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            disclosure
            // every cobalt call of the step, open or closed (APP-API-CONTRACT 38)
            if !step.calls.isEmpty {
                ChatCallTrail(calls: step.calls)
                    .padding(.top, 2)
                    .padding(.bottom, 6)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.horizontal, flat ? 0 : 12)
        .padding(.vertical, flat ? 0 : 4)
        .background {
            if !flat { RoundedRectangle(cornerRadius: 10, style: .continuous).fill(CobaltColor.surface) }
        }
        .animation(Motion.card, value: expanded)
        .animation(Motion.card, value: step.calls.count)
        .accessibilityValue(Copy.Chat.stepA11y(title, expanded: expanded))
    }

    private var disclosure: some View {
        DisclosureGroup(isExpanded: $expanded) {
            VStack(alignment: .leading, spacing: 10) {
                if !step.code.isEmpty { section(Copy.Chat.code, step.code) }
                if !step.logs.isEmpty { section(Copy.Chat.logs, step.logs.joined(separator: "\n")) }
                if let result = step.result, !result.isEmpty { section(Copy.Chat.result, result) }
                if let error = step.error, !error.isEmpty { section(Copy.Chat.error, error, isError: true) }
            }
            .padding(.top, 8)
        } label: {
            HStack(spacing: 8) {
                if step.status == .running {
                    ProgressView().controlSize(.mini)
                } else {
                    Image(systemName: step.status == .error ? Symbol.chatCodeFailed : step.kind == "job" ? ChatCardTone.job.symbol : Symbol.chatCode)
                        .font(.system(size: 12))
                        .foregroundStyle(step.status == .error ? CobaltColor.errorText : CobaltColor.caption)
                        .accessibilityHidden(true)
                }
                Text(title)
                    .font(CobaltType.caption)
                    .foregroundStyle(step.status == .error ? CobaltColor.errorText : CobaltColor.caption)
                    .contentTransition(.opacity)
            }
            .frame(minHeight: 28, alignment: .leading)
            .contentShape(Rectangle())
        }
        // the system chevron ignored `.tint` (the app's monochrome accent won), so the style draws its own
        .disclosureGroupStyle(ChatStepDisclosureStyle())
    }

    private func section(_ name: String, _ text: String, isError: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(name).font(CobaltType.badge).foregroundStyle(CobaltColor.caption)
            ScrollView(.horizontal, showsIndicators: false) {
                Text(text)
                    .font(CobaltType.captionSmall)
                    .foregroundStyle(isError ? CobaltColor.errorText : CobaltColor.text)
                    .fixedSize(horizontal: true, vertical: true)
                    .textSelection(.enabled)
                    .padding(8)
            }
            .background(CobaltColor.bg.opacity(0.6), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
    }
}

// MARK: - shown and attached posts

/// A row of thumbnails of library posts, in the order the message lists them. A post the library no longer has (it is not in
/// the thread's map) is a `removed` tile that does nothing. A tap opens the post.
struct ChatPostStrip: View {
    let model: AppModel
    let ids: [String]
    let posts: [String: LibraryPost]
    let side: CGFloat
    let showsTitles: Bool
    /// Taller than wide (a reply's picks); nil is square.
    var height: CGFloat? = nil
    let open: (LibraryPost) -> Void

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(alignment: .top, spacing: side > 60 ? 8 : 4) {
                ForEach(Array(ids.enumerated()), id: \.offset) { _, id in
                    if let post = posts[id] {
                        ChatPostTile(model: model, post: post, side: side, showsTitle: showsTitles, height: height) { open(post) }
                    } else {
                        ChatRemovedTile(side: side, showsTitle: showsTitles, height: height)
                    }
                }
            }
        }
        .scrollClipDisabled()
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Copy.Chat.shownA11y)
    }
}

/// One post as a square picture (the library's `FacePicture`) with a play badge on a video and its title under it.
struct ChatPostTile: View {
    let model: AppModel
    let post: LibraryPost
    let side: CGFloat
    let showsTitle: Bool
    var height: CGFloat? = nil
    let action: () -> Void

    var body: some View {
        let row = LibraryRow(item: model.mediaItem(for: post))
        Button(action: action) {
            VStack(alignment: .leading, spacing: 5) {
                FacePicture(item: row.item, maxPixel: Int(max(side, height ?? side) * 3), gradient: 0)
                    .frame(width: side, height: height ?? side)
                    .overlay(alignment: .bottomLeading) { badge(row) }
                    .clipShape(RoundedRectangle(cornerRadius: height != nil ? 14 : side > 60 ? 10 : 6, style: .continuous))
                if showsTitle {
                    LibraryTitleText(row: row, size: 10.5, weight: .regular)
                        .frame(width: side, alignment: .leading)
                }
            }
        }
        .buttonStyle(ChatTilePress())
        .accessibilityLabel(row.title)
        .accessibilityHint(Copy.Chat.openPostA11yHint)
        .accessibilityAddTraits(.isButton)
    }

    @ViewBuilder
    private func badge(_ row: LibraryRow) -> some View {
        if side > 60, row.kind == .video || row.kind == .gallery {
            Image(systemName: row.kind == .video ? Symbol.chatPlay : Symbol.Gallery.gallery)
                .font(.system(size: 9, weight: .bold))
                .foregroundStyle(CobaltColor.badgeInk)
                .padding(6)
                .background(CobaltColor.badgeBack, in: Circle())
                .padding(6)
                .accessibilityHidden(true)
        }
    }
}

/// The tile of a post the library no longer has.
struct ChatRemovedTile: View {
    let side: CGFloat
    let showsTitle: Bool
    var height: CGFloat? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            RoundedRectangle(cornerRadius: side > 60 ? 10 : 6, style: .continuous)
                .fill(CobaltColor.surface)
                .overlay {
                    Image(systemName: Symbol.chatRemoved)
                        .font(.system(size: side * 0.28))
                        .foregroundStyle(CobaltColor.caption)
                }
                .frame(width: side, height: height ?? side)
            if showsTitle {
                Text(Copy.Chat.removed)
                    .font(Font.cobalt(10.5))
                    .foregroundStyle(CobaltColor.caption)
                    .frame(width: side, alignment: .leading)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Copy.Chat.removedA11y)
    }
}

private struct ChatTilePress: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.opacity(configuration.isPressed ? 0.8 : 1)
    }
}

/// A disclosure row whose chevron is caption grey and turns as it opens; the whole label toggles it.
private struct ChatStepDisclosureStyle: DisclosureGroupStyle {
    func makeBody(configuration: Configuration) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(Motion.card) { configuration.isExpanded.toggle() }
            } label: {
                HStack(spacing: 8) {
                    configuration.label
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(CobaltColor.caption)
                        .rotationEffect(.degrees(configuration.isExpanded ? 90 : 0))
                        .accessibilityHidden(true)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if configuration.isExpanded {
                configuration.content
                    .transition(.opacity)
            }
        }
    }
}
