import CobaltKit
import SwiftUI

// Quick 10-foot "7TV Emotes in Chat" sheet presented from Watch mode.
// Lists recent 7TV emotes spotted in live chat (filtering `emote.asHit != nil`) with animated `TVEmotePicture`
// previews; clicking any emote opens a large preview with "Add to 7TV Set…" and "Save to Capystore Library".

struct TVChatEmotesSheet: View {
    let appModel: AppModel
    let emotes: [ChatEmote]
    let onDismiss: () -> Void

    @State private var filterText = ""
    @State private var inspectedEmote: ChatEmote?

    private static let columns: [GridItem] = Array(
        repeating: GridItem(.flexible(), spacing: 26, alignment: .top),
        count: 5
    )

    private var isSignedIn: Bool {
        appModel.settings.apiKey() != nil && appModel.capabilities.key != .invalid
    }

    /// Deduplicated 7TV emotes seen in chat, preserving order.
    private var sevenTvEmotes: [ChatEmote] {
        var seen = Set<String>()
        var out: [ChatEmote] = []
        for emote in emotes {
            guard emote.asHit != nil else { continue }
            if seen.insert(emote.id).inserted {
                out.append(emote)
            }
        }
        return out
    }

    private var filteredEmotes: [ChatEmote] {
        let q = filterText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let all = sevenTvEmotes
        guard !q.isEmpty else { return all }
        var starts: [ChatEmote] = []
        var contains: [ChatEmote] = []
        for emote in all {
            if emote.lowercasedName.hasPrefix(q) {
                starts.append(emote)
            } else if emote.lowercasedName.contains(q) {
                contains.append(emote)
            }
        }
        return starts + contains
    }

    var body: some View {
        ZStack {
            TVColor.bg.ignoresSafeArea()

            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 28) {
                    headerBar

                    if sevenTvEmotes.count > 8 {
                        filterBar
                    }

                    contentSection
                }
                .padding(.horizontal, 80)
                .padding(.top, 48)
                .padding(.bottom, 90)
            }
        }
        .task {
            if isSignedIn && appModel.sevenTv.state == .idle {
                await appModel.sevenTv.load()
            }
        }
        .onExitCommand {
            onDismiss()
        }
        .sheet(item: $inspectedEmote) { emote in
            if let hit = emote.asHit {
                TVSevenTvEmoteInspectSheet(
                    appModel: appModel,
                    hit: hit,
                    isSignedIn: isSignedIn,
                    zeroWidth: emote.zeroWidth,
                    subtitle: emote.source == .sevenTvGlobal ? "7TV Global Emote · seen in chat" : "7TV Channel Emote · seen in chat"
                )
            }
        }
    }

    private var headerBar: some View {
        HStack(alignment: .center, spacing: 20) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 14) {
                    Text("7TV Emotes in Chat")
                        .font(TVFont.mono(38, weight: .semibold))
                        .foregroundStyle(TVColor.text)
                    TVSevenTvTag(
                        text: "\(sevenTvEmotes.count) \(sevenTvEmotes.count == 1 ? "EMOTE" : "EMOTES")",
                        tint: TVColor.focus
                    )
                }
                Text("Select any emote to preview it large, add it to one of your 7TV sets, or save it to your Capystore library.")
                    .font(TVFont.mono(19))
                    .foregroundStyle(TVColor.caption)
            }
            Spacer()
            TVSevenTvPill(title: "Done", symbol: "checkmark", emphasized: true) {
                onDismiss()
            }
        }
    }

    private var filterBar: some View {
        HStack(spacing: 14) {
            HStack(spacing: 12) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(TVColor.caption)
                TextField("Filter chat emotes…", text: $filterText)
                    .font(TVFont.mono(22))
                    .autocorrectionDisabled()
            }
            .frame(maxWidth: 620)

            if !filterText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                TVSevenTvPill(title: "Clear", symbol: "xmark.circle.fill") {
                    filterText = ""
                }
            }
            Spacer()
        }
    }

    @ViewBuilder
    private var contentSection: some View {
        let items = filteredEmotes
        if sevenTvEmotes.isEmpty {
            VStack(spacing: 20) {
                Image(systemName: "sparkles")
                    .font(.system(size: 60, weight: .light))
                    .foregroundStyle(TVColor.caption)
                Text("No 7TV emotes seen in chat yet")
                    .font(TVFont.mono(28, weight: .semibold))
                    .foregroundStyle(TVColor.text)
                Text("As viewers send 7TV emotes in live chat, they'll appear here for quick saving and set management.")
                    .font(TVFont.mono(20))
                    .foregroundStyle(TVColor.caption)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 780)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 120)
        } else if items.isEmpty {
            VStack(spacing: 18) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 54, weight: .light))
                    .foregroundStyle(TVColor.caption)
                Text("No chat emotes match \"\(filterText)\"")
                    .font(TVFont.mono(26, weight: .semibold))
                    .foregroundStyle(TVColor.text)
                TVSevenTvPill(title: "Clear Filter", symbol: "xmark", emphasized: true) {
                    filterText = ""
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 100)
        } else {
            LazyVGrid(columns: Self.columns, spacing: 30) {
                ForEach(items) { emote in
                    TVSevenTvEmoteTile(
                        title: emote.name,
                        subtitle: emote.source == .sevenTvGlobal ? "Global" : nil,
                        url: emote.url,
                        animated: emote.animated,
                        emoteHeight: 84,
                        isZeroWidth: emote.zeroWidth
                    ) {
                        inspectedEmote = emote
                    }
                }
            }
        }
    }
}
