import Foundation
import Observation

/// The booru tab (APP-API-CONTRACT 72): this device's settings (only the blacklist is still one), the search and its pages.
/// General only (72.9): every request asks for general, and the server applies it with the hard block, the themes (always
/// hidden) and the blacklist; this model only asks and assigns what changed.
@MainActor @Observable
public final class BooruStore {
    public enum Phase: Equatable, Sendable {
        case idle
        case loading
        case loaded
        /// The search failed with this code (`error.booru.*`, a network code).
        case failed(String)
    }

    public private(set) var settings: BooruSettings?
    public private(set) var settingsLoaded = false
    public private(set) var settingsError: String?
    public private(set) var posts: [BooruPost] = []
    public private(set) var hidden = BooruHidden()
    public private(set) var phase: Phase = .idle
    public private(set) var loadingMore = false
    public private(set) var nextPage: Int?
    public private(set) var dropped: [String] = []
    /// The level the last page was filtered at (general).
    public private(set) var pageLevel: BooruLevel?
    public private(set) var suggestions: [BooruSuggestion] = []
    /// Posts the owner tapped to reveal (blurred ones), for this visit only.
    public private(set) var revealed: Set<Int> = []

    /// Active top-level feed (`browse`, `popular`, `viewed`, APP-API-CONTRACT 72.13).
    public private(set) var feed: BooruFeed = .browse
    /// Time window for the `popular` feed (`today`, `week`, `month`).
    public private(set) var popularPeriod: BooruPeriod = .day
    /// Ranking metric for the `popular` feed (`score` or `favourites`).
    public private(set) var popularMetric: BooruPopularMetric = .score
    /// Optional single tag filter on the `popular` feed (kept separate from `browse`'s 2-tag search).
    public private(set) var popularTags: String = ""
    /// Single-day offset for the `viewed` feed (`0` = today in Danbooru's timezone, `1` = yesterday).
    public private(set) var viewedDaysAgo: Int = 0
    /// Calendar date (`YYYY-MM-DD`, America/New_York) of the loaded `viewed` slice.
    public private(set) var viewedDate: String = BooruViewedDate.dateString(daysAgo: 0)
    /// How many raw posts Danbooru returned for that day's top-viewed list before filtering (typically 100).
    public private(set) var viewedTotal: Int = 0
    /// Original 1-based Danbooru view rank keyed by `post.id` for the surviving general posts.
    public private(set) var viewedRanks: [Int: Int] = [:]
    /// Preview of `popular · today` general posts shown beneath sparse or empty single-day `viewed` results.
    public private(set) var viewedFallbackPosts: [BooruPost] = []

    /// The browse search and shared refinements (`minScore`, `media`, `shape`). Change it with `search(_:)`.
    public private(set) var query = BooruQuery()
    /// The effective query for the active feed.
    public var activeQuery: BooruQuery {
        switch feed {
        case .browse:
            return query
        case .popular:
            return BooruQuery(
                tags: popularTags,
                order: popularMetric.order,
                period: popularPeriod,
                minScore: query.minScore,
                media: query.media,
                shape: query.shape)
        case .viewed:
            return BooruQuery(
                tags: "",
                order: .new,
                period: nil,
                minScore: query.minScore,
                media: query.media,
                shape: query.shape)
        }
    }
    /// The level asked for: always general (72.9), so Danbooru is asked for general posts only.
    var askedLevel: BooruLevel? { .general }
    public var available: Bool { client != nil }

    /// Finds a post in the main grid or in viewed's `popular today` fallback strip.
    public func post(id: Int) -> BooruPost? {
        posts.first { $0.id == id } ?? viewedFallbackPosts.first { $0.id == id }
    }

    /// The post may be shown: general only (72.9). The pane's post page asks this. Only the level is judged here: themes
    /// and the blacklist are the server's, and a post a new search merely left out of the grid is still allowed.
    public func allows(_ post: BooruPost) -> Bool {
        BooruLevel.shows(post.rating, at: .general)
    }

    @ObservationIgnored private let ctx: PipelineContext
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var suggestGeneration = 0
    private var client: (any BooruClient)? { ctx.client as? any BooruClient }

    init(context: PipelineContext) {
        self.ctx = context
    }

    // MARK: find a picture's booru post (72.11)

