import Foundation
import Testing
@testable import CobaltKit

// The booru tab (APP-API-CONTRACT 72): the wire shapes, the tag count and the store against the preview client.
@Suite struct BooruTests {
    @Test func levelsHaveNoExplicit() {
        #expect(BooruLevel.allCases.map(\.rawValue) == ["g", "s"])
        #expect(BooruLevel(rawValue: "e") == nil)
        #expect(BooruLevel.general < .sensitive)
    }

    @Test func countsOnlyRealTags() {
        let q = BooruQuery(tags: "Hatsune_Miku  umbrella rating:e status:any")
        #expect(q.tagList == ["hatsune_miku", "umbrella"])
        #expect(!q.tooManyTags)
        #expect(BooruQuery(tags: "a b c").tooManyTags)
        let items = BooruQuery(tags: "a", order: .popular, minScore: 10, media: .image, shape: .tall).items(page: 2, level: .general)
        #expect(items.map(\.0) == ["tags", "page", "order", "level", "min_score", "media", "shape"])
        #expect(items.map(\.1) == ["a", "2", "popular", "g", "10", "image", "tall"])
    }

    @Test func decodesThePage() throws {
        let json = """
        {"status":"success","level":"s","posts":[{"id":7,"rating":"s","blur":true,"media":"image","ext":"png","width":800,
        "height":1200,"size":1000,"score":10,"favs":5,"created_at":"2026-11-18T10:00:00.000+09:00","source":null,
        "page_url":"https://danbooru.donmai.us/posts/7","thumb_url":"https://cdn.donmai.us/360x360/a.webp",
        "sample_url":"https://cdn.donmai.us/sample/a.jpg","file_url":"https://cdn.donmai.us/original/a.png",
        "tags":{"artist":["x"],"character":[],"copyright":[],"general":["rain"],"meta":[]}}],
        "hidden":{"level":2,"theme":1,"blacklist":0,"refine":0,"blocked":1},"next_page":2,"dropped":["order"]}
        """
        let page = try CobaltJSON.decoder().decode(BooruPage.self, from: Data(json.utf8))
        #expect(page.level == .sensitive && page.nextPage == 2 && page.dropped == ["order"])
        #expect(page.posts.first?.blur == true && page.posts.first?.pageUrl.absoluteString == "https://danbooru.donmai.us/posts/7")
        #expect(page.hidden.byFilters == 1)
    }

    @Test func decodesTheSettings() throws {
        let json = """
        {"status":"success","level":"q","levels":["g","s","q"],"themes":{"partial":"blur","violence":"hide"},
        "theme_list":[{"id":"partial","label":"partial nudity","detail":"d","default":"blur","min_level":"q","tags":["topless"]}],
        "blacklist":"rain","updated_at":5}
        """
        let s = try CobaltJSON.decoder().decode(BooruSettings.self, from: Data(json.utf8))
        // an old server's "q" reads as sensitive, the highest level now
        #expect(s.level == .sensitive && s.blacklist == "rain" && s.updatedAt == 5)
        #expect(s.themes["partial"] == .blur)
        #expect(s.themeList.first?.minLevel == .sensitive)
        #expect(BooruSettingsPatch(level: .general, themes: ["partial": .hide]).json["level"] as? String == "g")
    }

    @MainActor @Test func storeAsksForGeneralOnly() async {
        let model = AppModel.preview(.happy)
        let store = model.booru
        await store.load()
        #expect(store.phase == .loaded)
        #expect(!store.posts.isEmpty)
        #expect(store.askedLevel == .general)
        #expect(store.pageLevel == .general)
        #expect(store.posts.allSatisfy { $0.rating == .general })
    }

