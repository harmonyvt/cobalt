import CobaltKit
import Observation
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

// The live chat beside or under the player (APP-API-CONTRACT 70): the room's modes, the lines (kept at the newest unless
// the owner scrolls up, then "paused · N new"), and the full-width composer dock with multi-line input, 500-char limit
// indicator, emote completion, replies, and redesigned emote picker.

/// One-shot token delivered from `TwitchEmoteInspectorSheet` to `TwitchChatComposerDock` to insert an emote into the draft.
struct TwitchEmoteInsertToken: Equatable {
    let id = UUID()
    let emote: ChatEmote
}

struct TwitchChatPane: View {
    let model: AppModel
    /// Seconds lines wait before they show (video-only AirPlay runs the TV behind, 70.5); 0 shows them at once.
    var delay: TimeInterval = 0
    /// The "chat" word over the lines; off when a card already says it (the pane's shelf).
    var showsLabel = true
    /// Optional combined chat model coordinating 1...4 streams. When nil, uses `model.twitch` single-stream chat.
    /// When coordinating only 1 stream, renders crisp single-stream chat with zero dual-stream clutter.
    var combined: TwitchCombinedChatModel? = nil
    /// Whether this pane renders the composer directly at its bottom. `TwitchStreamPage` sets this to `false`
    /// and docks `TwitchChatComposerDock` full-width underneath both streams and chat.
    var includesComposer = true
    /// Extra trailing padding on the filter bar so floating top-right system orbs never obscure the last chip.
    var filterTrailingClearance: CGFloat = 0
    /// Optional emote insertion token forwarded to the embedded composer dock when `includesComposer` is true.
    var pendingInsert: TwitchEmoteInsertToken? = nil
    let onAddEmote: (ChatEmote) -> Void
    /// Called when the user taps an emote (or zero-width stack) in chat.
    var onTapEmote: ((ChatEmote, [ChatEmote]) -> Void)? = nil

    @Environment(\.lifecycle) private var lifecycle

    private var store: TwitchStore { model.twitch }

    var body: some View {
        if let combined {
            TwitchCombinedChatContent(
                model: model,
                combined: combined,
                delay: delay,
                showsLabel: showsLabel,
                includesComposer: includesComposer,
                filterTrailingClearance: filterTrailingClearance,
                pendingInsert: pendingInsert,
                onAddEmote: onAddEmote,
                onTapEmote: onTapEmote)
        } else {
            let isPaused = store.isChatPaused
            VStack(spacing: 0) {
                TwitchChatHeader(
                    status: store.chatStatus,
                    room: store.chatRoom,
                    showsLabel: showsLabel,
                    isPaused: isPaused,
                    powerPreference: model.settings.powerPreference,
                    onSelectPowerPreference: { model.settings.powerPreference = $0 },
                    onTogglePause: { store.setChatPaused(!store.isChatPaused) })
                TwitchDelayedChatCutoff(delay: delay, active: !isPaused) { cutoff in
                    TwitchChatLines(
                        snapshot: store.chat,
                        cutoff: cutoff,
                        canAddEmotes: model.sevenTv.isLinked,
                        canReply: store.canSend,
                        isChatPaused: isPaused,
                        powerTier: lifecycle.power.tier,
                        onResumeChat: { store.setChatPaused(false) },
                        onReply: { store.replyTo = $0 },
                        onAddEmote: onAddEmote,
                        onTapEmote: onTapEmote)
                }
                if includesComposer {
                    TwitchChatComposerDock(
                        model: model,
                        combined: nil,
                        pendingInsert: pendingInsert,
                        onAddEmote: onAddEmote)
                }
            }
            .background(CobaltColor.bg)
        }
    }
}

/// Keeps chat lines under a single structural view identity even while `delay` or `active` toggles,
/// only running a 1 s clock when AirPlay video-only delay is active.
private struct TwitchDelayedChatCutoff<Content: View>: View {
    let delay: TimeInterval
    let active: Bool
    @ViewBuilder let content: (Date?) -> Content

    @State private var tickDate: Date = .now

    var body: some View {
        let cutoff: Date? = delay > 0 ? tickDate.addingTimeInterval(-delay) : nil
        content(cutoff)
            .task(id: delay > 0 && active) {
                guard delay > 0, active else { return }
                tickDate = .now
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(1))
                    guard !Task.isCancelled else { break }
                    tickDate = .now
                }
            }
    }
}

private struct TwitchChatHeader: View {
    let status: TwitchChatStatus
    let room: TwitchRoomState
    var showsLabel = true
    var isPaused = false
    var powerPreference: PowerPreference = .auto
    var onSelectPowerPreference: ((PowerPreference) -> Void)? = nil
    var onTogglePause: (() -> Void)? = nil

    @Environment(\.lifecycle) private var lifecycle
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var power: PowerPolicy { lifecycle.power }
    private var emotesPausedByPower: Bool { !power.allowAnimatedEmotes }
    private var emotesPausedByReduceMotion: Bool { power.allowAnimatedEmotes && reduceMotion }
    private var isDeviceUnderPressure: Bool {
        lifecycle.isLowPowerMode || lifecycle.thermal != .nominal || lifecycle.memoryPressure
    }
    private var showsOverrideBadge: Bool {
        powerPreference == .fullPower && isDeviceUnderPressure && !reduceMotion
    }
    private var showsPowerPill: Bool {
        emotesPausedByPower || emotesPausedByReduceMotion || showsOverrideBadge
    }

