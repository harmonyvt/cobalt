import CobaltKit
import SwiftUI
import UIKit

// Full-screen Apple TV Multi-Stream Watch Theater (1-4 concurrent streams + toggleable merged read-only chat).
// Keeps every active `TVStreamSlotSurface` inside one persistent `ForEach(host.activeSlots)` with animated frames
// so switching between Focus+Inset, 50/50 Split, Spotlight+Dock, 1+2 Mosaic, and 2x2 Quad Grid never tears down
// or flashes video. Siri Remote input while the HUD is hidden is handled by `TVRemotePressCatcher` with zero
// visual focus chrome (never a full-screen SwiftUI Button overlay).

struct TVWatchStageView: View {
    let appModel: AppModel
    let host: TVStreamHost
    let onClose: () -> Void
    var onOpenChatEmotes: (() -> Void)? = nil

    @State private var showChat = true
    @State private var showHUD = false
    @State private var showAddSheet = false
    @State private var hudHideTask: Task<Void, Never>?
    @FocusState private var focusedControl: ControlID?

    private enum ControlID: Hashable {
        case resumeLive
        case pauseStudio
        case slotFocus(TwitchStreamSlot)
        case slotAudio(TwitchStreamSlot)
        case slotVolDown(TwitchStreamSlot)
        case slotVolUp(TwitchStreamSlot)
        case slotSolo(TwitchStreamSlot)
        case slotRemove(TwitchStreamSlot)
        case layoutPreset(TVStageLayoutMode)
        case audioFocus
        case audioMixAll
        case audio7525
        case audioMute
        case layout
        case chatToggle
        case chatFilter
        case addStream
        case sevenTvEmotes
        case live
        case exit
    }

    private var store: TwitchStore { appModel.twitch }
    private var slots: [TwitchStreamSlot] { host.activeSlots }
    private var streamCount: Int { host.activeChannels.count }