    /// The booru posts `jpeg` is, general only, best first; empty when none is close. Slow (iqdb.org, about 40 s).
    public func find(jpeg: Data) async throws -> [BooruMatch] {
        guard let client else { throw PipelineFailure.unsupported }
        return try await client.booruFind(jpeg: jpeg)
    }

    /// Links the library post `item` belongs to with `match`: its link becomes the Danbooru page.
    public func link(item: String, match: BooruMatch) async throws -> BooruCredit {
        guard let client else { throw PipelineFailure.unsupported }
        return try await client.booruLink(item: item, match: match)
    }

    /// Reads the settings once, then the first page of the current search.
    public func load() async {
        if !settingsLoaded { await loadSettings() }
        if phase == .idle { await reload() }
    }

    public func loadSettings() async {
        guard let client else {
            settingsLoaded = true
            return
        }
        do {
            let s = try await client.booruSettings()
            if s != settings { settings = s }
            settingsError = nil
        } catch {
            settingsError = Self.code(error)
        }
        settingsLoaded = true
    }

    /// Changes the device's settings. Returns false (and keeps the old ones) when the server refused.
    @discardableResult
    public func update(_ patch: BooruSettingsPatch) async -> Bool {
        guard let client else { return false }
        do {
            let s = try await client.updateBooruSettings(patch)
            let changed = s != settings
            if changed { settings = s }
            settingsError = nil
            // new filters: start the grid over (blank, loading, page 1) so the change is plain to see
            if changed { await reload(fresh: true) }
            return true
        } catch {
            settingsError = Self.code(error)
            return false
        }
    }

    /// Adds one tag to the blacklist as its own line.
    @discardableResult
    public func blacklist(tag: String) async -> Bool {
        let current = settings?.blacklist ?? ""
        let lines = current.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        guard !lines.contains(tag) else { return true }
        let next = current.isEmpty ? tag : current.hasSuffix("\n") ? current + tag : current + "\n" + tag
        return await update(BooruSettingsPatch(blacklist: next))
    }

    /// Runs a new search from page 1 (in the active feed, or updates shared refinements).
    public func search(_ query: BooruQuery) async {
        self.query = query
        await reload()
    }

    /// Switches to `browse` and searches `query` (used when tapping a tag inside `BooruPostPage`).
    public func searchInBrowse(_ query: BooruQuery) async {
        self.query = query
        let switched = feed != .browse
        feed = .browse
        await reload(fresh: switched)
    }

    /// Switches between `browse`, `popular` and `viewed` (72.13).
    public func selectFeed(_ next: BooruFeed) async {
        guard feed != next else { return }
        feed = next
        await reload(fresh: true)
    }

    /// Updates `popular` feed controls and reloads it.
    public func setPopular(period: BooruPeriod? = nil, metric: BooruPopularMetric? = nil, tags: String? = nil) async {
        if let period { popularPeriod = period }
        if let metric { popularMetric = metric }
        if let tags { popularTags = tags }
        let switched = feed != .popular
        feed = .popular
        await reload(fresh: switched)
    }

    /// Steps the single-day `viewed` feed (`+1` = one day earlier, `-1` = one day newer toward today).
    public func stepViewedDay(_ delta: Int) async {
        let next = max(0, min(365, viewedDaysAgo + delta))
        guard next != viewedDaysAgo || feed != .viewed else { return }
        viewedDaysAgo = next
        viewedDate = BooruViewedDate.dateString(daysAgo: next)
        feed = .viewed
        await reload(fresh: true)
    }

    /// Jumps from `viewed`'s fallback strip straight into the full `popular · today` feed.
    public func jumpToPopularToday() async {
        popularPeriod = .day
        popularTags = ""
        feed = .popular
        await reload(fresh: true)
    }