    var body: some View {
        if showsLabel || statusText != nil || !modes.isEmpty || isPaused || power.isConserving || showsPowerPill {
            HStack(spacing: 6) {
                if showsLabel {
                    Text(Copy.Twitch.chat)
                        .font(Font.cobalt(13, .semibold))
                        .foregroundStyle(CobaltColor.text)
                }
                if let s = statusText {
                    Text(s)
                        .font(Font.cobalt(12))
                        .foregroundStyle(isProblem ? CobaltColor.errorText : CobaltColor.caption)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
                ForEach(modes, id: \.self) { mode in
                    Text(mode)
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(TwitchChatPalette.twitch)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(TwitchChatPalette.twitch.opacity(0.12), in: Capsule())
                }
                if showsPowerPill {
                    powerStatusMenu
                }
                if let onTogglePause, isPaused || (power.isConserving && !showsPowerPill) {
                    Button(action: onTogglePause) {
                        Label(
                            isPaused ? Copy.TwitchDualChat.resumeChat : Copy.TwitchDualChat.pauseChat,
                            systemImage: isPaused ? "play.fill" : "pause.fill"
                        )
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(isPaused ? Color.white : Color.orange)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(
                            isPaused ? TwitchChatPalette.twitch : Color.orange.opacity(0.16),
                            in: Capsule()
                        )
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("twitch.chat.pauseToggle")
                }
            }
            .padding(.horizontal, 12)
            .frame(height: 34)
        }
    }

    private var powerPillIcon: String {
        if emotesPausedByReduceMotion { return Symbol.Twitch.powerReduceMotion }
        if showsOverrideBadge { return Symbol.Twitch.powerOverride }
        switch power.reason {
        case .thermalFair, .thermalSerious, .thermalCritical: return Symbol.Twitch.powerThermal
        case .memoryPressure: return Symbol.Twitch.powerMemory
        case .lowPowerMode, .userPreference, .normal: return Symbol.Twitch.powerBattery
        }
    }

    private var powerPillLabel: String {
        if emotesPausedByReduceMotion { return Copy.Twitch.emotesPausedReduceMotion }
        if showsOverrideBadge { return Copy.Twitch.powerOverridePill }
        return Copy.Twitch.emotesPaused(power.reason)
    }

    private var powerPillTint: Color {
        if emotesPausedByReduceMotion { return CobaltColor.caption }
        if showsOverrideBadge { return TwitchChatPalette.twitch }
        return Color.orange
    }

    private var powerStatusMenu: some View {
        Menu {
            if emotesPausedByReduceMotion {
                Text(Copy.Twitch.reduceMotionReason)
            } else if emotesPausedByPower {
                Text(Copy.Twitch.powerPausedReason(power.reason, tier: power.tier))
                if let onSelectPowerPreference {
                    Divider()
                    Button {
                        onSelectPowerPreference(.fullPower)
                    } label: {
                        Label(Copy.Twitch.powerOverrideButton, systemImage: Symbol.Twitch.powerOverride)
                    }
                    .accessibilityIdentifier("twitch.chat.powerOverride")
                }
            } else if showsOverrideBadge {
                Text(Copy.Twitch.powerOverrideDetail)
                if let onSelectPowerPreference {
                    Divider()
                    Button {
                        onSelectPowerPreference(.auto)
                    } label: {
                        Label(Copy.Twitch.powerReturnAuto, systemImage: Symbol.Twitch.powerGauge)
                    }
                }
            }

            if let onSelectPowerPreference {
                Divider()
                Menu(Copy.Twitch.powerModeMenu) {
                    ForEach(PowerPreference.allCases, id: \.self) { pref in
                        Button {
                            onSelectPowerPreference(pref)
                        } label: {
                            if pref == powerPreference {
                                Label(Copy.Power.option(pref), systemImage: "checkmark")
                            } else {
                                Text(Copy.Power.option(pref))
                            }
                        }
                    }
                }
            }

            if let onTogglePause, !isPaused {
                Divider()
                Button(action: onTogglePause) {
                    Label(Copy.TwitchDualChat.pauseChat, systemImage: "pause.fill")
                }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: powerPillIcon)
                    .font(.system(size: 10.5, weight: .semibold))
                Text(powerPillLabel)
                    .font(.system(size: 10.5, weight: .semibold))
                    .lineLimit(1)
            }
            .foregroundStyle(powerPillTint)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(powerPillTint.opacity(0.15), in: Capsule())
            .overlay {
                Capsule().strokeBorder(powerPillTint.opacity(0.35), lineWidth: 0.75)
            }
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("twitch.chat.powerStatus")
    }

    private var statusText: String? {
        if isPaused { return nil }
        switch status {
        case .idle, .connecting: return Copy.Twitch.connecting
        case .joined(let canSend): return canSend ? nil : Copy.Twitch.readOnlyChat
        case .reconnecting(let s): return Copy.Twitch.reconnecting(s)
        case .failed: return Copy.Twitch.failed
        }
    }

    private var isProblem: Bool {
        if isPaused { return false }
        switch status {
        case .reconnecting, .failed: return true
        default: return false
        }
    }

    private var modes: [String] {
        var out: [String] = []
        if room.slowSeconds > 0 { out.append(Copy.Twitch.slow(room.slowSeconds)) }
        if room.emoteOnly { out.append(Copy.Twitch.emoteOnly) }
        if room.subsOnly { out.append(Copy.Twitch.subsOnly) }
        if room.followersOnlyMinutes >= 0 { out.append(Copy.Twitch.followersOnly) }
        return out
    }
}

private struct TwitchChatPausedBanner: View {
    let tier: PowerTier
    let onResume: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "pause.circle.fill")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Color.orange)
            VStack(alignment: .leading, spacing: 1) {
                Text(tier >= .lowPower
                    ? Copy.TwitchDualChat.chatPausedTier(tier.label)
                    : Copy.TwitchDualChat.chatPaused)
                    .font(Font.cobalt(12.5, .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                Text(Copy.TwitchDualChat.chatPausedHint)
                    .font(Font.cobalt(11))
                    .foregroundStyle(.white.opacity(0.75))
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            Button(action: onResume) {
                Label(Copy.TwitchDualChat.resumeChat, systemImage: "play.fill")
                    .font(Font.cobalt(12, .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .frame(minHeight: 30)
                    .background(TwitchChatPalette.twitch, in: Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("twitch.chat.resume")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .mediaGlassCapsule(interactive: false)
        .padding(.horizontal, 10)
        .padding(.bottom, 10)
        .accessibilityIdentifier("twitch.chat.pausedBanner")
    }
}

private struct TwitchChatLines: View {
    let snapshot: TwitchChatSnapshot?
    /// Lines newer than this wait (the owner's own show at once); nil shows every line.
    let cutoff: Date?
    let canAddEmotes: Bool
    let canReply: Bool
    let isChatPaused: Bool
    let powerTier: PowerTier
    let onResumeChat: () -> Void
    let onReply: (TwitchChatLine) -> Void
    let onAddEmote: (ChatEmote) -> Void
    let onTapEmote: ((ChatEmote, [ChatEmote]) -> Void)?

    @Environment(\.lifecycle) private var lifecycle

    /// Kept at the newest line; false once the owner scrolls up.
    @State private var following = true
    @State private var atBottom = true
    @State private var isUserDragging = false
    /// The newest line when the owner scrolled away, to count what came since.
    @State private var pausedAt: String?

    private static let bottom = "twitch-chat-bottom"

    private var lines: [TwitchChatLine] {
        let all = snapshot?.lines ?? []
        guard let cutoff else { return all }
        return all.filter { $0.mine || $0.timestamp <= cutoff }
    }

    private var newSincePause: Int {
        guard !following, let pausedAt, let i = lines.lastIndex(where: { $0.id == pausedAt }) else { return 0 }
        return lines.count - 1 - i
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 1) {
                    ForEach(lines) { line in
                        TwitchChatRow(
                            line: line,
                            paint: snapshot?.paints[line.login],
                            sevenTvBadge: snapshot?.sevenTvBadges[line.login],
                            canAddEmotes: canAddEmotes,
                            onReply: canReply ? onReply : nil,
                            onAddEmote: onAddEmote,
                            onTapEmote: onTapEmote)
                        .equatable()
                    }
                    Color.clear.frame(height: 1).id(Self.bottom)
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 6)
            }
            // Pin short chats to the bottom while keeping sizeChanges/initialOffset anchored at top so
            // LazyVStack row appends and top trims never fight our explicit non-animated scrollTo.
            .defaultScrollAnchor(.bottom, for: .alignment)
            .defaultScrollAnchor(.top, for: .sizeChanges)
            .defaultScrollAnchor(.top, for: .initialOffset)
            .scrollDismissesKeyboard(.interactively)
            .onAppear {
                if following && !isChatPaused {
                    DispatchQueue.main.async {
                        scrollToBottomImmediately(proxy: proxy)
                    }
                }
            }
            .onScrollGeometryChange(for: Bool.self) { g in
                g.visibleRect.maxY >= g.contentSize.height - 72
            } action: { _, now in
                atBottom = now
            }
            .onScrollGeometryChange(for: CGSize.self) { g in
                CGSize(width: g.containerSize.height, height: g.contentSize.height)
            } action: { _, _ in
                if following && !isChatPaused && !isUserDragging {
                    scrollToBottomImmediately(proxy: proxy)
                }
            }
            // Only the owner's own scrolling decides `following`; programmatic scrollTo animations never do.
            .onScrollPhaseChange { old, new in
                let dragging = new == .tracking || new == .interacting
                if isUserDragging != dragging {
                    isUserDragging = dragging
                }
                if dragging {
                    if following { pausedAt = lines.last?.id }
                    following = false
                } else if new == .idle, old == .interacting || old == .decelerating || old == .tracking {
                    following = atBottom
                    if following { pausedAt = nil }
                }
            }
            .onChange(of: lines.last?.id) {
                if following && !isChatPaused && !isUserDragging {
                    scrollToBottomImmediately(proxy: proxy)
                }
            }
            .onDisappear {
                isUserDragging = false
            }
            .overlay(alignment: .bottom) {
                if isChatPaused {
                    TwitchChatPausedBanner(tier: powerTier, onResume: onResumeChat)
                        .transition(.opacity)
                } else if !following {
                    Button {
                        following = true
                        pausedAt = nil
                        if lifecycle.power.isConserving {
                            scrollToBottomImmediately(proxy: proxy)
                        } else {
                            withAnimation(.snappy) { proxy.scrollTo(Self.bottom, anchor: .bottom) }
                        }
                    } label: {
                        Label(
                            newSincePause > 0 ? "\(Copy.Twitch.paused) · \(Copy.Twitch.newLines(newSincePause))" : Copy.Twitch.jumpDown,
                            systemImage: Symbol.Twitch.down)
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
                }
            }
        }
    }

    private func scrollToBottomImmediately(proxy: ScrollViewProxy) {
        var tx = Transaction()
        tx.disablesAnimations = true
        withTransaction(tx) {
            proxy.scrollTo(Self.bottom, anchor: .bottom)
        }
    }
}

// MARK: - combined multi-stream chat

private struct TwitchCombinedChatContent: View {
    let model: AppModel
    let combined: TwitchCombinedChatModel
    let delay: TimeInterval
    let showsLabel: Bool
    let includesComposer: Bool
    let filterTrailingClearance: CGFloat
    let pendingInsert: TwitchEmoteInsertToken?
    let onAddEmote: (ChatEmote) -> Void
    let onTapEmote: ((ChatEmote, [ChatEmote]) -> Void)?

    var body: some View {
        let isPaused = combined.isChatPaused
        VStack(spacing: 0) {
            TwitchChatHeader(
                status: combined.headerStatus,
                room: combined.headerRoom,
                showsLabel: showsLabel,
                isPaused: isPaused,
                powerPreference: model.settings.powerPreference,
                onSelectPowerPreference: { model.settings.powerPreference = $0 },
                onTogglePause: { combined.setChatPaused(!combined.isChatPaused) })
            if combined.isDualChannel {
                HStack(spacing: 0) {
                    TwitchDualChatFilterBar(
                        accents: combined.orderedAccents,
                        selection: combined.filter,
                        trailingClearance: filterTrailingClearance,
                        onSelect: { combined.setFilter($0) })
                    #if os(iOS)
                    // Keep Mixer outside the scrolling chips so it is always in reach, even
                    // with four long channel names and the auto-hiding video controls gone.
                    if !model.twitch.isChatOnly && !includesComposer {
                        TwitchAudioMixerButton(
                            displayNames: Dictionary(uniqueKeysWithValues: combined.orderedAccents.map {
                                ($0.channel, $0.displayName)
                            }),
                            compact: true
                        )
                        .padding(.trailing, 8)
                        .fixedSize()
                    }
                    #endif
                }
                .overlay(alignment: .bottom) { Divider() }
            }
            TwitchDelayedChatCutoff(delay: delay, active: !isPaused) { cutoff in
                TwitchCombinedChatLines(
                    combined: combined,
                    cutoff: cutoff,
                    canAddEmotes: model.sevenTv.isLinked,
                    onAddEmote: onAddEmote,
                    onTapEmote: onTapEmote)
            }
            if includesComposer {
                TwitchChatComposerDock(
                    model: model,
                    combined: combined,
                    pendingInsert: pendingInsert,
                    onAddEmote: onAddEmote)
            }
        }
        .background(CobaltColor.bg)
    }
}

/// Filter bar (`All` | `@StreamA` | `@StreamB`) with >= 44 pt hit targets (`Metrics.hit`).
/// Peeking a filter never mutates an already-open reply or locked mid-type composer target.
private struct TwitchDualChatFilterBar: View {
    let accents: [TwitchChannelAccent]
    let selection: TwitchChatChannelFilter
    var trailingClearance: CGFloat = 0
    let onSelect: (TwitchChatChannelFilter) -> Void

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                filterChip(
                    title: Copy.TwitchDualChat.filterAllCount(accents.count),
                    accent: nil,
                    selected: selection == .all,
                    identifier: "twitch.dual.filter.all"
                ) {
                    onSelect(.all)
                }
                ForEach(accents, id: \.channel) { accent in
                    filterChip(
                        title: Copy.TwitchDualChat.channelHandle(accent.displayName),
                        accent: accent,
                        selected: selection == .channel(accent.channel),
                        identifier: "twitch.dual.filter.\(accent.channel)"
                    ) {
                        onSelect(.channel(accent.channel))
                    }
                }
            }
            .padding(.leading, 10)
            .padding(.trailing, max(10, trailingClearance))
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(height: Metrics.hit)
    }

    private func filterChip(
        title: String,
        accent: TwitchChannelAccent?,
        selected: Bool,
        identifier: String,
        action: @escaping () -> Void
    ) -> some View {
        let tint = accent.map { TwitchChatPalette.accentColor($0) }
        let fill: Color = if selected {
            tint?.opacity(0.22) ?? CobaltColor.text
        } else {
            CobaltColor.surface
        }
        let ink: Color = if selected {
            tint != nil ? CobaltColor.text : CobaltColor.onText
        } else {
            CobaltColor.caption
        }

        return Button(action: action) {
            HStack(spacing: 5) {
                if let tint {
                    Circle()
                        .fill(tint)
                        .frame(width: 7, height: 7)
                        .shadow(color: selected ? tint.opacity(0.65) : .clear, radius: 3)
                }
                Text(title)
                    .font(Font.cobalt(12.5, selected ? .semibold : .medium))
                    .foregroundStyle(ink)
                    .lineLimit(1)
            }
            .padding(.horizontal, 11)
            .frame(height: 30)
            .background(fill, in: Capsule())
            .overlay {
                if selected, let tint {
                    Capsule().strokeBorder(tint.opacity(0.85), lineWidth: 1.25)
                } else if !selected {
                    Capsule().strokeBorder(CobaltColor.hairline, lineWidth: 0.75)
                }
            }
            .frame(minWidth: Metrics.hit, minHeight: Metrics.hit)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier(identifier)
    }
}

private struct TwitchCombinedChatLines: View {
    let combined: TwitchCombinedChatModel
    let cutoff: Date?
    let canAddEmotes: Bool
    let onAddEmote: (ChatEmote) -> Void
    let onTapEmote: ((ChatEmote, [ChatEmote]) -> Void)?

    @Environment(\.lifecycle) private var lifecycle

    @State private var following = true
    @State private var atBottom = true
    @State private var isUserDragging = false
    @State private var pausedAt: String?

    private static let bottom = "twitch-combined-chat-bottom"

    private var lines: [TwitchChatLine] {
        let visible = combined.visibleLines
        guard let cutoff else { return visible }
        return visible.filter { $0.mine || $0.timestamp <= cutoff }
    }

    private var newSincePause: Int {
        guard !following, let pausedAt, let i = lines.lastIndex(where: { $0.id == pausedAt }) else { return 0 }
        return lines.count - 1 - i
    }

    var body: some View {
        let isDual = combined.isDualChannel
        let avoidHues = combined.activeAccentHues
        let canReply = combined.canSendAny
        let isPaused = combined.isChatPaused

        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 1) {
                    ForEach(lines) { line in
                        TwitchChatRow(
                            line: line,
                            paint: combined.paint(for: line),
                            sevenTvBadge: combined.sevenTvBadge(for: line),
                            canAddEmotes: canAddEmotes,
                            channelAccent: isDual ? combined.accent(for: line.channel) : nil,
                            avoidAccentHues: avoidHues,
                            tapToReply: isDual && canReply,
                            onReply: canReply ? { combined.beginReply(to: $0) } : nil,
                            onAddEmote: onAddEmote,
                            onTapEmote: onTapEmote)
                        .equatable()
                    }
                    Color.clear.frame(height: 1).id(Self.bottom)
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 6)
            }
            .defaultScrollAnchor(.bottom, for: .alignment)
            .defaultScrollAnchor(.top, for: .sizeChanges)
            .defaultScrollAnchor(.top, for: .initialOffset)
            .scrollDismissesKeyboard(.interactively)
            .onAppear {
                if following && !isPaused {
                    DispatchQueue.main.async {
                        scrollToBottomImmediately(proxy: proxy)
                    }
                }
            }
            .onScrollGeometryChange(for: Bool.self) { g in
                g.visibleRect.maxY >= g.contentSize.height - 72
            } action: { _, now in
                atBottom = now
            }
            .onScrollGeometryChange(for: CGSize.self) { g in
                CGSize(width: g.containerSize.height, height: g.contentSize.height)
            } action: { _, _ in
                if following && !isPaused && !isUserDragging {
                    scrollToBottomImmediately(proxy: proxy)
                }
            }
            .onScrollPhaseChange { old, new in
                let dragging = new == .tracking || new == .interacting
                if isUserDragging != dragging {
                    isUserDragging = dragging
                }
                if dragging {
                    if following { pausedAt = lines.last?.id }
                    following = false
                } else if new == .idle, old == .interacting || old == .decelerating || old == .tracking {
                    following = atBottom
                    if following { pausedAt = nil }
                }
            }
            .onChange(of: lines.last?.id) {
                if following && !isPaused && !isUserDragging {
                    scrollToBottomImmediately(proxy: proxy)
                }
            }
            .onChange(of: combined.filter) {
                following = true
                pausedAt = nil
                scrollToBottomImmediately(proxy: proxy)
            }
            .onDisappear {
                isUserDragging = false
            }
            .overlay(alignment: .bottom) {
                if isPaused {
                    TwitchChatPausedBanner(tier: lifecycle.power.tier) {
                        combined.setChatPaused(false)
                    }
                    .transition(.opacity)
                } else if !following {
                    Button {
                        following = true
                        pausedAt = nil
                        if lifecycle.power.isConserving {
                            scrollToBottomImmediately(proxy: proxy)
                        } else {
                            withAnimation(.snappy) { proxy.scrollTo(Self.bottom, anchor: .bottom) }
                        }
                    } label: {
                        Label(
                            newSincePause > 0 ? "\(Copy.Twitch.paused) · \(Copy.Twitch.newLines(newSincePause))" : Copy.Twitch.jumpDown,
                            systemImage: Symbol.Twitch.down)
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
                }
            }
        }
    }

    private func scrollToBottomImmediately(proxy: ScrollViewProxy) {
        var tx = Transaction()
        tx.disablesAnimations = true
        withTransaction(tx) {
            proxy.scrollTo(Self.bottom, anchor: .bottom)
        }
    }
}

// MARK: - Full-Width Multi-Line Chat Composer Dock

#if os(macOS)
/// A Watch draft survives Browse, Dock and video-only presentation. It is never saved to
/// disk or shared with another channel, and leaving the session drops it with the pane item.
@MainActor @Observable
private final class MacTwitchDraft {
    var text = ""
    var sending = false
}
#endif

/// Unified full-width chat composer supporting both single-stream and multi-stream (`TwitchCombinedChatModel`) sessions:
/// - Spans the display beneath streams and chat on iOS, or the bottom of the chat column on Mac.
/// - Multi-line expanding `TextField(..., axis: .vertical)` (`1...5` lines) with live Twitch 500-char counter + ring.
/// - Opus's foolproof dual-target locking (`reply > filter > focus`), explicit `Menu` target picker, and full-width emote tray.
struct TwitchChatComposerDock: View {
    let model: AppModel
    var combined: TwitchCombinedChatModel? = nil
    var pendingInsert: TwitchEmoteInsertToken? = nil
    let onAddEmote: (ChatEmote) -> Void
    /// Optional notification when the inline emote picker opens or closes so surrounding posture chrome
    /// (such as the iPhone Duo tabletop bottom control pill) can collapse cleanly to preserve chat height.
    var onEmotePickerChange: ((Bool) -> Void)? = nil

