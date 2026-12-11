import CobaltKit
import SwiftUI

// Dedicated 7TV Global Emotes card & browseable set screen for the 7tv tab.
// Backed directly by `OfflineEmoteSetEngine` (via `model.twitch`), so 7TV's global emote set is synced,
// browseable, searchable, and cached offline even when no favourite streams exist or no 7TV account is linked.

/// Compact summary card for the 7TV global emote set shown in `SevenTvSetsPage` and `SevenTvNotLinkedPage`.
struct SevenTvGlobalSetCard: View {
    let model: AppModel
    let open: () -> Void

    @State private var globalSet: OfflineEmoteSet?

    private var offline: OfflineEmoteSetsSnapshot { model.twitch.offlineEmotes }
    private var columns: [GridItem] { Array(repeating: GridItem(.flexible(), spacing: 8), count: 4) }

    private var seasonalName: String? {
        guard let name = (offline.globalSetName ?? globalSet?.emoteSetName)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !name.isEmpty,
              name.lowercased() != "global",
              name.lowercased() != "global emotes",
              name.lowercased() != "7tv global"
        else { return nil }
        return name
    }

    var body: some View {
        Button(action: open) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 6) {
                    Image(systemName: Symbol.SevenTv.global)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(CobaltColor.caption)
                    Text(Copy.SevenTv.globalSection)
                        .font(CobaltType.captionSmall)
                        .foregroundStyle(CobaltColor.caption)
                    Spacer(minLength: 6)
                    if offline.isSyncingGlobal {
                        HStack(spacing: 4) {
                            ProgressView().controlSize(.mini)
                            Text(Copy.SevenTv.globalSyncing)
                                .font(CobaltType.badge)
                                .foregroundStyle(CobaltColor.caption)
                        }
                    } else if offline.isGlobalFullyCached, offline.globalEmoteCount > 0 {
                        Label(Copy.SevenTv.globalOfflineCached, systemImage: Symbol.SevenTv.setHasIt)
                            .font(CobaltType.badge)
                            .foregroundStyle(CobaltColor.success)
                    }
                }
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(Copy.SevenTv.globalEmotes)
                        .font(Font.cobalt(18, .semibold, relativeTo: .title3))
                        .foregroundStyle(CobaltColor.text)
                        .lineLimit(1)
                    if let seasonalName {
                        Text(seasonalName)
                            .font(CobaltType.captionSmall)
                            .foregroundStyle(CobaltColor.caption)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 6)
                    Image(systemName: Symbol.SevenTv.open)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(CobaltColor.caption)
                }
                if let globalSet, !globalSet.emotes.isEmpty {
                    Text(Copy.SevenTv.globalSummary(
                        count: globalSet.emotes.count,
                        animated: offline.globalAnimatedEmoteCount,
                        bytes: offline.globalDiskBytes
                    ))
                    .font(CobaltType.captionSmall)
                    .foregroundStyle(CobaltColor.caption)
                    .monospacedDigit()

                    LazyVGrid(columns: columns, spacing: 8) {
                        ForEach(globalSet.emotes.prefix(8), id: \.id) { record in
                            VStack(spacing: 3) {
                                EmotePicture(url: record.url, animated: record.animated, side: 40)
                                    .padding(4)
                                    .frame(maxWidth: .infinity)
                                    .background(CobaltColor.elevated, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                                Text(record.name)
                                    .font(CobaltType.badge)
                                    .foregroundStyle(CobaltColor.caption)
                                    .lineLimit(1)
                            }
                        }
                    }
                } else {
                    Text(offline.isSyncingGlobal ? Copy.SevenTv.globalSyncing : Copy.SevenTv.globalNotSynced)
                        .font(CobaltType.captionSmall)
                        .foregroundStyle(CobaltColor.caption)
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(CobaltColor.surface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Copy.SevenTv.globalCardA11y(
            count: globalSet?.emotes.count ?? offline.globalEmoteCount,
            cached: offline.isGlobalFullyCached
        ))
        .accessibilityHint(Copy.SevenTv.seeSetA11y(Copy.SevenTv.globalEmotes))
        .accessibilityAddTraits(.isButton)
        .task(id: offline.globalSyncedAt) {
            globalSet = await model.twitch.cachedGlobalEmoteSet()
            if globalSet == nil && !offline.isSyncingGlobal {
                model.twitch.syncGlobalEmotes(force: false)
            }
        }
    }
}