    /// Page 1 again. `fresh` drops the posts shown first, so the grid shows loading instead of the old filters' posts.
    public func reload(fresh: Bool = false) async {
        guard let client else { return }
        generation += 1
        let gen = generation
        let currentFeed = feed
        let active = activeQuery
        if currentFeed != .viewed, active.tagList.count > BooruQuery.maxTags(for: currentFeed) {
            phase = .failed("error.booru.too_many_tags")
            return
        }
        if fresh {
            posts = []
            hidden = BooruHidden()
            nextPage = nil
            viewedTotal = 0
            viewedRanks = [:]
            viewedFallbackPosts = []
        }
        phase = .loading
        revealed = []
        if currentFeed == .viewed {
            let requestedDate = viewedDaysAgo == 0 ? nil : BooruViewedDate.dateString(daysAgo: viewedDaysAgo)
            do {
                let page = try await client.booruViewed(date: requestedDate, refine: active, level: askedLevel)
                guard gen == generation else { return }
                posts = page.posts
                hidden = page.hidden
                viewedTotal = page.total
                viewedRanks = page.ranks
                viewedDate = page.date
                nextPage = nil
                dropped = []
                pageLevel = page.level
                phase = .loaded
                if page.posts.count < 6 {
                    let fallbackQuery = BooruQuery(
                        tags: "", order: .score, period: .day,
                        minScore: query.minScore, media: query.media, shape: query.shape)
                    let fallback = try? await client.booruPosts(fallbackQuery, page: 1, level: askedLevel)
                    guard gen == generation else { return }
                    if let fallback {
                        let shown = Set(page.posts.map(\.id))
                        viewedFallbackPosts = Array(fallback.posts.filter { !shown.contains($0.id) }.prefix(6))
                    } else {
                        viewedFallbackPosts = []
                    }
                } else {
                    viewedFallbackPosts = []
                }
            } catch {
                guard gen == generation else { return }
                phase = .failed(Self.code(error))
            }
            return
        }
        viewedTotal = 0
        viewedRanks = [:]
        viewedFallbackPosts = []
        do {
            let page = try await client.booruPosts(active, page: 1, level: askedLevel)
            guard gen == generation else { return }
            posts = page.posts
            hidden = page.hidden
            nextPage = page.nextPage
            dropped = page.dropped
            pageLevel = page.level
            phase = .loaded
            // a page the filters emptied: read on, so the grid is not blank while more exists
            if page.posts.count < 12, page.nextPage != nil { await loadMore() }
        } catch {
            guard gen == generation else { return }
            phase = .failed(Self.code(error))
        }
    }

    /// The next page, appended. Up to three pages are read in one go when the filters keep emptying them.
    public func loadMore() async {
        guard let client, feed != .viewed, let start = nextPage, !loadingMore, phase == .loaded else { return }
        loadingMore = true
        defer { loadingMore = false }
        let gen = generation
        let active = activeQuery
        var page = start
        var added = 0
        for _ in 0..<3 {
            guard let next = try? await client.booruPosts(active, page: page, level: askedLevel), gen == generation else { return }
            let known = Set(posts.map(\.id))
            let fresh = next.posts.filter { !known.contains($0.id) }
            posts.append(contentsOf: fresh)
            hidden = hidden + next.hidden
            nextPage = next.nextPage
            added += fresh.count
            guard added < 12, let n = next.nextPage else { break }
            page = n
        }
    }

    public func reveal(_ id: Int) { revealed.insert(id) }

    /// Tag suggestions for the last word typed.
    public func suggest(_ text: String) async {
        suggestGeneration += 1
        let gen = suggestGeneration
        let word = text.split(whereSeparator: \.isWhitespace).last.map(String.init) ?? ""
        guard let client, word.count >= 2, !text.hasSuffix(" ") else {
            if !suggestions.isEmpty { suggestions = [] }
            return
        }
        try? await Task.sleep(for: .milliseconds(180))
        guard gen == suggestGeneration else { return }
        let found = (try? await client.booruAutocomplete(word)) ?? []
        guard gen == suggestGeneration else { return }
        if found != suggestions { suggestions = found }
    }

    public func clearSuggestions() {
        suggestGeneration += 1
        if !suggestions.isEmpty { suggestions = [] }
    }

    func reset() {
        generation += 1
        settings = nil
        settingsLoaded = false
        posts = []
        hidden = BooruHidden()
        phase = .idle
        nextPage = nil
        viewedTotal = 0
        viewedRanks = [:]
        viewedFallbackPosts = []
        viewedDaysAgo = 0
        viewedDate = BooruViewedDate.dateString(daysAgo: 0)
    }

    static func code(_ error: Error) -> String {
        switch error as? CobaltError {
        case .api(let code, _): return code
        case .network: return "error.network"
        default: return "error.booru.generic"
        }
    }
}
