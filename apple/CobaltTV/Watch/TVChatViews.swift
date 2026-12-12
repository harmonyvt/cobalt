import CobaltKit
import SwiftUI

// Read-only 10-foot merged chat sidebar for Apple TV.
// Supports 1-4 simultaneous channels via `TwitchStore.combinedChat` (or single-channel `TwitchStore.chat`),
// rendering deterministic per-channel color rails + letter marks, Twitch & 7TV badges, GPU Metal 7TV name
// paints (`SevenTvPaintShader.metal`), and animated Twitch / 7TV / BTTV / FFZ emotes including zero-width stacks.

enum TVChatMetrics {
    static let sidebarWidth: CGFloat = 450
    static let bodyFontSize: CGFloat = 22
    static let metaFontSize: CGFloat = 18
    static let emoteHeight: CGFloat = 38
    static let badgeHeight: CGFloat = 24
}

struct TVChatSidebar: View {
    let store: TwitchStore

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
                Text(statusLabel)
                    .font(TVFont.mono(16))
                    .foregroundStyle(TVColor.caption)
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

    private var messageStream: some View {
        ScrollViewReader { proxy in
            ScrollView(.vertical) {
                LazyVStack(alignment: .leading, spacing: 10) {
                    ForEach(lines) { line in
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
                    Color.clear
                        .frame(height: 1)
                        .id("tv-chat-bottom")
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
            }
            .scrollIndicators(.hidden)
            .onChange(of: lines.last?.id) { _, lastID in
                guard lastID != nil else { return }
                proxy.scrollTo("tv-chat-bottom", anchor: .bottom)
            }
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
                    messageFlow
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
            let hasRail = line.mentionsMe || channelAccent != nil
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
                messageFlow
            }
            .padding(.leading, hasRail ? 14 : 6)
            .padding(.trailing, 8)
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                if line.mentionsMe {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(TVColor.twitch.opacity(0.22))
                }
            }
            .overlay(alignment: .leading) {
                if line.mentionsMe {
                    Capsule()
                        .fill(TVColor.twitch)
                        .frame(width: 4)
                        .padding(.leading, 3)
                        .padding(.vertical, 4)
                } else if let accent = channelAccent {
                    Capsule()
                        .fill(TVColor.channelAccent(accent).opacity(0.9))
                        .frame(width: 3.5)
                        .padding(.leading, 3)
                        .padding(.vertical, 4)
                }
            }
            .opacity(line.deleted ? 0.4 : 1)
        }
    }

    private var messageFlow: some View {
        TVChatFlowLayout(horizontalSpacing: 6, verticalSpacing: 4) {
            if let accent = channelAccent {
                channelMarkBadge(accent)
            }

            ForEach(allBadges.indices, id: \.self) { idx in
                let badge = allBadges[idx]
                TVEmotePicture(
                    url: badge.url,
                    animated: badge.animated,
                    height: TVChatMetrics.badgeHeight
                )
            }

            authorNameView

            ForEach(Array(line.renderPieces.enumerated()), id: \.offset) { _, piece in
                renderPiece(piece)
            }
        }
    }

    private var allBadges: [ChatBadge] {
        if let sevenTvBadge {
            return line.badges + [sevenTvBadge]
        }
        return line.badges
    }

    private var resolvedNameRGB: UInt32 {
        let base = line.color ?? TwitchUsernameColorShifter.defaultTwitchColor(for: line.login)
        let shifted = TwitchUsernameColorShifter.shiftedIfColliding(base, avoiding: avoidAccentHues)
        return Self.legibleOnDark(shifted)
    }

    @ViewBuilder
    private var authorNameView: some View {
        let label = line.kind == .action ? line.displayName : "\(line.displayName):"
        let nameFont = Font.system(size: TVChatMetrics.bodyFontSize, weight: .bold)
        if let paint {
            TVSevenTvPaintedName(
                text: label,
                font: nameFont,
                paint: paint,
                fallbackRGB: resolvedNameRGB
            )
        } else {
            Text(label)
                .font(nameFont)
                .foregroundStyle(Color(tvHex: resolvedNameRGB))
        }
    }

