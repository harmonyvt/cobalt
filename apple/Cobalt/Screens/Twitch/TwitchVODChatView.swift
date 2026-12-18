import CobaltKit
import SwiftUI

// Synchronized VOD chat replay pane reusing `TwitchChatRow`, `SevenTvPaintedLabel`, `EmotePicture`,
// and `TwitchEmoteInspectorSheet` (apple/ARCHITECTURE.md rules 2 & 3).
//
// Features:
//   - Header with `chat replay`, `7tv` badge, `synced` / `paused` indicator, and optional compact chat-expand toggle.
//   - Tappable timestamp chip (`1:14:19`) on each line to seek the VOD directly.
//   - Scroll-phase follow/pause state machine (`"paused · N new"` / `"jump to playhead"` Clear Liquid Glass capsule).
//   - Read-only tap-to-inspect on any emote or zero-width combo (Copy name, Add to 7TV set, Open on 7tv.app).

struct TwitchVODChatView: View {
    let snapshot: TwitchVODChatSnapshot
    let canAddEmotes: Bool
    var showExpandToggle: Bool = false
    var isChatExpanded: Bool = false
    var onToggleExpandChat: (() -> Void)? = nil
    let onSeekTo: (Double) -> Void
    let onAddEmote: (ChatEmote) -> Void
    let onTapEmote: (ChatEmote, [ChatEmote]) -> Void

    @Environment(\.lifecycle) private var lifecycle
    @State private var following = true
    @State private var atBottom = true
    @State private var isUserDragging = false
    @State private var pausedAtID: String?

    private static let bottomAnchor = "twitch-vod-chat-bottom"

    private var lines: [TwitchChatLine] { snapshot.lines }