    @Environment(\.horizontalSizeClass) private var sizeClass
    #if os(macOS)
    @Environment(Pane.self) private var pane: Pane?
    @Environment(\.paneItem) private var paneItem
    @Environment(\.isEnabled) private var isEnabled
    @State private var localDraft = MacTwitchDraft()
    private var draft: MacTwitchDraft {
        guard let pane, let paneItem, paneItem.isStream, pane.holds(paneItem) else { return localDraft }
        return pane.keepAlive("twitch.chat.draft", for: paneItem) { MacTwitchDraft() }
    }
    private var text: String {
        get { draft.text }
        nonmutating set { draft.text = newValue }
    }
    private var sending: Bool {
        get { draft.sending }
        nonmutating set { draft.sending = newValue }
    }
    private var textBinding: Binding<String> {
        @Bindable var saved = draft
        return $saved.text
    }
    #else
    @State private var text = ""
    @State private var sending = false
    private var textBinding: Binding<String> { $text }
    #endif
    /// The emote picker is open under the field (the keyboard is down meanwhile).
    @State private var picking = false
    @State private var dockWidth: CGFloat = 0
    @FocusState private var focused: Bool

    private var store: TwitchStore { model.twitch }
    private var canAddToSet: Bool { model.sevenTv.isLinked }
    private var isDual: Bool { combined?.isDualChannel == true }
    private var isWideDock: Bool { Platform.isMac || dockWidth >= 520 || sizeClass == .regular }