    @ViewBuilder
    private func renderPiece(_ piece: ChatRenderPiece) -> some View {
        let textColor = line.kind == .action ? Color(tvHex: resolvedNameRGB) : TVColor.text
        switch piece {
        case .word(let word):
            Text(word)
                .font(.system(size: TVChatMetrics.bodyFontSize, weight: .regular))
                .italic(line.kind == .action)
                .strikethrough(line.deleted)
                .foregroundStyle(textColor)

        case .emote(let base, let overlays):
            ZStack {
                TVEmotePicture(
                    url: base.url,
                    animated: base.animated,
                    height: TVChatMetrics.emoteHeight
                )
                .frame(
                    width: max(TVChatMetrics.emoteHeight, TVChatMetrics.emoteHeight * CGFloat(base.aspect)),
                    height: TVChatMetrics.emoteHeight
                )

                ForEach(overlays.indices, id: \.self) { idx in
                    let over = overlays[idx]
                    TVEmotePicture(
                        url: over.url,
                        animated: over.animated,
                        height: TVChatMetrics.emoteHeight
                    )
                    .frame(
                        width: max(TVChatMetrics.emoteHeight, TVChatMetrics.emoteHeight * CGFloat(over.aspect)),
                        height: TVChatMetrics.emoteHeight
                    )
                }
            }

        case .mention(let name):
            Text("@\(name)")
                .font(.system(size: TVChatMetrics.bodyFontSize, weight: .semibold))
                .foregroundStyle(TVColor.focus)

        case .link(let url):
            Text(url.host(percentEncoded: false) ?? url.absoluteString)
                .font(.system(size: TVChatMetrics.bodyFontSize))
                .underline()
                .foregroundStyle(TVColor.focus)
        }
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

    /// Boosts very dark Twitch username colors so they remain crisp on Apple TV OLED dark backgrounds.
    private static func legibleOnDark(_ rgb: UInt32) -> UInt32 {
        var r = Double((rgb >> 16) & 0xFF) / 255.0
        var g = Double((rgb >> 8) & 0xFF) / 255.0
        var b = Double(rgb & 0xFF) / 255.0
        let lum = 0.2126 * r + 0.7152 * g + 0.0722 * b
        if lum < 0.34 {
            let boost = (0.34 - lum) * 0.9
            r = min(1, r + boost)
            g = min(1, g + boost)
            b = min(1, b + boost)
        }
        return (UInt32((r * 255).rounded()) << 16) | (UInt32((g * 255).rounded()) << 8) | UInt32((b * 255).rounded())
    }
}

// MARK: - 7TV Metal Paint Name Renderer

private struct TVSevenTvPaintedName: View {
    let text: String
    let font: Font
    let paint: SevenTvPaint
    let fallbackRGB: UInt32

    @Environment(\.lifecycle) private var lifecycle

    private var fallbackRGBA: SevenTvRGBA {
        let r = Float((fallbackRGB >> 16) & 0xFF) / 255.0
        let g = Float((fallbackRGB >> 8) & 0xFF) / 255.0
        let b = Float(fallbackRGB & 0xFF) / 255.0
        return SevenTvRGBA(r: r, g: g, b: b, a: 1.0)
    }

    var body: some View {
        if lifecycle.power.allowPaintShaders {
            let uniforms = SevenTvPaintShaderUniforms(paint: paint)
            let underlay = paint.color.map { SevenTvRGBA.unpack($0, minAlpha: 0.35) } ?? fallbackRGBA
            let base = Text(text)
                .font(font)
                .foregroundStyle(.white)
                .visualEffect { view, proxy in
                    view.colorEffect(
                        ShaderLibrary.sevenTvPaintFill(
                            .float2(proxy.size),
                            .float(0),
                            .float4(underlay.r, underlay.g, underlay.b, underlay.a),
                            .float(uniforms.animIntensity),
                            .floatArray(uniforms.layerFloats),
                            .floatArray(uniforms.stopFloats)
                        )
                    )
                }
            if uniforms.shadowCount > 0 {
                base.layerEffect(
                    ShaderLibrary.sevenTvPaintShadow(
                        .float(Float(uniforms.shadowCount)),
                        .floatArray(uniforms.shadowFloats)
                    ),
                    maxSampleOffset: CGSize(width: CGFloat(uniforms.shadowPadX), height: CGFloat(uniforms.shadowPadY))
                )
            } else {
                base
            }
        } else {
            Text(text)
                .font(font)
                .foregroundStyle(Color(tvHex: fallbackRGB))
        }
    }
}

// MARK: - Wrapping Flow Layout for Inline Badges + Names + Words + Emotes

private struct TVChatFlowLayout: Layout {
    var horizontalSpacing: CGFloat = 6
    var verticalSpacing: CGFloat = 4

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? 420
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(ProposedViewSize(width: maxWidth, height: nil))
            if x > 0 && x + size.width > maxWidth {
                x = 0
                y += rowHeight + verticalSpacing
                rowHeight = 0
            }
            x += size.width + horizontalSpacing
            rowHeight = max(rowHeight, size.height)
        }

        return CGSize(width: maxWidth, height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let maxWidth = bounds.width
        var rows: [[(LayoutSubview, CGSize)]] = [[]]
        var rowHeights: [CGFloat] = [0]
        var x: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(ProposedViewSize(width: maxWidth, height: nil))
            if x > 0 && x + size.width > maxWidth {
                rows.append([])
                rowHeights.append(0)
                x = 0
            }
            rows[rows.count - 1].append((subview, size))
            rowHeights[rowHeights.count - 1] = max(rowHeights[rowHeights.count - 1], size.height)
            x += size.width + horizontalSpacing
        }

        var y = bounds.minY
        for (rowIdx, row) in rows.enumerated() {
            let h = rowHeights[rowIdx]
            var rx = bounds.minX
            for (subview, size) in row {
                let offsetY = y + (h - size.height) / 2
                subview.place(
                    at: CGPoint(x: rx, y: offsetY),
                    proposal: ProposedViewSize(width: size.width, height: size.height)
                )
                rx += size.width + horizontalSpacing
            }
            y += h + verticalSpacing
        }
    }
}