    private var defaultFocusControl: ControlID {
        if host.isPaused {
            return .resumeLive
        }
        if streamCount >= 2 {
            return .pauseStudio
        }
        return .pauseStudio
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            HStack(spacing: 0) {
                videoStage
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                if showChat {
                    TVChatSidebar(store: store)
                        .frame(width: TVChatMetrics.sidebarWidth)
                        .transition(.move(edge: .trailing))
                }
            }
            .ignoresSafeArea()
            .animation(.easeInOut(duration: 0.25), value: showChat)

            if host.isPaused {
                pauseScrim
                    .transition(.opacity)
            }
        }
        .background {
            // Zero-visual-chrome Siri Remote handler when HUD and Pause Studio are hidden.
            // Never draws a tvOS focus highlight box over video or merged chat.
            TVRemotePressCatcher(
                isCapturing: !showHUD && !showAddSheet && !host.isPaused,
                onRevealHUD: { revealHUD() }
            )
            .frame(width: 1, height: 1)
            .focusEffectDisabled()
        }
        .overlay(alignment: .top) {
            if host.isPaused {
                pauseTopHeader
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .overlay(alignment: .bottom) {
            if host.isPaused {
                pauseControlStudio
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            } else if showHUD {
                controlDock
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.24), value: host.isPaused)
        .animation(.easeInOut(duration: 0.22), value: showHUD)
        .onAppear {
            showChat = host.preferredShowChat
            store.setChatVisible(showChat)
            if host.isPaused {
                hudHideTask?.cancel()
                focusedControl = .resumeLive
            }
        }
        .onChange(of: host.preferredShowChat) { _, preferred in
            if showChat != preferred {
                showChat = preferred
            }
            store.setChatVisible(preferred)
        }
        .onChange(of: host.handoffRevision) { _, _ in
            showChat = host.preferredShowChat
            store.setChatVisible(showChat)
        }
        .onChange(of: showChat) { _, visible in
            store.setChatVisible(visible)
            if host.preferredShowChat != visible {
                host.setShowChat(visible)
            }
        }
        .onChange(of: host.isPaused) { _, paused in
            hudHideTask?.cancel()
            if paused {
                showHUD = false
                focusedControl = .resumeLive
            } else {
                showHUD = false
                focusedControl = nil
            }
        }
        .onDisappear {
            hudHideTask?.cancel()
        }
        .onPlayPauseCommand {
            if host.isPaused {
                host.setPaused(false)
            } else {
                host.setPaused(true)
            }
        }
        .onExitCommand {
            if showAddSheet {
                showAddSheet = false
            } else if host.isPaused {
                host.setPaused(false)
            } else if showHUD {
                hideHUD()
            } else {
                host.stopAll()
                onClose()
            }
        }
        .sheet(isPresented: $showAddSheet) {
            TVAddStreamSheet(
                store: store,
                activeChannels: host.activeChannels,
                onPick: { channel in
                    host.addChannel(channel, store: store)
                    showAddSheet = false
                    if !host.isPaused {
                        bumpHUDTimer()
                    }
                },
                onRemove: { channel in
                    host.removeChannel(channel, store: store)
                    if host.activeChannels.isEmpty {
                        showAddSheet = false
                        onClose()
                    }
                },
                onDismiss: {
                    showAddSheet = false
                }
            )
        }
    }

    // MARK: - Multi-Stream Video Stage

    private var videoStage: some View {
        GeometryReader { geo in
            let geometries = computeTileGeometries(in: geo.size)
            ZStack(alignment: .topLeading) {
                Color.black
                ForEach(slots) { slot in
                    if let rect = geometries[slot], rect.width > 1, rect.height > 1 {
                        slotTile(slot: slot, isSpotlight: slot == host.spotlightSlot, compact: rect.width < 520 || rect.height < 360)
                            .frame(width: rect.width, height: rect.height)
                            .position(x: rect.midX, y: rect.midY)
                            .zIndex(tileZIndex(for: slot))
                    }
                }
            }
            .animation(.spring(response: 0.34, dampingFraction: 0.86), value: layoutAnimationKey)
        }
        .clipped()
    }

    private struct LayoutAnimKey: Equatable {
        let count: Int
        let mode: TVStageLayoutMode
        let spotlight: TwitchStreamSlot
        let showHUD: Bool
        let isPaused: Bool
    }

    private var layoutAnimationKey: LayoutAnimKey {
        LayoutAnimKey(
            count: streamCount,
            mode: host.layoutMode,
            spotlight: host.spotlightSlot,
            showHUD: showHUD,
            isPaused: host.isPaused
        )
    }

    private func tileZIndex(for slot: TwitchStreamSlot) -> Double {
        if streamCount == 2 && host.layoutMode == .spotlight {
            return slot == host.spotlightSlot ? 1 : 5
        }
        return Double(slot.rawValue + 1)
    }

    private func computeTileGeometries(in size: CGSize) -> [TwitchStreamSlot: CGRect] {
        guard size.width > 1, size.height > 1 else { return [:] }
        let gap: CGFloat = 6
        var out: [TwitchStreamSlot: CGRect] = [:]

        switch streamCount {
        case 0:
            break
        case 1:
            out[.a] = CGRect(origin: .zero, size: size)
        case 2:
            let hero = host.spotlightSlot == .b ? TwitchStreamSlot.b : .a
            let companion: TwitchStreamSlot = hero == .a ? .b : .a
            switch host.layoutMode {
            case .spotlight:
                // Focus + 16:9 corner inset PiP
                out[hero] = CGRect(origin: .zero, size: size)
                let insetW = min(max(360, size.width * 0.28), 520)
                let insetH = (insetW * 9 / 16).rounded()
                let margin: CGFloat = 28
                let bottomOffset: CGFloat = host.isPaused ? 360 : (showHUD ? 250 : 28)
                let insetY = max(margin, size.height - insetH - bottomOffset)
                out[companion] = CGRect(
                    x: max(margin, size.width - insetW - margin),
                    y: insetY,
                    width: insetW,
                    height: insetH
                )
            case .grid:
                // 50/50 Side-by-Side
                let w = max(1, (size.width - gap) / 2)
                out[.a] = CGRect(x: 0, y: 0, width: w, height: size.height)
                out[.b] = CGRect(x: w + gap, y: 0, width: w, height: size.height)
            case .split7030:
                // 70/30 Side-by-Side: 70% focused hero left + 30% companion right (zero overlap)
                let heroW = max(1, (size.width * 0.70).rounded())
                let sideW = max(1, size.width - heroW - gap)
                out[hero] = CGRect(x: 0, y: 0, width: heroW, height: size.height)
                out[companion] = CGRect(x: heroW + gap, y: 0, width: sideW, height: size.height)
            case .stacked:
                // 50/50 Stacked Top/Bottom
                let h = max(1, (size.height - gap) / 2)
                out[.a] = CGRect(x: 0, y: 0, width: size.width, height: h)
                out[.b] = CGRect(x: 0, y: h + gap, width: size.width, height: h)
            case .theaterStrip:
                // 74% Cinema Top Hero + 26% Bottom Companion Strip
                let heroH = max(1, (size.height * 0.74).rounded())
                let stripH = max(1, size.height - heroH - gap)
                out[hero] = CGRect(x: 0, y: 0, width: size.width, height: heroH)
                out[companion] = CGRect(x: 0, y: heroH + gap, width: size.width, height: stripH)
            }
        case 3:
            let spot = slots.contains(host.spotlightSlot) ? host.spotlightSlot : .a
            let others = slots.filter { $0 != spot }
            switch host.layoutMode {
            case .spotlight:
                // Hero ~73% width + 2 stacked live dock tiles on right ~27%
                let dockW = max(320, (size.width * 0.27).rounded())
                let heroW = max(1, size.width - dockW - gap)
                out[spot] = CGRect(x: 0, y: 0, width: heroW, height: size.height)
                let tileH = max(1, (size.height - gap) / 2)
                for (idx, s) in others.enumerated() {
                    out[s] = CGRect(
                        x: heroW + gap,
                        y: CGFloat(idx) * (tileH + gap),
                        width: dockW,
                        height: tileH
                    )
                }
            case .grid:
                // 1+2 Mosaic: hero left (58%) + 2 stacked right (42%)
                let leftW = max(1, (size.width * 0.58).rounded())
                let rightW = max(1, size.width - leftW - gap)
                let tileH = max(1, (size.height - gap) / 2)
                out[spot] = CGRect(x: 0, y: 0, width: leftW, height: size.height)
                for (idx, s) in others.enumerated() {
                    out[s] = CGRect(
                        x: leftW + gap,
                        y: CGFloat(idx) * (tileH + gap),
                        width: rightW,
                        height: tileH
                    )
                }
            case .split7030:
                // 68% hero left + 32% stacked companions right
                let heroW = max(1, (size.width * 0.68).rounded())
                let sideW = max(1, size.width - heroW - gap)
                let tileH = max(1, (size.height - gap) / 2)
                out[spot] = CGRect(x: 0, y: 0, width: heroW, height: size.height)
                for (idx, s) in others.enumerated() {
                    out[s] = CGRect(
                        x: heroW + gap,
                        y: CGFloat(idx) * (tileH + gap),
                        width: sideW,
                        height: tileH
                    )
                }
            case .stacked:
                // 60% Top Hero + 40% Bottom Horizontal Row
                let topH = max(1, (size.height * 0.60).rounded())
                let botH = max(1, size.height - topH - gap)
                let tileW = max(1, (size.width - gap) / 2)
                out[spot] = CGRect(x: 0, y: 0, width: size.width, height: topH)
                for (idx, s) in others.enumerated() {
                    out[s] = CGRect(
                        x: CGFloat(idx) * (tileW + gap),
                        y: topH + gap,
                        width: tileW,
                        height: botH
                    )
                }
            case .theaterStrip:
                // 74% Cinema Top Hero + 26% Bottom Companion Strip
                let topH = max(1, (size.height * 0.74).rounded())
                let botH = max(1, size.height - topH - gap)
                let tileW = max(1, (size.width - gap) / 2)
                out[spot] = CGRect(x: 0, y: 0, width: size.width, height: topH)
                for (idx, s) in others.enumerated() {
                    out[s] = CGRect(
                        x: CGFloat(idx) * (tileW + gap),
                        y: topH + gap,
                        width: tileW,
                        height: botH
                    )
                }
            }
        default:
            // 4 streams
            let spot = slots.contains(host.spotlightSlot) ? host.spotlightSlot : .a
            let others = slots.filter { $0 != spot }
            switch host.layoutMode {
            case .spotlight:
                // Hero 75% width + 3 stacked dock tiles on right 25%
                let dockW = max(300, (size.width * 0.25).rounded())
                let heroW = max(1, size.width - dockW - gap)
                out[spot] = CGRect(x: 0, y: 0, width: heroW, height: size.height)
                let tileH = max(1, (size.height - gap * 2) / 3)
                for (idx, s) in others.enumerated() {
                    out[s] = CGRect(
                        x: heroW + gap,
                        y: CGFloat(idx) * (tileH + gap),
                        width: dockW,
                        height: tileH
                    )
                }
            case .grid:
                // 2x2 Quad Grid
                let w = max(1, (size.width - gap) / 2)
                let h = max(1, (size.height - gap) / 2)
                let coords: [(CGFloat, CGFloat)] = [(0, 0), (w + gap, 0), (0, h + gap), (w + gap, h + gap)]
                for (idx, s) in slots.enumerated() where idx < coords.count {
                    out[s] = CGRect(x: coords[idx].0, y: coords[idx].1, width: w, height: h)
                }
            case .split7030:
                // 68% hero left + 32% 3 stacked companions right
                let heroW = max(1, (size.width * 0.68).rounded())
                let sideW = max(1, size.width - heroW - gap)
                let tileH = max(1, (size.height - gap * 2) / 3)
                out[spot] = CGRect(x: 0, y: 0, width: heroW, height: size.height)
                for (idx, s) in others.enumerated() {
                    out[s] = CGRect(
                        x: heroW + gap,
                        y: CGFloat(idx) * (tileH + gap),
                        width: sideW,
                        height: tileH
                    )
                }
            case .stacked:
                // 60% Top Hero + 40% Bottom Horizontal Row (3 across)
                let topH = max(1, (size.height * 0.60).rounded())
                let botH = max(1, size.height - topH - gap)
                let tileW = max(1, (size.width - gap * 2) / 3)
                out[spot] = CGRect(x: 0, y: 0, width: size.width, height: topH)
                for (idx, s) in others.enumerated() {
                    out[s] = CGRect(
                        x: CGFloat(idx) * (tileW + gap),
                        y: topH + gap,
                        width: tileW,
                        height: botH
                    )
                }
            case .theaterStrip:
                // 74% Cinema Top Hero + 26% Bottom Companion Strip (3 across)
                let topH = max(1, (size.height * 0.74).rounded())
                let botH = max(1, size.height - topH - gap)
                let tileW = max(1, (size.width - gap * 2) / 3)
                out[spot] = CGRect(x: 0, y: 0, width: size.width, height: topH)
                for (idx, s) in others.enumerated() {
                    out[s] = CGRect(
                        x: CGFloat(idx) * (tileW + gap),
                        y: topH + gap,
                        width: tileW,
                        height: botH
                    )
                }
            }
        }
        return out
    }

    private func slotTile(slot: TwitchStreamSlot, isSpotlight: Bool, compact: Bool) -> some View {
        let st = host.state(for: slot)
        let ch = host.channel(for: slot) ?? ""
        let accent = TVColor.slotAccent(slot)
        let name = store.displayName(for: ch)
        let gain = host.effectiveGain(for: slot)
        let isAudible = host.isSlotAudible(slot)
        let isSolo = host.isSlotSolo(slot)
        let isMixingMultiple = !host.isMuted && host.audioMixer.audibleSlots.count >= 2
        let isInset = streamCount == 2 && host.layoutMode == .spotlight && !isSpotlight

        return ZStack {
            TVStreamSlotSurface(host: host, slot: slot)

            if st.isLoading || st.isBuffering {
                ProgressView()
                    .scaleEffect(compact ? 1.0 : 1.35)
                    .padding(18)
                    .background(.black.opacity(0.55), in: Circle())
            } else if st.isOffline {
                VStack(spacing: 10) {
                    Image(systemName: "tv.slash")
                        .font(.system(size: compact ? 28 : 44))
                        .foregroundStyle(TVColor.caption)
                    Text("\(name) is offline")
                        .font(TVFont.mono(compact ? 17 : 24, weight: .semibold))
                        .foregroundStyle(TVColor.text)
                }
                .padding(24)
                .background(.black.opacity(0.75), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            } else if st.hasError {
                VStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: compact ? 28 : 40))
                        .foregroundStyle(TVColor.warning)
                    Text("Stream interrupted")
                        .font(TVFont.mono(compact ? 16 : 22, weight: .semibold))
                        .foregroundStyle(TVColor.text)
                    if let msg = st.errorMessage, !msg.isEmpty {
                        Text(msg)
                            .font(TVFont.mono(compact ? 13 : 16))
                            .foregroundStyle(TVColor.caption)
                            .lineLimit(2)
                    }
                }
                .padding(22)
                .background(.black.opacity(0.78), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            }

            // Corner slot & audio status badge
            if streamCount >= 2 {
                VStack {
                    HStack {
                        HStack(spacing: 8) {
                            Text(slot.label)
                                .font(TVFont.mono(compact ? 12 : 14, weight: .bold))
                                .foregroundStyle(.black)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(accent, in: Capsule())

                            Text(name)
                                .font(TVFont.mono(compact ? 15 : 18, weight: .semibold))
                                .foregroundStyle(.white)
                                .lineLimit(1)

                            if isAudible {
                                HStack(spacing: 4) {
                                    Image(systemName: isSolo ? "pin.fill" : "speaker.wave.2.fill")
                                        .font(.system(size: compact ? 12 : 14, weight: .semibold))
                                    if isSolo {
                                        Text("SOLO")
                                            .font(TVFont.mono(compact ? 11 : 13, weight: .bold))
                                    } else if isMixingMultiple {
                                        Text("\(Int((gain * 100).rounded()))%")
                                            .font(TVFont.mono(compact ? 11 : 13, weight: .semibold))
                                    }
                                }
                                .foregroundStyle(accent)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(accent.opacity(0.18), in: Capsule())
                            } else {
                                Image(systemName: "speaker.slash.fill")
                                    .font(.system(size: compact ? 12 : 14, weight: .medium))
                                    .foregroundStyle(.white.opacity(0.45))
                            }

                            if let delay = st.delay, delay > 0.1 {
                                Text(String(format: "%.1fs", delay))
                                    .font(TVFont.mono(compact ? 12 : 14))
                                    .foregroundStyle(.white.opacity(0.68))
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(.black.opacity(0.70), in: Capsule())
                        Spacer()
                    }
                    Spacer()
                }
                .padding(compact ? 10 : 16)
            } else if host.isMuted {
                VStack {
                    HStack {
                        HStack(spacing: 7) {
                            Image(systemName: "speaker.slash.fill")
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundStyle(TVColor.warning)
                            Text("MUTED")
                                .font(TVFont.mono(15, weight: .semibold))
                                .foregroundStyle(.white)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .background(.black.opacity(0.72), in: Capsule())
                        Spacer()
                    }
                    Spacer()
                }
                .padding(20)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: isInset ? 18 : 0, style: .continuous))
        .overlay {
            if isInset {
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(accent.opacity(0.9), lineWidth: 3)
            } else if streamCount >= 2 && isSpotlight && (showHUD || host.isPaused) {
                Rectangle()
                    .strokeBorder(accent, lineWidth: 4)
            }
        }
        .shadow(color: isInset ? .black.opacity(0.75) : .clear, radius: 22, x: 0, y: 12)
    }

    // MARK: - Refined Pause Mode Studio (Non-Auto-Hiding)

    private var pauseScrim: some View {
        ZStack {
            Color.black.opacity(0.42)
            LinearGradient(
                colors: [
                    Color.black.opacity(0.55),
                    Color.clear,
                    Color.clear,
                    Color.black.opacity(0.68),
                ],
                startPoint: .top,
                endPoint: .bottom
            )
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
    }

    private var pauseTopHeader: some View {
        HStack(spacing: 18) {
            HStack(spacing: 8) {
                Image(systemName: "pause.fill")
                    .font(.system(size: 16, weight: .bold))
                Text("PAUSED")
                    .font(TVFont.mono(17, weight: .bold))
            }
            .foregroundStyle(.black)
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .background(TVColor.warning, in: Capsule())

            Text("Live on pause — edit layout & mix freely")
                .font(TVFont.mono(18, weight: .medium))
                .foregroundStyle(TVColor.text)
                .lineLimit(1)

            Spacer(minLength: 16)

            HStack(spacing: 10) {
                headerMetaPill(
                    symbol: "play.tv.fill",
                    text: streamCount == 1
                        ? store.displayName(for: host.activeChannels.first ?? "")
                        : "\(streamCount) streams",
                    tint: TVColor.text
                )

                if streamCount >= 2 {
                    headerMetaPill(
                        symbol: host.layoutMode.symbol,
                        text: host.layoutMode.label(streamCount: streamCount),
                        tint: TVColor.focus
                    )
                }

                headerMetaPill(
                    symbol: host.isMuted ? "speaker.slash.fill" : "waveform",
                    text: host.audioModeLabel(),
                    tint: host.isMuted ? TVColor.warning : TVColor.success
                )
            }
        }
        .padding(.horizontal, 28)
        .padding(.vertical, 16)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(
            Capsule()
                .strokeBorder(Color.white.opacity(0.16), lineWidth: 1)
        )
        .padding(.horizontal, 44)
        .padding(.top, 28)
    }

    private func headerMetaPill(symbol: String, text: String, tint: Color) -> some View {
        HStack(spacing: 7) {
            Image(systemName: symbol)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(tint)
            Text(text)
                .font(TVFont.mono(15, weight: .semibold))
                .foregroundStyle(TVColor.text)
                .lineLimit(1)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .background(Color.white.opacity(0.08), in: Capsule())
    }

    private var pauseControlStudio: some View {
        VStack(alignment: .leading, spacing: 16) {
            // Row 1: Prominent Resume Live + Audio Presets + Chat + Streams + 7TV + Exit
            HStack(spacing: 10) {
                dockButton(
                    id: .resumeLive,
                    title: "Resume Live",
                    symbol: "play.fill",
                    active: true,
                    accent: TVColor.success
                ) {
                    host.setPaused(false)
                }

                dockDivider

                if streamCount >= 2 {
                    dockButton(
                        id: .audioFocus,
                        title: "Follow Focus",
                        symbol: "scope",
                        active: !host.isMuted && host.isFollowFocusAudio
                    ) {
                        host.setAudioFollowFocus()
                    }

                    dockButton(
                        id: .audioMixAll,
                        title: streamCount == 2 ? "50 / 50 Mix" : "Mix All",
                        symbol: "speaker.wave.3.fill",
                        active: !host.isMuted && host.isMixAllActive,
                        accent: TVColor.success
                    ) {
                        host.setAudioMixAll()
                    }

                    dockButton(
                        id: .audio7525,
                        title: "75 / 25",
                        symbol: "slider.horizontal.3",
                        active: host.is7525Active,
                        accent: TVColor.focus
                    ) {
                        host.setAudio7525()
                    }
                }

                dockButton(
                    id: .audioMute,
                    title: host.isMuted ? "Unmute" : "Mute",
                    symbol: host.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill",
                    active: host.isMuted,
                    accent: TVColor.warning
                ) {
                    host.toggleMute()
                }

                dockDivider

                dockButton(
                    id: .chatToggle,
                    title: showChat ? "Chat On" : "Chat Off",
                    symbol: showChat ? "bubble.left.and.bubble.right.fill" : "bubble.left.and.bubble.right",
                    active: showChat
                ) {
                    showChat.toggle()
                }

                if streamCount >= 2 && showChat {
                    dockButton(
                        id: .chatFilter,
                        title: currentChatFilterLabel,
                        symbol: "line.3.horizontal.decrease.circle"
                    ) {
                        cycleChatFilter()
                    }
                }

                dockButton(
                    id: .addStream,
                    title: "+ Streams (\(streamCount)/4)",
                    symbol: "plus.rectangle.on.rectangle"
                ) {
                    showAddSheet = true
                }

                if let onOpenChatEmotes {
                    dockButton(
                        id: .sevenTvEmotes,
                        title: "7TV",
                        symbol: "face.smiling"
                    ) {
                        onOpenChatEmotes()
                    }
                }

                Spacer(minLength: 6)

                dockButton(id: .exit, title: "Exit", symbol: "xmark", accent: TVColor.error) {
                    host.stopAll()
                    onClose()
                }
            }

            // Row 2: All 5 Multi-Stream Layout Mixes (instant live preview behind the scrim)
            if streamCount >= 2 {
                HStack(spacing: 10) {
                    Text("LAYOUT")
                        .font(TVFont.mono(13, weight: .bold))
                        .foregroundStyle(TVColor.caption)
                        .padding(.trailing, 4)

                    ForEach(TVStageLayoutMode.allCases, id: \.self) { mode in
                        dockButton(
                            id: .layoutPreset(mode),
                            title: mode.label(streamCount: streamCount),
                            symbol: mode.symbol,
                            active: host.layoutMode == mode,
                            accent: TVColor.focus
                        ) {
                            host.setLayoutMode(mode)
                        }
                    }

                    Spacer(minLength: 0)
                }
            }

            // Row 3: Per-Stream Mixer Cards (granular volume control even for 2 streams!)
            HStack(spacing: 12) {
                ForEach(slots) { slot in
                    pauseSlotMixerCard(for: slot)
                }
            }
        }
        .padding(.horizontal, 28)
        .padding(.vertical, 22)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 30, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 30, style: .continuous)
                .strokeBorder(Color.white.opacity(0.16), lineWidth: 1.5)
        )
        .padding(.horizontal, 40)
        .padding(.bottom, 28)
        .onAppear {
            hudHideTask?.cancel()
            focusedControl = .resumeLive
        }
    }

    private func pauseSlotMixerCard(for slot: TwitchStreamSlot) -> some View {
        let ch = host.channel(for: slot) ?? ""
        let name = store.displayName(for: ch)
        let accent = TVColor.slotAccent(slot)
        let isSpotlight = slot == host.spotlightSlot
        let isAudible = host.isSlotAudible(slot)
        let isSolo = host.isSlotSolo(slot)
        let volume = host.slotVolume(for: slot)
        let volumePct = Int((volume * 100).rounded())

        return VStack(alignment: .leading, spacing: 10) {
            // Card header: Slot badge + channel name + live percentage pill
            HStack(spacing: 8) {
                Text(slot.label)
                    .font(TVFont.mono(13, weight: .bold))
                    .foregroundStyle(.black)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(accent, in: Capsule())

                Text(name)
                    .font(TVFont.mono(16, weight: .semibold))
                    .foregroundStyle(TVColor.text)
                    .lineLimit(1)

                Spacer(minLength: 4)

                Text(isSolo ? "SOLO" : (isAudible ? "\(volumePct)%" : "MUTED"))
                    .font(TVFont.mono(13, weight: .bold))
                    .foregroundStyle(isAudible ? accent : TVColor.caption)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(
                        (isAudible ? accent : Color.white).opacity(0.14),
                        in: Capsule()
                    )
            }

            // Granular volume bar (0% - 100%)
            GeometryReader { barGeo in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.white.opacity(0.14))
                    Capsule()
                        .fill(isAudible ? accent : TVColor.caption.opacity(0.4))
                        .frame(width: max(0, barGeo.size.width * CGFloat(volume)))
                }
            }
            .frame(height: 6)

            // Quick action row: Focus + Vol - / + + Audio Toggle + Solo + Remove
            HStack(spacing: 6) {
                if streamCount >= 2 {
                    Button {
                        host.focus(slot)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: isSpotlight ? "star.fill" : "scope")
                                .font(.system(size: 13, weight: .semibold))
                            Text(isSpotlight ? "Focus" : "Focus")
                                .font(TVFont.mono(13, weight: .semibold))
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                    }
                    .buttonStyle(TVDockPillButtonStyle(active: isSpotlight, accent: accent))
                    .focusEffectDisabled()
                    .focused($focusedControl, equals: .slotFocus(slot))
                }

                Button {
                    host.nudgeSlotVolume(slot, delta: -0.10)
                } label: {
                    Image(systemName: "minus")
                        .font(.system(size: 14, weight: .bold))
                        .frame(width: 36, height: 34)
                }
                .buttonStyle(TVDockPillButtonStyle(active: false, accent: accent))
                .focusEffectDisabled()
                .focused($focusedControl, equals: .slotVolDown(slot))
                .accessibilityLabel("Lower \(name) volume")

                Button {
                    host.nudgeSlotVolume(slot, delta: 0.10)
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 14, weight: .bold))
                        .frame(width: 36, height: 34)
                }
                .buttonStyle(TVDockPillButtonStyle(active: false, accent: accent))
                .focusEffectDisabled()
                .focused($focusedControl, equals: .slotVolUp(slot))
                .accessibilityLabel("Raise \(name) volume")

                Button {
                    host.toggleSlotAudio(slot)
                } label: {
                    Image(systemName: isAudible ? "speaker.wave.2.fill" : "speaker.slash.fill")
                        .font(.system(size: 14, weight: .semibold))
                        .frame(width: 38, height: 34)
                }
                .buttonStyle(TVDockPillButtonStyle(active: isAudible, accent: accent))
                .focusEffectDisabled()
                .focused($focusedControl, equals: .slotAudio(slot))
                .accessibilityLabel(isAudible ? "Mute \(name)" : "Unmute \(name)")

                if streamCount >= 2 {
                    Button {
                        host.soloSlot(slot)
                    } label: {
                        Image(systemName: isSolo ? "pin.fill" : "pin")
                            .font(.system(size: 13, weight: .semibold))
                            .frame(width: 36, height: 34)
                    }
                    .buttonStyle(TVDockPillButtonStyle(active: isSolo, accent: accent))
                    .focusEffectDisabled()
                    .focused($focusedControl, equals: .slotSolo(slot))
                    .accessibilityLabel(isSolo ? "Release solo on \(name)" : "Solo \(name)")

                    Button {
                        host.removeChannel(ch, store: store)
                        if host.activeChannels.isEmpty {
                            onClose()
                        }
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 13, weight: .bold))
                            .frame(width: 36, height: 34)
                    }
                    .buttonStyle(TVDockPillButtonStyle(active: false, accent: TVColor.error))
                    .focusEffectDisabled()
                    .focused($focusedControl, equals: .slotRemove(slot))
                    .accessibilityLabel("Remove \(name)")
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(isSpotlight ? accent.opacity(0.75) : Color.white.opacity(0.10), lineWidth: isSpotlight ? 2 : 1)
        )
    }

    private var dockDivider: some View {
        Divider()
            .frame(height: 28)
            .overlay(Color.white.opacity(0.18))
            .padding(.horizontal, 2)
    }

    // MARK: - Siri Remote Quick Control Dock (While Playing)

    private var controlDock: some View {
        VStack(spacing: 16) {
            // Row 1: Stream Focus + Per-Stream Audio Mute / Solo Controls
            HStack(spacing: 12) {
                ForEach(slots) { slot in
                    streamAudioCluster(for: slot)
                }

                Spacer(minLength: 12)

                HStack(spacing: 10) {
                    HStack(spacing: 7) {
                        Image(systemName: host.isMuted ? "speaker.slash.fill" : "waveform")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(host.isMuted ? TVColor.warning : TVColor.focus)
                        Text(host.audioModeLabel())
                            .font(TVFont.mono(15, weight: .semibold))
                            .foregroundStyle(TVColor.text)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .background(Color.white.opacity(0.08), in: Capsule())
                }
            }

            // Row 2: Pause & Edit Studio + Quick Audio Modes + Layout / Chat / Streams / Live / Exit
            HStack(spacing: 12) {
                dockButton(
                    id: .pauseStudio,
                    title: "Pause & Edit",
                    symbol: "pause.fill",
                    active: false,
                    accent: TVColor.warning
                ) {
                    host.setPaused(true)
                }

                dockDivider

                if streamCount >= 2 {
                    dockButton(
                        id: .audioFocus,
                        title: "Follow Focus",
                        symbol: "scope",
                        active: !host.isMuted && host.isFollowFocusAudio
                    ) {
                        host.setAudioFollowFocus()
                        bumpHUDTimer()
                    }

                    dockButton(
                        id: .audioMixAll,
                        title: streamCount == 2 ? "50 / 50 Mix" : "Mix All",
                        symbol: "speaker.wave.3.fill",
                        active: !host.isMuted && host.isMixAllActive,
                        accent: TVColor.success
                    ) {
                        host.setAudioMixAll()
                        bumpHUDTimer()
                    }
                }

                dockButton(
                    id: .audioMute,
                    title: host.isMuted ? "Unmute" : "Mute",
                    symbol: host.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill",
                    active: host.isMuted,
                    accent: TVColor.warning
                ) {
                    host.toggleMute()
                    bumpHUDTimer()
                }

                dockDivider

                if streamCount >= 2 {
                    dockButton(
                        id: .layout,
                        title: host.layoutMode.label(streamCount: streamCount),
                        symbol: host.layoutMode.symbol
                    ) {
                        host.toggleLayoutMode()
                        bumpHUDTimer()
                    }
                }

                dockButton(
                    id: .chatToggle,
                    title: showChat ? "Hide Chat" : "Show Chat",
                    symbol: showChat ? "bubble.left.and.bubble.right.fill" : "bubble.left.and.bubble.right",
                    active: showChat
                ) {
                    showChat.toggle()
                    bumpHUDTimer()
                }

                if streamCount >= 2 && showChat {
                    dockButton(
                        id: .chatFilter,
                        title: "Chat: \(currentChatFilterLabel)",
                        symbol: "line.3.horizontal.decrease.circle"
                    ) {
                        cycleChatFilter()
                        bumpHUDTimer()
                    }
                }

                dockButton(
                    id: .addStream,
                    title: streamCount < TVStreamHost.maxStreams ? "Streams (\(streamCount)/4)" : "Manage (4/4)",
                    symbol: "plus.rectangle.on.rectangle"
                ) {
                    hudHideTask?.cancel()
                    showAddSheet = true
                }

                if let onOpenChatEmotes {
                    dockButton(
                        id: .sevenTvEmotes,
                        title: "7TV",
                        symbol: "face.smiling"
                    ) {
                        hudHideTask?.cancel()
                        onOpenChatEmotes()
                    }
                }

                dockButton(id: .live, title: "Live", symbol: "bolt.fill") {
                    host.jumpAllToLive()
                    bumpHUDTimer()
                }

                Spacer(minLength: 8)

                dockButton(id: .exit, title: "Lobby", symbol: "xmark") {
                    host.stopAll()
                    onClose()
                }
            }
        }
        .padding(.horizontal, 30)
        .padding(.vertical, 22)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 28, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 28, style: .continuous)
                .strokeBorder(Color.white.opacity(0.14), lineWidth: 1)
        )
        .padding(.horizontal, 40)
        .padding(.bottom, 32)
        .onAppear {
            focusedControl = defaultFocusControl
        }
        .onChange(of: focusedControl) { _, _ in
            if !host.isPaused {
                bumpHUDTimer()
            }
        }
    }

    private func streamAudioCluster(for slot: TwitchStreamSlot) -> some View {
        let ch = host.channel(for: slot) ?? ""
        let name = store.displayName(for: ch)
        let accent = TVColor.slotAccent(slot)
        let isSpotlight = slot == host.spotlightSlot
        let isAudible = host.isSlotAudible(slot)
        let isSolo = host.isSlotSolo(slot)

        return HStack(spacing: 6) {
            Button {
                host.focus(slot)
                bumpHUDTimer()
            } label: {
                HStack(spacing: 8) {
                    Circle()
                        .fill(isSpotlight ? Color.black.opacity(0.7) : accent)
                        .frame(width: 9, height: 9)
                    Text(name)
                        .font(TVFont.mono(17, weight: .semibold))
                        .lineLimit(1)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
            }
            .buttonStyle(TVDockPillButtonStyle(active: isSpotlight, accent: accent))
            .focusEffectDisabled()
            .focused($focusedControl, equals: .slotFocus(slot))

            if streamCount >= 2 {
                Button {
                    host.toggleSlotAudio(slot)
                    bumpHUDTimer()
                } label: {
                    Image(systemName: isAudible ? "speaker.wave.2.fill" : "speaker.slash.fill")
                        .font(.system(size: 16, weight: .semibold))
                        .frame(width: 44, height: 42)
                }
                .buttonStyle(TVDockPillButtonStyle(active: isAudible, accent: accent))
                .focusEffectDisabled()
                .focused($focusedControl, equals: .slotAudio(slot))
                .accessibilityLabel(isAudible ? "Mute \(name)" : "Unmute \(name)")

                Button {
                    host.soloSlot(slot)
                    bumpHUDTimer()
                } label: {
                    HStack(spacing: 4) {
                        if isSolo {
                            Image(systemName: "pin.fill")
                                .font(.system(size: 12, weight: .bold))
                        }
                        Text("Solo")
                            .font(TVFont.mono(15, weight: .semibold))
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                }
                .buttonStyle(TVDockPillButtonStyle(active: isSolo, accent: accent))
                .focusEffectDisabled()
                .focused($focusedControl, equals: .slotSolo(slot))
                .accessibilityLabel(isSolo ? "Release solo on \(name)" : "Solo \(name) audio")
            }
        }
        .padding(4)
        .background(Color.white.opacity(0.06), in: Capsule())
    }

    private func dockButton(
        id: ControlID,
        title: String,
        symbol: String,
        active: Bool = false,
        accent: Color = TVColor.focus,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: symbol)
                    .font(.system(size: 16, weight: .semibold))
                Text(title)
                    .font(TVFont.mono(16, weight: .medium))
                    .lineLimit(1)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 11)
        }
        .buttonStyle(TVDockPillButtonStyle(active: active, accent: accent))
        .focusEffectDisabled()
        .focused($focusedControl, equals: id)
    }

    private var currentChatFilterLabel: String {
        switch store.combinedChat.filter {
        case .all:
            return "Merged"
        case .channel(let ch):
            return store.displayName(for: ch)
        }
    }

    private func cycleChatFilter() {
        let channels = host.activeChannels
        guard channels.count >= 2 else { return }
        let next: TVHandoffChatFilter
        switch store.combinedChat.filter {
        case .all:
            next = .channel(channels[0])
        case .channel(let current):
            if let idx = channels.firstIndex(of: current), idx + 1 < channels.count {
                next = .channel(channels[idx + 1])
            } else {
                next = .all
            }
        }
        host.setChatFilter(next, store: store)
    }

    private func revealHUD() {
        guard !host.isPaused else { return }
        showHUD = true
        focusedControl = defaultFocusControl
        bumpHUDTimer()
    }

    private func hideHUD() {
        hudHideTask?.cancel()
        showHUD = false
        focusedControl = nil
    }

    private func bumpHUDTimer() {
        hudHideTask?.cancel()
        guard !host.isPaused else { return }
        hudHideTask = Task {
            try? await Task.sleep(for: .seconds(8))
            guard !Task.isCancelled, !showAddSheet, !host.isPaused else { return }
            showHUD = false
            focusedControl = nil
        }
    }
}