    private var activeEmotes: TwitchEmoteList {
        combined?.activeEmotes ?? store.emotes
    }

    private var canSendToTarget: Bool {
        combined?.canSendToTarget ?? store.canSend
    }

    private var activeReply: TwitchChatLine? {
        combined != nil ? combined?.replyTo : store.replyTo
    }

    private var currentWord: Substring {
        TwitchChatComposerRules.currentToken(in: text)
    }

    private var completions: [ChatEmote] {
        guard focused, !currentWord.hasPrefix("@") else { return [] }
        return activeEmotes.completions(for: String(currentWord))
    }

    private var charCount: Int {
        TwitchChatComposerRules.characterCount(text)
    }

    private var remainingChars: Int {
        TwitchChatComposerRules.remainingCharacters(text)
    }

    private var counterTone: TwitchChatComposerRules.CounterTone {
        TwitchChatComposerRules.tone(for: text)
    }

    private var isOverLimit: Bool {
        counterTone == .overLimit
    }

    private var preparedMessage: String {
        TwitchChatComposerRules.preparedForSend(text)
    }

    private var targetAccent: TwitchChannelAccent? {
        guard let combined else { return nil }
        return combined.composerTarget.channelLogin.flatMap { combined.accent(for: $0) }
    }

    private var channelCount: Int {
        max(2, combined?.orderedAccents.count ?? 2)
    }

