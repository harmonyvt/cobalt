import CobaltKit
import SwiftUI

/// The fixed button and the optional video HUD both operate on the playing session.
/// Audio routing stays with the player when the window, playback layout or chat changes.
struct TwitchAudioMixerButton: View {
    var displayNames: [String: String] = [:]
    var compact = false
    @State private var presented = false

    private var host: TwitchPlayerHost { .shared }
    private var silent: Bool { host.isMuted || host.multiMixer.audibleSlots.isEmpty }

    var body: some View {
        Button {
            presented.toggle()
        } label: {
            Label(Copy.Twitch.mixer, systemImage: silent ? Symbol.Twitch.muted : Symbol.Twitch.audioMixer)
                .labelStyle(.titleAndIcon)
                .font(.system(size: compact ? 12 : 13, weight: .semibold))
                .lineLimit(1)
                .fixedSize()
                .foregroundStyle(silent ? Color.orange : Color.primary)
                .padding(.horizontal, 11)
                .frame(height: compact ? 28 : 32)
                .background(TwitchChatPalette.twitch.opacity(0.19), in: Capsule())
                .overlay { Capsule().strokeBorder(TwitchChatPalette.twitch.opacity(0.42), lineWidth: 1) }
                .frame(minHeight: Platform.isMac ? 30 : Metrics.hit)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(Copy.Twitch.mixerTitle)
        .accessibilityLabel(Copy.Twitch.mixerTitle)
        .accessibilityValue(silent ? Copy.Twitch.mixerSilent :
            (host.multiMixer.isPinned ? Copy.Twitch.mixerManual : Copy.Twitch.mixerFollowing))
        .accessibilityIdentifier("twitch.audio.mixer")
        .disabled(host.activeChannels.count < 2)
        .twitchAudioMixer(isPresented: $presented, displayNames: displayNames)
    }
}

extension View {
    @ViewBuilder
    func twitchAudioMixer(isPresented: Binding<Bool>, displayNames: [String: String]) -> some View {
        #if os(macOS)
        popover(isPresented: isPresented, arrowEdge: .bottom) {
            TwitchAudioMixer(displayNames: displayNames)
                .frame(width: 364)
        }
        #else
        sheet(isPresented: isPresented) {
            let count = TwitchPlayerHost.shared.activeChannels.count
            ScrollView {
                TwitchAudioMixer(displayNames: displayNames)
                    .frame(maxWidth: 560)
                    .frame(maxWidth: .infinity)
                    .padding(.top, 10)
            }
            .scrollBounceBehavior(.basedOnSize)
            .presentationDetents([.height(192 + CGFloat(count) * 100), .large])
            .presentationDragIndicator(.visible)
        }
        #endif
    }
}

private struct TwitchAudioMixer: View {
    let displayNames: [String: String]
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme

    private var host: TwitchPlayerHost { .shared }
    private var mixer: TwitchMultiAudioMixer { host.multiMixer }
    private var slots: [TwitchStreamSlot] { TwitchStreamSlot.slots(forCount: host.activeChannels.count) }

    private var summary: String {
        if host.isMuted || mixer.audibleSlots.isEmpty { return Copy.Twitch.mixerSilent }
        return mixer.isPinned ? Copy.Twitch.mixerManual : Copy.Twitch.mixerFollowing
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(Copy.Twitch.mixerTitle).font(.headline)
                    Text(summary)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                Button {
                    // A mix with every slider at zero is silent even without a master mute.
                    if mixer.audibleSlots.isEmpty {
                        mixer.followSpotlight()
                        if host.isMuted { host.toggleMute() }
                    } else {
                        host.toggleMute()
                    }
                } label: {
                    let silent = host.isMuted || mixer.audibleSlots.isEmpty
                    Label(silent ? Copy.Twitch.mixerUnmute : Copy.Twitch.mixerMute,
                          systemImage: silent ? Symbol.Twitch.muted : Symbol.Twitch.unmuted)
                        .font(.callout.weight(.medium))
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("twitch.audio.master")
                Button(Copy.close, systemImage: Symbol.Twitch.close) { dismiss() }
                    .labelStyle(.iconOnly)
                    .buttonBorderShape(.circle)
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("twitch.audio.close")
            }

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) { presets }
                VStack(spacing: 6) { presets }
            }

