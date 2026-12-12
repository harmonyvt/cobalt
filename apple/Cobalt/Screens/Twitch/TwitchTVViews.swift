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
    private var handoff: TwitchTVHandoff { .shared }
    #if os(iOS)
    @Bindable private var tv = TwitchTV.shared
    #endif

    private var isMultiStream: Bool { context.channels.count >= 2 }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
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
        .frame(minWidth: 400, idealWidth: 440, minHeight: 320, idealHeight: 380)
        #endif
        .onAppear {
            handoff.beginObserving()
            handoff.resetStatus()
        }
        .onDisappear {
            handoff.endObserving()
        }
        #if os(iOS)
        // tv mode took over: nothing left to choose here
        .onChange(of: tv.onTV) { _, on in if on { dismiss() } }
        #endif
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
}