    private var targetDisplayName: String {
        guard let combined else {
            return store.displayName(for: store.channel ?? "")
        }
        switch combined.composerTarget {
        case .both:
            return Copy.TwitchDualChat.allChannels(channelCount)
        case .channel(let ch):
            return combined.displayName(for: ch)
        }
    }

    private var activeTargetChannel: String? {
        if let combined {
            return combined.composerTarget.channelLogin
        }
        return store.channel
    }

    private var promptText: String {
        if !canSendToTarget {
            if let ch = activeTargetChannel {
                let platform = StreamAddress.platform(for: ch)
                if !platform.supportsSendingChat {
                    return Copy.Twitch.composerReadOnlyPlatform(platform.lowercaseName)
                }
            }
            return Copy.Twitch.composerReadOnly
        }
        guard let combined, combined.isDualChannel else { return Copy.Twitch.composerPrompt }
        if Platform.isMac { return Copy.TwitchDualChat.message }
        if combined.composerTarget.isBoth {
            return Copy.TwitchDualChat.composerPromptAll(channelCount)
        }
        return Copy.TwitchDualChat.composerPrompt(targetDisplayName)
    }

    private var canSendNow: Bool {
        canSendToTarget && TwitchChatComposerRules.canSend(text) && !sending
    }

    private var showCounter: Bool {
        canSendToTarget && (focused || charCount > 0)
    }

