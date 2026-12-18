import CobaltKit
import SwiftUI
#if os(iOS)
import UIKit
#endif

// The booru tab (APP-API-CONTRACT 72): Danbooru search under this device's own content level (general, sensitive or
// never questionable or explicit) and filters, all applied by the server. A grid of posts; a post opens
// in the screen pane (`BooruPostPage`: the picture, its tags and "save"), and so do the filters (`BooruFiltersPage`). While the screen is mirrored, recorded or on a TV, only general shows (safe mode).

struct BooruScreen: View {
    let model: AppModel
    let tier: Tier

    @State private var text = ""
    @FocusState private var searchFocused: Bool
    @Environment(Pane.self) private var pane: Pane?

    private var store: BooruStore { model.booru }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                feedSwitcher
                switch store.feed {
                case .browse:
                    searchField(prompt: Copy.Booru.searchPrompt, maxTags: BooruQuery.maxTags(for: .browse))
                    if searchFocused, !store.suggestions.isEmpty { suggestions }
                    browseChips
                    if !store.dropped.isEmpty, store.query.order != .new { notice(Copy.Booru.dropped, symbol: Symbol.Booru.filters) }
                case .popular:
                    searchField(prompt: Copy.Booru.popularSearchPrompt, maxTags: BooruQuery.maxTags(for: .popular))
                    if searchFocused, !store.suggestions.isEmpty { suggestions }
                    popularChips
                    if !store.dropped.isEmpty { notice(Copy.Booru.dropped, symbol: Symbol.Booru.filters) }
                case .viewed:
                    viewedDateBar
                    mediaChipsRow
                    viewedMeta
                }
                content
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(maxWidth: 1400, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .scrollDismissesKeyboard(.immediately)
        .refreshable { await store.reload() }
        .background(CobaltColor.bg)
        .navigationTitle(Copy.Booru.title)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button(Copy.Booru.filters, systemImage: Symbol.Booru.filters) { pane?.open(.booruFilters) }
            }
        }
        .task {
            syncText()
            await store.load()
        }
        // a tag picked on a post's page searches from there: the field follows the store's active feed
        .onChange(of: store.query.tags) { _, tags in
            if store.feed == .browse { text = tags }
        }
        .onChange(of: store.popularTags) { _, tags in
            if store.feed == .popular { text = tags }
        }
        .onChange(of: store.feed) { _, _ in
            store.clearSuggestions()
            searchFocused = false
            syncText()
        }
    }

    private func syncText() {
        switch store.feed {
        case .browse: text = store.query.tags
        case .popular: text = store.popularTags
        case .viewed: text = ""
        }
    }

    // MARK: feed switcher (72.13)

    private var feedSwitcher: some View {
        HStack(spacing: 3) {
            ForEach(BooruFeed.allCases, id: \.self) { f in
                let on = store.feed == f
                Button {
                    Task { await store.selectFeed(f) }
                } label: {
                    Text(Copy.Booru.feed(f))
                        .font(CobaltType.caption)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity)
                        .frame(minHeight: 34)
                        .foregroundStyle(on ? CobaltColor.onText : CobaltColor.caption)
                        .background(on ? CobaltColor.text : Color.clear, in: Capsule())
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("booru.feed.\(f.rawValue)")
            }
        }
        .padding(3)
        .background(CobaltColor.surface, in: Capsule())
    }

    // MARK: search

    private func searchField(prompt: String, maxTags: Int) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Image(systemName: Symbol.Booru.search).foregroundStyle(CobaltColor.caption)
                TextField(prompt, text: $text)
                    .textFieldStyle(.plain)
                    .font(CobaltType.body)
                    .autocorrectionDisabled()
                    .focused($searchFocused)
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    .submitLabel(.search)
                    #endif
                    .onSubmit(runSearch)
                    .onChange(of: text) { _, now in
                        if searchFocused { Task { await store.suggest(now) } }
                    }
                if !text.isEmpty {
                    Button(Copy.Booru.close, systemImage: Symbol.Booru.clear) {
                        text = ""
                        runSearch()
                    }
                    .labelStyle(.iconOnly)
                    .foregroundStyle(CobaltColor.caption)
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 12)
            .frame(minHeight: Metrics.hit)
            .background(CobaltColor.surface, in: Capsule())
            let n = BooruQuery(tags: text).tagList.count
            let over = n > maxTags
            let overCopy = store.feed == .popular ? Copy.Booru.tooManyPopularTags : Copy.Booru.tooManyTags
            Text(over ? overCopy : Copy.Booru.tagsUsed(n, max: maxTags))
                .font(CobaltType.captionSmall)
                .foregroundStyle(over ? CobaltColor.errorText : CobaltColor.caption)
                .padding(.leading, 14)
        }
    }

    private var suggestions: some View {
        VStack(spacing: 0) {
            ForEach(store.suggestions) { s in
                Button {
                    var words = text.split(whereSeparator: \.isWhitespace).map(String.init)
                    if !words.isEmpty { words.removeLast() }
                    words.append(s.name)
                    text = words.joined(separator: " ") + " "
                    store.clearSuggestions()
                } label: {
                    HStack {
                        Text(s.name).font(CobaltType.body).foregroundStyle(BooruTagColor.of(s.kind))
                        Spacer()
                        Text(s.count.formatted(.number.notation(.compactName))).font(CobaltType.caption).foregroundStyle(CobaltColor.caption)
                    }
                    .padding(.horizontal, 14)
                    .frame(minHeight: 40)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .background(CobaltColor.surface, in: RoundedRectangle(cornerRadius: Metrics.radius))
    }

    private func runSearch() {
        store.clearSuggestions()
        searchFocused = false
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        if store.feed == .popular {
            Task { await store.setPopular(tags: trimmed) }
            return
        }
        var q = store.query
        q.tags = trimmed
        Task { await store.search(q) }
    }

    // MARK: chips & viewed controls

    private var browseChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                Menu {
                    Picker(Copy.Booru.order, selection: orderBinding) {
                        ForEach(BooruOrder.allCases, id: \.self) { Text(Copy.Booru.order($0)).tag($0) }
                    }
                } label: {
                    BooruChip(text: Copy.Booru.order(store.query.order), dot: nil, on: store.query.order != .new)
                }
                .menuStyle(.button)
                .buttonStyle(.plain)
                if let period = store.query.period {
                    Menu {
                        Picker(Copy.Booru.period, selection: periodBinding) {
                            Text(Copy.Booru.allTime).tag(BooruPeriod?.none)
                            ForEach(BooruPeriod.allCases, id: \.self) { Text(Copy.Booru.period($0)).tag(BooruPeriod?.some($0)) }
                        }
                    } label: {
                        BooruChip(text: Copy.Booru.period(period), dot: nil, on: true)
                    }
                    .menuStyle(.button)
                    .buttonStyle(.plain)
                }
                mediaChipButtons
            }
        }
    }

    private var popularChips: some View {
        VStack(alignment: .leading, spacing: 6) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(BooruPeriod.allCases, id: \.self) { p in
                        Button {
                            Task { await store.setPopular(period: p) }
                        } label: {
                            BooruChip(text: Copy.Booru.period(p), dot: nil, on: store.popularPeriod == p)
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("booru.period.\(p.rawValue)")
                    }
                    Menu {
                        Picker(Copy.Booru.order, selection: popularMetricBinding) {
                            ForEach(BooruPopularMetric.allCases, id: \.self) { Text(Copy.Booru.metric($0)).tag($0) }
                        }
                    } label: {
                        BooruChip(text: Copy.Booru.metric(store.popularMetric), dot: CobaltColor.focus, on: false)
                    }
                    .menuStyle(.button)
                    .buttonStyle(.plain)
                }
            }
            mediaChipsRow
        }
    }

    private var mediaChipsRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                mediaChipButtons
            }
        }
    }

    private var mediaChipButtons: some View {
        ForEach(BooruMedia.allCases, id: \.self) { m in
            Button {
                var q = store.query
                q.media = q.media == m ? nil : m
                Task { await store.search(q) }
            } label: {
                BooruChip(text: Copy.Booru.media(m), dot: nil, on: store.query.media == m)
            }
            .buttonStyle(.plain)
        }
    }

    private var viewedDateBar: some View {
        HStack(spacing: 8) {
            Button {
                Task { await store.stepViewedDay(1) }
            } label: {
                Image(systemName: Symbol.Booru.prev)
                    .font(.system(size: 13, weight: .semibold))
                    .frame(width: 36, height: 36)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(CobaltColor.text)
            .accessibilityLabel(Copy.Booru.prevDay)
            .accessibilityIdentifier("booru.viewed.prev")

            Spacer(minLength: 4)

            Text(Copy.Booru.viewedDateTitle(daysAgo: store.viewedDaysAgo))
                .font(CobaltType.caption)
                .foregroundStyle(CobaltColor.text)
                .lineLimit(1)

            Spacer(minLength: 4)

            Button {
                Task { await store.stepViewedDay(-1) }
            } label: {
                Image(systemName: Symbol.Booru.next)
                    .font(.system(size: 13, weight: .semibold))
                    .frame(width: 36, height: 36)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(store.viewedDaysAgo == 0 ? CobaltColor.disabledInk.opacity(0.45) : CobaltColor.text)
            .disabled(store.viewedDaysAgo == 0)
            .accessibilityLabel(Copy.Booru.nextDay)
            .accessibilityIdentifier("booru.viewed.next")
        }
        .padding(.horizontal, 6)
        .frame(minHeight: Metrics.hit)
        .background(CobaltColor.surface, in: Capsule())
    }

    private var viewedMeta: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(Copy.Booru.viewedSiteWide)
                .font(CobaltType.captionSmall)
                .foregroundStyle(CobaltColor.caption)
            if store.phase == .loaded, store.viewedTotal > 0 {
                Text(Copy.Booru.viewedSummary(kept: store.posts.count, total: store.viewedTotal))
                    .font(CobaltType.captionSmall)
                    .foregroundStyle(CobaltColor.caption)
            }
        }
        .padding(.leading, 4)
    }

    private var orderBinding: Binding<BooruOrder> {
        Binding(get: { store.query.order }, set: { o in
            var q = store.query
            q.order = o
            Task { await store.search(q) }
        })
    }

    private var periodBinding: Binding<BooruPeriod?> {
        Binding(get: { store.query.period }, set: { p in
            var q = store.query
            q.period = p
            Task { await store.search(q) }
        })
    }

    private var popularMetricBinding: Binding<BooruPopularMetric> {
        Binding(get: { store.popularMetric }, set: { m in
            Task { await store.setPopular(metric: m) }
        })
    }

    private func notice(_ text: String, symbol: String) -> some View {
        Label(text, systemImage: symbol)
            .font(CobaltType.caption)
            .foregroundStyle(CobaltColor.caption)
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(CobaltColor.surface, in: RoundedRectangle(cornerRadius: Metrics.radius))
    }

    // MARK: the grid

    private var loadingLine: some View {
        Text(Copy.Booru.loading).font(CobaltType.body).foregroundStyle(CobaltColor.caption).padding(.top, 30)
            .frame(maxWidth: .infinity)
    }

    @ViewBuilder private var content: some View {
        switch store.phase {
        case .idle:
            loadingLine
        case .loading where store.posts.isEmpty && store.viewedFallbackPosts.isEmpty:
            loadingLine
        case .failed(let code):
            VStack(spacing: 10) {
                Text(Copy.Booru.failure(code, feed: store.feed)).font(CobaltType.body).foregroundStyle(CobaltColor.caption)
                    .multilineTextAlignment(.center)
                if code != "error.booru.too_many_tags" {
                    Button(Copy.Booru.retry, systemImage: Symbol.Booru.retry) { Task { await store.reload() } }
                        .buttonStyle(.cobaltSecondary(fullWidth: false, compact: true))
                }
            }
            .padding(.top, 30)
            .frame(maxWidth: .infinity)
        default:
            if store.feed == .viewed {
                viewedContent
            } else if store.posts.isEmpty {
                VStack(spacing: 4) {
                    Text(Copy.Booru.empty).font(CobaltType.bodyMedium)
                    Text(Copy.Booru.emptyHint).font(CobaltType.caption).foregroundStyle(CobaltColor.caption)
                }
                .padding(.top, 30)
                .frame(maxWidth: .infinity)
            } else {
                grid
            }
        }
    }

    private var viewedContent: some View {
        VStack(alignment: .leading, spacing: 14) {
            if store.posts.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text(Copy.Booru.viewedEmpty).font(CobaltType.bodyMedium)
                    Text(Copy.Booru.viewedEmptyHint).font(CobaltType.caption).foregroundStyle(CobaltColor.caption)
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(CobaltColor.surface, in: RoundedRectangle(cornerRadius: Metrics.radius))
            } else {
                DuoAdaptiveGrid(minItemWidth: tier == .compact ? 108 : 150, spacing: 4) {
                    ForEach(store.posts) { post in
                        tile(for: post, rank: store.viewedRanks[post.id], stat: nil)
                    }
                }
            }
            if !store.viewedFallbackPosts.isEmpty {
                Divider().overlay(CobaltColor.hairline).padding(.top, 2)
                Button {
                    Task { await store.jumpToPopularToday() }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: Symbol.Booru.popularJump)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(CobaltColor.caption)
                        Text(Copy.Booru.popularToday)
                            .font(CobaltType.caption)
                            .foregroundStyle(CobaltColor.text)
                        Spacer(minLength: 4)
                        Image(systemName: Symbol.Booru.next)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(CobaltColor.caption)
                    }
                    .padding(.horizontal, 2)
                    .frame(minHeight: 32)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("booru.viewed.popularToday")

                DuoAdaptiveGrid(minItemWidth: tier == .compact ? 108 : 150, spacing: 4) {
                    ForEach(store.viewedFallbackPosts) { post in
                        tile(for: post, rank: nil, stat: (symbol: Symbol.Booru.score, text: Copy.Booru.score(post.score)))
                    }
                }
            }
        }
    }

    private var grid: some View {
        VStack(spacing: 12) {
            DuoAdaptiveGrid(minItemWidth: tier == .compact ? 108 : 150, spacing: 4) {
                ForEach(store.posts) { post in
                    tile(for: post, rank: nil, stat: popularStat(for: post))
                        .onAppear {
                            if post.id == store.posts.last?.id { Task { await store.loadMore() } }
                        }
                }
            }
            if store.hidden.byFilters > 0 {
                Text(Copy.Booru.hidden(store.hidden.byFilters)).font(CobaltType.captionSmall).foregroundStyle(CobaltColor.caption)
            }
            if store.loadingMore {
                ProgressView().padding(8)
            } else if store.nextPage != nil {
                Button(Copy.Booru.more) { Task { await store.loadMore() } }
                    .buttonStyle(.cobaltSecondary(fullWidth: false, compact: true))
            }
        }
    }

    private func popularStat(for post: BooruPost) -> (symbol: String, text: String)? {
        guard store.feed == .popular else { return nil }
        switch store.popularMetric {
        case .score: return (symbol: Symbol.Booru.score, text: Copy.Booru.score(post.score))
        case .favs: return (symbol: Symbol.Booru.favs, text: Copy.Booru.favs(post.favs))
        }
    }

    private func tile(for post: BooruPost, rank: Int?, stat: (symbol: String, text: String)?) -> some View {
        BooruTile(post: post, covered: post.blur && !store.revealed.contains(post.id), rank: rank, stat: stat) {
            if post.blur && !store.revealed.contains(post.id) {
                store.reveal(post.id)
            } else {
                pane?.open(.booruPost(post.id))
            }
        }
    }
}

