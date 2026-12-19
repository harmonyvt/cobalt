import CoreGraphics
import Foundation
import Testing
@testable import CobaltKit

@Suite("Twitch VODs, 7TV Chat Replay & Clipping")
struct TwitchVODTests {

    // MARK: - Address & Timestamp Parsing

    @Test("TwitchVODAddress parses URL shapes, scheme-less input, vod: prefix, and ?t= timestamps")
    func parsesVODAddressesAndTimestamps() {
        #expect(
            TwitchVODAddress.parse("https://www.twitch.tv/videos/2198765432?t=1h14m19s")
                == TwitchVODAddress(videoID: "2198765432", startSeconds: 4459)
        )
        #expect(
            TwitchVODAddress.parse("twitch.tv/videos/2198765432?t=14m19s")
                == TwitchVODAddress(videoID: "2198765432", startSeconds: 859)
        )
        #expect(
            TwitchVODAddress.parse("https://m.twitch.tv/ludwig/video/2198765432?t=95s")
                == TwitchVODAddress(videoID: "2198765432", startSeconds: 95, channelHint: "ludwig")
        )
        #expect(
            TwitchVODAddress.parse("https://twitch.tv/LUDWIG/v/2198765432?t=120")
                == TwitchVODAddress(videoID: "2198765432", startSeconds: 120, channelHint: "ludwig")
        )
        #expect(
            TwitchVODAddress.parse("vod:2198765432")
                == TwitchVODAddress(videoID: "2198765432")
        )

        // Rejects non-VOD inputs
        #expect(TwitchVODAddress.parse("https://www.twitch.tv/ludwig") == nil)
        #expect(TwitchVODAddress.parse("https://www.twitch.tv/ludwig/videos") == nil)
        #expect(TwitchVODAddress.parse("https://clips.twitch.tv/FunnyClip") == nil)
        #expect(TwitchVODAddress.parse("https://www.twitch.tv/videos/notanumber") == nil)
        #expect(TwitchVODAddress.parse("123456") == nil)

        // Formatting helpers
        #expect(TwitchVODAddress.formatTimestamp(4459) == "1h14m19s")
        #expect(TwitchVODAddress.formatTimestamp(859) == "14m19s")
        #expect(TwitchVODAddress.formatTimestamp(45) == "45s")
        #expect(TwitchVODAddress.formatClock(4459) == "1:14:19")
        #expect(TwitchVODAddress.formatClock(859) == "14:19")
        #expect(TwitchVODAddress.formatClock(5) == "0:05")
    }

    // MARK: - Muted Segments & HLS Playlist Detection

    @Test("Muted segment helpers merge overlaps and detect *-muted.ts entries in VOD playlists")
    func detectsAndMergesMutedSegments() {
        let merged = TwitchVODMutedSegment.merged([
            TwitchVODMutedSegment(offset: 100, duration: 60),
            TwitchVODMutedSegment(offset: 155, duration: 45),
            TwitchVODMutedSegment(offset: 300, duration: 30),
        ])
        #expect(merged.count == 2)
        #expect(merged[0] == TwitchVODMutedSegment(offset: 100, duration: 100))
        #expect(merged[0].contains(150))
        #expect(!merged[0].contains(201))
        #expect(merged[0].overlaps(start: 190, end: 220))
        #expect(!merged[0].overlaps(start: 210, end: 250))

        let m3u8 = """
        #EXTM3U
        #EXT-X-TARGETDURATION:10
        #EXTINF:10.0,
        0.ts
        #EXTINF:10.0,
        1-muted.ts
        #EXTINF:10.0,
        2-muted.ts
        #EXTINF:10.0,
        3.ts
        #EXT-X-ENDLIST
        """
        let playlist = TwitchHLSParser.parseMedia(m3u8, baseURL: URL(string: "https://cdn.example.com/vod/chunked/index-dvr.m3u8")!)
        let detected = TwitchVODResolver.detectMutedSegments(from: playlist)
        #expect(detected == [TwitchVODMutedSegment(offset: 10, duration: 20)])
    }

    // MARK: - Storyboard Parsing

    @Test("Parses CloudFront seekPreviewsURL storyboard JSON and resolves sprite sheet tile coordinates")
    func parsesStoryboardManifest() throws {
        let json = """
        [
          {
            "quality": "low",
            "width": 160,
            "height": 90,
            "cols": 5,
            "rows": 4,
            "interval": 10,
            "count": 40,
            "images": ["story-low-0.jpg", "story-low-1.jpg"]
          },
          {
            "quality": "high",
            "width": 220,
            "height": 124,
            "cols": 5,
            "rows": 4,
            "interval": 10,
            "count": 40,
            "images": ["story-high-0.jpg", "story-high-1.jpg"]
          }
        ]
        """
        let infoURL = URL(string: "https://d2nvs31859zcd8.cloudfront.net/abc/storyboards/2198765432-info.json")!
        let board = try #require(TwitchVODStoryboard.parse(data: Data(json.utf8), infoURL: infoURL))
        #expect(board.width == 220)
        #expect(board.height == 124)
        #expect(board.images.count == 2)

        // t = 235s -> index 23 -> sheet 1 (20..39), local index 3 -> row 0, col 3
        let spec = try #require(board.frame(at: 235))
        #expect(spec.sheetURL.absoluteString == "https://d2nvs31859zcd8.cloudfront.net/abc/storyboards/story-high-1.jpg")
        #expect(spec.col == 3)
        #expect(spec.row == 0)
        #expect(spec.tileWidth == 220)
        #expect(spec.tileHeight == 124)
    }

    // MARK: - VOD Resolver (GQL + Usher + Channel Videos)

    @Test("TwitchVODResolver resolves token, Usher VOD master playlist, metadata, and detects sub-only VODs")
    func resolvesVODAndSubOnlyError() async throws {
        let masterM3U8 = """
        #EXTM3U
        #EXT-X-MEDIA:TYPE=VIDEO,GROUP-ID="chunked",NAME="1080p60 (source)",AUTOSELECT=YES,DEFAULT=YES
        #EXT-X-STREAM-INF:BANDWIDTH=6500000,RESOLUTION=1920x1080,CODECS="avc1.64002A,mp4a.40.2",VIDEO="chunked",FRAME-RATE=60.000
        https://cdn.example.com/vod/chunked/index-dvr.m3u8
        #EXT-X-MEDIA:TYPE=VIDEO,GROUP-ID="720p60",NAME="720p60",AUTOSELECT=YES,DEFAULT=NO
        #EXT-X-STREAM-INF:BANDWIDTH=3200000,RESOLUTION=1280x720,CODECS="avc1.4D401F,mp4a.40.2",VIDEO="720p60",FRAME-RATE=60.000
        https://cdn.example.com/vod/720p60/index-dvr.m3u8
        #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="audio_only",NAME="Audio Only",AUTOSELECT=NO,DEFAULT=NO
        #EXT-X-STREAM-INF:BANDWIDTH=160000,CODECS="mp4a.40.2",VIDEO="audio_only"
        https://cdn.example.com/vod/audio_only/index-dvr.m3u8
        """

        let infoJSON = """
        {
          "data": {
            "video": {
              "id": "2198765432",
              "title": "Mario Kart World Record Grind",
              "lengthSeconds": 10800,
              "broadcastType": "ARCHIVE",
              "createdAt": "2026-12-10T04:00:00Z",
              "viewCount": 42100,
              "previewThumbnailURL": "https://static-cdn.jtvnw.net/cf_vods/thumb-640x360.jpg",
              "seekPreviewsURL": null,
              "owner": { "id": "44445592", "login": "ludwig", "displayName": "ludwig", "profileImageURL": "https://cdn.example.com/avatar.png" },
              "game": { "name": "Mario Kart 8 Deluxe" },
              "muteInfo": {
                "mutedSegmentConnection": {
                  "nodes": [{ "offset": 4460, "duration": 180 }]
                }
              }
            }
          }
        }
        """

        let tokenJSON = """
        {
          "data": {
            "videoPlaybackAccessToken": {
              "value": "{\\"vod_id\\":2198765432,\\"restricted_bitrates\\":[]}",
              "signature": "sig123"
            }
          }
        }
        """

        let resolver = TwitchVODResolver { request in
            let urlStr = request.url?.absoluteString ?? ""
            if urlStr.contains("usher.ttvnw.net/vod/2198765432.m3u8") {
                #expect(urlStr.contains("nauthsig=sig123"))
                #expect(urlStr.contains("allow_audio_only=true"))
                return (Data(masterM3U8.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
            if urlStr.contains("gql.twitch.tv/gql") {
                let body = String(data: request.httpBody ?? Data(), encoding: .utf8) ?? ""
                if body.contains("videoPlaybackAccessToken") {
                    return (Data(tokenJSON.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
                }
                #expect(body.contains("muteInfo"))
                #expect(body.contains("mutedSegmentConnection"))
                #expect(!body.contains("mutedSegments"))
                return (Data(infoJSON.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
            throw URLError(.badURL)
        }

        let resolved = try await resolver.resolveVOD(id: "2198765432")
        #expect(resolved.info.id == "2198765432")
        #expect(resolved.info.channelLogin == "ludwig")
        #expect(resolved.info.mutedSegments == [TwitchVODMutedSegment(offset: 4460, duration: 180)])
        #expect(resolved.variants.count == 3)
        #expect(resolved.defaultVariant?.isSource == true)
        let hasAudioOnly = resolved.variants.contains { $0.isAudioOnly }
        #expect(hasAudioOnly)

        // Sub-only restricted token throws subscriberOnly
        let subOnlyResolver = TwitchVODResolver { request in
            let subJSON = """
            {
              "data": {
                "videoPlaybackAccessToken": {
                  "value": "{\\"vod_id\\":2198765433,\\"chansub\\":{\\"restricted_bitrates\\":[\\"chunked\\",\\"720p60\\"]}}",
                  "signature": "subsig"
                }
              }
            }
            """
            return (Data(subJSON.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        await #expect(throws: TwitchVODError.subscriberOnly) {
            _ = try await subOnlyResolver.fetchPlaybackToken(vodID: "2198765433")
        }
    }

    @Test("TwitchVODResolver handles null mutedSegmentConnection, falls back to minimal query on schema drift, and surfaces GQL errors")
    func handlesMuteInfoNullAndSchemaDriftFallback() async throws {
        let nullMuteJSON = """
        {
          "data": {
            "video": {
              "id": "2960751932",
              "title": "late night stream",
              "lengthSeconds": 36290,
              "broadcastType": "ARCHIVE",
              "createdAt": "2026-12-18T10:00:00Z",
              "viewCount": 1400,
              "previewThumbnailURL": "https://static-cdn.jtvnw.net/cf_vods/thumb.jpg",
              "seekPreviewsURL": "https://d2nvs31859zcd8.cloudfront.net/abc/storyboards/2960751932-info.json",
              "muteInfo": { "mutedSegmentConnection": null },
              "game": { "name": "Just Chatting" },
              "owner": { "id": "999", "login": "nymphelia", "displayName": "nymphelia", "profileImageURL": null }
            }
          }
        }
        """
        let nullMuteResolver = TwitchVODResolver { request in
            (Data(nullMuteJSON.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        let info = try await nullMuteResolver.fetchVODInfo(vodID: "2960751932")
        #expect(info.id == "2960751932")
        #expect(info.channelLogin == "nymphelia")
        #expect(info.mutedSegments.isEmpty)

        actor OpRecorder {
            var ops: [String] = []
            func record(_ body: String) {
                if body.contains("VideoMetadataMinimal") {
                    ops.append("VideoMetadataMinimal")
                } else if body.contains("VideoMetadata") {
                    ops.append("VideoMetadata")
                }
            }
        }
        let recorder = OpRecorder()
        let driftResolver = TwitchVODResolver { request in
            let body = String(data: request.httpBody ?? Data(), encoding: .utf8) ?? ""
            await recorder.record(body)
            if body.contains("VideoMetadataMinimal") {
                #expect(!body.contains("muteInfo"))
                return (Data(nullMuteJSON.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
            let schemaError = """
            {"errors":[{"message":"Cannot query field \\"muteInfo\\" on type \\"Video\\"."}]}
            """
            return (Data(schemaError.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        let recovered = try await driftResolver.fetchVODInfo(vodID: "2960751932", authToken: "stale-token")
        #expect(recovered.id == "2960751932")
        #expect(await recorder.ops == ["VideoMetadata", "VideoMetadataMinimal"])

        let failingGQLResolver = TwitchVODResolver { request in
            let err = """
            {"errors":[{"message":"service temporarily unavailable"}]}
            """
            return (Data(err.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        await #expect(throws: TwitchVODError.tokenFailed("service temporarily unavailable")) {
            _ = try await failingGQLResolver.fetchVODInfo(vodID: "2960751932")
        }
    }

    @Test("TwitchVODStore transitions chat status from loading to failed when VOD resolution fails")
    @MainActor
    func storeMarksChatFailedWhenVODResolveFails() async {
        let resolver = TwitchVODResolver { request in
            let empty = """
            {"data":{"video":null}}
            """
            return (Data(empty.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        let store = TwitchVODStore(resolver: resolver, isPreview: true)
        await store.open(vodID: "2960751932", authToken: nil)

        #expect(!store.isLoadingVOD)
        #expect(store.resolvedVOD == nil)
        #expect(store.loadError == TwitchVODError.unavailable.localizedDescription)
        #expect(store.chat.status == .failed(TwitchVODError.unavailable.localizedDescription))
    }

    @Test("TwitchVODResolver fetches anonymous channel videos via GQL")
    func fetchesChannelVideosViaGQL() async throws {
        let gqlResponse = """
        {
          "data": {
            "user": {
              "id": "44445592",
              "login": "ludwig",
              "displayName": "ludwig",
              "profileImageURL": "https://cdn.example.com/a.png",
              "videos": {
                "edges": [
                  {
                    "node": {
                      "id": "2198765432",
                      "title": "Big Stream",
                      "lengthSeconds": 7200,
                      "broadcastType": "ARCHIVE",
                      "createdAt": "2026-12-10T01:00:00Z",
                      "viewCount": 12000,
                      "previewThumbnailURL": "https://cdn.example.com/t.jpg",
                      "game": { "name": "Just Chatting" }
                    }
                  }
                ]
              }
            }
          }
        }
        """
        let resolver = TwitchVODResolver { request in
            (Data(gqlResponse.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        let videos = await resolver.fetchChannelVideos(login: "ludwig", type: .archive, limit: 10)
        #expect(videos.count == 1)
        #expect(videos[0].id == "2198765432")
        #expect(videos[0].gameName == "Just Chatting")
    }

    // MARK: - Continue Watching Persistence

    @Test("TwitchVODProgressStore enforces >15s save, >=95% clear, and disk round-trip")
    func persistsContinueWatchingProgress() async {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("vod-progress-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = TwitchVODProgressStore(directory: dir)
        let info = TwitchVODInfo(
            id: "2198765432",
            title: "Late Night VOD",
            channelID: "1",
            channelLogin: "ludwig",
            channelDisplayName: "ludwig",
            durationSeconds: 3600
        )

        // < 15s is ignored
        let ignored = await store.record(info: info, position: 10)
        #expect(ignored.isEmpty)

        // > 15s is saved and persisted
        let saved = await store.record(info: info, position: 600)
        #expect(saved.count == 1)
        #expect(saved[0].positionSeconds == 600)

        let reloaded = TwitchVODProgressStore(directory: dir)
        let fromDisk = await reloaded.load()
        #expect(fromDisk.count == 1)
        #expect(fromDisk[0].id == "2198765432")
        #expect(fromDisk[0].positionSeconds == 600)

        // >= 95% clears Continue Watching
        let cleared = await reloaded.record(info: info, position: 3450)
        #expect(cleared.isEmpty)
    }

    // MARK: - VOD Chat Replay & Hype Aggregator

    @Test("TwitchVODChatEngine parses comments, seeks with 15s lookback, hits RAM buffer, and rebases clip chat")
    func replaysVODChatAndRebasesClips() async {
        let page1JSON = """
        {
          "data": {
            "video": {
              "comments": {
                "edges": [
                  {
                    "cursor": "c1",
                    "node": {
                      "id": "m1",
                      "contentOffsetSeconds": 90,
                      "commenter": { "id": "101", "login": "alice", "displayName": "Alice" },
                      "message": {
                        "userColor": "#FF6B6B",
                        "userBadges": [],
                        "fragments": [
                          { "text": "WHOA ", "emoticon": null },
                          { "text": "PogChamp", "emoticon": { "emoticonID": "305954156" } }
                        ]
                      }
                    }
                  },
                  {
                    "cursor": "c2",
                    "node": {
                      "id": "m2",
                      "contentOffsetSeconds": 102,
                      "commenter": null,
                      "message": {
                        "userColor": null,
                        "userBadges": [],
                        "fragments": [
                          { "text": "deleted user line", "emoticon": null }
                        ]
                      }
                    }
                  }
                ],
                "pageInfo": { "hasNextPage": false }
              }
            }
          }
        }
        """

        actor FetchCounter {
            var count = 0
            func inc() { count += 1 }
        }
        let counter = FetchCounter()

        let engine = TwitchVODChatEngine(
            vodID: "2198765432",
            channelLogin: "ludwig",
            channelID: "44445592",
            durationSeconds: 3600,
            fetch: { request in
                let url = request.url?.absoluteString ?? ""
                let body = String(data: request.httpBody ?? Data(), encoding: .utf8) ?? ""
                if url.contains("gql.twitch.tv/gql") && body.contains("VideoCommentsByOffsetOrCursor") {
                    await counter.inc()
                    return (Data(page1JSON.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
                }
                // Empty 7TV / badge lookups for offline determinism
                return (Data("{}".utf8), HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!)
            }
        )

        await engine.start(initialPlayheadSeconds: 100, enableBackgroundProbes: false)
        var snap = await engine.currentSnapshot()
        for await next in engine.snapshots {
            snap = next
            if next.status == .ready { break }
        }
        #expect(snap.lines.count == 1)
        #expect(snap.lines[0].displayName == "Alice")
        #expect(snap.lines[0].vodOffsetSeconds == 90)
        #expect(snap.lines[0].fragments.contains(where: {
            if case .emote(let e) = $0 { return e.name == "PogChamp" }
            return false
        }))

        // Advance playhead to 105 -> includes m2 (deleted user handled gracefully) from RAM buffer without extra fetch
        await engine.updatePlayhead(105, playbackRate: 1.0)
        let snap2 = await engine.currentSnapshot()
        #expect(snap2.lines.count == 2)
        #expect(snap2.lines[1].displayName == "deleted user")

        // Seek backwards to 95 -> hits RAM buffer with zero extra GQL calls
        let callsBefore = await counter.count
        await engine.seek(to: 95, immediate: true)
        let snap3 = await engine.currentSnapshot()
        let callsAfter = await counter.count
        #expect(callsAfter == callsBefore)
        #expect(snap3.lines.count == 1)

        // Clip chat extraction rebases timestamps relative to keyframeAnchorSeconds (88s)
        let clipLog = await engine.fetchCommentsForClip(
            startSeconds: 90,
            endSeconds: 105,
            keyframeAnchorSeconds: 88
        )
        #expect(clipLog.entries.count == 2)
        #expect(abs(clipLog.entries[0].t - 2.0) < 0.01) // 90 - 88
        #expect(abs(clipLog.entries[1].t - 14.0) < 0.01) // 102 - 88
        await engine.stop()
    }

    @Test("TwitchVODHypeAggregator upgrades sampled buckets to reviewed and surfaces top emote peaks")
    func aggregatesTwoTierHypeBucketsAndPeaks() {
        var agg = TwitchVODHypeAggregator(durationSeconds: 1000, bucketCount: 20) // 50s/bucket
        let emoteURL = URL(string: "https://cdn.7tv.app/emote/01F6/2x.webp")!
        let pogEmote = ChatEmote(id: "7tv-pog", name: "Pog", url: emoteURL, animated: false, zeroWidth: false, source: .sevenTv)
        let omegaEmote = ChatEmote(id: "7tv-omega", name: "OMEGALUL", url: emoteURL, animated: false, zeroWidth: false, source: .sevenTv)
        let catEmote = ChatEmote(id: "7tv-cat", name: "CatJAM", url: emoteURL, animated: true, zeroWidth: false, source: .sevenTv)

        func makeLine(id: String, offset: Double, emote: ChatEmote) -> TwitchChatLine {
            TwitchChatLine(
                id: id,
                kind: .message,
                login: "u\(id)",
                displayName: "U\(id)",
                color: nil,
                badges: [],
                fragments: [.emote(emote)],
                timestamp: Date(),
                mentionsMe: false,
                mine: false,
                replyTo: nil,
                vodOffsetSeconds: offset
            )
        }

        let sampleLines = (0..<5).map { i in makeLine(id: "s\(i)", offset: 110 + Double(i) * 2, emote: omegaEmote) }
        agg.ingestSample(probeOffsetSeconds: 120, lines: sampleLines)
        let snap1 = agg.snapshot()
        #expect(snap1.buckets[2].coverage == .sampled)
        #expect(snap1.sampledCount == 1)

        // Reviewed playback upgrades bucket 2 and cannot be downgraded by a later sample
        let reviewedLines = (0..<12).map { i in makeLine(id: "r\(i)", offset: 105 + Double(i) * 2, emote: pogEmote) }
        agg.ingestReviewed(lines: reviewedLines, coveredRange: 100...149)
        agg.ingestSample(probeOffsetSeconds: 120, lines: sampleLines)

        let secondBurst = (0..<8).map { i in makeLine(id: "b\(i)", offset: 710 + Double(i) * 2, emote: catEmote) }
        agg.ingestReviewed(lines: secondBurst, coveredRange: 700...749)

        let snap2 = agg.snapshot()
        #expect(snap2.buckets[2].coverage == .reviewed)
        #expect(snap2.buckets[2].topEmote?.name == "Pog")
        #expect(snap2.reviewedCount == 2)
        #expect(snap2.peaks.count == 2)
        #expect(snap2.peaks.contains(where: { $0.emote.name == "Pog" && $0.count == 12 }))
        #expect(snap2.peaks.contains(where: { $0.emote.name == "CatJAM" && $0.count == 8 }))
    }

    // MARK: - VOD Clip Extractor Math, Exact Trim & Backwards-Compatible Drafts

    @Test("TwitchVODClipExtractor selects overlapping HLS segments and computes exact trim offsets")
    func selectsSegmentsAndExactTrim() {
        let base = URL(string: "https://cdn.example.com/vod/chunked/index-dvr.m3u8")!
        let m3u8 = """
        #EXTM3U
        #EXT-X-TARGETDURATION:10
        #EXTINF:10.0,
        0.ts
        #EXTINF:10.0,
        1.ts
        #EXTINF:10.0,
        2.ts
        #EXTINF:10.0,
        3.ts
        #EXTINF:10.0,
        4.ts
        #EXT-X-ENDLIST
        """
        let playlist = TwitchHLSParser.parseMedia(m3u8, baseURL: base)
        let selection = TwitchVODClipExtractor.selectSegments(in: playlist, startSeconds: 14, endSeconds: 32)
        // Includes segment 1 (10..20), 2 (20..30), 3 (30..40)
        #expect(selection.count == 3)
        #expect(selection.first?.startOffset == 10)
        #expect(selection.last?.endOffset == 40)

        let trim = TwitchVODClipExtractor.computeExactTrim(
            requestedStart: 14,
            requestedEnd: 32,
            keyframeAnchor: 10,
            writtenDuration: 30
        )
        #expect(trim.trimIn == 4)
        #expect(trim.trimOut == 22)
    }

    @Test("TwitchClipDraft decodes legacy JSON without VOD fields and Studio timeline honors trimIn/trimOut")
    func decodesLegacyDraftAndHonorsExactTrim() throws {
        // Legacy JSON missing sourceVodID, vodStartSeconds, vodEndSeconds, trimIn, trimOut
        let legacyJSON = """
        {
          "id": "twLegacy1",
          "channel": "gigguk",
          "title": "gigguk · 30 s clip",
          "kind": "clip",
          "createdAt": 1764000000,
          "updatedAt": 1764000000,
          "duration": 30,
          "width": 1920,
          "height": 1080,
          "videoFileName": "twLegacy1.mp4",
          "chatFileName": "twLegacy1.chat.json",
          "chatLineCount": 12,
          "density": [1, 2, 3],
          "chatGaps": [],
          "isFresh": true,
          "edit": {
            "orientation": "portrait",
            "layout": "split",
            "splitRatio": 0.45,
            "topRegion": "A",
            "regionA": { "cx": 0.8, "cy": 0.8, "w": 0.3 },
            "regionB": { "cx": 0.5, "cy": 0.5, "w": 0.5 },
            "pip": { "x": 0.7, "y": 0.1, "w": 0.25 },
            "chat": {
              "enabled": true,
              "placement": "bottom",
              "look": "liquidGlass",
              "scale": 1.0,
              "showEmotes": true,
              "showBadges": true,
              "showPaints": true,
              "syncOffset": 0
            }
          }
        }
        """
        let decoded = try JSONDecoder().decode(TwitchClipDraft.self, from: Data(legacyJSON.utf8))
        #expect(decoded.id == "twLegacy1")
        #expect(decoded.sourceVodID == nil)
        #expect(decoded.edit.trimIn == nil)
        #expect(decoded.edit.trimOut == nil)
        #expect(decoded.effectiveDuration == 30)

        // VOD clip with exact trim [4s, 22s] inside 30s keyframe-aligned source MP4
        var vodEdit = TwitchClipEditConfig()
        vodEdit.trimIn = 4
        vodEdit.trimOut = 22
        let vodDraft = TwitchClipDraft(
            id: "twVod1",
            channel: "ludwig",
            title: "ludwig · 1:14:19 · 18 s",
            kind: .vodClip,
            duration: 30,
            width: 1920,
            height: 1080,
            videoFileName: "twVod1.mp4",
            chatFileName: "twVod1.chat.json",
            chatLineCount: 25,
            density: [2, 5, 10],
            sourceVodID: "2198765432",
            vodStartSeconds: 4459,
            vodEndSeconds: 4477,
            edit: vodEdit
        )
        #expect(vodDraft.effectiveDuration == 18)

        let timeline = TwitchClipTimelineBridge.buildStudioTimeline(
            draft: vodDraft,
            videoItemID: "item-vid",
            chatItemID: "item-chat",
            fps: 30
        )
        let lane0 = try #require(timeline.clips.first { $0.lane == 0 })
        let lane1 = try #require(timeline.clips.first { $0.lane == 1 })
        let lane2 = try #require(timeline.clips.first { $0.lane == 2 })
        #expect(timeline.clips.count == 3)
        #expect(lane0.in == 4)
        #expect(lane0.out == 22)
        #expect(lane1.in == 4)
        #expect(lane1.out == 22)
        // Lane 2 chat GIF starts at 0 and matches trimmed clip duration (18s)
        #expect(lane2.in == 0)
        #expect(lane2.out == 18)
    }

    // MARK: - PaneItem.twitchVOD

    @Test("PaneItem.twitchVOD keeps running, ranks in bar, and round-trips Codable")
    func paneItemTwitchVODBehavior() throws {
        let item = PaneItem.twitchVOD("2198765432")
        #expect(item.keepsRunning)
        #expect(item.barRank == 1)
        #expect(item.isVOD)
        #expect(!item.isStream)
        #expect(item.vodID == "2198765432")

        let data = try JSONEncoder().encode(item)
        let decoded = try JSONDecoder().decode(PaneItem.self, from: data)
        #expect(decoded == item)
    }

    // MARK: - Direction A · Theater Layout, Duo Rail Clearance & Peak Navigation

    @Test("Unfolded Duo gives the filmstrip both columns and accounts for the system rail once")
    func unfoldedTrimWorkspace() {
        let size = CGSize(width: 893, height: 614)
        let cleared = TwitchVODLayout.railClearance(
            containerSize: size, localTrailingSafeArea: 58, hostTrailingSafeArea: 58,
            occlusion: nil, anyDivision: nil, ownsGlassHUD: true, isFullscreen: false,
            isTabletop: false, isWideSideBySide: true, isMac: false, hostWidth: 951
        )
        #expect(cleared.wideTrailingGutter == TwitchVODLayout.standardInset)
        let watch = TwitchVODLayout.Workspace(size: size, trimming: false)
        #expect(!watch.trimBelowBothPanes)
        #expect(watch.chatWidth >= 300)
        #expect(size.width - watch.chatWidth >= 560)
        let edit = TwitchVODLayout.Workspace(size: size, trimming: true)
        #expect(edit.trimBelowBothPanes)
        #expect(edit.videoMaxHeight >= 300)
        #expect(!TwitchVODLayout.Workspace(size: size, trimming: true, compactControls: true).trimBelowBothPanes)
        for compact in [CGSize(width: 844, height: 390), CGSize(width: 390, height: 844)] {
            #expect(!TwitchVODLayout.Workspace(size: compact, trimming: true).trimBelowBothPanes)
        }
    }

    @Test("Trim coordinates cover the selected media without leaving the VOD or crossing handles")
    func trimLimits() {
        #expect(TwitchVODLayout.trimWindow(start: 0, end: 12, duration: 12) == 0...12)
        #expect(TwitchVODLayout.trimWindow(start: 100, end: 130, duration: 300) == 84...146)
        #expect(TwitchVODLayout.trimWindow(start: 270, end: 300, duration: 300) == 238...300)
        #expect(TwitchVODLayout.trimEdge(isOut: false, target: 140, start: 100, end: 130.25, duration: 300) == 129.25)
        #expect(TwitchVODLayout.trimEdge(isOut: true, target: 99, start: 100.25, end: 130, duration: 300) == 101.25)
        #expect(TwitchVODLayout.trimEdge(isOut: true, target: 900, start: 100, end: 130, duration: 1000) == 700)
        #expect(TwitchVODLayout.trimEdge(isOut: false, target: 0, start: 100, end: 675, duration: 700) == 75)
        #expect(TwitchVODLayout.trimEdge(isOut: true, target: 305, start: 100, end: 299, duration: 300) == 300)
    }

    @Test("Recording tracks the source playhead, enforces a one-second minimum and caps at the editor limit")
    func recordPlaybackInterval() throws {
        let recording = try #require(TwitchVODRecording(playhead: 112.25, duration: 3600))
        #expect(recording.elapsed(at: 112.25) == 0)
        #expect(recording.elapsed(at: 109) == 0)
        #expect(recording.clip(endingAt: 113) == nil)
        #expect(recording.clip(endingAt: 113.25) == 112.25...113.25)
        #expect(recording.clip(endingAt: 151.5) == 112.25...151.5)
        #expect(recording.limit == 112.25 + EditValidation.maxSeconds)
        #expect(recording.clip(endingAt: 800) == 112.25...712.25)
        let nearEnd = try #require(TwitchVODRecording(playhead: 3580, duration: 3600))
        #expect(nearEnd.clip(endingAt: 3600.2) == 3580...3600)
        #expect(TwitchVODRecording(playhead: 3599.1, duration: 3600) == nil)
        #expect(TwitchVODRecording(playhead: .nan, duration: 3600) == nil)
        #expect(TwitchVODRecording(playhead: 4, duration: .infinity) == nil)
    }

    @Test("TwitchVODLayout reserves trailing clearance on iPhone Duo Outer Portrait and stays symmetric on compact iPhone and Duo Inner Portrait")
    func duoRailClearanceAcrossPostures() {
        // iPhone Duo Outer Portrait (466 x 678): top-trailing punch-hole occlusion, no division, window trailing safe area 0
        let duoOuter = TwitchVODLayout.railClearance(
            containerSize: CGSize(width: 466, height: 678),
            localTrailingSafeArea: 0,
            hostTrailingSafeArea: 0,
            occlusion: CGRect(x: 416, y: 10, width: 34, height: 34),
            anyDivision: nil,
            ownsGlassHUD: true,
            isFullscreen: false,
            isTabletop: false,
            isWideSideBySide: false,
            isMac: false
        )
        #expect(duoOuter.hasFloatingPortraitRail)
        #expect(duoOuter.portraitRailTrailing == TwitchVODLayout.floatingRailMinTrailing)
        #expect(duoOuter.leadingInset == TwitchVODLayout.standardInset)

        // iPhone Duo Inner Portrait (669 x 951): horizontal top navigation bar, anyDivision present -> no floating side rail
        let duoInnerPortrait = TwitchVODLayout.railClearance(
            containerSize: CGSize(width: 669, height: 951),
            localTrailingSafeArea: 0,
            hostTrailingSafeArea: 0,
            occlusion: nil,
            anyDivision: CGRect(x: 0, y: 470, width: 669, height: 12),
            ownsGlassHUD: true,
            isFullscreen: false,
            isTabletop: false,
            isWideSideBySide: false,
            isMac: false
        )
        #expect(!duoInnerPortrait.hasFloatingPortraitRail)
        #expect(duoInnerPortrait.portraitRailTrailing == TwitchVODLayout.standardInset)

        // Standard Compact iPhone (402 x 874): centered Dynamic Island -> symmetric 16 pt
        let compactPhone = TwitchVODLayout.railClearance(
            containerSize: CGSize(width: 402, height: 874),
            localTrailingSafeArea: 0,
            hostTrailingSafeArea: 0,
            occlusion: CGRect(x: 138, y: 11, width: 126, height: 37),
            anyDivision: nil,
            ownsGlassHUD: true,
            isFullscreen: false,
            isTabletop: false,
            isWideSideBySide: false,
            isMac: false
        )
        #expect(!compactPhone.hasFloatingPortraitRail)
        #expect(compactPhone.portraitRailTrailing == TwitchVODLayout.standardInset)

        // Duo Inner Landscape (951 x 669, side-by-side): media keeps 16 pt; right pane does not double-inset if localTrailingSafeArea == 0
        let duoLandscapeClearedByHost = TwitchVODLayout.railClearance(
            containerSize: CGSize(width: 893, height: 669),
            localTrailingSafeArea: 0,
            hostTrailingSafeArea: 58,
            occlusion: CGRect(x: 840, y: 20, width: 34, height: 34),
            anyDivision: CGRect(x: 470, y: 0, width: 12, height: 669),
            ownsGlassHUD: true,
            isFullscreen: false,
            isTabletop: false,
            isWideSideBySide: true,
            isMac: false
        )
        #expect(duoLandscapeClearedByHost.portraitRailTrailing == TwitchVODLayout.standardInset)
        #expect(duoLandscapeClearedByHost.wideTrailingGutter == TwitchVODLayout.standardInset)

        // Duo Inner Landscape when local view extends under the 58 pt trailing rail
        let duoLandscapeLocalRail = TwitchVODLayout.railClearance(
            containerSize: CGSize(width: 951, height: 669),
            localTrailingSafeArea: 58,
            hostTrailingSafeArea: 58,
            occlusion: nil,
            anyDivision: CGRect(x: 470, y: 0, width: 12, height: 669),
            ownsGlassHUD: true,
            isFullscreen: false,
            isTabletop: false,
            isWideSideBySide: true,
            isMac: false
        )
        #expect(duoLandscapeLocalRail.portraitRailTrailing == TwitchVODLayout.standardInset)
        #expect(duoLandscapeLocalRail.wideTrailingGutter == 72)

        // Fullscreen & macOS stay standard
        let fullscreen = TwitchVODLayout.railClearance(
            containerSize: CGSize(width: 466, height: 678),
            localTrailingSafeArea: 58,
            hostTrailingSafeArea: 58,
            occlusion: CGRect(x: 416, y: 10, width: 34, height: 34),
            anyDivision: nil,
            ownsGlassHUD: true,
            isFullscreen: true,
            isTabletop: false,
            isWideSideBySide: false,
            isMac: false
        )
        #expect(fullscreen == .standard)

        let mac = TwitchVODLayout.railClearance(
            containerSize: CGSize(width: 466, height: 678),
            localTrailingSafeArea: 58,
            hostTrailingSafeArea: 58,
            occlusion: CGRect(x: 416, y: 10, width: 34, height: 34),
            anyDivision: nil,
            ownsGlassHUD: true,
            isFullscreen: false,
            isTabletop: false,
            isWideSideBySide: false,
            isMac: true
        )
        #expect(mac == .standard)
    }

    @Test("TwitchVODLayout thins colliding peak pins by highest count and steps prev/next cleanly")
    func peakCollisionThinningAndStepping() {
        let emoteURL = URL(string: "https://cdn.7tv.app/emote/test/2x.webp")!
        let makePeak: (String, Double, Int) -> TwitchVODHypePeak = { id, sec, count in
            TwitchVODHypePeak(
                id: id,
                offsetSeconds: sec,
                emote: ChatEmote(id: id, name: id, url: emoteURL, animated: false, source: .sevenTv),
                count: count,
                messagesPerMinute: Double(count * 2)
            )
        }

        // Peaks at 100s (count 30) and 115s (count 90) collide on a 300 pt wide track for a 3600s VOD (~1.25 pt apart)
        let peaks = [
            makePeak("p1", 100, 30),
            makePeak("p2", 115, 90),
            makePeak("p3", 1800, 55),
            makePeak("p4", 3200, 75),
        ]

        let visible = TwitchVODLayout.visiblePeakIndices(peaks: peaks, duration: 3600, trackWidth: 300, minSpacing: 30)
        // Keeps p2 (count 90) over p1 (count 30), plus p3 and p4 in chronological order
        #expect(visible == [1, 2, 3])

        // Next/previous stepping with wraparound and 1.5s tolerance
        #expect(TwitchVODLayout.adjacentPeak(in: peaks, from: 0, direction: .next)?.id == "p1")
        #expect(TwitchVODLayout.adjacentPeak(in: peaks, from: 115, direction: .next)?.id == "p3")
        #expect(TwitchVODLayout.adjacentPeak(in: peaks, from: 3200, direction: .next)?.id == "p1")
        #expect(TwitchVODLayout.adjacentPeak(in: peaks, from: 116, direction: .previous)?.id == "p1")
        #expect(TwitchVODLayout.adjacentPeak(in: peaks, from: 100, direction: .previous)?.id == "p4")

        // Nearest peak highlight
        #expect(TwitchVODLayout.nearestPeakID(in: peaks, to: 1812) == "p3")
        #expect(TwitchVODLayout.nearestPeakID(in: peaks, to: 900) == nil)
    }

    @Test("TwitchVODLayout formats compact relative ages")
    func formatsRelativeAges() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(TwitchVODLayout.formatRelativeAge(from: now.addingTimeInterval(-30), now: now) == "just now")
        #expect(TwitchVODLayout.formatRelativeAge(from: now.addingTimeInterval(-600), now: now) == "10m ago")
        #expect(TwitchVODLayout.formatRelativeAge(from: now.addingTimeInterval(-5 * 3600), now: now) == "5h ago")
        #expect(TwitchVODLayout.formatRelativeAge(from: now.addingTimeInterval(-2 * 86400), now: now) == "2d ago")
        #expect(TwitchVODLayout.formatRelativeAge(from: now.addingTimeInterval(-14 * 86400), now: now) == "2w ago")
        #expect(TwitchVODLayout.formatRelativeAge(from: now.addingTimeInterval(-90 * 86400), now: now) == "3mo ago")
        #expect(TwitchVODLayout.formatRelativeAge(from: now.addingTimeInterval(-400 * 86400), now: now) == "1y ago")
    }
}
