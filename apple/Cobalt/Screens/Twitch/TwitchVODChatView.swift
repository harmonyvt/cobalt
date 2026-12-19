import CobaltKit
import SwiftUI

// Synchronized VOD chat replay pane reusing `TwitchChatRow`, `SevenTvPaintedLabel`, `EmotePicture`,
// and `TwitchEmoteInspectorSheet` (apple/ARCHITECTURE.md rules 2 & 3).
//
// Direction A · Theater styling:
//   - Transparent over the dark theater canvas (no light/dark seam), with subtle edge fade on the log.
//   - Compact header (`chat replay` + `7TV` pill + dot-prefixed `synced`/`paused` + 44 pt expand toggle).
//   - Tappable monospaced timestamp chips (`1:14:19`) on each line to seek directly.
//   - Scroll-phase follow/pause state machine (`"paused · N new"` / `"jump to playhead"` Clear Liquid Glass capsule).
//   - Distinct recovery states: retryable chat-only failure (keeping playback & clipping usable) vs.
//     permanently absent chat replay (calm explanation, no misleading retry button).

struct TwitchVODChatView: View {
    let snapshot: TwitchVODChatSnapshot
    let canAddEmotes: Bool
    var showExpandToggle: Bool = false
    var isChatExpanded: Bool = false
    var leadingInset: CGFloat = 16
    var trailingInset: CGFloat = 16
    var headerTrailingInset: CGFloat = 16
    var canSeek = true
    var onToggleExpandChat: (() -> Void)? = nil
    var onRetryChat: (() -> Void)? = nil
    let onSeekTo: (Double) -> Void
    let onAddEmote: (ChatEmote) -> Void
    let onTapEmote: (ChatEmote, [ChatEmote]) -> Void

    @Environment(\.lifecycle) private var lifecycle
    @State private var following = true
    @State private var atBottom = true
    @State private var isUserDragging = false
    @State private var pausedAtID: String?

    private static let bottomAnchor = "twitch-vod-chat-bottom"
    private static let syncedDot = Color(hex: 0x6DD9B0)
    private static let pausedGold = Color(hex: 0xFFC25C)
    private static let sevenTvRed = Color(hex: 0xFC504B)
    private static let mutedInk = Color(hex: 0xB6B5BF)
    private static let iconTint = Color(hex: 0xCEC4E8)

    private var lines: [TwitchChatLine] { snapshot.lines }

    private var newSincePause: Int {
        guard !following, let pausedAtID, let idx = lines.lastIndex(where: { $0.id == pausedAtID }) else {
            return 0
        }
        return max(0, lines.count - 1 - idx)
    }

