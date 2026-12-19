#if os(macOS)
import CobaltKit
import SwiftUI

struct MacTwitchChatToggle: View {
    @Binding var hidden: Bool

    var body: some View {
        let title = hidden ? Copy.Twitch.showChat : Copy.Twitch.hideChat
        Button(title, systemImage: "sidebar.right") { hidden.toggle() }
            .help(title)
            .keyboardShortcut("c", modifiers: [.command, .option])
            .accessibilityIdentifier("twitch.mac.toggleChat")
    }
}

/// Keep the chat and its draft mounted as the player moves between the window and the dock.
struct MacTwitchChatColumn<Content: View>: View {
    let sideBySide: Bool
    let availableWidth: CGFloat
    var hidden = false
    @ViewBuilder let content: () -> Content

    @SceneStorage("twitch.chatWidth") private var preferredWidth = 0.0
    @Environment(\.layoutDirection) private var direction
    @GestureState private var translation: CGFloat = 0
    @State private var hovering = false

    private var baseWidth: CGFloat {
        TwitchWatchLayout.macChatWidth(for: availableWidth, preferred: CGFloat(preferredWidth))
    }

    private func resizedWidth(by distance: CGFloat) -> CGFloat {
        let proposed = baseWidth + (direction == .rightToLeft ? distance : -distance)
        return TwitchWatchLayout.macChatWidth(for: availableWidth, preferred: max(1, proposed))
    }

    var body: some View {
        VStack(spacing: 0, content: content)
            .padding(.leading, sideBySide ? 7 : 0)
            .frame(width: sideBySide ? resizedWidth(by: translation) : nil)
            .frame(maxWidth: sideBySide ? nil : .infinity, maxHeight: .infinity)
            .background(CobaltColor.bg)
            .clipped()
            .overlay(alignment: sideBySide ? .leading : .top) {
                if sideBySide { divider } else { Divider() }
            }
            .frame(width: hidden ? 0 : nil)
            .clipped()
            .disabled(hidden)
            .allowsHitTesting(!hidden)
            .accessibilityHidden(hidden)
    }

    private var divider: some View {
        let active = hovering || translation != 0
        return Rectangle()
            .fill(active ? TwitchChatPalette.twitch : CobaltColor.hairline)
            .frame(width: active ? 2 : 1)
            .overlay {
                Capsule().fill(active ? TwitchChatPalette.twitch : CobaltColor.caption)
                    .frame(width: 3, height: 32)
            }
            .frame(width: 7)
            .contentShape(Rectangle())
            .pointerStyle(.columnResize)
            .onHover { hovering = $0 }
            .onTapGesture(count: 2) { preferredWidth = 0 }
            .gesture(
                DragGesture(minimumDistance: 2, coordinateSpace: .global)
                    .updating($translation) { drag, offset, _ in offset = drag.translation.width }
                    .onEnded { drag in preferredWidth = Double(resizedWidth(by: drag.translation.width)) }
            )
            .help(Copy.Twitch.resizeChat)
            .accessibilityElement()
            .accessibilityLabel(Copy.Twitch.chatWidth)
            .accessibilityValue("\(Int(baseWidth)) pt")
            .accessibilityAdjustableAction { adjustment in
                let step: CGFloat = adjustment == .increment ? 20 : -20
                preferredWidth = Double(TwitchWatchLayout.macChatWidth(for: availableWidth, preferred: baseWidth + step))
            }
            .accessibilityIdentifier("twitch.chat.resize")
    }
}
#endif