// MARK: - pieces

struct BooruChip: View {
    let text: String
    let dot: Color?
    let on: Bool

    var body: some View {
        HStack(spacing: 5) {
            if let dot { Circle().fill(dot).frame(width: 8, height: 8) }
            Text(text).font(CobaltType.caption).lineLimit(1)
        }
        .padding(.horizontal, 11)
        .frame(minHeight: 32)
        .foregroundStyle(on ? CobaltColor.onText : CobaltColor.text)
        .background(on ? CobaltColor.text : CobaltColor.surface, in: Capsule())
        .contentShape(Capsule())
    }
}

enum BooruTagColor {
    static func of(_ k: BooruSuggestion.Kind) -> Color {
        switch k {
        case .artist: return Color(hex: 0xff8a8a)
        case .character: return Color(hex: 0x62d36f)
        case .copyright: return CobaltColor.collectionSet
        case .meta: return CobaltColor.collection
        case .general: return CobaltColor.text
        }
    }
}

/// One post in the grid: its thumbnail, or a cover when a theme set to blur matched (tap shows it).
struct BooruTile: View {
    let post: BooruPost
    let covered: Bool
    var rank: Int? = nil
    var stat: (symbol: String, text: String)? = nil
    let tap: () -> Void

    var body: some View {
        Button(action: tap) {
            Color.clear
                .aspectRatio(3 / 4, contentMode: .fit)
                .overlay {
                    AsyncImage(url: post.thumbUrl) { phase in
                        if let image = phase.image {
                            image.resizable().scaledToFill()
                        } else {
                            LinearGradient(colors: [CobaltColor.frameTop, CobaltColor.frameBottom], startPoint: .top, endPoint: .bottom)
                        }
                    }
                    .blur(radius: covered ? 22 : 0)
                    .mediaMask()
                }
                .overlay {
                    if covered {
                        ZStack {
                            CobaltColor.scrim
                            Label(Copy.Booru.tapToShow, systemImage: Symbol.Booru.blur)
                                .font(CobaltType.captionSmall)
                                .foregroundStyle(CobaltColor.badgeInk)
                        }
                    }
                }
                .overlay(alignment: .topLeading) {
                    if let rank {
                        Text(Copy.Booru.rank(rank))
                            .font(CobaltType.badge)
                            .foregroundStyle(CobaltColor.badgeInk)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 3)
                            .background(CobaltColor.badgeBack, in: Capsule())
                            .padding(6)
                    }
                }
                .overlay(alignment: .bottomLeading) {
                    if let stat {
                        HStack(spacing: 3) {
                            Image(systemName: stat.symbol).font(.system(size: 9, weight: .semibold))
                            Text(stat.text).font(CobaltType.badge)
                        }
                        .foregroundStyle(CobaltColor.badgeInk)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .background(CobaltColor.badgeBack, in: Capsule())
                        .padding(6)
                    }
                }
                .overlay(alignment: .bottomTrailing) {
                    if post.media != .image {
                        Image(systemName: post.media == .video ? Symbol.Booru.video : Symbol.Booru.animated)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(CobaltColor.badgeInk)
                            .padding(5)
                            .background(CobaltColor.badgeBack, in: Circle())
                            .padding(6)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: Metrics.thumbRadius))
                .contentShape(RoundedRectangle(cornerRadius: Metrics.thumbRadius))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(post.tags.character.first ?? post.tags.general.prefix(3).joined(separator: ", "))
        .accessibilityIdentifier("booru.tile")
    }
}