    var body: some View {
        Group {
            switch snapshot.status {
            case .failed:
                chatFailedState
            case .unavailable where lines.isEmpty:
                chatPermanentlyUnavailableState
            default:
                VStack(spacing: 0) {
                    header
                    chatBody
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Header

    private var header: some View {
        HStack(spacing: 7) {
            Text(Copy.TwitchVOD.chatReplay)
                .font(Font.cobalt(15, .semibold))
                .layoutPriority(1)
                .foregroundStyle(.white)
                .lineLimit(1)

            Text(Copy.TwitchVOD.sevenTvBadge.uppercased())
                .font(.system(size: 9.5, weight: .heavy, design: .rounded))
                .foregroundStyle(.white)
                .padding(.horizontal, 6)
                .padding(.vertical, 2.5)
                .background(Self.sevenTvRed, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                .fixedSize(horizontal: true, vertical: false)

            Spacer(minLength: 6)

            statusIndicator

            if showExpandToggle, let onToggleExpandChat {
                Button(action: onToggleExpandChat) {
                    Image(systemName: isChatExpanded ? "chevron.down" : "chevron.up")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.85))
                        .frame(width: Metrics.hit, height: Metrics.hit)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.trailing, -10)
                .accessibilityLabel(isChatExpanded ? Copy.TwitchVOD.showControls : Copy.TwitchVOD.expandChat)
                .accessibilityIdentifier("twitch.vod.chat.expandToggle")
            }
        }
        .padding(.leading, leadingInset)
        .padding(.trailing, headerTrailingInset)
        .frame(height: 44)
    }

    @ViewBuilder
    private var statusIndicator: some View {
        switch snapshot.status {
        case .loading where lines.isEmpty:
            HStack(spacing: 5) {
                ProgressView()
                    .controlSize(.mini)
                    .tint(.white.opacity(0.75))
                Text(Copy.Twitch.connecting)
                    .font(Font.cobalt(12, .medium))
                    .foregroundStyle(Self.mutedInk)
                    .lineLimit(1)
            }
        case .failed(let msg):
            Text(msg)
                .font(Font.cobalt(11.5))
                .foregroundStyle(CobaltColor.errorText)
                .lineLimit(1)
        case .unavailable:
            Text(Copy.TwitchVOD.noChatReplayTitle)
                .font(Font.cobalt(12))
                .foregroundStyle(Self.mutedInk)
                .lineLimit(1)
        case .loading:
            // Older messages remain visible while the next replay window downloads.
            ProgressView().controlSize(.mini).tint(Self.mutedInk)
        case .idle, .ready:
            HStack(spacing: 5) {
                Circle()
                    .fill(following ? Self.syncedDot : Self.pausedGold)
                    .frame(width: 6, height: 6)
                Text(following ? Copy.TwitchVOD.synced : Copy.Twitch.paused)
                    .font(Font.cobalt(12, .medium))
                    .foregroundStyle(following ? Self.mutedInk : Self.pausedGold)
                    .lineLimit(1)
            }
        }
    }

    // MARK: - Recovery & Empty States

    private var chatFailedState: some View {
        VStack(spacing: 10) {
            Image(systemName: Symbol.Twitch.chat)
                .font(.system(size: 26, weight: .regular))
                .foregroundStyle(Self.iconTint)

            Text(Copy.TwitchVOD.chatFailedTitle)
                .font(Font.cobalt(17, .semibold))
                .foregroundStyle(.white)
                .multilineTextAlignment(.center)

            Text(Copy.TwitchVOD.chatFailedBody)
                .font(Font.cobalt(13.5))
                .foregroundStyle(Color(hex: 0xC5C0CF))
                .multilineTextAlignment(.center)
                .frame(maxWidth: 280)

            if let onRetryChat {
                Button(action: onRetryChat) {
                    Label(Copy.TwitchVOD.tryAgain, systemImage: Symbol.Twitch.retry)
                        .font(Font.cobalt(13.5, .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 18)
                        .frame(minHeight: Metrics.hit)
                        .mediaGlassCapsule()
                }
                .buttonStyle(.plain)
                .padding(.top, 4)
                .accessibilityIdentifier("twitch.vod.chat.retry")
            }
        }
        .padding(.leading, leadingInset)
        .padding(.trailing, trailingInset)
        .padding(.vertical, 20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var chatPermanentlyUnavailableState: some View {
        VStack(spacing: 8) {
            Image(systemName: Symbol.Twitch.chat)
                .font(.system(size: 26, weight: .regular))
                .foregroundStyle(Self.iconTint.opacity(0.85))

            Text(Copy.TwitchVOD.noChatReplayTitle)
                .font(Font.cobalt(17, .semibold))
                .foregroundStyle(.white)
                .multilineTextAlignment(.center)

            Text(Copy.TwitchVOD.noChatReplayBody)
                .font(Font.cobalt(13.5))
                .foregroundStyle(Color(hex: 0xC5C0CF))
                .multilineTextAlignment(.center)
                .frame(maxWidth: 280)
        }
        .padding(.leading, leadingInset)
        .padding(.trailing, trailingInset)
        .padding(.vertical, 20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Scrolling Replay Log

    private var chatBody: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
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
                            onTapTimestamp: !canSeek ? nil : line.vodOffsetSeconds.map { offset in
                                {
                                    following = true
                                    pausedAtID = nil
                                    onSeekTo(offset)
                                }
                            }
                        )
                        .equatable()
                    }
                    Color.clear.frame(height: 1).id(Self.bottomAnchor)
                }
                .padding(.leading, max(4, leadingInset - 8))
                .padding(.trailing, max(4, trailingInset - 8))
                .padding(.top, 4)
                .padding(.bottom, 8)
            }
            .mask {
                LinearGradient(
                    stops: [
                        .init(color: .clear, location: 0.0),
                        .init(color: .black, location: 0.03),
                        .init(color: .black, location: 0.97),
                        .init(color: .clear, location: 1.0),
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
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
                        .lineLimit(1)
                        .padding(.horizontal, 16)
                        .frame(minHeight: 38)
                        .foregroundStyle(.white)
                        .mediaGlassCapsule(tint: TwitchChatPalette.twitch)
                        .shadow(color: .black.opacity(0.32), radius: 10, y: 4)
                    }
                    .buttonStyle(.plain)
                    .padding(.bottom, 8)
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