    private var newSincePause: Int {
        guard !following, let pausedAtID, let idx = lines.lastIndex(where: { $0.id == pausedAtID }) else {
            return 0
        }
        return max(0, lines.count - 1 - idx)
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().overlay(CobaltColor.border.opacity(0.6))
            chatBody
        }
        .background(CobaltColor.bg)
    }

    private var header: some View {
        HStack(spacing: 7) {
            Image(systemName: Symbol.Twitch.chat)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(CobaltColor.caption)
            Text(Copy.TwitchVOD.chatReplay)
                .font(Font.cobalt(13, .semibold))
                .foregroundStyle(CobaltColor.text)
                .lineLimit(1)
            Text(Copy.TwitchVOD.sevenTvBadge)
                .font(.system(size: 10, weight: .bold, design: .monospaced))
                .foregroundStyle(TwitchChatPalette.twitch)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(TwitchChatPalette.twitch.opacity(0.16), in: Capsule())

            Spacer(minLength: 4)

            statusBadge

            if showExpandToggle, let onToggleExpandChat {
                Button(action: onToggleExpandChat) {
                    Image(systemName: isChatExpanded ? "chevron.down" : "chevron.up")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(CobaltColor.caption)
                        .frame(width: 30, height: 30)
                        .background(CobaltColor.surface, in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isChatExpanded ? Copy.TwitchVOD.showControls : Copy.TwitchVOD.expandChat)
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 36)
    }

    @ViewBuilder
    private var statusBadge: some View {
        switch snapshot.status {
        case .loading:
            HStack(spacing: 4) {
                ProgressView().controlSize(.mini)
                Text(Copy.Twitch.connecting)
                    .font(Font.cobalt(11))
                    .foregroundStyle(CobaltColor.caption)
            }
        case .failed(let msg):
            Text(msg)
                .font(Font.cobalt(11))
                .foregroundStyle(CobaltColor.errorText)
                .lineLimit(1)
        case .unavailable:
            Text(Copy.TwitchVOD.noChatReplay)
                .font(Font.cobalt(11))
                .foregroundStyle(CobaltColor.caption)
                .lineLimit(1)
        case .idle, .ready:
            Text(following ? Copy.TwitchVOD.synced : Copy.Twitch.paused)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(following ? CobaltColor.caption : Color.orange)
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(
                    (following ? CobaltColor.surface : Color.orange.opacity(0.16)),
                    in: Capsule()
                )
        }
    }

    private var chatBody: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 1) {
                    if lines.isEmpty, snapshot.status == .unavailable {
                        Text(Copy.TwitchVOD.noChatReplay)
                            .font(Font.cobalt(12.5))
                            .foregroundStyle(CobaltColor.caption)
                            .frame(maxWidth: .infinity, alignment: .center)
                            .padding(.vertical, 32)
                    } else {
                        ForEach(lines) { line in
                            let stamp = line.vodOffsetSeconds.map { TwitchVODAddress.formatClock($0) }
                            TwitchChatRow(
                                line: line,
                                paint: snapshot.paints[line.login],
                                sevenTvBadge: snapshot.sevenTvBadges[line.login],
                                canAddEmotes: canAddEmotes,
                                paused: isUserDragging,
                                vodTimestamp: stamp,
                                onReply: nil,
                                onAddEmote: onAddEmote,
                                onTapEmote: onTapEmote,
                                onTapTimestamp: line.vodOffsetSeconds.map { offset in
                                    {
                                        following = true
                                        pausedAtID = nil
                                        onSeekTo(offset)
                                    }
                                }
                            )
                            .equatable()
                        }
                    }
                    Color.clear.frame(height: 1).id(Self.bottomAnchor)
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 6)
            }
            .defaultScrollAnchor(.bottom, for: .alignment)
            .defaultScrollAnchor(.top, for: .sizeChanges)
            .defaultScrollAnchor(.top, for: .initialOffset)
            .onScrollGeometryChange(for: Bool.self) { g in
                g.visibleRect.maxY >= g.contentSize.height - 72
            } action: { _, now in
                atBottom = now
            }
            .onScrollGeometryChange(for: CGSize.self) { g in
                CGSize(width: g.containerSize.height, height: g.contentSize.height)
            } action: { _, _ in
                if following && !isUserDragging {
                    scrollToBottomImmediately(proxy: proxy)
                }
            }
            .onScrollPhaseChange { old, new in
                let dragging = new == .tracking || new == .interacting
                if isUserDragging != dragging {
                    isUserDragging = dragging
                }
                if dragging {
                    if following { pausedAtID = lines.last?.id }
                    following = false
                } else if new == .idle, old == .interacting || old == .decelerating || old == .tracking {
                    following = atBottom
                    if following { pausedAtID = nil }
                }
            }
            .onChange(of: lines.last?.id) {
                if following && !isUserDragging {
                    scrollToBottomImmediately(proxy: proxy)
                }
            }
            .overlay(alignment: .bottom) {
                if !following {
                    Button {
                        following = true
                        pausedAtID = nil
                        if lifecycle.power.isConserving {
                            scrollToBottomImmediately(proxy: proxy)
                        } else {
                            withAnimation(.snappy) { proxy.scrollTo(Self.bottomAnchor, anchor: .bottom) }
                        }
                    } label: {
                        Label(
                            newSincePause > 0
                                ? "\(Copy.Twitch.paused) · \(Copy.Twitch.newLines(newSincePause))"
                                : Copy.TwitchVOD.jumpToPlayhead,
                            systemImage: Symbol.Twitch.down
                        )
                        .font(Font.cobalt(12.5, .semibold).monospacedDigit())
                        .padding(.horizontal, 14)
                        .frame(minHeight: 34)
                        .foregroundStyle(.white)
                        .mediaGlassCapsule(tint: TwitchChatPalette.twitch)
                        .shadow(color: .black.opacity(0.28), radius: 8, y: 3)
                    }
                    .buttonStyle(.plain)
                    .padding(.bottom, 10)
                    .transition(.opacity)
                    .accessibilityIdentifier("twitch.vod.chat.jumpToPlayhead")
                }
            }
        }
    }

    private func scrollToBottomImmediately(proxy: ScrollViewProxy) {
        var tx = Transaction()
        tx.disablesAnimations = true
        withTransaction(tx) {
            proxy.scrollTo(Self.bottomAnchor, anchor: .bottom)
        }
    }
}