    var body: some View {
        VStack(spacing: 0) {
            if !completions.isEmpty { completionRow }
            if let reply = activeReply { replyBanner(reply) }
            if let combined, combined.isTargetOutOfFocus { outOfFocusBanner(combined: combined) }

            #if os(macOS)
            if let combined, combined.isDualChannel {
                HStack(spacing: 8) {
                    Text(Copy.TwitchDualChat.sendTo)
                        .font(Font.cobalt(12, .medium))
                        .foregroundStyle(CobaltColor.caption)
                        .fixedSize()
                    targetMenuButton(combined: combined)
                    Spacer(minLength: 0)
                    if showCounter { characterLimitBadge }
                }
                .padding(.horizontal, 12)
                .padding(.top, 8)
            }
            #endif

            HStack(alignment: .bottom, spacing: 8) {
                Button(
                    picking ? Copy.Twitch.hideEmotes : Copy.Twitch.showEmotes,
                    systemImage: picking ? Symbol.Twitch.keyboard : Symbol.Twitch.emotes
                ) {
                    togglePicker()
                }
                .labelStyle(.iconOnly)
                .font(.system(size: 18, weight: .medium))
                .foregroundStyle(picking ? TwitchChatPalette.twitch : CobaltColor.caption)
                .frame(width: 38, height: 40)
                .background(
                    picking ? TwitchChatPalette.twitch.opacity(0.14) : CobaltColor.surface,
                    in: Circle()
                )
                .overlay {
                    Circle().strokeBorder(
                        picking ? TwitchChatPalette.twitch.opacity(0.45) : CobaltColor.hairline.opacity(0.75),
                        lineWidth: 0.75
                    )
                }
                .contentShape(Rectangle())
                .buttonStyle(.plain)
                .accessibilityIdentifier("twitch.emotes")
                #if os(macOS)
                .help(Copy.Twitch.showEmotes)
                .popover(isPresented: $picking, arrowEdge: .bottom) {
                    emotePicker.frame(width: 360, height: 320)
                }
                #endif

                #if os(iOS)
                if let combined, combined.isDualChannel {
                    targetMenuButton(combined: combined)
                }
                #endif

                // Multi-line expanding input container with embedded 500-char counter + progress ring.
                HStack(alignment: .bottom, spacing: 8) {
                    TextField(promptText, text: textBinding, axis: .vertical)
                        .textFieldStyle(.plain)
                        .font(Font.cobalt(14.5))
                        .lineLimit(1...5)
                        .autocorrectionDisabled()
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        #endif
                        .focused($focused)
                        .disabled(!canSendToTarget)
                        .accessibilityIdentifier("twitch.composer.message")
                        #if os(macOS)
                        .onSubmit(send)
                        #endif
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 9)

                    if showCounter && !(Platform.isMac && isDual) {
                        characterLimitBadge
                            .padding(.bottom, 8)
                    }
                }
                .padding(.leading, 14)
                .padding(.trailing, showCounter ? 10 : 14)
                .frame(minHeight: 40)
                .background(CobaltColor.surface, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                .overlay { fieldBorderOverlay }

                #if os(iOS)
                if focused || picking {
                    Button(Copy.Twitch.hideKeyboard, systemImage: Symbol.Twitch.hideKeyboard) {
                        dismissKeyboard()
                    }
                    .labelStyle(.iconOnly)
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(CobaltColor.caption)
                    .frame(width: 38, height: 40)
                    .contentShape(Rectangle())
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("twitch.hideKeyboard")
                }
                #endif

                sendButton
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)

            #if os(iOS)
            if picking {
                emotePicker
                    .frame(height: isWideDock ? 288 : 248)
                    .overlay(alignment: .top) { Divider() }
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            #endif
        }
        .background(CobaltColor.bg)
        .overlay(alignment: .top) { Divider() }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width in
            if abs(width - dockWidth) > 1 { dockWidth = width }
        }
        .animation(.snappy(duration: 0.22), value: picking)
        #if os(macOS)
        .onChange(of: isEnabled) { _, enabled in
            if !enabled {
                picking = false
                focused = false
            }
        }
        #endif
        .onChange(of: focused) { _, now in
            if now {
                picking = false
                combined?.composerDidOpen()
            } else if !picking {
                combined?.composerDidClose(hasDraft: !preparedMessage.isEmpty)
            }
        }
        .onChange(of: picking) { _, now in
            onEmotePickerChange?(now)
            if now {
                combined?.composerDidOpen()
            } else if !focused {
                combined?.composerDidClose(hasDraft: !preparedMessage.isEmpty)
            }
        }
        .onDisappear {
            if picking {
                onEmotePickerChange?(false)
            }
        }
        .onChange(of: activeReply?.id) { _, nextID in
            if nextID != nil, canSendToTarget {
                picking = false
                focused = true
            }
        }
        .onChange(of: pendingInsert) { _, token in
            guard let token, canSendToTarget else { return }
            pick(token.emote)
            if !picking { focused = true }
        }
    }

