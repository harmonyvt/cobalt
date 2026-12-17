import CobaltKit
import SwiftUI

// Read-only 10-foot merged chat sidebar for Apple TV.
// Supports 1-4 simultaneous channels via `TwitchStore.combinedChat` (or single-channel `TwitchStore.chat`),
// rendering deterministic per-channel color rails + letter marks, Twitch & 7TV badges, full GPU Metal 7TV name
// paints (`TVSevenTvPaintedLabel` + `SevenTvPaintShader.metal`), and animated Twitch / 7TV / BTTV / FFZ emotes
// including zero-width stacks.

enum TVChatMetrics {
    static let sidebarWidth: CGFloat = 450
    static let bodyFontSize: CGFloat = 22
    static let metaFontSize: CGFloat = 18
    static let emoteHeight: CGFloat = 38
    static let badgeHeight: CGFloat = 24
    static let flowSpacing: CGFloat = 6
    static let flowLineSpacing: CGFloat = 4
    static let bodyFont = Font.system(size: bodyFontSize, weight: .regular)
    static let nameFont = Font.system(size: bodyFontSize, weight: .bold)
}

struct TVChatSidebar: View {
    let store: TwitchStore

    @Environment(\.lifecycle) private var lifecycle

    /// Deduplicated newest-first list of 7TV emotes appearing in recent live chat lines (supports both single and
    /// multi-stream merged chat), for quick-add flows from the Watch HUD / Pause Mode.
    @MainActor
    static func recentSevenTvEmotes(from store: TwitchStore) -> [ChatEmote] {
        let sourceLines = store.isDualStream
            ? store.combinedChat.visibleLines
            : (store.chat?.lines ?? [])
        var seen = Set<String>()
        var out: [ChatEmote] = []
        for line in sourceLines.reversed() {
            for fragment in line.fragments {
                let emotes: [ChatEmote]
                switch fragment {
                case .emote(let emote):
                    emotes = [emote]
                case .stack(let base, let overlays):
                    emotes = [base] + overlays
                default:
                    emotes = []
                }
                for emote in emotes where emote.asHit != nil && seen.insert(emote.id).inserted {
                    out.append(emote)
                }
            }
        }
        return out
    }

    private var isMerged: Bool { store.isDualStream }
    private var combined: TwitchCombinedChatModel { store.combinedChat }

    private var lines: [TwitchChatLine] {
        if isMerged {
            return combined.visibleLines
        }
        return store.chat?.lines ?? []
    }

    private var status: TwitchChatStatus {
        isMerged ? combined.headerStatus : store.chatStatus
    }

    private var avoidAccentHues: [Double] {
        isMerged ? combined.activeAccentHues : []
    }

