#if os(macOS)
import CobaltKit
import SwiftUI

/// PiP stays in the same control group in Watch, the dock and the now-playing bar.
struct MacTwitchPiPButton: View {
    let active: Bool
    let available: Bool
    let action: () -> Void

    var body: some View {
        let title = active ? Copy.Twitch.pipExit : Copy.Twitch.pipEnter
        Button(Copy.Mac.pip, systemImage: active ? Symbol.Twitch.pipExit : Symbol.Twitch.pipEnter, action: action)
            .labelStyle(.titleAndIcon)
            .fixedSize()
            .foregroundStyle(active ? TwitchChatPalette.twitch : Color.primary)
            .disabled(!available && !active)
            .accessibilityLabel(title)
            .accessibilityIdentifier("twitch.toolbar.pip")
            .help(available || active ? title : Copy.Mac.pipUnavailable)
    }
}

/// One menu for all native layouts, including the less common stacked and theater views.
struct MacTwitchLayoutMenu: View {
    let count: Int
    private var host: TwitchPlayerHost { .shared }
    private var layout: TwitchMultiStageMode {
        count > 2 ? host.multiStageMode : host.dualStageMode.multiStageMode
    }

    var body: some View {
        Menu {
            Picker(Copy.Mac.layout, selection: Binding(get: { layout }, set: { host.setStageLayoutMode($0) })) {
                ForEach(TwitchMultiStageMode.allCases, id: \.self) { mode in
                    Label(mode.label(forStreamCount: count), systemImage: mode.symbolName(forStreamCount: count))
                        .tag(mode)
                }
            }
            .pickerStyle(.inline)
        } label: {
            Label(Copy.Mac.layout, systemImage: layout.symbolName(forStreamCount: count))
        }
        .help(Copy.Mac.layout)
        .accessibilityIdentifier("twitch.mac.layout")
    }
}

/// Selecting a channel changes visual focus. The shared mixer decides whether audio follows.
struct MacTwitchStreamStrip: View {
    let channels: [String]
    let store: TwitchStore
    let add: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    private var host: TwitchPlayerHost { .shared }
    private var slots: [TwitchStreamSlot] { TwitchStreamSlot.slots(forCount: channels.count) }
    private var focused: TwitchStreamSlot {
        channels.count > 2 ? host.multiMixer.spotlightSlot : host.dualMixer.focusedSlot.streamSlot
    }

    var body: some View {
        HStack(spacing: 10) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    ForEach(slots) { slot in
                        card(slot, compact: false)
                    }
                }
                HStack(spacing: 6) {
                    ForEach(slots) { slot in
                        card(slot, compact: true)
                    }
                }
            }
            if channels.count < PaneItem.maxSimultaneousStreams {
                Button(Copy.Mac.addStream, systemImage: "plus", action: add)
                    .labelStyle(.iconOnly)
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.circle)
                    .controlSize(.large)
                    .help(Copy.Mac.addStream)
                    .accessibilityIdentifier("twitch.mac.strip.add")
            }
        }
        .padding(.horizontal, 14)
        .padding(.bottom, 12)
    }

    private func card(_ slot: TwitchStreamSlot, compact: Bool) -> some View {
        let channel = channels[slot.rawValue]
        let name = store.displayName(for: channel)
        let stream = store.streamInfo(for: channel)
        let selected = channels.count == 1 || slot == focused
        let audible = !host.isMuted && (channels.count == 1 || host.multiMixer.audibleSlots.contains(slot))
        let accent = Color(dualRGB: colorScheme == .dark ? slot.darkRGB : slot.lightRGB)
        let border = selected ? TwitchChatPalette.twitch : CobaltColor.hairline
        return Button {
            host.setSpotlight(slot)
        } label: {
            HStack(spacing: compact ? 5 : 10) {
                if !compact {
                    ZStack(alignment: .bottomTrailing) {
                        Circle()
                            .fill(accent.opacity(0.18))
                            .overlay {
                                if let avatar = store.channelInfo(for: channel)?.avatar {
                                    StillImage(url: avatar)
                                        .clipShape(Circle())
                                } else {
                                    Text(name.prefix(1).uppercased())
                                        .font(.headline)
                                        .foregroundStyle(accent)
                                }
                            }
                            .frame(width: 32, height: 32)
                        if stream != nil {
                            Circle()
                                .fill(.red)
                                .frame(width: 9, height: 9)
                                .overlay { Circle().stroke(CobaltColor.bg, lineWidth: 2) }
                        }
                    }
                } else {
                    Circle().fill(accent).frame(width: 6, height: 6)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(name).font(.body.weight(.semibold))
                    if !compact, let stream {
                        Text(stream.game.isEmpty ? stream.title : stream.game)
                            .foregroundStyle(.secondary)
                            .font(.callout)
                    }
                }
                .lineLimit(1)
                Spacer(minLength: 0)
                if audible {
                    Image(systemName: Symbol.Twitch.unmuted)
                        .foregroundStyle(accent)
                        .font(.caption)
                        .accessibilityLabel(Copy.Mac.audible)
                }
            }
            .padding(.horizontal, compact ? 7 : 12)
            .frame(minWidth: compact ? 0 : 164, maxWidth: .infinity, minHeight: compact ? 38 : 54)
            .background(selected ? TwitchChatPalette.twitch.opacity(0.12) : Color.secondary.opacity(0.09),
                        in: RoundedRectangle(cornerRadius: 10))
            .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(border, lineWidth: selected ? 1.5 : 1) }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(name)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("twitch.mac.focus.\(slot.letter)")
    }
}
#endif
