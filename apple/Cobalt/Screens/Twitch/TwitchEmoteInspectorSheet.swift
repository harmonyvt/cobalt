import CobaltKit
import SwiftUI

/// Selection payload when the owner taps an emote (or zero-width emote stack) inside Twitch chat.
struct TwitchInspectedEmote: Identifiable, Equatable {
    let id = UUID()
    let base: ChatEmote
    let over: [ChatEmote]

    var all: [ChatEmote] { [base] + over }
}

/// Compact inspector presented as a sheet over the live stream when tapping an emote in chat,
/// so the stream keeps playing underneath while inspecting, copying, inserting, or adding to 7TV.
struct TwitchEmoteInspectorSheet: View {
    let inspected: TwitchInspectedEmote
    let canSend: Bool
    let canAddToSet: Bool
    /// Optional explanatory footnote (used in VOD chat replay to note that 7TV cosmetics are current).
    var footnote: String? = nil
    let onInsert: ((ChatEmote) -> Void)?
    let onAddToSet: (ChatEmote) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var selectedIndex = 0
    @State private var copied = false

    private var allEmotes: [ChatEmote] { inspected.all }
    private var selected: ChatEmote {
        allEmotes.indices.contains(selectedIndex) ? allEmotes[selectedIndex] : inspected.base
    }
    private var isSevenTv: Bool { selected.asHit != nil }
    private var previewWidth: CGFloat {
        let aspect = CGFloat(max(0.5, min(3.2, selected.aspect)))
        return min(220, 88 * aspect)
    }

    var body: some View {
        VStack(spacing: 16) {
            // Preview hero: shows the full zero-width stack when viewing the base emote, or the individual overlay emote.
            ZStack {
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(CobaltColor.surface)
                if selectedIndex == 0 && !inspected.over.isEmpty {
                    ZStack {
                        previewPicture(inspected.base, height: 88)
                        ForEach(Array(inspected.over.enumerated()), id: \.offset) { _, top in
                            previewPicture(top, height: 88)
                        }
                    }
                    .frame(width: previewWidth, height: 88)
                } else {
                    previewPicture(selected, height: 88)
                        .frame(width: previewWidth, height: 88)
                }
            }
            .frame(maxWidth: .infinity)
            .frame(height: 118)
            .overlay {
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(CobaltColor.hairline.opacity(0.6), lineWidth: 0.75)
            }

            VStack(spacing: 6) {
                Text(selected.name)
                    .font(Font.cobalt(18, .semibold))
                    .foregroundStyle(CobaltColor.text)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                    .textSelection(.enabled)

                HStack(spacing: 6) {
                    tagPill(Copy.Twitch.emoteSource(selected.source), tint: TwitchChatPalette.twitch)
                    if selected.animated {
                        tagPill(Copy.Twitch.emoteAnimated, tint: CobaltColor.caption)
                    }
                    if selected.zeroWidth {
                        tagPill(Copy.Twitch.emoteZeroWidth, tint: CobaltColor.caption)
                    }
                }
            }

            if allEmotes.count > 1 {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(Array(allEmotes.enumerated()), id: \.offset) { index, emote in
                            let active = index == selectedIndex
                            Button {
                                selectedIndex = index
                                copied = false
                            } label: {
                                HStack(spacing: 5) {
                                    EmotePicture(url: emote.url, animated: emote.animated, side: 20)
                                        .frame(width: 20, height: 20)
                                    Text(emote.name)
                                        .font(Font.cobalt(12, active ? .semibold : .medium))
                                        .foregroundStyle(active ? CobaltColor.text : CobaltColor.caption)
                                        .lineLimit(1)
                                }
                                .padding(.horizontal, 10)
                                .frame(height: 30)
                                .background(
                                    active ? TwitchChatPalette.twitch.opacity(0.18) : CobaltColor.surface,
                                    in: Capsule()
                                )
                                .overlay {
                                    Capsule().strokeBorder(
                                        active ? TwitchChatPalette.twitch.opacity(0.65) : CobaltColor.hairline,
                                        lineWidth: 0.75
                                    )
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }

            VStack(spacing: 8) {
                HStack(spacing: 8) {
                    if canSend, let onInsert {
                        actionButton(
                            title: Copy.Twitch.emoteInsert,
                            systemImage: Symbol.Twitch.send,
                            prominent: true
                        ) {
                            onInsert(selected)
                            dismiss()
                        }
                        .accessibilityIdentifier("twitch.emoteInspector.insert")
                    }

                    actionButton(
                        title: copied ? Copy.Twitch.emoteCopied : Copy.Twitch.emoteCopyName,
                        systemImage: copied ? "checkmark" : Symbol.Twitch.copy,
                        prominent: !(canSend && onInsert != nil)
                    ) {
                        TwitchPasteboard.copy(selected.name)
                        copied = true
                    }
                    .accessibilityIdentifier("twitch.emoteInspector.copy")
                }

                if isSevenTv {
                    HStack(spacing: 8) {
                        if canAddToSet {
                            actionButton(
                                title: Copy.Twitch.addToSet,
                                systemImage: Symbol.SevenTv.add,
                                prominent: false
                            ) {
                                let target = selected
                                dismiss()
                                DispatchQueue.main.async {
                                    onAddToSet(target)
                                }
                            }
                            .accessibilityIdentifier("twitch.emoteInspector.addToSet")
                        }

                        actionButton(
                            title: Copy.Twitch.emoteOpenSevenTv,
                            systemImage: Symbol.Twitch.open,
                            prominent: false
                        ) {
                            openURL(SevenTvEmoteRule.pageURL(selected.id))
                        }
                        .accessibilityIdentifier("twitch.emoteInspector.open7tv")
                    }
                }
                if let footnote, !footnote.isEmpty {
                    Text(footnote)
                        .font(Font.cobalt(11.5, relativeTo: .caption))
                        .foregroundStyle(CobaltColor.caption)
                        .multilineTextAlignment(.center)
                        .padding(.top, 2)
                }
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(CobaltColor.bg)
        #if os(macOS)
        .frame(minWidth: 340, minHeight: 300)
        #endif
    }

    private func previewPicture(_ emote: ChatEmote, height: CGFloat) -> some View {
        let width = min(220, height * CGFloat(max(0.5, min(3.2, emote.aspect))))
        return EmotePicture(url: emote.url, animated: emote.animated, side: min(width, 96), fixedFrame: false)
            .frame(width: width, height: height)
            .clipped()
    }

    private func tagPill(_ title: String, tint: Color) -> some View {
        Text(title)
            .font(Font.cobalt(11, .semibold))
            .foregroundStyle(tint)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(tint.opacity(0.14), in: Capsule())
    }

    private func actionButton(
        title: String,
        systemImage: String,
        prominent: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Label(title, systemImage: systemImage)
                .font(Font.cobalt(13, .semibold))
                .foregroundStyle(prominent ? Color.white : CobaltColor.text)
                .frame(maxWidth: .infinity)
                .frame(height: 40)
                .background(
                    prominent ? TwitchChatPalette.twitch : CobaltColor.surface,
                    in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                )
                .overlay {
                    if !prominent {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(CobaltColor.hairline, lineWidth: 0.75)
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
