import CobaltKit
import SwiftUI

// The phone / Mac side of watching on a TV (APP-API-CONTRACT 70.5 + Apple TV native multi-stream handoff):
// - `TwitchTVCard` (iOS only): stands in for the player while Screen Mirroring's TV window is active.
// - `TwitchTVSheet` (iOS + macOS): "Put on TV" sheet featuring live Apple TV online presence & 1-tap
//   multi-stream handoff (1–4 streams + merged chat, instant over Bonjour LAN or queued via server when closed),
//   plus iOS single-stream Screen Mirroring ("tv mode") and Video-Only AirPlay below.

#if os(iOS)
/// In place of the player while capystore's window is on the TV: what's on, how far behind live, and the few controls that
/// matter from the couch.
struct TwitchTVCard: View {
    let model: AppModel
    var compact = false

    private var tv: TwitchTV { .shared }
    private var host: TwitchPlayerHost { .shared }
    private var store: TwitchStore { model.twitch }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                still
                    .frame(width: compact ? 112 : 176)
                VStack(alignment: .leading, spacing: 4) {
                    Label(Copy.Twitch.onTV, systemImage: Symbol.Twitch.tv)
                        .font(Font.cobalt(12, .semibold))
                        .foregroundStyle(TwitchTVPalette.tv)
                    Text(store.channelInfo?.displayName ?? store.channel ?? "")
                        .font(Font.cobalt(compact ? 14 : 16, .semibold))
                        .foregroundStyle(CobaltColor.text)
                        .lineLimit(1)
                    if let s = store.stream {
                        Text(s.title)
                            .font(Font.cobalt(12.5))
                            .foregroundStyle(CobaltColor.caption)
                            .lineLimit(compact ? 1 : 2)
                    }
                    TwitchDelayBadge(host: host)
                }
                Spacer(minLength: 0)
            }
            HStack(spacing: 6) {
                control(tv.dimmed ? Copy.Twitch.undim : Copy.Twitch.dim,
                        icon: tv.dimmed ? Symbol.Twitch.undim : Symbol.Twitch.dim, on: tv.dimmed) { tv.toggleDim() }
                control(Copy.Twitch.toLive, icon: Symbol.Twitch.jumpToLive, on: false) { host.jumpToLive() }
                    .disabled(host.delay == nil || host.isCatchingUp)
                control(Copy.Twitch.chatOnTV, icon: Symbol.Twitch.chatOnTV, on: tv.chatOnTV) { tv.chatOnTV.toggle() }
                control(Copy.Twitch.mirrorInstead, icon: Symbol.Twitch.mirror, on: false) { tv.wanted = false }
            }
        }
        .padding(10)
        .background(CobaltColor.surface, in: RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(TwitchTVPalette.tv.opacity(0.35)))
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
    }

    /// Twitch's preview still for the channel (refreshed by Twitch every few minutes): not the stream itself, which plays
    /// once, on the TV.
    private var still: some View {
        ZStack {
            Rectangle().fill(CobaltColor.frameBase)
            if let url = store.stream?.thumbnail { StillImage(url: url) }
            Image(systemName: Symbol.Twitch.tv)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.white)
                .padding(6)
                .background(.black.opacity(0.5), in: Circle())
        }
        .aspectRatio(16 / 9, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .mediaMask()
    }

    private func control(_ title: String, icon: String, on: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 3) {
                Image(systemName: icon).font(.system(size: 15, weight: .semibold))
                Text(title).font(Font.cobalt(11, .medium)).lineLimit(1).minimumScaleFactor(0.8)
            }
            .frame(maxWidth: .infinity, minHeight: Metrics.hit)
            .foregroundStyle(on ? TwitchTVPalette.onTV : CobaltColor.text)
            .background(on ? TwitchTVPalette.tv : CobaltColor.elevated, in: RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}
#endif

/// "Put on TV" sheet (iOS + macOS): native Apple TV handoff for 1–4 streams + merged chat, plus
/// single-stream Screen Mirroring and AirPlay on iOS.
struct TwitchTVSheet: View {
    let context: TwitchTVHandoffContext

    @Environment(\.dismiss) private var dismiss
    @State private var remoteTab: RemoteSection = .watch
    private var handoff: TwitchTVHandoff { .shared }
    #if os(iOS)
    @Bindable private var tv = TwitchTV.shared
    #endif

    private enum RemoteSection: String, CaseIterable {
        case watch = "Watch"
        case wallpaper = "Wallpaper"
    }

    private var isMultiStream: Bool { context.channels.count >= 2 }

    private var activeRemoteStatus: TVPresenceStatus? {
        guard handoff.hasOnlineTV,
              let status = handoff.remoteStatus,
              status.mode == .watching,
              !status.channels.isEmpty
        else { return nil }
        return status
    }