    private var roomModes: [String] {
        guard !isMerged else { return [] }
        let room = store.chatRoom
        var out: [String] = []
        if room.slowSeconds > 0 { out.append("slow \(room.slowSeconds)s") }
        if room.emoteOnly { out.append("emote-only") }
        if room.subsOnly { out.append("subs-only") }
        if room.followersOnlyMinutes >= 0 { out.append("followers-only") }
        return out
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().overlay(Color.white.opacity(0.08))
            messageStream
        }
        .background(Color(tvHex: 0x0C0C0E).opacity(0.94))
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Circle()
                    .fill(statusColor)
                    .frame(width: 10, height: 10)
                Text(isMerged ? "MERGED CHAT" : "LIVE CHAT")
                    .font(TVFont.mono(19, weight: .semibold))
                    .foregroundStyle(TVColor.text)
                Spacer()
                if !lifecycle.power.allowAnimatedEmotes {
                    Text("emotes paused · \(lifecycle.power.reason.shortLabel)")
                        .font(TVFont.mono(13, weight: .semibold))
                        .foregroundStyle(TVColor.warning)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 3)
                        .background(TVColor.warning.opacity(0.16), in: Capsule())
                        .lineLimit(1)
                } else {
                    Text(statusLabel)
                        .font(TVFont.mono(16))
                        .foregroundStyle(TVColor.caption)
                }
            }

            if isMerged {
                HStack(spacing: 8) {
                    filterChip(label: "All", color: TVColor.text, selected: combined.filter == .all)
                    ForEach(combined.orderedAccents, id: \.channel) { accent in
                        let isSelected = combined.filter == .channel(accent.channel)
                        filterChip(
                            label: "\(accent.mark) \(accent.displayName)",
                            color: TVColor.channelAccent(accent),
                            selected: isSelected
                        )
                    }
                }
                .lineLimit(1)
            } else if !roomModes.isEmpty {
                HStack(spacing: 8) {
                    ForEach(roomModes, id: \.self) { mode in
                        Text(mode)
                            .font(TVFont.mono(14, weight: .semibold))
                            .foregroundStyle(TVColor.twitch)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 3)
                            .background(TVColor.twitch.opacity(0.16), in: Capsule())
                            .overlay(
                                Capsule()
                                    .strokeBorder(TVColor.twitch.opacity(0.35), lineWidth: 1)
                            )
                    }
                }
                .lineLimit(1)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 16)
    }

    private func filterChip(label: String, color: Color, selected: Bool) -> some View {
        Text(label)
            .font(TVFont.mono(15, weight: selected ? .semibold : .regular))
            .lineLimit(1)
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .foregroundStyle(selected ? .black : color)
            .background(selected ? color : color.opacity(0.14), in: Capsule())
    }

    /// Keep the 10-foot read-only sidebar tightly bounded so LazyVStack stays light on RAM and never strands
    /// its scroll offset when `PowerPolicy` trims the store's backing line buffer under memory pressure.
    private static let maxRenderedLines = 60

    private var visibleLines: [TwitchChatLine] {
        let all = lines
        if all.count <= Self.maxRenderedLines {
            return all
        }
        return Array(all.suffix(Self.maxRenderedLines))
    }

    private var messageStream: some View {
        let shown = visibleLines
        return Group {
            if shown.isEmpty {
                emptyChatPlaceholder
            } else {
                ScrollViewReader { proxy in
                    ScrollView(.vertical) {
                        LazyVStack(alignment: .leading, spacing: 10) {
                            ForEach(shown) { line in
                                let accent = isMerged ? combined.accent(for: line.channel) : nil
                                let paint = paint(for: line)
                                let sevenBadge = sevenTvBadge(for: line)
                                TVChatRow(
                                    line: line,
                                    paint: paint,
                                    sevenTvBadge: sevenBadge,
                                    channelAccent: accent,
                                    avoidAccentHues: avoidAccentHues
                                )
                                .equatable()
                                .id(line.id)
                            }
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 12)
                    }
                    .defaultScrollAnchor(.bottom)
                    .scrollIndicators(.hidden)
                    .onAppear {
                        scrollToLatest(proxy: proxy, lastID: shown.last?.id)
                    }
                    .onScrollGeometryChange(for: CGSize.self) { g in
                        CGSize(width: g.containerSize.height, height: g.contentSize.height)
                    } action: { _, _ in
                        scrollToLatest(proxy: proxy, lastID: visibleLines.last?.id)
                    }
                    .onChange(of: shown.last?.id) { _, lastID in
                        scrollToLatest(proxy: proxy, lastID: lastID)
                    }
                    .onChange(of: shown.count) { _, _ in
                        scrollToLatest(proxy: proxy, lastID: visibleLines.last?.id)
                    }
                    .onChange(of: combined.filter) { _, _ in
                        scrollToLatest(proxy: proxy, lastID: visibleLines.last?.id)
                    }
                    .onChange(of: isMerged) { _, _ in
                        scrollToLatest(proxy: proxy, lastID: visibleLines.last?.id)
                    }
                }
            }
        }
    }

    private func scrollToLatest(proxy: ScrollViewProxy, lastID: String?) {
        guard let lastID else { return }
        var tx = Transaction(animation: nil)
        tx.disablesAnimations = true
        withTransaction(tx) {
            proxy.scrollTo(lastID, anchor: .bottom)
        }
    }

    private var emptyChatPlaceholder: some View {
        VStack(spacing: 12) {
            if case .connecting = status {
                ProgressView()
                    .tint(TVColor.caption)
            } else if case .reconnecting = status {
                ProgressView()
                    .tint(TVColor.warning)
            }
            Text(emptyStatusMessage)
                .font(TVFont.mono(18))
                .foregroundStyle(TVColor.caption)
                .multilineTextAlignment(.center)
        }
        .padding(.horizontal, 28)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var emptyStatusMessage: String {
        if store.isChatPaused { return "chat paused" }
        switch status {
        case .connecting:
            return "joining chat…"
        case .reconnecting(let s):
            return "reconnecting in \(s)s…"
        case .failed:
            return "chat offline"
        case .joined:
            if isMerged, case .channel(let ch) = combined.filter {
                return "waiting for \(combined.displayName(for: ch)) chat…"
            }
            return "waiting for messages…"
        case .idle:
            return "connecting to chat…"
        }
    }

    private func paint(for line: TwitchChatLine) -> SevenTvPaint? {
        if isMerged {
            return combined.paint(for: line)
        }
        return store.chat?.paints[line.login.lowercased()]
    }

    private func sevenTvBadge(for line: TwitchChatLine) -> ChatBadge? {
        if isMerged {
            return combined.sevenTvBadge(for: line)
        }
        return store.chat?.sevenTvBadges[line.login.lowercased()]
    }

    private var statusColor: Color {
        switch status {
        case .joined: TVColor.success
        case .connecting, .reconnecting: TVColor.warning
        case .failed: TVColor.error
        case .idle: TVColor.caption
        }
    }

    private var statusLabel: String {
        switch status {
        case .joined: "read-only"
        case .connecting: "connecting…"
        case .reconnecting(let s): "reconnecting (\(s)s)"
        case .failed: "offline"
        case .idle: "idle"
        }
    }
}

