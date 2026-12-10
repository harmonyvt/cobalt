import CobaltKit
import SwiftUI

/// Live activity feed showing every command executed in the on-device Linux VM by
/// `mcp:local`, `mcp:relay`, `cobalt`, `ytdlp`, `helper`, or `user`.
struct TerminalActivityView: View {
    let events: [UnkernelActivityEvent]
    let onClear: () -> Void

    @State private var expandedIDs: Set<UUID> = []

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("\(events.count) \(events.count == 1 ? "event" : "events")")
                    .font(CobaltType.captionSmall)
                    .foregroundStyle(CobaltColor.caption)
                    .monospacedDigit()
                Spacer()
                if !events.isEmpty {
                    Button {
                        expandedIDs.removeAll()
                        onClear()
                    } label: {
                        Label("clear", systemImage: Symbol.delete)
                            .font(CobaltType.captionSmall)
                            .foregroundStyle(CobaltColor.caption)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("terminal.activity.clear")
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(CobaltColor.bg)

            Divider().overlay(CobaltColor.hairline)

            if events.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "waveform.path.ecg")
                        .font(.system(size: 24))
                        .foregroundStyle(CobaltColor.caption)
                        .accessibilityHidden(true)
                    Text("no kernel activity yet")
                        .font(CobaltType.body)
                        .foregroundStyle(CobaltColor.text)
                    Text("commands from shells, cobalt jobs, and mcp clients appear here.")
                        .font(CobaltType.captionSmall)
                        .foregroundStyle(CobaltColor.caption)
                        .multilineTextAlignment(.center)
                }
                .padding(24)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    ForEach(events) { event in
                        TerminalActivityRow(
                            event: event,
                            expanded: expandedIDs.contains(event.id),
                            onToggle: {
                                if expandedIDs.contains(event.id) {
                                    expandedIDs.remove(event.id)
                                } else {
                                    expandedIDs.insert(event.id)
                                }
                            }
                        )
                        .listRowBackground(CobaltColor.row)
                        .listRowInsets(EdgeInsets(top: 8, leading: 12, bottom: 8, trailing: 12))
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
            }
        }
        .background(CobaltColor.bg)
    }
}

/// Narrow Equatable row for a single `UnkernelActivityEvent` (ARCHITECTURE.md Rule 3).
private struct TerminalActivityRow: View, Equatable {
    let event: UnkernelActivityEvent
    let expanded: Bool
    let onToggle: () -> Void

    @State private var copied = false

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.event == rhs.event && lhs.expanded == rhs.expanded
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button(action: onToggle) {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 6) {
                        Text(event.caller.rawValue)
                            .font(CobaltType.badge)
                            .foregroundStyle(callerColor)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(callerColor.opacity(0.16), in: Capsule())

                        Text(event.tool.lowercased())
                            .font(CobaltType.badge)
                            .foregroundStyle(CobaltColor.caption)

                        Spacer(minLength: 4)

                        Text("\(event.elapsedMs) ms")
                            .font(CobaltType.badge)
                            .foregroundStyle(CobaltColor.caption)
                            .monospacedDigit()

                        exitPill
                    }

                    Text(event.command)
                        .font(CobaltType.captionSmall)
                        .foregroundStyle(CobaltColor.text)
                        .lineLimit(expanded ? nil : 2)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .buttonStyle(.plain)

            if expanded {
                expandedOutput
            }
        }
    }

    @ViewBuilder
    private var exitPill: some View {
        if event.running {
            HStack(spacing: 4) {
                ProgressView().controlSize(.mini)
                Text("run")
                    .font(CobaltType.badge)
                    .foregroundStyle(CobaltColor.collection)
            }
        } else if let code = event.exitCode {
            Text("exit \(code)")
                .font(CobaltType.badge)
                .monospacedDigit()
                .foregroundStyle(code == 0 ? CobaltColor.success : CobaltColor.errorText)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background((code == 0 ? CobaltColor.success : CobaltColor.errorText).opacity(0.15), in: Capsule())
        }
    }

    private var expandedOutput: some View {
        let combined = [
            event.stdoutTail.isEmpty ? nil : event.stdoutTail,
            event.stderrTail.isEmpty ? nil : "[stderr]\n" + event.stderrTail,
        ]
        .compactMap { $0 }
        .joined(separator: "\n")

        return VStack(alignment: .leading, spacing: 6) {
            if !combined.isEmpty {
                ScrollView(.horizontal, showsIndicators: true) {
                    Text(combined)
                        .font(Font.cobalt(11))
                        .foregroundStyle(CobaltColor.text.opacity(0.9))
                        .textSelection(.enabled)
                        .padding(8)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.black, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            } else {
                Text("no stdout / stderr captured")
                    .font(CobaltType.badge)
                    .foregroundStyle(CobaltColor.caption)
            }

            HStack {
                Spacer()
                Button {
                    let payload = combined.isEmpty ? event.command : "$ \(event.command)\n\(combined)"
                    Pasteboard.copy(payload)
                    copied = true
                } label: {
                    Label(copied ? "copied" : "copy", systemImage: copied ? Symbol.checkmark : Symbol.copy)
                        .font(CobaltType.badge)
                        .foregroundStyle(copied ? CobaltColor.success : CobaltColor.text)
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var callerColor: Color {
        switch event.caller {
        case .localMCP, .relayMCP: CobaltColor.collectionSet
        case .cobalt, .ytdlp: CobaltColor.linkBlue
        case .helper: CobaltColor.collection
        case .chat: CobaltColor.sharedInk
        case .user: CobaltColor.success
        }
    }
}