/// Full filterable grid of 7TV's global emote set (embedded on Mac/wide iPad, or pushed on iPhone).
struct SevenTvGlobalSetView: View {
    let model: AppModel
    var embedded = false

    @State private var globalSet: OfflineEmoteSet?
    @State private var filter = ""
    @Environment(\.shell) private var shell
    @Environment(\.openURL) private var openURL
    @Environment(Pane.self) private var pane: Pane?

    private var offline: OfflineEmoteSetsSnapshot { model.twitch.offlineEmotes }

    private var emotes: [CachedEmoteRecord] {
        globalSet?.emotes ?? []
    }

    private var filtered: [CachedEmoteRecord] {
        let q = filter.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return emotes }
        var starts: [CachedEmoteRecord] = []
        var contains: [CachedEmoteRecord] = []
        for record in emotes {
            let lower = record.name.lowercased()
            if lower.hasPrefix(q) {
                starts.append(record)
            } else if lower.contains(q) {
                contains.append(record)
            }
        }
        return starts + contains
    }

    private var seasonalName: String? {
        guard let name = (offline.globalSetName ?? globalSet?.emoteSetName)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !name.isEmpty,
              name.lowercased() != "global",
              name.lowercased() != "global emotes",
              name.lowercased() != "7tv global"
        else { return nil }
        return name
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            if !emotes.isEmpty {
                SevenTvSearchField(placeholder: Copy.SevenTv.filter(emotes.count), text: $filter)
            }
            content
        }
        .padding(.horizontal, Metrics.gutter)
        .padding(.top, embedded ? 0 : 8)
        .frame(maxWidth: embedded ? .infinity : Metrics.columnMax)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(CobaltColor.bg)
        .modifier(GlobalSetNavChrome(embedded: embedded))
        .task(id: offline.globalSyncedAt) {
            globalSet = await model.twitch.cachedGlobalEmoteSet()
            if globalSet == nil && !offline.isSyncingGlobal {
                model.twitch.syncGlobalEmotes(force: true)
            }
        }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(Copy.SevenTv.globalEmotes)
                        .font(Font.cobalt(embedded ? 20 : 18, .semibold, relativeTo: .title2))
                        .foregroundStyle(CobaltColor.text)
                        .lineLimit(1)
                        .accessibilityAddTraits(.isHeader)
                    if let seasonalName {
                        Text(seasonalName)
                            .font(CobaltType.badge)
                            .foregroundStyle(CobaltColor.caption)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(CobaltColor.elevated, in: Capsule())
                            .lineLimit(1)
                    }
                }
                if !emotes.isEmpty {
                    Text(Copy.SevenTv.globalSummary(
                        count: emotes.count,
                        animated: offline.globalAnimatedEmoteCount,
                        bytes: offline.globalDiskBytes
                    ))
                    .font(CobaltType.captionSmall)
                    .foregroundStyle(CobaltColor.caption)
                    .monospacedDigit()
                } else {
                    Text(Copy.SevenTv.globalSubtitle)
                        .font(CobaltType.captionSmall)
                        .foregroundStyle(CobaltColor.caption)
                }
            }
            Spacer(minLength: 8)
            Button {
                model.twitch.syncGlobalEmotes(force: true)
            } label: {
                HStack(spacing: 5) {
                    if offline.isSyncingGlobal {
                        ProgressView().controlSize(.mini)
                    } else {
                        Image(systemName: Symbol.SevenTv.sync)
                            .font(.system(size: 12, weight: .semibold))
                    }
                    Text(offline.isSyncingGlobal ? Copy.SevenTv.globalSyncing : Copy.SevenTv.globalSync)
                }
            }
            .buttonStyle(.cobaltSecondary(fullWidth: false, compact: true))
            .disabled(offline.isSyncingGlobal)
            .accessibilityIdentifier("seventv.global.sync")
        }
    }

    @ViewBuilder
    private var content: some View {
        if emotes.isEmpty {
            VStack(spacing: 10) {
                if offline.isSyncingGlobal {
                    ProgressView()
                    Text(Copy.SevenTv.globalSyncing)
                        .font(CobaltType.caption)
                        .foregroundStyle(CobaltColor.caption)
                } else {
                    Image(systemName: Symbol.SevenTv.global)
                        .font(.system(size: 28, weight: .regular))
                        .foregroundStyle(CobaltColor.caption)
                    Text(Copy.SevenTv.globalEmpty)
                        .font(CobaltType.caption)
                        .foregroundStyle(CobaltColor.caption)
                    Button(Copy.SevenTv.globalSync, systemImage: Symbol.SevenTv.sync) {
                        model.twitch.syncGlobalEmotes(force: true)
                    }
                    .buttonStyle(.cobaltPrimary(fullWidth: false, compact: true))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(.vertical, 36)
        } else if filtered.isEmpty {
            Text(Copy.SevenTv.globalFilterMiss)
                .font(CobaltType.caption)
                .foregroundStyle(CobaltColor.caption)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 12)
        } else {
            ScrollView {
                DuoAdaptiveGrid(minItemWidth: 72, spacing: 12) {
                    ForEach(filtered, id: \.id) { record in
                        tile(record)
                    }
                }
                .padding(.bottom, 16)
            }
            .scrollDismissesKeyboard(.immediately)
            .refreshable {
                model.twitch.syncGlobalEmotes(force: true)
            }
        }
    }

    private func tile(_ record: CachedEmoteRecord) -> some View {
        Button {
            openEmote(record)
        } label: {
            VStack(spacing: 4) {
                EmotePicture(url: record.url, animated: record.animated, side: 44)
                    .padding(6)
                    .frame(maxWidth: .infinity)
                    .background(CobaltColor.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(alignment: .topTrailing) {
                        if record.zeroWidth {
                            Image(systemName: Symbol.SevenTv.zeroWidth)
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(CobaltColor.caption)
                                .padding(4)
                        }
                    }
                Text(record.name)
                    .font(CobaltType.badge)
                    .foregroundStyle(CobaltColor.text)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(record.name)
        .contextMenu {
            Button(Copy.Twitch.copyName, systemImage: Symbol.Twitch.copy) {
                TwitchPasteboard.copy(record.name)
                shell.showStatus(record.name)
            }
            if model.sevenTv.isLinked, let hit = record.chatEmote.asHit {
                Button(Copy.SevenTv.addToSetAction, systemImage: Symbol.SevenTv.addToSet) {
                    SevenTvEmoteHits.remember(hit)
                    pane?.open(.emoteAddToSet(hit.id))
                }
            }
            if let pageURL = URL(string: "https://7tv.app/emotes/\(record.id)") {
                Button(Copy.SevenTv.openWebsite, systemImage: Symbol.SevenTv.website) {
                    openURL(pageURL)
                }
            }
        }
    }

    private func openEmote(_ record: CachedEmoteRecord) {
        guard let hit = record.chatEmote.asHit else { return }
        SevenTvEmoteHits.remember(hit)
        pane?.open(.emote(hit.id))
    }
}

private struct GlobalSetNavChrome: ViewModifier {
    let embedded: Bool

    func body(content: Content) -> some View {
        if embedded {
            content
        } else {
            content
                .navigationTitle(Copy.SevenTv.globalEmotes)
                #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
                #endif
        }
    }
}