    private var emotePicker: some View {
        TwitchEmotePicker(
            store: store,
            canAddToSet: canAddToSet,
            emotesOverride: combined?.activeEmotes,
            recentOverride: combined?.recentEmotesForActiveTarget,
            channelNameOverride: combined != nil ? targetDisplayName : nil,
            onAddEmote: onAddEmote,
            onPick: pick
        )
    }

    /// Twitter/X-inspired circular limit progress ring + monospaced count (`used/500` or `-over`).
    private var characterLimitBadge: some View {
        let progress = min(1.0, Double(charCount) / Double(TwitchChatComposerRules.maxLength))
        let ringColor: Color = switch counterTone {
        case .normal:
            charCount == 0 ? CobaltColor.hairline : TwitchChatPalette.twitch.opacity(0.75)
        case .caution:
            Color.orange
        case .overLimit:
            CobaltColor.errorText
        }
        let textColor: Color = switch counterTone {
        case .normal: CobaltColor.caption
        case .caution: Color.orange
        case .overLimit: CobaltColor.errorText
        }
        let label = isOverLimit ? "\(remainingChars)" : "\(charCount)/\(TwitchChatComposerRules.maxLength)"

        return HStack(spacing: 5) {
            ZStack {
                Circle()
                    .stroke(CobaltColor.hairline.opacity(0.6), lineWidth: 2)
                Circle()
                    .trim(from: 0, to: progress)
                    .stroke(ringColor, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                    .rotationEffect(.degrees(-90))
            }
            .frame(width: 14, height: 14)

            Text(label)
                .font(Font.cobalt(11, isOverLimit || counterTone == .caution ? .semibold : .medium).monospacedDigit())
                .foregroundStyle(textColor)
                .lineLimit(1)
        }
        .fixedSize()
        .accessibilityIdentifier("twitch.composer.charLimit")
        .accessibilityLabel("\(charCount) of \(TwitchChatComposerRules.maxLength) characters")
    }

    /// Leading channel selector button opening a SwiftUI `Menu` (NEVER tap-to-cycle).
    /// The Mac has a separate recipient row with room for the actual channel handle.
    private func targetMenuButton(combined: TwitchCombinedChatModel) -> some View {
        let isBoth = combined.composerTarget.isBoth
        let singleTint = targetAccent.map { TwitchChatPalette.accentColor($0) } ?? TwitchChatPalette.twitch
        let gradient = TwitchChatPalette.dualAccentGradient(for: combined.orderedAccents)
        let allLabel = Copy.TwitchDualChat.allChannels(channelCount)

        return Menu {
            ForEach(combined.orderedAccents, id: \.channel) { accent in
                let isSelected = combined.composerTarget == .channel(accent.channel)
                Button {
                    combined.selectSendTarget(.channel(accent.channel))
                } label: {
                    if isSelected {
                        Label(Copy.TwitchDualChat.channelHandle(accent.displayName), systemImage: "checkmark")
                    } else {
                        Text(Copy.TwitchDualChat.channelHandle(accent.displayName))
                    }
                }
            }
            Divider()
            Button {
                combined.selectSendTarget(.both)
            } label: {
                if isBoth {
                    Label(allLabel, systemImage: "checkmark")
                } else {
                    Text(allLabel)
                }
            }
        } label: {
            HStack(spacing: 5) {
                if isBoth {
                    HStack(spacing: 2) {
                        ForEach(combined.orderedAccents, id: \.channel) { accent in
                            Circle()
                                .fill(TwitchChatPalette.accentColor(accent))
                                .frame(width: 6, height: 6)
                        }
                    }
                    Text(Copy.TwitchDualChat.allShort(channelCount))
                        .font(Font.cobalt(12.5, .semibold))
                        .foregroundStyle(CobaltColor.text)
                        .lineLimit(1)
                } else {
                    Circle()
                        .fill(singleTint)
                        .frame(width: 7, height: 7)
                    Text(isWideDock ? Copy.TwitchDualChat.channelHandle(targetDisplayName) : (targetAccent?.mark ?? targetDisplayName))
                        .font(Font.cobalt(12.5, .semibold))
                        .foregroundStyle(CobaltColor.text)
                        .lineLimit(1)
                        .frame(maxWidth: isWideDock ? 140 : 44, alignment: .leading)
                }
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(CobaltColor.caption)
            }
            .padding(.horizontal, 10)
            .frame(height: Platform.isMac ? 26 : 40)
            .background(isBoth ? CobaltColor.surface : singleTint.opacity(0.14), in: Capsule())
            .overlay {
                if isBoth {
                    Capsule().strokeBorder(gradient, lineWidth: 1.5)
                } else {
                    Capsule().strokeBorder(singleTint.opacity(0.55), lineWidth: 1)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        #if os(macOS)
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .help(isBoth ? allLabel : Copy.TwitchDualChat.sendingTo(targetDisplayName))
        #endif
        .accessibilityLabel(Copy.TwitchDualChat.sendTargetMenu)
        .accessibilityValue(isBoth ? allLabel : Copy.TwitchDualChat.channelHandle(targetDisplayName))
        .accessibilityIdentifier("twitch.dual.targetMenu")
    }

    @ViewBuilder private var fieldBorderOverlay: some View {
        let shape = RoundedRectangle(cornerRadius: 20, style: .continuous)
        if isOverLimit {
            shape.strokeBorder(CobaltColor.errorText.opacity(0.85), lineWidth: 1.5)
        } else if let combined, combined.isDualChannel {
            if combined.composerTarget.isBoth {
                shape.strokeBorder(
                    TwitchChatPalette.dualAccentGradient(for: combined.orderedAccents),
                    lineWidth: 1.5
                )
            } else if let accent = targetAccent {
                shape.strokeBorder(TwitchChatPalette.accentColor(accent).opacity(focused ? 0.7 : 0.42), lineWidth: 1)
            }
        } else {
            shape.strokeBorder(
                focused ? TwitchChatPalette.twitch.opacity(0.55) : CobaltColor.hairline.opacity(0.85),
                lineWidth: focused ? 1.15 : 0.75
            )
        }
    }

    @ViewBuilder private var sendButton: some View {
        if let combined, combined.isDualChannel, combined.composerTarget.isBoth {
            let gradient = TwitchChatPalette.dualAccentGradient(for: combined.orderedAccents)
            let sendAllLabel = Copy.TwitchDualChat.sendToAll(channelCount)
            Button(action: send) {
                HStack(spacing: 5) {
                    Text(sendAllLabel)
                        .font(Font.cobalt(12.5, .semibold))
                    Image(systemName: Symbol.Twitch.send)
                        .font(.system(size: 12, weight: .bold))
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 13)
                .frame(height: 40)
                .background {
                    if canSendNow {
                        Capsule().fill(gradient)
                    } else {
                        Capsule().fill(CobaltColor.elevated)
                    }
                }
            }
            .buttonStyle(.plain)
            .disabled(!canSendNow)
            .accessibilityLabel(sendAllLabel)
            .accessibilityIdentifier("twitch.dual.sendBoth")
        } else {
            let fill = canSendNow
                ? (isDual ? targetAccent.map { TwitchChatPalette.accentColor($0) } ?? TwitchChatPalette.twitch : TwitchChatPalette.twitch)
                : CobaltColor.elevated
            Button(
                isDual ? Copy.TwitchDualChat.sendingTo(targetDisplayName) : Copy.Twitch.send,
                systemImage: Symbol.Twitch.send,
                action: send
            )
            .labelStyle(.iconOnly)
            .font(.system(size: 15, weight: .bold))
            .foregroundStyle(.white)
            .frame(width: 40, height: 40)
            .background(fill, in: Circle())
            .buttonStyle(.plain)
            .disabled(!canSendNow)
        }
    }

    private func outOfFocusBanner(combined: TwitchCombinedChatModel) -> some View {
        let tint = targetAccent.map { TwitchChatPalette.accentColor($0) } ?? CobaltColor.caption
        return HStack(spacing: 6) {
            Circle()
                .fill(tint)
                .frame(width: 6, height: 6)
            Text(Copy.TwitchDualChat.notInFocus(targetDisplayName))
                .font(Font.cobalt(12, .medium))
                .foregroundStyle(tint)
                .lineLimit(1)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.top, 6)
        .accessibilityIdentifier("twitch.dual.outOfFocus")
    }

    private func replyBanner(_ reply: TwitchChatLine) -> some View {
        let replyAccent = combined?.isDualChannel == true ? combined?.accent(for: reply.channel) : nil
        return HStack(spacing: 6) {
            if let accent = replyAccent {
                let tint = TwitchChatPalette.accentColor(accent)
                Text(accent.mark)
                    .font(.system(size: 10, weight: .bold, design: .rounded))
                    .foregroundStyle(tint)
                    .padding(.horizontal, accent.mark.count > 1 ? 3 : 0)
                    .frame(minWidth: 16, minHeight: 16)
                    .background(tint.opacity(0.18), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
            }
            Image(systemName: Symbol.Twitch.reply)
            Text("\(Copy.Twitch.replyingTo(reply.displayName)): \(reply.plainText)")
                .lineLimit(1)
            Spacer(minLength: 0)
            Button(Copy.Twitch.cancelReply, systemImage: Symbol.Twitch.close) {
                if let combined {
                    combined.cancelReply(composerOpen: focused, hasDraft: !preparedMessage.isEmpty)
                } else {
                    store.replyTo = nil
                }
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.plain)
            .frame(width: 30, height: 30)
        }
        .font(Font.cobalt(12))
        .foregroundStyle(CobaltColor.caption)
        .padding(.horizontal, 12)
        .padding(.top, 6)
    }

    private var completionRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(completions, id: \.self) { emote in
                    Button { complete(emote) } label: {
                        HStack(spacing: 5) {
                            EmotePicture(url: emote.url, animated: emote.animated, side: 22)
                            Text(emote.name)
                                .font(Font.cobalt(12.5, .medium))
                                .foregroundStyle(CobaltColor.text)
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 9)
                        .frame(height: 32)
                        .background(CobaltColor.surface, in: Capsule())
                        .overlay {
                            Capsule().strokeBorder(CobaltColor.hairline.opacity(0.7), lineWidth: 0.5)
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 10)
            .padding(.top, 6)
        }
    }

    private func dismissKeyboard() {
        focused = false
        picking = false
        #if os(iOS)
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        #endif
    }

    private func togglePicker() {
        if picking {
            picking = false
            if canSendToTarget { focused = true }
        } else {
            focused = false
            picking = true
        }
    }

    private func pick(_ emote: ChatEmote) {
        var next = text
        if !next.isEmpty, !next.hasSuffix(" "), !next.hasSuffix("\n") { next += " " }
        next += emote.name + " "
        guard TwitchChatComposerRules.characterCount(next) <= TwitchChatComposerRules.maxLength else { return }
        text = next
        if let combined {
            combined.noteEmotePicked(emote)
        } else {
            store.noteEmotePicked(emote)
        }
    }

    private func complete(_ emote: ChatEmote) {
        text = TwitchChatComposerRules.replacingCurrentToken(in: text, with: emote.name)
    }

    private func send() {
        guard canSendNow else { return }
        let message = preparedMessage
        #if os(macOS)
        let submittedDraft = draft
        let originalText = submittedDraft.text
        #endif
        sending = true
        Task {
            let ok: Bool
            if let combined {
                ok = await combined.send(message)
            } else {
                ok = await store.send(message)
            }
            #if os(macOS)
            if ok, submittedDraft.text == originalText { submittedDraft.text = "" }
            submittedDraft.sending = false
            #else
            if ok { text = "" }
            sending = false
            #endif
            if !picking { focused = true }
        }
    }
}