// MARK: - Single TV Chat Row (Equatable, narrow inputs per ARCHITECTURE.md Rule 3)

struct TVChatRow: View, Equatable {
    let line: TwitchChatLine
    let paint: SevenTvPaint?
    let sevenTvBadge: ChatBadge?
    let channelAccent: TwitchChannelAccent?
    let avoidAccentHues: [Double]

    nonisolated static func == (lhs: TVChatRow, rhs: TVChatRow) -> Bool {
        lhs.line == rhs.line
            && lhs.paint == rhs.paint
            && lhs.sevenTvBadge == rhs.sevenTvBadge
            && lhs.channelAccent == rhs.channelAccent
            && lhs.avoidAccentHues == rhs.avoidAccentHues
    }

    @Environment(\.lifecycle) private var lifecycle

    var body: some View {
        switch line.kind {
        case .system:
            HStack(spacing: 8) {
                if let accent = channelAccent {
                    channelMarkBadge(accent)
                }
                Text(line.plainText)
                    .font(TVFont.mono(TVChatMetrics.metaFontSize))
                    .foregroundStyle(TVColor.caption)
            }
            .frame(maxWidth: .infinity, alignment: .center)
            .padding(.vertical, 4)

        case .notice(let noticeText):
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    if let accent = channelAccent {
                        channelMarkBadge(accent)
                    }
                    Text(noticeText)
                        .font(.system(size: 19, weight: .semibold))
                        .foregroundStyle(TVColor.twitch)
                }
                if !line.fragments.isEmpty {
                    messageContent
                }
            }
            .padding(.leading, 14)
            .padding(.trailing, 10)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                LinearGradient(
                    colors: [TVColor.twitch.opacity(0.24), TVColor.twitch.opacity(0.05)],
                    startPoint: .leading,
                    endPoint: .trailing
                ),
                in: RoundedRectangle(cornerRadius: 12, style: .continuous)
            )
            .overlay(alignment: .leading) {
                let stripe = channelAccent.map { TVColor.channelAccent($0) } ?? TVColor.twitch
                Capsule()
                    .fill(stripe)
                    .frame(width: 4)
                    .padding(.leading, 3)
                    .padding(.vertical, 6)
            }

        case .message, .action:
            let hasRail = line.mentionsMe || channelAccent != nil || line.mine
            VStack(alignment: .leading, spacing: 4) {
                if let reply = line.replyTo {
                    HStack(spacing: 6) {
                        Image(systemName: "arrowshape.turn.up.left.fill")
                            .font(.system(size: 13))
                        Text("@\(reply.displayName): \(reply.text)")
                            .lineLimit(1)
                    }
                    .font(.system(size: 16))
                    .foregroundStyle(TVColor.caption)
                }
                messageContent
            }
            .padding(.leading, hasRail ? 14 : 6)
            .padding(.trailing, 8)
            .padding(.vertical, line.mentionsMe ? 6 : 4)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                if let wash = rowWash {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(wash)
                }
            }
            .overlay(alignment: .leading) {
                if hasRail {
                    leadingRail
                }
            }
            .opacity(line.deleted ? 0.4 : 1)
        }
    }

    private var rowWash: LinearGradient? {
        if line.mentionsMe {
            return LinearGradient(
                colors: [TVColor.twitch.opacity(0.26), TVColor.twitch.opacity(0.05)],
                startPoint: .leading,
                endPoint: .trailing
            )
        }
        if line.mine {
            return LinearGradient(
                colors: [Color.white.opacity(0.085), Color.white.opacity(0.015)],
                startPoint: .leading,
                endPoint: .trailing
            )
        }
        return nil
    }

    @ViewBuilder
    private var leadingRail: some View {
        if line.mentionsMe {
            Capsule()
                .fill(TVColor.twitch)
                .frame(width: 4)
                .shadow(color: TVColor.twitch.opacity(0.65), radius: 4)
                .padding(.leading, 3)
                .padding(.vertical, 4)
        } else if let accent = channelAccent {
            Capsule()
                .fill(TVColor.channelAccent(accent).opacity(0.9))
                .frame(width: 3.5)
                .padding(.leading, 3)
                .padding(.vertical, 4)
        } else if line.mine {
            Capsule()
                .fill(TVColor.caption.opacity(0.55))
                .frame(width: 3.5)
                .padding(.leading, 3)
                .padding(.vertical, 4)
        }
    }

    // MARK: - Name / Paint Styling

    private var fallbackNameRGBA: SevenTvRGBA {
        TVSevenTvPalette.rgbaValues(line.color, login: line.login, dark: true, avoiding: avoidAccentHues)
    }

    private var fallbackNameColor: Color {
        let c = fallbackNameRGBA
        return Color(.sRGB, red: Double(c.r), green: Double(c.g), blue: Double(c.b), opacity: Double(c.a))
    }

    private var plainNameColor: Color {
        if let paint {
            return TVSevenTvPalette.solidFallbackColor(paint: paint, fallback: fallbackNameRGBA)
        }
        return fallbackNameColor
    }

    private var usesPaintShader: Bool {
        paint != nil && lifecycle.power.allowPaintShaders
    }

    private var actionMessageStyle: AnyShapeStyle {
        if let paint, lifecycle.power.allowPaintShaders, let style = TVSevenTvPalette.style(for: paint) {
            return style
        }
        return AnyShapeStyle(fallbackNameColor)
    }

    // MARK: - Word-Run Coalescing & Plain-Text Fast Path

    /// Coalesced flow items merging consecutive plain `.word` tokens into compact wrapped text runs so rows create
    /// 5-10x fewer SwiftUI subviews while preserving inline wrapping, `@mention` pills, emotes, and links.
    private enum CoalescedPiece {
        case textRun(String)
        case mention(String)
        case link(URL)
        case emote(ChatEmote, [ChatEmote])
    }

    private var isPlainTextOnly: Bool {
        channelAccent == nil
            && !line.mentionsMe
            && line.badges.isEmpty
            && sevenTvBadge == nil
            && !usesPaintShader
            && (line.kind == .message || line.kind == .action)
            && line.renderPieces.allSatisfy {
                if case .word = $0 { return true }
                return false
            }
    }

    private var coalescedPieces: [CoalescedPiece] {
        var out: [CoalescedPiece] = []
        out.reserveCapacity(max(1, line.renderPieces.count / 2))
        var run = ""
        var wordsInRun = 0
        let maxRunChars = 16
        let maxWordsPerRun = 3

        func flushRun() {
            if !run.isEmpty {
                out.append(.textRun(run))
                run.removeAll(keepingCapacity: true)
                wordsInRun = 0
            }
        }

        for piece in line.renderPieces {
            switch piece {
            case .word(let word):
                if run.isEmpty {
                    run = word
                    wordsInRun = 1
                } else if run.count + 1 + word.count <= maxRunChars && wordsInRun < maxWordsPerRun {
                    run.append(" ")
                    run.append(word)
                    wordsInRun += 1
                } else {
                    flushRun()
                    run = word
                    wordsInRun = 1
                }
            case .mention(let m):
                flushRun()
                out.append(.mention(m))
            case .link(let url):
                flushRun()
                out.append(.link(url))
            case .emote(let base, let overlays):
                flushRun()
                out.append(.emote(base, overlays))
            }
        }
        flushRun()
        return out
    }

    private func pieceIdentity(_ piece: CoalescedPiece, offset: Int) -> String {
        switch piece {
        case .textRun: return "t-\(offset)"
        case .mention(let m): return "m-\(offset)-\(m)"
        case .link(let u): return "l-\(offset)-\(u.absoluteString)"
        case .emote(let base, let over):
            if over.isEmpty { return "e-\(offset)-\(base.id)" }
            return "e-\(offset)-\(base.id)-\(over.map(\.id).joined(separator: "+"))"
        }
    }

    @ViewBuilder
    private var messageContent: some View {
        if isPlainTextOnly {
            plainTextMessage
        } else {
            let pieces = coalescedPieces
            TVChatFlowLayout(
                horizontalSpacing: TVChatMetrics.flowSpacing,
                verticalSpacing: TVChatMetrics.flowLineSpacing
            ) {
                if let accent = channelAccent {
                    channelMarkBadge(accent)
                }
                if line.mentionsMe {
                    mentionMicroBadge
                }
                ForEach(Array(line.badges.enumerated()), id: \.element.id) { _, badge in
                    badgeView(badge)
                }
                if let sevenTvBadge {
                    badgeView(sevenTvBadge)
                }
                nameWithOptionalColonView
                ForEach(Array(pieces.enumerated()), id: \.offset) { offset, piece in
                    renderPiece(piece)
                        .id(pieceIdentity(piece, offset: offset))
                }
            }
        }
    }

    /// Single-`Text` fast path for plain-text lines (zero `TVChatFlowLayout` passes, 1 subview total).
    private var plainTextMessage: some View {
        let body = line.renderPieces.compactMap { piece -> String? in
            if case .word(let word) = piece { return word }
            return nil
        }.joined(separator: " ")

        let namePart = Text(line.displayName)
            .font(TVChatMetrics.nameFont)
            .foregroundStyle(plainNameColor)

        if line.kind == .action {
            let bodyPart = Text(body.isEmpty ? "" : " \(body)")
                .font(TVChatMetrics.bodyFont)
                .italic()
                .foregroundStyle(fallbackNameColor)
                .strikethrough(line.deleted)
            return Text("\(namePart)\(bodyPart)")
                .lineSpacing(TVChatMetrics.flowLineSpacing)
                .fixedSize(horizontal: false, vertical: true)
        } else {
            let colonPart = Text(body.isEmpty ? ":" : ": ")
                .font(TVChatMetrics.bodyFont)
                .foregroundStyle(TVColor.caption)
            let bodyPart = Text(body)
                .font(TVChatMetrics.bodyFont)
                .foregroundStyle(TVColor.text)
                .strikethrough(line.deleted)
            return Text("\(namePart)\(colonPart)\(bodyPart)")
                .lineSpacing(TVChatMetrics.flowLineSpacing)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private var nameWithOptionalColonView: some View {
        if let paint, lifecycle.power.allowPaintShaders {
            TVSevenTvPaintedLabel(
                text: line.displayName,
                font: TVChatMetrics.nameFont,
                paint: paint,
                fallback: fallbackNameRGBA
            )
            if line.kind == .message {
                Text(":")
                    .font(TVChatMetrics.bodyFont)
                    .foregroundStyle(TVColor.caption)
                    .padding(.leading, -TVChatMetrics.flowSpacing)
            }
        } else if line.kind == .message {
            let namePart = Text(line.displayName)
                .font(TVChatMetrics.nameFont)
                .foregroundStyle(plainNameColor)
            let colonPart = Text(":")
                .font(TVChatMetrics.bodyFont)
                .foregroundStyle(TVColor.caption)
            Text("\(namePart)\(colonPart)")
        } else {
            Text(line.displayName)
                .font(TVChatMetrics.nameFont)
                .foregroundStyle(plainNameColor)
        }
    }

    private func badgeView(_ badge: ChatBadge) -> some View {
        TVEmotePicture(
            url: badge.url,
            animated: badge.animated,
            height: TVChatMetrics.badgeHeight
        )
        .frame(width: TVChatMetrics.badgeHeight, height: TVChatMetrics.badgeHeight)
        .accessibilityLabel(badge.title)
    }

    @ViewBuilder
    private func renderPiece(_ piece: CoalescedPiece) -> some View {
        switch piece {
        case .textRun(let run):
            Text(run)
                .font(TVChatMetrics.bodyFont)
                .italic(line.kind == .action)
                .strikethrough(line.deleted)
                .foregroundStyle(line.kind == .action ? actionMessageStyle : AnyShapeStyle(TVColor.text))

        case .emote(let base, let overlays):
            TVChatEmoteView(emote: base, over: overlays, height: TVChatMetrics.emoteHeight)

        case .mention(let name):
            Text("@\(name)")
                .font(.system(size: TVChatMetrics.bodyFontSize, weight: .semibold))
                .foregroundStyle(TVColor.text)
                .padding(.horizontal, 6)
                .padding(.vertical, 1)
                .background(
                    line.mentionsMe ? TVColor.twitch.opacity(0.28) : TVColor.elevated,
                    in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                )

        case .link(let url):
            Text(url.host(percentEncoded: false) ?? url.absoluteString)
                .font(TVChatMetrics.bodyFont)
                .underline()
                .foregroundStyle(TVColor.focus)
                .lineLimit(1)
        }
    }

    private var mentionMicroBadge: some View {
        Text("@")
            .font(.system(size: 14, weight: .heavy, design: .rounded))
            .foregroundStyle(TVColor.twitch)
            .frame(width: 24, height: 24)
            .background(TVColor.twitch.opacity(0.22), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(TVColor.twitch.opacity(0.45), lineWidth: 1)
            )
            .accessibilityHidden(true)
    }

    private func channelMarkBadge(_ accent: TwitchChannelAccent) -> some View {
        let color = TVColor.channelAccent(accent)
        return Text(accent.mark)
            .font(TVFont.mono(15, weight: .semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(color.opacity(0.18), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
    }
}

// MARK: - Inline Emote + Zero-Width Stack View (Parity with iOS TwitchEmoteView)

struct TVChatEmoteView: View {
    let emote: ChatEmote
    var over: [ChatEmote] = []
    var height: CGFloat = TVChatMetrics.emoteHeight

    private var width: CGFloat {
        height * CGFloat(max(0.5, min(4, emote.aspect)))
    }

    var body: some View {
        ZStack {
            picture(emote, width: width)
            ForEach(Array(over.enumerated()), id: \.offset) { _, top in
                picture(top, width: height * CGFloat(max(0.5, min(4, top.aspect))))
            }
        }
        .frame(width: width, height: height)
        .accessibilityLabel(([emote] + over).map(\.name).joined(separator: " "))
    }

    private func picture(_ e: ChatEmote, width: CGFloat) -> some View {
        // Keep tall/narrow emotes sharp at `height * 2` while capping wide emotes at `96 * 2` (192 px bucket)
        // so animated 7TV emotes stay inside the cached hub fast path and render at full `width × height`.
        let maxPixel = Int((max(height, min(width, 96)) * 2).rounded())
        return TVEmotePicture(
            url: e.url,
            animated: e.animated,
            height: height,
            maxPixelOverride: maxPixel,
            fixedFrame: false
        )
        .frame(width: width, height: height)
        .clipped()
    }
}

// MARK: - Cached Wrapping Flow Layout for Inline Badges + Names + Words + Emotes

/// Wraps children left-to-right, centering each line vertically. Caches natural subview sizes and the last arranged
/// rows across `sizeThatFits` -> `placeSubviews` (matching iOS `TwitchFlow`) so fast multi-stream chats stay at 60 fps.
private struct TVChatFlowLayout: Layout {
    var horizontalSpacing: CGFloat = 6
    var verticalSpacing: CGFloat = 4

    struct Cache {
        var naturalSizes: [CGSize] = []
        var lastWidth: CGFloat = -1
        var lastRows: [Row] = []
    }

    struct Item {
        var index: Int
        var size: CGSize
    }

    struct Row {
        var items: [Item] = []
        var width: CGFloat = 0
        var height: CGFloat = 0
    }

    func makeCache(subviews: Subviews) -> Cache {
        var cache = Cache()
        cache.naturalSizes = subviews.map { $0.sizeThatFits(.unspecified) }
        return cache
    }

    func updateCache(_ cache: inout Cache, subviews: Subviews) {
        cache.naturalSizes = subviews.map { $0.sizeThatFits(.unspecified) }
        cache.lastWidth = -1
        cache.lastRows = []
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
        let rows = arrange(width: proposal.width ?? .infinity, subviews: subviews, cache: &cache)
        let height = rows.reduce(0) { $0 + $1.height } + verticalSpacing * CGFloat(max(0, rows.count - 1))
        let width = rows.map(\.width).max() ?? 0
        return CGSize(width: proposal.width ?? width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) {
        let rows = arrange(width: bounds.width, subviews: subviews, cache: &cache)
        var y = bounds.minY
        for row in rows {
            var x = bounds.minX
            for item in row.items {
                let size = item.size
                subviews[item.index].place(
                    at: CGPoint(x: x, y: y + (row.height - size.height) / 2),
                    proposal: ProposedViewSize(width: size.width, height: size.height)
                )
                x += size.width + horizontalSpacing
            }
            y += row.height + verticalSpacing
        }
    }

    private func arrange(width: CGFloat, subviews: Subviews, cache: inout Cache) -> [Row] {
        if cache.naturalSizes.count != subviews.count {
            cache.naturalSizes = subviews.map { $0.sizeThatFits(.unspecified) }
            cache.lastWidth = -1
        }
        if cache.lastWidth == width {
            return cache.lastRows
        }
        var rows: [Row] = []
        var row = Row()
        for i in subviews.indices {
            var size = cache.naturalSizes[i]
            if size.width > width {
                // Very long word or URL: wrap inside the available row width.
                size = subviews[i].sizeThatFits(ProposedViewSize(width: width, height: nil))
                size.width = min(size.width, width)
            }
            let needed = row.items.isEmpty ? size.width : row.width + horizontalSpacing + size.width
            if needed > width, !row.items.isEmpty {
                rows.append(row)
                row = Row()
            }
            row.width = row.items.isEmpty ? size.width : row.width + horizontalSpacing + size.width
            row.height = max(row.height, size.height)
            row.items.append(Item(index: i, size: size))
        }
        if !row.items.isEmpty {
            rows.append(row)
        }
        if width.isFinite {
            cache.lastWidth = width
            cache.lastRows = rows
        }
        return rows
    }
}