// MARK: - Custom tvOS Dock Pill ButtonStyle (crisp focus ring, zero system white-box artifact)

private struct TVDockPillButtonStyle: ButtonStyle {
    var active: Bool = false
    var accent: Color = TVColor.focus

    @Environment(\.isFocused) private var isFocused

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(isFocused ? .black : (active ? .black : TVColor.text))
            .background(
                Capsule()
                    .fill(isFocused ? Color.white : (active ? accent : Color.white.opacity(0.14)))
            )
            .overlay(
                Capsule()
                    .strokeBorder(
                        isFocused ? accent : (active ? accent.opacity(0.85) : Color.white.opacity(0.12)),
                        lineWidth: isFocused ? 3 : 1
                    )
            )
            .scaleEffect(configuration.isPressed ? 0.96 : (isFocused ? 1.07 : 1.0))
            .shadow(color: isFocused ? accent.opacity(0.45) : .clear, radius: 14, y: 6)
            .animation(.easeOut(duration: 0.14), value: isFocused)
            .animation(.easeOut(duration: 0.10), value: configuration.isPressed)
    }
}

// MARK: - Zero-Visual-Chrome Siri Remote Press Catcher

/// Transparent, focus-effect-free UIKit press catcher for tvOS theater mode.
/// While `isCapturing` is true (HUD and sheets hidden), installs `UITapGestureRecognizer` / `UISwipeGestureRecognizer`
/// on the hosting view controller's view so pressing Select or Up/Down on the Siri Remote reveals the control dock
/// without EVER rendering a white focus rectangle over the video stage or merged chat.
private struct TVRemotePressCatcher: UIViewRepresentable {
    let isCapturing: Bool
    let onRevealHUD: () -> Void