    @Test func creditKeepsThePageAndTheArtist() throws {
        let json = #"""
        {"id":7,"rating":"g","blur":false,"media":"image","ext":"png","width":10,"height":10,"size":1,"score":3,"favs":42,
         "created_at":"2024-01-02T03:04:05.678-05:00","source":"https://www.pixiv.net/artworks/99",
         "page_url":"https://danbooru.donmai.us/posts/7","thumb_url":"https://cdn.donmai.us/t.jpg","sample_url":"https://cdn.donmai.us/s.jpg",
         "file_url":"https://cdn.donmai.us/original/f.png",
         "tags":{"artist":["mochi_(artist)"],"character":["hatsune_miku"],"copyright":["vocaloid"],"general":[],"meta":[]}}
        """#
        let d = JSONDecoder()
        d.keyDecodingStrategy = .convertFromSnakeCase
        let post = try d.decode(BooruPost.self, from: Data(json.utf8))
        let c = BooruCredit(post: post)
        #expect(c.page.absoluteString == "https://danbooru.donmai.us/posts/7")
        #expect(c.artist == "mochi_(artist)" && c.source == "https://www.pixiv.net/artworks/99" && c.title == "hatsune miku")
        #expect(c.postedAt == 1_704_182_645_678 && c.favs == 42)
        var o = StudioCreateOptions()
        o.booru = c
        let body = o.body(link: post.fileUrl)
        #expect(body["url"] as? String == "https://cdn.donmai.us/original/f.png")
        #expect((body["booru"] as? [String: Any])?["page"] as? String == "https://danbooru.donmai.us/posts/7")
    }

    @Test func iqdbPageParses() {
        let html = """
        <div><table><tr><th>Your image</th></tr><tr><td class='image'><img src='/thu/x.jpg'></td></tr><tr><td>850×973 JPEG</td></tr></table>
        <table><tr><th>Best match</th></tr><tr><td class='image'><a href="//danbooru.donmai.us/posts/5001000"><img src='/danbooru/d/8/9/a.jpg' alt="Rating: s Score: 2 Tags: 1girl"></a></td></tr><tr><td>900×1030 [Safe]</td></tr><tr><td>97% similarity</td></tr></table>
        <table><tr><th>Possible match</th></tr><tr><td class='image'><a href="//danbooru.donmai.us/posts/9310510"><img src='b.jpg'></a></td></tr><tr><td>57% similarity</td></tr></table>
        <table><tr><th>Possible match</th></tr><tr><td class='image'><a href="//danbooru.donmai.us/posts/7831511"><img src='c.jpg'></a></td></tr><tr><td>62% similarity</td></tr></table>
        <table><tr><th>Additional match</th></tr><tr><td class='image'><a href="//danbooru.donmai.us/posts/5001000"><img src='d.jpg'></a></td></tr><tr><td>90% similarity</td></tr></table></div>
        """
        let found = Iqdb.parse(html: html)
        #expect(found.map(\.post) == [5001000, 7831511])
        #expect(found.map(\.similarity) == [97, 62])
        #expect(Iqdb.parse(html: "<p>No relevant matches</p>").isEmpty)
        let req = Iqdb.request(jpeg: Data([0xff, 0xd8]), boundary: "B")
        #expect(req.httpMethod == "POST" && req.url == Iqdb.url)
        let body = String(decoding: req.httpBody ?? Data(), as: UTF8.self)
        #expect(body.contains("name=\"service[]\"\r\n\r\n1\r\n") && body.contains("name=\"file\"; filename=\"picture.jpg\""))
    }

    @Test func sureMatchIsNinetyOrMore() {
        let p = PreviewBooru.post(1, level: .general)
        #expect(BooruMatch(post: p, similarity: 90).isSure)
        #expect(!BooruMatch(post: p, similarity: 89).isSure)
    }

    @Test func danbooruSearchAnswerParses() {
        let list: [[String: Any]] = [
            ["post_id": 12, "score": 71.4, "post": ["id": 12, "rating": "g"]],
            ["post_id": 34, "score": 96.6],
            ["post_id": 12, "score": 50.0],
            ["post_id": 56, "score": 40.2],
            ["score": 99.0],
        ]
        let found = DanbooruAccount.parse(list)
        #expect(found.map(\.post) == [34, 12])
        #expect(found.map(\.similarity) == [97, 71])
        #expect(found[1].object?["rating"] as? String == "g" && found[0].object == nil)
        let a = DanbooruAccount(login: " mochi ", apiKey: "k3y\n")
        #expect(a.login == "mochi" && a.authorization == "Basic " + Data("mochi:k3y".utf8).base64EncodedString())
    }

    @Test func levelShowsNoHigherThanAsked() {
        #expect(BooruLevel.shows(.general, at: .general))
        #expect(!BooruLevel.shows(.sensitive, at: .general))
        #expect(BooruLevel.shows(.sensitive, at: .sensitive))
        #expect(BooruLevel.shows(.general, at: .sensitive))
        #expect(BooruLevel.shows(.sensitive, at: nil))
    }

    /// A post open in the pane is judged by the store: general only (72.9), whatever the device's old settings said.
    @MainActor @Test func storeAllowsGeneralOnly() async throws {
        let model = AppModel.preview(.happy)
        let store = model.booru
        await store.load()
        let general = try #require(store.posts.first { $0.rating == .general })
        #expect(store.allows(general))
        var sensitive = general
        sensitive.rating = .sensitive
        #expect(!store.allows(sensitive))
    }

    @Test func periodAndViewedDateHelpers() {
        #expect(BooruPeriod.day.danbooruTag == "age:<1d")
        #expect(BooruPeriod.week.danbooruTag == "age:<1w")
        #expect(BooruPeriod.month.danbooruTag == "age:<1mo")
        #expect(BooruOrder.popular.danbooruTag(for: nil) == "order:rank")
        #expect(BooruOrder.popular.danbooruTag(for: .week) == "order:score")
        #expect(BooruOrder.favs.danbooruTag(for: .month) == "order:favcount")
        #expect(BooruQuery.maxTags(for: .browse) == 2)
        #expect(BooruQuery.maxTags(for: .popular) == 1)
        #expect(BooruQuery.maxTags(for: .viewed) == 0)

        let items = BooruQuery(tags: "miku", order: .score, period: .week).items(page: 1, level: .general)
        #expect(items.contains { $0.0 == "period" && $0.1 == "week" })

        // 2026-12-18T00:15:00Z is 2026-12-17 19:15 EST in Danbooru's America/New_York timezone
        let instant = Date(timeIntervalSince1970: 1_797_552_900)
        #expect(BooruViewedDate.dateString(daysAgo: 0, now: instant) == "2026-12-17")
        #expect(BooruViewedDate.dateString(daysAgo: 1, now: instant) == "2026-12-16")
        #expect(BooruViewedDate.shortLabel(daysAgo: 0, now: instant) == "dec 17")
        #expect(BooruViewedDate.shortLabel(daysAgo: 1, now: instant) == "dec 16")
    }

    @MainActor @Test func storeSwitchesPopularAndViewedFeeds() async throws {
        let model = AppModel.preview(.happy)
        let store = model.booru
        await store.load()
        #expect(store.feed == .browse)

        // Popular feed: 1 tag allowed, 2 tags rejected
        await store.setPopular(period: .week, metric: .favs, tags: "hatsune_miku")
        #expect(store.feed == .popular)
        #expect(store.activeQuery.order == .favs)
        #expect(store.activeQuery.period == .week)
        #expect(store.phase == .loaded && !store.posts.isEmpty)

        await store.setPopular(tags: "a b")
        #expect(store.phase == .failed("error.booru.too_many_tags"))

        // Viewed feed: single-day slice with original ranks + popular today fallback
        await store.selectFeed(.viewed)
        #expect(store.feed == .viewed)
        #expect(store.phase == .loaded)
        #expect(store.viewedTotal == 100)
        #expect(store.posts.count == 2)
        #expect(store.viewedRanks[store.posts[0].id] == 14)
        #expect(store.viewedRanks[store.posts[1].id] == 63)
        #expect(!store.viewedFallbackPosts.isEmpty)
        let fallback = try #require(store.viewedFallbackPosts.first)
        #expect(store.post(id: fallback.id) == fallback)

        // Stepping back a day updates offset and keeps bounds
        await store.stepViewedDay(1)
        #expect(store.viewedDaysAgo == 1)
        await store.stepViewedDay(-5)
        #expect(store.viewedDaysAgo == 0)

        // Jump to popular today switches cleanly
        await store.jumpToPopularToday()
        #expect(store.feed == .popular)
        #expect(store.popularPeriod == .day)
        #expect(store.popularTags.isEmpty)
    }
}