            Divider()
            ForEach(slots) { slot in
                if let channel = host.channel(for: slot) {
                    let name = displayNames[StreamAddress.canonicalKey(for: channel)] ?? StreamAddress.displayLabel(for: channel)
                    channelRow(slot, name: name)
                }
            }
        }
        .padding(16)
        .onChange(of: host.activeChannels.count) { _, count in
            if count < 2 { dismiss() }
        }
    }

    @ViewBuilder private var presets: some View {
        let favorsFocus = mixer.isPinned && slots.allSatisfy {
            abs(mixer.slotWeight(for: $0) - ($0 == mixer.spotlightSlot ? 0.75 : 0.25)) < 0.005
        }
        let equalWeight = mixer.slotWeight(for: .a)
        let equal = mixer.isPinned && equalWeight > 0 && slots.allSatisfy {
            abs(mixer.slotWeight(for: $0) - equalWeight) < 0.005
        }
        preset(Copy.Twitch.mixerFollow, selected: !mixer.isPinned) { mixer.followSpotlight() }
        preset(Copy.Twitch.mixerFavor, selected: favorsFocus) { mixer.favorSpotlight() }
        preset(Copy.Twitch.mixerEqual, selected: equal) { mixer.mixAll() }
    }

    private func preset(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.callout.weight(.medium))
                .fixedSize(horizontal: true, vertical: false)
                .padding(.horizontal, 8)
                .frame(maxWidth: .infinity, minHeight: Platform.isMac ? 32 : Metrics.hit)
                .background(selected ? TwitchChatPalette.twitch.opacity(0.28) : Color.secondary.opacity(0.12),
                            in: RoundedRectangle(cornerRadius: 10))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func channelRow(_ slot: TwitchStreamSlot, name: String) -> some View {
        let weight = mixer.slotWeight(for: slot)
        let active = weight > 0
        let solo = mixer.mode == .pinned(slot)
        let accent = Color(dualRGB: colorScheme == .dark ? slot.darkRGB : slot.lightRGB)
        return VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Text(slot.letter)
                    .font(.caption.bold())
                    .foregroundStyle(accent)
                    .frame(width: 22, height: 22)
                    .background(accent.opacity(0.15), in: Circle())
                    .accessibilityHidden(true)
                Text(name)
                    .font(.body.weight(.semibold))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 0)
                Text(weight, format: .percent.precision(.fractionLength(0)))
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Button {
                    mixer.toggleAudio(for: slot)
                } label: {
                    Image(systemName: active ? Symbol.Twitch.unmuted : Symbol.Twitch.muted)
                        .foregroundStyle(active ? Color.primary : Color.secondary)
                        .frame(width: Platform.isMac ? 30 : Metrics.hit, height: Platform.isMac ? 30 : Metrics.hit)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(active ? Copy.Twitch.mute : Copy.Twitch.unmute) \(name)")
                .accessibilityIdentifier("twitch.audio.mute.\(slot.letter)")
                Button {
                    mixer.toggleSolo(slot)
                } label: {
                    Text(Copy.Twitch.solo.capitalized)
                        .font(.callout.weight(.medium))
                        .padding(.horizontal, 10)
                        .frame(minHeight: 28)
                        .background(solo ? accent.opacity(0.24) : Color.secondary.opacity(0.12), in: Capsule())
                        .frame(minHeight: Platform.isMac ? 30 : Metrics.hit)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(solo ? Copy.Twitch.mixerEndSolo(name) : Copy.Twitch.mixerSolo(name))
                .accessibilityAddTraits(solo ? .isSelected : [])
                .accessibilityIdentifier("twitch.audio.solo.\(slot.letter)")
            }
            Slider(value: Binding(
                get: { mixer.slotWeight(for: slot) },
                set: { mixer.setVolume(for: slot, to: $0) }
            ), in: 0...1, step: 0.01)
            .tint(accent)
            .accessibilityLabel(Copy.Twitch.mixerLevel(name))
            .accessibilityValue(Text(weight, format: .percent.precision(.fractionLength(0))))
            .accessibilityIdentifier("twitch.audio.level.\(slot.letter)")
        }
    }
}