    func makeUIView(context: Context) -> CatcherView {
        let view = CatcherView()
        view.onRevealHUD = onRevealHUD
        view.isCapturing = isCapturing
        return view
    }

    func updateUIView(_ uiView: CatcherView, context: Context) {
        uiView.onRevealHUD = onRevealHUD
        uiView.isCapturing = isCapturing
    }

    static func dismantleUIView(_ uiView: CatcherView, coordinator: ()) {
        uiView.teardownRecognizers()
    }

    final class CatcherView: UIView, UIGestureRecognizerDelegate {
        var onRevealHUD: (() -> Void)?
        var isCapturing: Bool = false {
            didSet {
                updateRecognizersEnabled()
                if isCapturing != oldValue, isCapturing, window != nil {
                    setNeedsFocusUpdate()
                    updateFocusIfNeeded()
                }
            }
        }

        private weak var attachedHostView: UIView?
        private var installedRecognizers: [UIGestureRecognizer] = []

        override var canBecomeFocused: Bool { isCapturing }

        override init(frame: CGRect) {
            super.init(frame: frame)
            backgroundColor = .clear
            isOpaque = false
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        override func willMove(toWindow newWindow: UIWindow?) {
            super.willMove(toWindow: newWindow)
            if newWindow == nil {
                teardownRecognizers()
            }
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window != nil else { return }
            installRecognizersIfNeeded()
            updateRecognizersEnabled()
            if isCapturing {
                setNeedsFocusUpdate()
                updateFocusIfNeeded()
            }
        }

        private var hostViewForRecognizers: UIView? {
            var responder: UIResponder? = next
            while let current = responder {
                if let vc = current as? UIViewController {
                    return vc.view
                }
                responder = current.next
            }
            return window
        }

        private func installRecognizersIfNeeded() {
            guard let target = hostViewForRecognizers else { return }
            if attachedHostView === target && !installedRecognizers.isEmpty { return }
            teardownRecognizers()

            let selectTap = UITapGestureRecognizer(target: self, action: #selector(handleRevealPress))
            selectTap.allowedPressTypes = [NSNumber(value: UIPress.PressType.select.rawValue)]
            selectTap.cancelsTouchesInView = false
            selectTap.delegate = self

            let arrowTap = UITapGestureRecognizer(target: self, action: #selector(handleRevealPress))
            arrowTap.allowedPressTypes = [
                NSNumber(value: UIPress.PressType.upArrow.rawValue),
                NSNumber(value: UIPress.PressType.downArrow.rawValue),
            ]
            arrowTap.cancelsTouchesInView = false
            arrowTap.delegate = self

            let swipeUp = UISwipeGestureRecognizer(target: self, action: #selector(handleRevealPress))
            swipeUp.direction = .up
            swipeUp.cancelsTouchesInView = false
            swipeUp.delegate = self

            let swipeDown = UISwipeGestureRecognizer(target: self, action: #selector(handleRevealPress))
            swipeDown.direction = .down
            swipeDown.cancelsTouchesInView = false
            swipeDown.delegate = self

            let recognizers: [UIGestureRecognizer] = [selectTap, arrowTap, swipeUp, swipeDown]
            for recognizer in recognizers {
                recognizer.isEnabled = isCapturing
                target.addGestureRecognizer(recognizer)
            }
            attachedHostView = target
            installedRecognizers = recognizers
        }

        private func updateRecognizersEnabled() {
            for recognizer in installedRecognizers {
                recognizer.isEnabled = isCapturing
            }
        }

        func teardownRecognizers() {
            if let host = attachedHostView {
                for recognizer in installedRecognizers {
                    host.removeGestureRecognizer(recognizer)
                }
            }
            installedRecognizers.removeAll()
            attachedHostView = nil
        }

        @objc private func handleRevealPress() {
            guard isCapturing else { return }
            onRevealHUD?()
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            true
        }
    }
}

// MARK: - Manage / Add Stream Sheet (up to 4 simultaneous streams)

private struct TVAddStreamSheet: View {
    let store: TwitchStore
    let activeChannels: [String]
    let onPick: (String) -> Void
    let onRemove: (String) -> Void
    let onDismiss: () -> Void

    @State private var manualInput = ""

    private var canAddMore: Bool { activeChannels.count < TVStreamHost.maxStreams }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 36) {
                    // Currently active streams (tap to remove)
                    VStack(alignment: .leading, spacing: 16) {
                        Text("ACTIVE STREAMS (\(activeChannels.count) / \(TVStreamHost.maxStreams))")
                            .font(TVFont.mono(22, weight: .semibold))
                            .foregroundStyle(TVColor.caption)
                        HStack(spacing: 18) {
                            ForEach(Array(activeChannels.enumerated()), id: \.element) { idx, ch in
                                let slot = TwitchStreamSlot(rawValue: idx) ?? .d
                                let accent = TVColor.slotAccent(slot)
                                Button {
                                    onRemove(ch)
                                } label: {
                                    HStack(spacing: 10) {
                                        Circle().fill(accent).frame(width: 10, height: 10)
                                        Text(store.displayName(for: ch))
                                            .font(TVFont.mono(20, weight: .semibold))
                                        Image(systemName: "xmark.circle.fill")
                                            .foregroundStyle(TVColor.caption)
                                    }
                                    .padding(.horizontal, 22)
                                    .padding(.vertical, 14)
                                }
                                .buttonStyle(TVDockPillButtonStyle(active: false, accent: accent))
                                .focusEffectDisabled()
                            }
                        }
                    }

                    if canAddMore {
                        // Manual channel entry
                        VStack(alignment: .leading, spacing: 14) {
                            Text("ADD BY NAME OR URL (TWITCH, kick:slug, yt:@handle)")
                                .font(TVFont.mono(20, weight: .semibold))
                                .foregroundStyle(TVColor.caption)
                            HStack(spacing: 18) {
                                TextField("channel name…", text: $manualInput)
                                    .font(TVFont.mono(24))
                                    .frame(maxWidth: 520)
                                Button("Add Stream") {
                                    let trimmed = manualInput.trimmingCharacters(in: .whitespacesAndNewlines)
                                    if let addr = StreamAddress.parse(trimmed) {
                                        onPick(addr.canonicalKey)
                                        manualInput = ""
                                    }
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(TVColor.focus)
                                .disabled(StreamAddress.parse(manualInput) == nil)
                            }
                        }

                        // Followed live channels not already playing
                        let available = store.following.filter {
                            !activeChannels.contains(StreamAddress.canonicalKey(for: $0.login))
                        }
                        if !available.isEmpty {
                            VStack(alignment: .leading, spacing: 16) {
                                Text("LIVE FOLLOWING")
                                    .font(TVFont.mono(22, weight: .semibold))
                                    .foregroundStyle(TVColor.caption)
                                LazyVGrid(
                                    columns: [GridItem(.adaptive(minimum: 340, maximum: 420), spacing: 28)],
                                    spacing: 28
                                ) {
                                    ForEach(available) { stream in
                                        Button {
                                            onPick(stream.login)
                                        } label: {
                                            VStack(alignment: .leading, spacing: 10) {
                                                TVRemoteImage(url: stream.thumbnail, maxPixel: 480)
                                                    .aspectRatio(16 / 9, contentMode: .fill)
                                                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                                                Text(stream.displayName)
                                                    .font(TVFont.mono(21, weight: .semibold))
                                                    .foregroundStyle(TVColor.text)
                                                    .lineLimit(1)
                                                Text("\(stream.game) · \(TVFormat.viewers(stream.viewers))")
                                                    .font(TVFont.mono(17))
                                                    .foregroundStyle(TVColor.caption)
                                                    .lineLimit(1)
                                            }
                                            .padding(14)
                                            .background(TVColor.surface, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                                        }
                                        .buttonStyle(.card)
                                    }
                                }
                            }
                        }
                    }
                }
                .padding(50)
            }
            .background(TVColor.bg.ignoresSafeArea())
            .navigationTitle("Manage Multi-Stream")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done", systemImage: "xmark") { onDismiss() }
                }
            }
        }
    }
}
