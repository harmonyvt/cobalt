import SwiftUI

/// Floating touch accessory bar for the on-device terminal (iOS).
///
/// Row 1: `ESC`, `TAB`, sticky `CTRL` toggle (mutually exclusive with snippets, wired into `window.cobaltTerm.setCtrlArmed`),
/// `^C`, arrows (`↑`, `↓`, `←`, `→`), `|`, `/`, `~`, `PASTE`, snippets toggle, and `↓ kb` keyboard dismiss.
/// Collapsible Row 2: either Ctrl chords OR common Linux / media / `fx` snippets (never stacked together).
struct TerminalKeyBar: View {
    @Binding var ctrlSticky: Bool
    let onSendText: (String) -> Void
    let onSendControl: (String) -> Void
    let onClear: () -> Void
    let onPaste: () -> Void
    let onDismissKeyboard: () -> Void

    @State private var showSnippets = false

    private static let snippets: [(label: String, command: String)] = [
        ("fx", "fx\n"),
        ("cobalt-svc status", "cobalt-svc status all\n"),
        ("ls -lh /mnt/io", "ls -lh /mnt/io\n"),
        ("yt-dlp -F", "yt-dlp -F "),
        ("ffprobe", "ffprobe "),
        ("free -m", "free -m\n"),
        ("clear", "clear\n"),
    ]

    private static let ctrlChords: [(label: String, control: String)] = [
        ("^C", "CTRL+C"),
        ("^D", "CTRL+D"),
        ("^Z", "CTRL+Z"),
        ("^L", "CTRL+L"),
        ("^A", "CTRL+A"),
        ("^E", "CTRL+E"),
        ("^R", "CTRL+R"),
        ("^U", "CTRL+U"),
    ]

    var body: some View {
        VStack(spacing: 6) {
            if ctrlSticky {
                chordStrip
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
            } else if showSnippets {
                snippetsStrip
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
            }

            primaryRow
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .animation(Motion.press, value: ctrlSticky)
        .animation(Motion.press, value: showSnippets)
        .onChange(of: ctrlSticky) { _, armed in
            if armed && showSnippets {
                showSnippets = false
            }
        }
    }

    private var primaryRow: some View {
        MediaGlassGroup(spacing: 6) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 5) {
                    keyCap("esc") { sendOrCtrl("ESC", literal: nil) }
                    keyCap("tab") { sendOrCtrl("TAB", literal: nil) }

                    Button {
                        let next = !ctrlSticky
                        if next { showSnippets = false }
                        ctrlSticky = next
                    } label: {
                        Text("ctrl")
                            .font(CobaltType.pill)
                            .foregroundStyle(ctrlSticky ? .black : CobaltColor.text)
                            .padding(.horizontal, 10)
                            .frame(minHeight: 34)
                            .mediaGlassCapsule(
                                interactive: true,
                                tint: ctrlSticky ? CobaltColor.success : Color.black.opacity(0.55)
                            )
                    }
                    .buttonStyle(.plain)
                    .accessibilityValue(ctrlSticky ? "on" : "off")
                    .accessibilityIdentifier("terminal.key.ctrl")

                    keyCap("^c", tint: CobaltColor.errorText.opacity(0.28)) {
                        ctrlSticky = false
                        onSendControl("CTRL+C")
                    }

                    symbolKey("arrow.up", label: "up") { onSendControl("UP") }
                    symbolKey("arrow.down", label: "down") { onSendControl("DOWN") }
                    symbolKey("arrow.left", label: "left") { onSendControl("LEFT") }
                    symbolKey("arrow.right", label: "right") { onSendControl("RIGHT") }

                    keyCap("|") { sendLiteral("|") }
                    keyCap("/") { sendLiteral("/") }
                    keyCap("~") { sendLiteral("~") }

                    Button(action: onPaste) {
                        Label("paste", systemImage: Symbol.paste)
                            .font(CobaltType.pill)
                            .foregroundStyle(CobaltColor.text)
                            .padding(.horizontal, 10)
                            .frame(minHeight: 34)
                            .mediaGlassCapsule(interactive: true)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("terminal.key.paste")

                    Button {
                        let next = !showSnippets
                        if next { ctrlSticky = false }
                        showSnippets = next
                    } label: {
                        HStack(spacing: 3) {
                            Text("snip")
                                .font(CobaltType.pill)
                            Image(systemName: showSnippets ? "chevron.down" : "chevron.up")
                                .font(.system(size: 10, weight: .semibold))
                        }
                        .foregroundStyle(showSnippets ? CobaltColor.success : CobaltColor.text)
                        .padding(.horizontal, 10)
                        .frame(minHeight: 34)
                        .mediaGlassCapsule(interactive: true)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("toggle command snippets")
                    .accessibilityIdentifier("terminal.key.snippets")

                    Button(action: onDismissKeyboard) {
                        HStack(spacing: 4) {
                            Image(systemName: "arrow.down")
                                .font(.system(size: 10, weight: .semibold))
                            Text("kb")
                                .font(CobaltType.pill)
                        }
                        .foregroundStyle(CobaltColor.text)
                        .padding(.horizontal, 10)
                        .frame(minHeight: 34)
                        .mediaGlassCapsule(interactive: true)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("dismiss keyboard")
                    .accessibilityIdentifier("terminal.key.dismissKeyboard")
                }
                .padding(.vertical, 2)
            }
        }
    }

    private var chordStrip: some View {
        MediaGlassGroup(spacing: 6) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 5) {
                    ForEach(Self.ctrlChords, id: \.label) { item in
                        keyCap(item.label.lowercased(), tint: CobaltColor.collectionSet.opacity(0.32)) {
                            onSendControl(item.control)
                            ctrlSticky = false
                        }
                    }
                }
            }
        }
    }

    private var snippetsStrip: some View {
        MediaGlassGroup(spacing: 6) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(Self.snippets, id: \.label) { snippet in
                        Button {
                            if snippet.label == "clear" {
                                onClear()
                                onSendText("clear\n")
                            } else {
                                onSendText(snippet.command)
                            }
                        } label: {
                            Text(snippet.label)
                                .font(CobaltType.captionSmall)
                                .foregroundStyle(CobaltColor.text)
                                .padding(.horizontal, 10)
                                .frame(minHeight: 32)
                                .mediaGlassCapsule(interactive: true, tint: Color.white.opacity(0.08))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    private func keyCap(_ title: String, tint: Color? = nil, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(CobaltType.pill)
                .foregroundStyle(CobaltColor.text)
                .padding(.horizontal, 10)
                .frame(minWidth: 34, minHeight: 34)
                .mediaGlassCapsule(interactive: true, tint: tint)
        }
        .buttonStyle(.plain)
    }

    private func symbolKey(_ symbol: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(CobaltColor.text)
                .frame(width: 34, height: 34)
                .mediaGlassCircle(interactive: true)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    private func sendOrCtrl(_ control: String, literal: String?) {
        ctrlSticky = false
        if let literal {
            onSendText(literal)
        } else {
            onSendControl(control)
        }
    }

    private func sendLiteral(_ char: String) {
        if ctrlSticky, let upper = char.uppercased().first, upper.isASCII, upper.isLetter {
            onSendControl("CTRL+\(upper)")
            ctrlSticky = false
        } else {
            onSendText(char)
        }
    }
}