    private var activeWallpaperState: TVWallpaperRemoteState? {
        guard handoff.hasOnlineTV else { return nil }
        return handoff.remoteStatus?.wallpaper ?? TVWallpaperRemoteState()
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if handoff.hasOnlineTV, context.appModel != nil {
                        Picker("Apple TV Mode", selection: $remoteTab) {
                            Text("Watch & Handoff").tag(RemoteSection.watch)
                            Text("Wallpaper Remote").tag(RemoteSection.wallpaper)
                        }
                        .pickerStyle(.segmented)
                    }

                    if remoteTab == .wallpaper,
                       let appModel = context.appModel,
                       let wpState = activeWallpaperState {
                        TwitchTVWallpaperRemoteView(
                            appModel: appModel,
                            deviceName: handoff.preferredPeer?.deviceName ?? handoff.remoteStatus?.deviceName ?? "Apple TV",
                            state: wpState,
                            onAction: { action in
                                handoff.sendControl(.wallpaper(action))
                            }
                        )
                    } else {
                        if let liveStatus = activeRemoteStatus {
                            liveRemoteCard(status: liveStatus)
                        }

                        appleTVCard

                        #if os(iOS)
                        if !isMultiStream {
                            tvMode
                            videoOnly
                        } else {
                            Text(Copy.Twitch.appleTVMultiNotice)
                                .font(Font.cobalt(12))
                                .foregroundStyle(CobaltColor.caption)
                                .fixedSize(horizontal: false, vertical: true)
                                .padding(.horizontal, 4)
                        }
                        #endif
                    }
                }
                .padding(16)
            }
            .background(CobaltColor.bg)
            .navigationTitle(Copy.Twitch.putOnTV)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                CobaltBackToolbarItem(title: Copy.Twitch.close, cancels: true) {
                    dismiss()
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 420, idealWidth: 460, minHeight: 380, idealHeight: 540)
        #endif
        .onAppear {
            handoff.beginObserving()
            handoff.resetStatus()
            if let id = handoff.preferredPeer?.id {
                handoff.beginRemoteSync(peerID: id)
            }
        }
        .onChange(of: handoff.preferredPeer?.id) { _, nextID in
            if let nextID {
                handoff.beginRemoteSync(peerID: nextID)
            } else {
                handoff.endRemoteSync()
            }
        }
        .onDisappear {
            handoff.endRemoteSync()
            handoff.endObserving()
        }
        #if os(iOS)
        // tv mode took over: nothing left to choose here
        .onChange(of: tv.onTV) { _, on in if on { dismiss() } }
        #endif
    }

    // MARK: - Live Bidirectional Apple TV Remote Control

    private func liveRemoteCard(status: TVPresenceStatus) -> some View {
        let count = status.channels.count
        let accent: Color = status.isPaused ? TwitchTVPalette.paused : TwitchTVPalette.online

        return option(selected: true, accent: accent) {
            // Header
            HStack(spacing: 8) {
                Label("Now Playing on \(status.deviceName)", systemImage: Symbol.Twitch.appleTV)
                    .font(Font.cobalt(15, .semibold))
                    .foregroundStyle(CobaltColor.text)
                    .lineLimit(1)
                Spacer(minLength: 6)
                HStack(spacing: 5) {
                    Circle()
                        .fill(accent)
                        .frame(width: 7, height: 7)
                    Text(status.isPaused ? "Paused on TV" : "Live")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(accent)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(accent.opacity(0.16), in: Capsule())
            }

            // Transport row: Pause & Edit / Resume Live + Jump to Live + Stop TV
            HStack(spacing: 8) {
                Button {
                    handoff.sendControl(.setPaused(!status.isPaused))
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: status.isPaused ? "play.fill" : "pause.fill")
                            .font(.system(size: 13, weight: .bold))
                        Text(status.isPaused ? "Resume Live" : "Pause & Edit")
                            .font(Font.cobalt(13, .semibold))
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, minHeight: 38)
                    .foregroundStyle(status.isPaused ? TwitchTVPalette.onTV : CobaltColor.text)
                    .background(
                        status.isPaused ? TwitchTVPalette.online : TwitchTVPalette.paused.opacity(0.22),
                        in: RoundedRectangle(cornerRadius: 11)
                    )
                    .overlay {
                        if !status.isPaused {
                            RoundedRectangle(cornerRadius: 11)
                                .strokeBorder(TwitchTVPalette.paused.opacity(0.55), lineWidth: 1)
                        }
                    }
                }
                .buttonStyle(.plain)

                remoteCompactButton(
                    title: "Live",
                    symbol: "bolt.fill",
                    active: false,
                    accent: TwitchTVPalette.tv
                ) {
                    handoff.sendControl(.jumpToLive)
                }

                remoteCompactButton(
                    title: "Stop TV",
                    symbol: "stop.fill",
                    active: false,
                    accent: CobaltColor.errorText
                ) {
                    handoff.sendControl(.stopAll)
                }
            }

            // All 5 Layout Mixes (2+ streams)
            if count >= 2 {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Layout")
                        .font(Font.cobalt(11.5, .semibold))
                        .foregroundStyle(CobaltColor.caption)

                    ScrollView(.horizontal) {
                        HStack(spacing: 6) {
                            ForEach(TVHandoffLayoutMode.allCases, id: \.self) { mode in
                                let selected = status.layoutMode == mode
                                Button {
                                    handoff.sendControl(.setLayout(mode))
                                } label: {
                                    HStack(spacing: 5) {
                                        Image(systemName: mode.symbolName)
                                            .font(.system(size: 11.5, weight: .semibold))
                                        Text(mode.label(forStreamCount: count))
                                            .font(Font.cobalt(11.5, .semibold))
                                            .lineLimit(1)
                                    }
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 7)
                                    .foregroundStyle(selected ? TwitchTVPalette.onTV : CobaltColor.text)
                                    .background(
                                        selected ? TwitchTVPalette.tv : CobaltColor.elevated,
                                        in: Capsule()
                                    )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    .scrollIndicators(.hidden)
                }
            }

            // Audio Mix Presets (Follow Focus, 50/50 Mix / Mix All, 75/25, Mute)
            VStack(alignment: .leading, spacing: 6) {
                Text("Audio Mix")
                    .font(Font.cobalt(11.5, .semibold))
                    .foregroundStyle(CobaltColor.caption)

                ScrollView(.horizontal) {
                    HStack(spacing: 6) {
                        if count >= 2 {
                            remotePresetPill(
                                title: "Follow Focus",
                                symbol: "scope",
                                active: !status.isMuted && status.audioMode == .followFocus,
                                accent: TwitchTVPalette.tv
                            ) {
                                handoff.sendControl(.setAudioFollowFocus)
                            }

                            remotePresetPill(
                                title: count == 2 ? "50 / 50 Mix" : "Mix All",
                                symbol: "speaker.wave.3.fill",
                                active: !status.isMuted && status.audioMode == .mixAll,
                                accent: TwitchTVPalette.online
                            ) {
                                handoff.sendControl(.setAudioMixAll)
                            }

                            remotePresetPill(
                                title: "75 / 25",
                                symbol: "slider.horizontal.3",
                                active: isRemote7525(status),
                                accent: TwitchTVPalette.tv
                            ) {
                                handoff.applyRemote7525Preset()
                            }
                        }

                        remotePresetPill(
                            title: status.isMuted ? "Unmute" : "Mute",
                            symbol: status.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill",
                            active: status.isMuted,
                            accent: TwitchTVPalette.paused
                        ) {
                            handoff.sendControl(.setMuted(!status.isMuted))
                        }
                    }
                }
                .scrollIndicators(.hidden)
            }

            // Per-Stream Granular Mixer Rows (works for 1, 2, 3, or 4 streams!)
            VStack(spacing: 8) {
                ForEach(Array(status.channels.enumerated()), id: \.element) { idx, ch in
                    remoteStreamRow(
                        channel: ch,
                        slot: TwitchStreamSlot(rawValue: idx) ?? .d,
                        status: status
                    )
                }
            }

            // Chat Controls on TV
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    remotePresetPill(
                        title: status.showChat ? "Chat On TV" : "Chat Hidden",
                        symbol: status.showChat ? "bubble.left.and.bubble.right.fill" : "bubble.left.and.bubble.right",
                        active: status.showChat,
                        accent: TwitchTVPalette.tv
                    ) {
                        handoff.sendControl(.setShowChat(!status.showChat))
                    }
                    Spacer(minLength: 0)
                }

                if status.showChat && count >= 2 {
                    ScrollView(.horizontal) {
                        HStack(spacing: 6) {
                            remoteFilterChip(
                                title: "All Chat",
                                selected: status.chatFilter == .all
                            ) {
                                handoff.sendControl(.setChatFilter(.all))
                            }

                            ForEach(status.channels, id: \.self) { ch in
                                remoteFilterChip(
                                    title: context.displayName(for: ch),
                                    selected: status.chatFilter == .channel(ch)
                                ) {
                                    handoff.sendControl(.setChatFilter(.channel(ch)))
                                }
                            }
                        }
                    }
                    .scrollIndicators(.hidden)
                }
            }

            if let err = handoff.lastControlError, !err.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: Symbol.Twitch.warn)
                        .foregroundStyle(CobaltColor.errorText)
                    Text(err)
                        .font(Font.cobalt(11.5))
                        .foregroundStyle(CobaltColor.errorText)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(CobaltColor.errorText.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
            }
        }
    }

    private func remoteStreamRow(
        channel: String,
        slot: TwitchStreamSlot,
        status: TVPresenceStatus
    ) -> some View {
        let count = status.channels.count
        let slotColor = Self.slotColor(slot)
        let isFocused = status.focusedChannel == channel
        let isSolo = !status.isMuted && status.soloChannel == channel
        let volume = remoteVolume(for: channel, in: status)
        let isAudible = !status.isMuted && (volume > 0.01 || status.audibleChannels.contains(channel))
        let pct = Int((volume * 100).rounded())

        return VStack(spacing: 7) {
            HStack(spacing: 8) {
                // Tap channel label to focus/spotlight on TV
                Button {
                    handoff.sendControl(.focusChannel(channel))
                } label: {
                    HStack(spacing: 7) {
                        Text(slot.label)
                            .font(Font.cobalt(10.5, .semibold))
                            .foregroundStyle(.black)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(slotColor, in: Capsule())

                        Text(context.displayName(for: channel))
                            .font(Font.cobalt(13, .semibold))
                            .foregroundStyle(CobaltColor.text)
                            .lineLimit(1)

                        if isFocused && count >= 2 {
                            Text("Focus")
                                .font(Font.cobalt(10, .semibold))
                                .foregroundStyle(slotColor)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(slotColor.opacity(0.16), in: Capsule())
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                // Audio Toggle
                Button {
                    handoff.sendControl(.toggleChannelAudio(channel))
                } label: {
                    Image(systemName: isAudible ? "speaker.wave.2.fill" : "speaker.slash.fill")
                        .font(.system(size: 12.5, weight: .semibold))
                        .frame(width: 30, height: 30)
                        .foregroundStyle(isAudible ? .black : CobaltColor.caption)
                        .background(isAudible ? slotColor : CobaltColor.surface, in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isAudible ? "Mute \(context.displayName(for: channel))" : "Unmute \(context.displayName(for: channel))")

                // Solo (2+ streams)
                if count >= 2 {
                    Button {
                        handoff.sendControl(.soloChannel(channel))
                    } label: {
                        Image(systemName: isSolo ? "pin.fill" : "pin")
                            .font(.system(size: 11.5, weight: .semibold))
                            .frame(width: 30, height: 30)
                            .foregroundStyle(isSolo ? .black : CobaltColor.text)
                            .background(isSolo ? slotColor : CobaltColor.surface, in: Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(isSolo ? "Release solo" : "Solo \(context.displayName(for: channel))")

                    // Remove stream
                    Button {
                        handoff.sendControl(.removeChannel(channel))
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 11, weight: .bold))
                            .frame(width: 28, height: 28)
                            .foregroundStyle(CobaltColor.caption)
                            .background(CobaltColor.surface, in: Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Remove \(context.displayName(for: channel))")
                }
            }

            // Granular per-stream volume slider (always available, even for 2 streams!)
            HStack(spacing: 8) {
                Slider(
                    value: Binding(
                        get: { Double(volume) },
                        set: { newVal in
                            handoff.setRemoteChannelVolume(
                                channel: channel,
                                volume: Float(newVal),
                                immediate: false
                            )
                        }
                    ),
                    in: 0...1,
                    onEditingChanged: { editing in
                        if !editing {
                            let settled = remoteVolume(for: channel, in: handoff.remoteStatus ?? status)
                            handoff.setRemoteChannelVolume(
                                channel: channel,
                                volume: settled,
                                immediate: true
                            )
                        }
                    }
                )
                .tint(slotColor)

                Text(isSolo ? "SOLO" : "\(pct)%")
                    .font(Font.cobalt(11, .semibold))
                    .foregroundStyle(isAudible ? slotColor : CobaltColor.caption)
                    .frame(width: 38, alignment: .trailing)
                    .monospacedDigit()
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 9)
        .background(CobaltColor.elevated, in: RoundedRectangle(cornerRadius: 12))
        .overlay {
            if isFocused && count >= 2 {
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(slotColor.opacity(0.45), lineWidth: 1)
            }
        }
    }

    private func remoteVolume(for channel: String, in status: TVPresenceStatus) -> Float {
        if status.isMuted { return 0 }
        if let explicit = status.channelVolumes[channel] {
            return max(0, min(1, explicit))
        }
        return status.audibleChannels.contains(channel) ? 1.0 : 0.0
    }

    private func isRemote7525(_ status: TVPresenceStatus) -> Bool {
        guard !status.isMuted, status.channels.count >= 2 else { return false }
        let focus = status.focusedChannel ?? status.channels[0]
        guard remoteVolume(for: focus, in: status) >= 0.95 else { return false }
        let companions = status.channels.filter { $0 != focus }
        return !companions.isEmpty && companions.allSatisfy { abs(remoteVolume(for: $0, in: status) - 0.35) < 0.06 }
    }

    private func remoteCompactButton(
        title: String,
        symbol: String,
        active: Bool,
        accent: Color,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: symbol)
                    .font(.system(size: 12, weight: .semibold))
                Text(title)
                    .font(Font.cobalt(12, .semibold))
                    .lineLimit(1)
            }
            .padding(.horizontal, 12)
            .frame(minHeight: 38)
            .foregroundStyle(active ? TwitchTVPalette.onTV : accent)
            .background(
                active ? accent : CobaltColor.elevated,
                in: RoundedRectangle(cornerRadius: 11)
            )
        }
        .buttonStyle(.plain)
    }

    private func remotePresetPill(
        title: String,
        symbol: String,
        active: Bool,
        accent: Color,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: symbol)
                    .font(.system(size: 11.5, weight: .semibold))
                Text(title)
                    .font(Font.cobalt(11.5, .semibold))
                    .lineLimit(1)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .foregroundStyle(active ? TwitchTVPalette.onTV : CobaltColor.text)
            .background(active ? accent : CobaltColor.elevated, in: Capsule())
        }
        .buttonStyle(.plain)
    }

    private func remoteFilterChip(title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(Font.cobalt(11.5, .medium))
                .foregroundStyle(selected ? TwitchTVPalette.onTV : CobaltColor.text)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(selected ? TwitchTVPalette.tv : CobaltColor.elevated, in: Capsule())
        }
        .buttonStyle(.plain)
    }

    private static func slotColor(_ slot: TwitchStreamSlot) -> Color {
        let rgb = slot.darkRGB
        return Color(
            .sRGB,
            red: Double((rgb >> 16) & 0xff) / 255,
            green: Double((rgb >> 8) & 0xff) / 255,
            blue: Double(rgb & 0xff) / 255,
            opacity: 1
        )
    }

    // MARK: - Apple TV Multi-Stream Handoff Card

    private var appleTVCard: some View {
        let online = handoff.hasOnlineTV
        let highlighted = online || isMultiStream

        return option(selected: highlighted, accent: online ? TwitchTVPalette.online : TwitchTVPalette.tv) {
            HStack(spacing: 8) {
                Label(Copy.Twitch.appleTVTitle, systemImage: Symbol.Twitch.appleTV)
                    .font(Font.cobalt(15, .semibold))
                    .foregroundStyle(CobaltColor.text)
                Spacer()
                HStack(spacing: 5) {
                    Circle()
                        .fill(online ? TwitchTVPalette.online : CobaltColor.caption.opacity(0.45))
                        .frame(width: 7, height: 7)
                    Text(online ? Copy.Twitch.appleTVOnlineBadge : Copy.Twitch.appleTVOfflineBadge)
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(online ? TwitchTVPalette.online : CobaltColor.caption)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(
                    (online ? TwitchTVPalette.online : CobaltColor.caption).opacity(0.14),
                    in: Capsule()
                )
            }

            streamSummaryStrip

            if online {
                Text(Copy.Twitch.appleTVLiveBody)
                    .font(Font.cobalt(13))
                    .foregroundStyle(CobaltColor.caption)
                    .fixedSize(horizontal: false, vertical: true)

                VStack(spacing: 6) {
                    ForEach(handoff.peers) { peer in
                        peerRow(peer, selected: peer.id == handoff.preferredPeer?.id)
                    }
                }

                Button {
                    handoff.send(context: context, targetPeerID: handoff.preferredPeer?.id)
                } label: {
                    HStack(spacing: 8) {
                        if handoff.isSending {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: Symbol.Twitch.putOnTV)
                        }
                        Text(Copy.Twitch.appleTVSend(count: context.channels.count))
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.cobaltPrimary(fullWidth: true, compact: true))
                .disabled(handoff.isSending || context.channels.isEmpty)
                .accessibilityIdentifier("twitch.tv.handoff.send")
            } else {
                Text(context.canUseCloudFallback ? Copy.Twitch.appleTVOfflineHint : Copy.Twitch.appleTVOfflineSignedOut)
                    .font(Font.cobalt(13))
                    .foregroundStyle(CobaltColor.caption)
                    .fixedSize(horizontal: false, vertical: true)

                if context.canUseCloudFallback {
                    Button {
                        handoff.send(context: context, forceCloudQueue: true)
                    } label: {
                        HStack(spacing: 8) {
                            if handoff.isSending {
                                ProgressView().controlSize(.small)
                            } else {
                                Image(systemName: Symbol.Twitch.putOnTV)
                            }
                            Text(Copy.Twitch.appleTVQueue(count: context.channels.count))
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.cobaltPrimary(fullWidth: true, compact: true))
                    .disabled(handoff.isSending || context.channels.isEmpty)
                    .accessibilityIdentifier("twitch.tv.handoff.queue")
                }
            }

            deliveryStatusView
        }
    }

    private var streamSummaryStrip: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 6) {
                ForEach(context.channels, id: \.self) { ch in
                    let focused = ch == context.focusedChannel && context.channels.count >= 2
                    HStack(spacing: 5) {
                        if focused {
                            Image(systemName: "speaker.wave.2.fill")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(TwitchTVPalette.tv)
                        }
                        Text(context.displayName(for: ch))
                            .font(Font.cobalt(11.5, .medium))
                            .foregroundStyle(CobaltColor.text)
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(CobaltColor.elevated, in: Capsule())
                }

                if isMultiStream {
                    Text(context.layoutMode == .grid ? Copy.Twitch.gridLayout : Copy.Twitch.spotlightLayout)
                        .font(Font.cobalt(11))
                        .foregroundStyle(CobaltColor.caption)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(CobaltColor.elevated.opacity(0.6), in: Capsule())
                }
            }
        }
        .scrollIndicators(.hidden)
    }

    private func peerRow(_ peer: TVHandoffPeer, selected: Bool) -> some View {
        Button {
            handoff.selectPeer(peer.id)
        } label: {
            HStack(spacing: 10) {
                Circle()
                    .fill(TwitchTVPalette.online)
                    .frame(width: 8, height: 8)
                VStack(alignment: .leading, spacing: 2) {
                    Text(peer.deviceName)
                        .font(Font.cobalt(13.5, .semibold))
                        .foregroundStyle(CobaltColor.text)
                        .lineLimit(1)
                    Text(peer.modeSummary(displayName: context.displayName(for:)))
                        .font(Font.cobalt(12))
                        .foregroundStyle(CobaltColor.caption)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
                if handoff.peers.count > 1 && selected {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(TwitchTVPalette.online)
                }
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(CobaltColor.elevated, in: RoundedRectangle(cornerRadius: 12))
            .overlay {
                if selected && handoff.peers.count > 1 {
                    RoundedRectangle(cornerRadius: 12)
                        .strokeBorder(TwitchTVPalette.online.opacity(0.65), lineWidth: 1.5)
                }
            }
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private var deliveryStatusView: some View {
        switch handoff.phase {
        case .idle:
            EmptyView()
        case .sending(let name):
            HStack(spacing: 8) {
                ProgressView().controlSize(.small).tint(TwitchTVPalette.tv)
                Text(Copy.Twitch.appleTVSending(name))
                    .font(Font.cobalt(12.5))
                    .foregroundStyle(TwitchTVPalette.tv)
            }
        case .sentLAN(let name, let count, _):
            HStack(spacing: 8) {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(TwitchTVPalette.online)
                Text(Copy.Twitch.appleTVSent(name, count: count))
                    .font(Font.cobalt(12.5, .medium))
                    .foregroundStyle(CobaltColor.text)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                if let onChatOnlyLocal = context.onChatOnlyLocal {
                    Button {
                        onChatOnlyLocal()
                        dismiss()
                    } label: {
                        Label(Copy.Twitch.chatOnly, systemImage: Symbol.Twitch.chatOnly)
                            .font(Font.cobalt(12, .semibold))
                            .foregroundStyle(TwitchChatPalette.twitch)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("twitch.tv.sent.chatOnly")
                }
                if let onPauseLocal = context.onPauseLocal {
                    Button(Copy.Twitch.appleTVPauseHere) {
                        onPauseLocal()
                        dismiss()
                    }
                    .font(Font.cobalt(12, .semibold))
                    .foregroundStyle(TwitchTVPalette.tv)
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(TwitchTVPalette.online.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
        case .queuedCloud(let count, _):
            HStack(spacing: 8) {
                Image(systemName: "clock.badge.checkmark")
                    .foregroundStyle(TwitchTVPalette.tv)
                Text(Copy.Twitch.appleTVQueued(count: count))
                    .font(Font.cobalt(12.5, .medium))
                    .foregroundStyle(CobaltColor.text)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(TwitchTVPalette.tv.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
        case .failed(let msg):
            HStack(spacing: 8) {
                Image(systemName: Symbol.Twitch.warn)
                    .foregroundStyle(CobaltColor.errorText)
                Text(msg)
                    .font(Font.cobalt(12.5))
                    .foregroundStyle(CobaltColor.errorText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(CobaltColor.errorText.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
        }
    }

    // MARK: - iOS Single-Stream Fallback Options

    #if os(iOS)
    private var tvMode: some View {
        option(selected: !handoff.hasOnlineTV) {
            HStack {
                Label(Copy.Twitch.tvModeTitle, systemImage: Symbol.Twitch.tv)
                    .font(Font.cobalt(15, .semibold))
                    .foregroundStyle(CobaltColor.text)
                Spacer()
                Text(Copy.Twitch.tvModeBadge)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(TwitchTVPalette.tv)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(TwitchTVPalette.tv.opacity(0.12), in: Capsule())
            }
            Text(Copy.Twitch.tvModeBody)
                .font(Font.cobalt(13))
                .foregroundStyle(CobaltColor.caption)
                .fixedSize(horizontal: false, vertical: true)
            if tv.screenConnected, !tv.wanted {
                Button(Copy.Twitch.tvModeUse) { tv.wanted = true }
                    .buttonStyle(.cobaltPrimary(fullWidth: true, compact: true))
            } else {
                VStack(alignment: .leading, spacing: 7) {
                    ForEach(Array(Copy.Twitch.tvModeSteps.enumerated()), id: \.offset) { i, step in
                        HStack(spacing: 9) {
                            Text("\(i + 1)")
                                .font(Font.cobalt(11.5, .semibold))
                                .frame(width: 22, height: 22)
                                .background(CobaltColor.elevated, in: Circle())
                            Text(step).font(Font.cobalt(13))
                        }
                        .foregroundStyle(CobaltColor.text)
                    }
                }
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small).tint(TwitchTVPalette.tv)
                    Text(Copy.Twitch.tvModeWaiting)
                        .font(Font.cobalt(12.5))
                        .foregroundStyle(TwitchTVPalette.tv)
                }
            }
        }
    }

    private var videoOnly: some View {
        option(selected: false) {
            Label(Copy.Twitch.videoOnlyTitle, systemImage: Symbol.Twitch.airPlay)
                .font(Font.cobalt(15, .semibold))
                .foregroundStyle(CobaltColor.text)
            Text(Copy.Twitch.videoOnlyBody)
                .font(Font.cobalt(13))
                .foregroundStyle(CobaltColor.caption)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 10) {
                Menu {
                    Picker(Copy.Twitch.chatDelayTitle, selection: $tv.chatDelay) {
                        ForEach(TwitchTV.delayChoices, id: \.self) { s in
                            Text(Copy.Twitch.chatDelayChoice(s)).tag(s)
                        }
                    }
                } label: {
                    Label(Copy.Twitch.chatDelay(tv.chatDelay), systemImage: Symbol.Twitch.slow)
                        .font(Font.cobalt(12.5, .medium))
                        .padding(.horizontal, 12)
                        .frame(minHeight: 34)
                        .background(CobaltColor.elevated, in: Capsule())
                        .foregroundStyle(CobaltColor.text)
                }
                Spacer()
                TwitchAirPlayButton()
                    .frame(width: Metrics.hit, height: Metrics.hit)
                    .background(CobaltColor.elevated, in: Circle())
                    .accessibilityLabel(Copy.Twitch.pickTV)
            }
        }
    }
    #endif

    private func option<Content: View>(
        selected: Bool,
        accent: Color = TwitchTVPalette.tv,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 9) { content() }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(CobaltColor.surface, in: RoundedRectangle(cornerRadius: 18))
            .overlay {
                if selected { RoundedRectangle(cornerRadius: 18).strokeBorder(accent, lineWidth: 2) }
            }
    }
}

enum TwitchTVPalette {
    /// The cyan that means "going out to a TV" (the mockup's seam light).
    static let tv = Color(red: 0.16, green: 0.85, blue: 0.96)
    static let onTV = Color(red: 0, green: 0.07, blue: 0.09)
    /// Live online presence dot for Apple TV over Bonjour LAN.
    static let online = Color(red: 0.24, green: 0.84, blue: 0.48)
    /// Warm amber used for Pause Mode indicators on both Apple TV and iPhone/Mac Remote.
    static let paused = Color(red: 0.98, green: 0.72, blue: 0.22)
}

/// Standalone Apple TV Remote sheet (accessible even when no stream is open on iPhone/Mac) for live
/// Wallpaper layout/source/search control and Watch playback control over TV Link Protocol v2.
struct TwitchTVRemoteSheet: View {
    let appModel: AppModel
    var onOpenChatOnly: (([String]) -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    private var handoff: TwitchTVHandoff { .shared }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if !handoff.hasOnlineTV {
                        VStack(spacing: 12) {
                            Image(systemName: "appletv.fill")
                                .font(.system(size: 36, weight: .medium))
                                .foregroundStyle(CobaltColor.caption)
                            Text("Searching for Apple TV on Wi-Fi…")
                                .font(Font.cobalt(15, .semibold))
                                .foregroundStyle(CobaltColor.text)
                            Text("Open Capystore on your Apple TV on the same Wi-Fi network to control Wallpaper layouts, search, and live multi-streams directly over LAN.")
                                .font(Font.cobalt(13))
                                .foregroundStyle(CobaltColor.caption)
                                .multilineTextAlignment(.center)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(24)
                        .background(CobaltColor.surface, in: RoundedRectangle(cornerRadius: 18))
                    } else {
                        if handoff.peers.count > 1 {
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 8) {
                                    ForEach(handoff.peers) { peer in
                                        let selected = peer.id == handoff.preferredPeer?.id
                                        Button {
                                            handoff.selectPeer(peer.id)
                                        } label: {
                                            HStack(spacing: 6) {
                                                Circle()
                                                    .fill(TwitchTVPalette.online)
                                                    .frame(width: 7, height: 7)
                                                Text(peer.deviceName)
                                                    .font(Font.cobalt(12.5, .semibold))
                                            }
                                            .foregroundStyle(selected ? TwitchTVPalette.onTV : CobaltColor.text)
                                            .padding(.horizontal, 12)
                                            .frame(minHeight: 34)
                                            .background(selected ? TwitchTVPalette.tv : CobaltColor.elevated, in: Capsule())
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                            }
                        }

                        if let status = handoff.remoteStatus, status.mode == .watching, !status.channels.isEmpty {
                            VStack(alignment: .leading, spacing: 10) {
                                HStack {
                                    Label(status.modeSummary(), systemImage: "play.tv.fill")
                                        .font(Font.cobalt(14, .semibold))
                                        .foregroundStyle(CobaltColor.text)
                                    Spacer()
                                    Button {
                                        handoff.sendControl(.switchMode(.wallpaper))
                                    } label: {
                                        Label("Wallpaper", systemImage: "photo.on.rectangle.angled")
                                            .font(Font.cobalt(12, .semibold))
                                            .foregroundStyle(TwitchTVPalette.tv)
                                            .padding(.horizontal, 10)
                                            .frame(minHeight: 30)
                                            .background(TwitchTVPalette.tv.opacity(0.14), in: Capsule())
                                    }
                                    .buttonStyle(.plain)
                                }

                                HStack(spacing: 8) {
                                    Button {
                                        handoff.sendControl(.setPaused(!status.isPaused))
                                    } label: {
                                        Label(status.isPaused ? "Resume Live" : "Pause & Edit", systemImage: status.isPaused ? "play.fill" : "pause.fill")
                                            .font(Font.cobalt(13, .semibold))
                                            .foregroundStyle(TwitchTVPalette.onTV)
                                            .frame(maxWidth: .infinity, minHeight: 38)
                                            .background(status.isPaused ? TwitchTVPalette.online : TwitchTVPalette.paused, in: RoundedRectangle(cornerRadius: 12))
                                    }
                                    .buttonStyle(.plain)

                                    Button {
                                        handoff.sendControl(.stopAll)
                                    } label: {
                                        Label("Stop", systemImage: "stop.fill")
                                            .font(Font.cobalt(13, .semibold))
                                            .foregroundStyle(CobaltColor.errorText)
                                            .padding(.horizontal, 14)
                                            .frame(minHeight: 38)
                                            .background(CobaltColor.errorText.opacity(0.14), in: RoundedRectangle(cornerRadius: 12))
                                    }
                                    .buttonStyle(.plain)
                                }

                                if let onOpenChatOnly {
                                    Button {
                                        onOpenChatOnly(status.channels)
                                        dismiss()
                                    } label: {
                                        Label(Copy.Twitch.chatOnlyHere, systemImage: Symbol.Twitch.chatOnly)
                                            .font(Font.cobalt(13, .semibold))
                                            .foregroundStyle(TwitchChatPalette.twitch)
                                            .frame(maxWidth: .infinity, minHeight: 38)
                                            .background(TwitchChatPalette.twitch.opacity(0.14), in: RoundedRectangle(cornerRadius: 12))
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityIdentifier("twitch.tvRemote.chatOnlyHere")
                                }
                            }
                            .padding(14)
                            .background(CobaltColor.surface, in: RoundedRectangle(cornerRadius: 18))
                        }

                        TwitchTVWallpaperRemoteView(
                            appModel: appModel,
                            deviceName: handoff.preferredPeer?.deviceName ?? handoff.remoteStatus?.deviceName ?? "Apple TV",
                            state: handoff.remoteStatus?.wallpaper ?? TVWallpaperRemoteState(),
                            onAction: { action in
                                handoff.sendControl(.wallpaper(action))
                            }
                        )
                    }
                }
                .padding(16)
            }
            .background(CobaltColor.bg)
            .navigationTitle("Apple TV Remote")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                CobaltBackToolbarItem(title: Copy.Twitch.close, cancels: true) {
                    dismiss()
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 420, idealWidth: 460, minHeight: 460, idealHeight: 620)
        #endif
        .onAppear {
            handoff.beginObserving()
            if let id = handoff.preferredPeer?.id {
                handoff.beginRemoteSync(peerID: id)
            }
        }
        .onChange(of: handoff.preferredPeer?.id) { _, nextID in
            if let nextID {
                handoff.beginRemoteSync(peerID: nextID)
            } else {
                handoff.endRemoteSync()
            }
        }
        .onDisappear {
            handoff.endRemoteSync()
            handoff.endObserving()
        }
    }
}
