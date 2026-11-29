import AVFoundation
import Foundation
import Synchronization
import Testing
@testable import CobaltKit

struct TwitchClipTests {
    // MARK: - Split-Frame Geometry & Aspect Lock

    @Test func splitSeamSnapsToPresetDetents() {
        #expect(TwitchClipTimelineBridge.snapSplitRatio(0.485) == 0.50)
        #expect(TwitchClipTimelineBridge.snapSplitRatio(0.41) == 0.40)
        #expect(TwitchClipTimelineBridge.snapSplitRatio(0.36) == 0.35)
        #expect(TwitchClipTimelineBridge.snapSplitRatio(0.61) == 0.60)
        #expect(TwitchClipTimelineBridge.snapSplitRatio(0.64) == 0.65)
        // Far from any detent stays smooth (within clamp)
        #expect(abs(TwitchClipTimelineBridge.snapSplitRatio(0.55) - 0.55) < 0.0001)
        // Clamps to [0.25, 0.75]
        #expect(TwitchClipTimelineBridge.snapSplitRatio(0.10) == 0.25)
        #expect(TwitchClipTimelineBridge.snapSplitRatio(0.95) == 0.75)
    }

    @Test func cropRectAlwaysLocksToSlotAspectRatio() {
        let presets: [(TwitchClipLayout, Double, TwitchClipChatPlacement)] = [
            (.split, 0.50, .bottom),
            (.split, 0.40, .bottom),
            (.split, 0.35, .seam),
            (.split, 0.60, .band),
            (.pip, 0.50, .bottom),
            (.single, 0.50, .top),
        ]
        let sourceAspect = 16.0 / 9.0

        for (layout, ratio, placement) in presets {
            var config = TwitchClipEditConfig(layout: layout, splitRatio: ratio)
            config.chat.placement = placement
            for slot in TwitchClipTimelineBridge.slots(for: config) {
                let expectedAspect = TwitchClipTimelineBridge.slotAspect(for: slot.region, config: config)
                let crop = TwitchClipTimelineBridge.cropRect(
                    for: slot.region,
                    config: config,
                    sourceAspect: sourceAspect
                )
                #expect(crop.x >= -0.0001 && crop.y >= -0.0001)
                #expect(crop.x + crop.w <= 1.0001 && crop.y + crop.h <= 1.0001)
                let cropPixelAspect = (crop.w * sourceAspect) / crop.h
                #expect(abs(cropPixelAspect - expectedAspect) < 0.01, "layout=\(layout) slot=\(slot.region) got \(cropPixelAspect) expected \(expectedAspect)")
            }
        }
    }

    @Test func swapTopRegionFlipsVerticalOrder() {
        var config = TwitchClipEditConfig(layout: .split, splitRatio: 0.40, topRegion: .a)
        let slotsNormal = TwitchClipTimelineBridge.slots(for: config)
        #expect(slotsNormal.count == 2)
        #expect(slotsNormal.first(where: { $0.region == .a })?.rect.y == 0)
        #expect((slotsNormal.first(where: { $0.region == .b })?.rect.y ?? 0) > 0.35)

        config.topRegion = .b
        let slotsSwapped = TwitchClipTimelineBridge.slots(for: config)
        #expect(slotsSwapped.first(where: { $0.region == .b })?.rect.y == 0)
        #expect((slotsSwapped.first(where: { $0.region == .a })?.rect.y ?? 0) > 0.35)
    }

    // MARK: - Studio Editor v2 Timeline Handoff (Without Rendering)

    @Test func studioTimelineBuildsValidV2TimelineForAllLayouts() throws {
        let videoID = "AAAAAAAAAAAAAAAA"
        let chatID = "BBBBBBBBBBBBBBBB"
        let layouts: [TwitchClipLayout] = [.split, .pip, .single]

        for layout in layouts {
            var edit = TwitchClipEditConfig(layout: layout, splitRatio: 0.40)
            edit.chat.enabled = true
            edit.chat.placement = layout == .split ? .seam : .bottom

            let draft = TwitchClipDraft(
                id: "draft-\(layout.rawValue)",
                channel: "caedrel",
                title: "caedrel clip",
                kind: .clip,
                duration: 30,
                videoFileName: "clip.mp4",
                chatFileName: "clip.chat.json",
                chatLineCount: 25,
                edit: edit
            )

            let timeline = TwitchClipTimelineBridge.buildStudioTimeline(
                draft: draft,
                videoItemID: videoID,
                chatItemID: chatID,
                fps: 30
            )
            #expect(timeline.version == 2)
            #expect(timeline.canvas.w == 1080)
            #expect(timeline.canvas.h == 1920)

            // Round-trip through the strict v2 server-parity parser (`EditLanes.parse`)
            let encoded = try JSONEncoder().encode(timeline)
            let parsed = EditLanes.parse(encoded)
            guard case .ok(let roundTripped) = parsed else {
                Issue.record("EditLanes.parse failed for \(layout): \(parsed)")
                continue
            }
            #expect(roundTripped.version == 2)
            // Lane 0 must carry audio (unmuted); Lane 1 (when present) must be muted so audio doesn't double!
            let lane0 = roundTripped.clips.filter { $0.lane == 0 }
            #expect(lane0.count == 1)
            #expect(lane0[0].muted == false)
            if layout != .single {
                let lane1 = roundTripped.clips.filter { $0.lane == 1 }
                #expect(lane1.count == 1)
                #expect(lane1[0].muted == true)
            }
            // Lane 2 carries the transparent animated chat GIF
            let lane2 = roundTripped.clips.filter { $0.lane == 2 }
            #expect(lane2.count == 1)
            #expect(lane2[0].item == chatID)
            #expect(lane2[0].frame != nil)
        }
    }

    @Test func landscapeOrientationGeometryAndStudioTimeline() throws {
        // Backwards-compatible decoding: legacy JSON without `orientation` defaults to `.portrait`
        let encoded = try JSONEncoder().encode(TwitchClipEditConfig())
        var raw = try #require(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        raw.removeValue(forKey: "orientation")
        let legacyJSON = try JSONSerialization.data(withJSONObject: raw)
        let decodedLegacy = try JSONDecoder().decode(TwitchClipEditConfig.self, from: legacyJSON)
        #expect(decodedLegacy.orientation == .portrait)

        // Landscape single + sidebar band: video takes 74% width centered vertically at 16:9 (zero crop), chat takes 26% full-height right sidebar
        var sidebarConfig = TwitchClipEditConfig(
            orientation: .landscape,
            layout: .single,
            regionB: TwitchClipRegionTarget(cx: 0.5, cy: 0.5, w: 1.0)
        )
        sidebarConfig.chat.enabled = true
        sidebarConfig.chat.placement = .band

        let size = TwitchClipTimelineBridge.canvasSize(for: sidebarConfig)
        #expect(size.w == 1920 && size.h == 1080)

        let sidebarSlots = TwitchClipTimelineBridge.slots(for: sidebarConfig)
        #expect(sidebarSlots.count == 1)
        #expect(sidebarSlots[0].region == .b)
        #expect(abs(sidebarSlots[0].rect.w - 0.74) < 0.001)
        #expect(abs(sidebarSlots[0].rect.h - 0.74) < 0.001)
        #expect(abs(sidebarSlots[0].rect.y - 0.13) < 0.001)

        let sidebarChatRect = TwitchClipTimelineBridge.chatOverlayRect(for: sidebarConfig)
        #expect(abs(sidebarChatRect.x - 0.74) < 0.001)
        #expect(abs(sidebarChatRect.w - 0.26) < 0.001)
        #expect(abs(sidebarChatRect.h - 1.0) < 0.001)

        // Landscape single + overlay: video is full 16:9 uncropped (Region B), chat overlays on right/bottom/top
        for placement in [TwitchClipChatPlacement.seam, .bottom, .top] {
            var overlayConfig = TwitchClipEditConfig(
                orientation: .landscape,
                layout: .single,
                regionB: TwitchClipRegionTarget(cx: 0.5, cy: 0.5, w: 1.0)
            )
            overlayConfig.chat.enabled = true
            overlayConfig.chat.placement = placement
            let slots = TwitchClipTimelineBridge.slots(for: overlayConfig)
            #expect(slots.count == 1)
            #expect(slots[0].region == .b)
            #expect(abs(slots[0].rect.w - 1.0) < 0.001)
            #expect(abs(slots[0].rect.h - 1.0) < 0.001)
            let crop = TwitchClipTimelineBridge.cropRect(for: .b, config: overlayConfig, sourceAspect: 16.0 / 9.0)
            #expect(abs(crop.w - 1.0) < 0.01 && abs(crop.h - 1.0) < 0.01)
            let chatRect = TwitchClipTimelineBridge.chatOverlayRect(for: overlayConfig)
            #expect(chatRect.w > 0.2 && chatRect.h > 0.2)
            #expect(chatRect.x >= 0 && chatRect.y >= 0 && chatRect.x + chatRect.w <= 1.001 && chatRect.y + chatRect.h <= 1.001)
        }

        // Studio timeline handoff for 16:9 landscape uses 1920x1080 wide canvas
        let draft = TwitchClipDraft(
            id: "draft-landscape",
            channel: "caedrel",
            title: "wide clip",
            kind: .clip,
            duration: 20,
            videoFileName: "clip.mp4",
            chatFileName: "clip.chat.json",
            chatLineCount: 15,
            edit: sidebarConfig
        )
        let timeline = TwitchClipTimelineBridge.buildStudioTimeline(
            draft: draft,
            videoItemID: "AAAAAAAAAAAAAAAA",
            chatItemID: "BBBBBBBBBBBBBBBB",
            fps: 30
        )
        #expect(timeline.canvas.w == 1920)
        #expect(timeline.canvas.h == 1080)
        let encodedTimeline = try JSONEncoder().encode(timeline)
        guard case .ok(let roundTripped) = EditLanes.parse(encodedTimeline) else {
            Issue.record("EditLanes.parse failed for landscape timeline")
            return
        }
        #expect(roundTripped.canvas.w == 1920)
        #expect(roundTripped.canvas.h == 1080)
    }

    // MARK: - Recorded Chat Log (Sync Nudge, Gaps, Density)

    @Test func recordedChatLogHandlesSyncNudgeGapsAndDensity() {
        let entries = [
            RecordedChatEntry(id: "1", t: 2.0, login: "a", displayName: "A", fragments: [.text("hello")]),
            RecordedChatEntry(id: "2", t: 2.5, login: "b", displayName: "B", fragments: [.text("pog")]),
            RecordedChatEntry(id: "3", t: 10.0, login: "c", displayName: "C", fragments: [.text("gg")]),
        ]
        let gaps = [RecordedChatGap(start: 5.0, end: 8.5)]
        let log = RecordedChatLog(channel: "caedrel", duration: 15, entries: entries, gaps: gaps)

        #expect(log.isInGap(at: 6.0) == true)
        #expect(log.isInGap(at: 3.0) == false)

        // At t = 2.6 with 0 offset, messages 1 and 2 are visible
        let visibleNow = log.visibleEntries(at: 2.6, syncOffset: 0)
        #expect(visibleNow.map(\.id) == ["1", "2"])

        // Shifting chat +1.0s later (syncOffset = +1.0) means at t = 2.6 neither has arrived yet
        let shifted = log.visibleEntries(at: 2.6, syncOffset: 1.0)
        #expect(shifted.isEmpty)

        // Density buckets capture peak at bucket 2
        let buckets = log.densityBuckets(maxBuckets: 15)
        #expect(buckets.count == 15)
        #expect(buckets[2] == 2)
        #expect(buckets[10] == 1)
    }

    @Test func chatKeyframesCaptureMessageArrivalsAndGapBoundaries() {
        let entries = [
            RecordedChatEntry(id: "1", t: 1.0, login: "a", displayName: "A", fragments: [.text("hi")]),
            RecordedChatEntry(id: "2", t: 4.0, login: "b", displayName: "B", fragments: [.text("yo")]),
        ]
        let gaps = [RecordedChatGap(start: 6.0, end: 8.0)]
        let log = RecordedChatLog(channel: "caedrel", duration: 10, entries: entries, gaps: gaps)

        let keyframes = TwitchClipRenderer.buildChatKeyframes(
            log: log,
            config: TwitchClipChatConfig(),
            duration: 10,
            maxFrames: 60
        )
        #expect(keyframes.first == 0)
        #expect(keyframes.last == 10)
        #expect(keyframes.contains(where: { abs($0 - 1.0) < 0.05 }))
        #expect(keyframes.contains(where: { abs($0 - 4.0) < 0.05 }))
        #expect(keyframes.contains(where: { abs($0 - 6.0) < 0.05 }))
        #expect(keyframes.contains(where: { abs($0 - 8.0) < 0.05 }))
    }

    // MARK: - Rolling Buffer & Chat Gap Capture in TwitchClipRecorder

    @Test func recorderTracksBufferedSecondsAndChatGaps() async {
        let recorder = TwitchClipRecorder()
        await recorder.reset(for: "caedrel")
        let base = Date(timeIntervalSince1970: 1_700_000_000)

        // Feed 10 seconds of synthetic video samples (1 keyframe every 2 seconds)
        let sps = Data([0x67, 0x42, 0x00, 0x1E])
        let pps = Data([0x68, 0xCE, 0x38, 0x80])
        for sec in 0...10 {
            let pts = Int64(sec) * 90_000
            let frame = DemuxedVideoFrame(
                avccData: Data([0x00, 0x00, 0x00, 0x02, 0x65, 0x88]),
                pts90k: pts,
                dts90k: pts,
                isKeyframe: sec % 2 == 0,
                sps: sec % 2 == 0 ? sps : nil,
                pps: sec % 2 == 0 ? pps : nil
            )
            await recorder.ingestSamples([.video(frame)], now: base.addingTimeInterval(Double(sec)))
        }

        let buffered = await recorder.bufferedSeconds()
        #expect(abs(buffered - 10.0) < 0.05)

        // Simulate chat connected -> reconnecting -> joined
        var joined = TwitchChatSnapshot(channel: "caedrel")
        joined.status = .joined(canSend: true)
        var dropped = TwitchChatSnapshot(channel: "caedrel")
        dropped.status = .reconnecting(retryIn: 3)
        await recorder.ingestChatSnapshot(joined, now: base.addingTimeInterval(1))
        await recorder.ingestChatSnapshot(dropped, now: base.addingTimeInterval(3))
        await recorder.ingestChatSnapshot(joined, now: base.addingTimeInterval(7))

        let state = await recorder.currentState(now: base.addingTimeInterval(10))
        #expect(state.channel == "caedrel")
        #expect(abs(state.bufferedSeconds - 10.0) < 0.05)
        #expect(state.isRecording == false)
    }

    // MARK: - Off-Main Storage Persistence

    @Test func storagePersistsAndReloadsDrafts() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("twitch-clip-tests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let storage = TwitchClipStorage(directory: tempDir)
        try await storage.ensureDirectory()

        // Create a dummy video file so existence filter keeps the draft
        let videoURL = tempDir.appendingPathComponent("clip1.mp4")
        try Data([0x00, 0x00, 0x00, 0x18]).write(to: videoURL)

        var edit = TwitchClipEditConfig(layout: .split, splitRatio: 0.35, topRegion: .b)
        edit.chat.look = .clearText
        edit.chat.syncOffset = -0.25

        let draft = TwitchClipDraft(
            id: "clip1",
            channel: "caedrel",
            title: "baron steal",
            kind: .clip,
            duration: 28.5,
            videoFileName: "clip1.mp4",
            chatFileName: "clip1.chat.json",
            chatLineCount: 42,
            chatGaps: [RecordedChatGap(start: 10, end: 14)],
            density: [1, 3, 8, 2],
            edit: edit
        )

        await storage.saveDrafts([draft])
        let loaded = await storage.loadDrafts()
        #expect(loaded.count == 1)
        #expect(loaded[0].id == "clip1")
        #expect(loaded[0].title == "baron steal")
        #expect(loaded[0].edit.splitRatio == 0.35)
        #expect(loaded[0].edit.topRegion == .b)
        #expect(loaded[0].edit.chat.look == .clearText)
        #expect(loaded[0].edit.chat.syncOffset == -0.25)
        #expect(loaded[0].totalChatGapSeconds == 4.0)
    }

    // MARK: - Passthrough MP4 Multi-Track Interleaving (Regression for AVAssetWriter Deadlock)

    @Test func passthroughMP4InterleavesLongMultiTrackClipWithBFrames() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("twitch-clip-mp4-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let sps = MPEGTSDemuxerTests.sampleSPS
        let pps = MPEGTSDemuxerTests.samplePPS
        let asc = Data([0x11, 0x90]) // 48 kHz stereo AAC-LC
        let aacPayload = Data([0x21, 0x10, 0x04, 0x60, 0x8C, 0x1C])

        // 12 KB per video frame × 600 frames (~7.2 MB at 60 fps = 10 s) exceeds AVAssetWriter's
        // single-track interleave buffer and would deadlock forever if video were written before audio.
        func makeAVCC(nalHeader: UInt8, bodySize: Int) -> Data {
            let nalLen = UInt32(1 + bodySize)
            var out = Data(capacity: 4 + Int(nalLen))
            out.append(UInt8((nalLen >> 24) & 0xFF))
            out.append(UInt8((nalLen >> 16) & 0xFF))
            out.append(UInt8((nalLen >> 8) & 0xFF))
            out.append(UInt8(nalLen & 0xFF))
            out.append(nalHeader)
            out.append(Data(repeating: 0xAA, count: bodySize))
            return out
        }
        let idrAVCC = makeAVCC(nalHeader: 0x65, bodySize: 12_000)
        let sliceAVCC = makeAVCC(nalHeader: 0x41, bodySize: 12_000)

        let base90k: Int64 = 900_000
        let frameStep: Int64 = 1_500 // 60 fps in 90 kHz ticks
        // Realistic B-frame reorder pattern (PTS >= DTS with positive composition offsets)
        let ctsPattern: [Int64] = [3_000, 4_500, 0, 1_500]
        var videoFrames: [DemuxedVideoFrame] = []
        videoFrames.reserveCapacity(600)
        for i in 0..<600 {
            let dts = base90k + Int64(i) * frameStep
            let pts = dts + ctsPattern[i % ctsPattern.count]
            let isKey = (i % 120 == 0)
            videoFrames.append(DemuxedVideoFrame(
                avccData: isKey ? idrAVCC : sliceAVCC,
                pts90k: pts,
                dts90k: dts,
                isKeyframe: isKey,
                sps: isKey ? sps : nil,
                pps: isKey ? pps : nil
            ))
        }

        // 10 seconds of 48 kHz AAC (1024 samples/frame = 1920 ticks at 90 kHz)
        var audioFrames: [DemuxedAudioFrame] = []
        audioFrames.reserveCapacity(469)
        for i in 0..<469 {
            let pts = base90k + Int64(i) * 1_920
            audioFrames.append(DemuxedAudioFrame(
                aacData: aacPayload,
                pts90k: pts,
                sampleRate: 48_000,
                channels: 2,
                audioObjectType: 2,
                audioSpecificConfig: asc
            ))
        }

        let outputURL = tempDir.appendingPathComponent("interleaved-10s.mp4")
        let size = try await TwitchClipRecorder.writePassthroughMP4(
            videoFrames: videoFrames,
            audioFrames: audioFrames,
            basePTS90k: videoFrames[0].pts90k, // Intentionally pass PTS (> DTS) to verify B-frame base clamping
            to: outputURL
        )
        #expect(size.w > 0 && size.h > 0)
        #expect(FileManager.default.fileExists(atPath: outputURL.path))

        let asset = AVURLAsset(url: outputURL)
        let duration = try await asset.load(.duration).seconds
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        #expect(videoTracks.count == 1)
        #expect(audioTracks.count == 1)
        #expect(duration >= 9.5 && duration <= 10.6)
    }

    @Test func continuousRecordingStartStopAndInstantClipClearSavingState() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("twitch-clip-rec-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let recorder = TwitchClipRecorder()
        await recorder.reset(for: "yogscast")

        let sps = MPEGTSDemuxerTests.sampleSPS
        let pps = MPEGTSDemuxerTests.samplePPS
        let asc = Data([0x11, 0x90])
        let aacPayload = Data([0x21, 0x10, 0x04, 0x60, 0x8C, 0x1C])

        var idr = Data([0x00, 0x00, 0x20, 0x01, 0x65])
        idr.append(Data(repeating: 0x55, count: 0x2000))
        var nonIdr = Data([0x00, 0x00, 0x20, 0x01, 0x41])
        nonIdr.append(Data(repeating: 0x33, count: 0x2000))

        let base = Date(timeIntervalSince1970: 1_700_000_000)

        // Seed 2 seconds before starting recording
        for i in 0..<60 {
            let pts = Int64(i) * 3_000
            let isKey = (i % 30 == 0)
            let samples: [DemuxedSample] = [
                .video(DemuxedVideoFrame(
                    avccData: isKey ? idr : nonIdr,
                    pts90k: pts,
                    dts90k: pts,
                    isKeyframe: isKey,
                    sps: isKey ? sps : nil,
                    pps: isKey ? pps : nil
                )),
                .audio(DemuxedAudioFrame(
                    aacData: aacPayload,
                    pts90k: pts,
                    sampleRate: 48_000,
                    channels: 2,
                    audioObjectType: 2,
                    audioSpecificConfig: asc
                )),
            ]
            await recorder.ingestSamples(samples, now: base.addingTimeInterval(Double(i) / 30.0))
        }

        try await recorder.startRecording(channel: "yogscast", destinationDir: tempDir, now: base.addingTimeInterval(2.0))
        let midState = await recorder.currentState(now: base.addingTimeInterval(2.0))
        #expect(midState.isRecording == true)
        #expect(midState.isSaving == false)

        // Feed 6 more seconds during continuous recording
        for i in 60..<240 {
            let pts = Int64(i) * 3_000
            let isKey = (i % 30 == 0)
            let samples: [DemuxedSample] = [
                .video(DemuxedVideoFrame(
                    avccData: isKey ? idr : nonIdr,
                    pts90k: pts,
                    dts90k: pts,
                    isKeyframe: isKey,
                    sps: isKey ? sps : nil,
                    pps: isKey ? pps : nil
                )),
                .audio(DemuxedAudioFrame(
                    aacData: aacPayload,
                    pts90k: pts,
                    sampleRate: 48_000,
                    channels: 2,
                    audioObjectType: 2,
                    audioSpecificConfig: asc
                )),
            ]
            await recorder.ingestSamples(samples, now: base.addingTimeInterval(Double(i) / 30.0))
        }

        let recResult = try await recorder.stopRecording(title: "yogscast rec", now: base.addingTimeInterval(8.0))
        #expect(recResult.draft.kind == .recording)
        #expect(FileManager.default.fileExists(atPath: tempDir.appendingPathComponent(recResult.draft.videoFileName).path))
        #expect(FileManager.default.fileExists(atPath: tempDir.appendingPathComponent(recResult.draft.chatFileName).path))

        let afterRec = await recorder.currentState(now: base.addingTimeInterval(8.1))
        #expect(afterRec.isRecording == false)
        #expect(afterRec.isSaving == false)
        #expect(afterRec.savingKind == nil)

        // Instant clip right after recording should also succeed and clear isSaving
        let clipResult = try await recorder.saveInstantClip(
            requestedSeconds: 30,
            channel: "yogscast",
            title: "yogscast instant",
            destinationDir: tempDir,
            now: base.addingTimeInterval(8.2)
        )
        #expect(clipResult.draft.kind == .clip)
        #expect(FileManager.default.fileExists(atPath: tempDir.appendingPathComponent(clipResult.draft.videoFileName).path))

        let afterClip = await recorder.currentState(now: base.addingTimeInterval(8.3))
        #expect(afterClip.isSaving == false)
        #expect(afterClip.savingKind == nil)
    }

    // MARK: - 7TV / Twitch Emotes (Animated & Static), Spacing, Backfill, and Overlay Rasterizer

    private static func makeSolidCGImage(width: Int = 32, height: Int = 32, r: UInt8, g: UInt8, b: UInt8) throws -> CGImage {
        let cs = CGColorSpaceCreateDeviceRGB()
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        for i in stride(from: 0, to: pixels.count, by: 4) {
            pixels[i] = r
            pixels[i + 1] = g
            pixels[i + 2] = b
            pixels[i + 3] = 255
        }
        let ctx = try #require(CGContext(
            data: &pixels,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        return try #require(ctx.makeImage())
    }

    @Test func recordedChatBadgeBackwardCompatAndPlainTextSpacing() throws {
        // Legacy JSON without `animated` decodes cleanly with `animated == false`
        let legacyJSON = Data(#"{"id":"subscriber/12","title":"1-Year Sub","url":"https://example.invalid/badge.png"}"#.utf8)
        let decodedLegacy = try JSONDecoder().decode(RecordedChatBadge.self, from: legacyJSON)
        #expect(decodedLegacy.animated == false)
        #expect(decodedLegacy.id == "subscriber/12")

        let animBadge = RecordedChatBadge(
            id: "7tv/vip",
            title: "7TV",
            url: URL(string: "https://example.invalid/7tv-badge.webp")!,
            animated: true
        )
        let roundTrip = try JSONDecoder().decode(RecordedChatBadge.self, from: JSONEncoder().encode(animBadge))
        #expect(roundTrip.animated == true)

        // Emote + text boundary inserts a space instead of jamming `rcdMadgewhy block ceo man`
        let madge = RecordedChatEmote(
            id: "7tv:madge",
            name: "rcdMadge",
            url: URL(string: "https://example.invalid/madge.webp")!,
            animated: true,
            zeroWidth: false
        )
        let hat = RecordedChatEmote(
            id: "7tv:hat",
            name: "SantaHat",
            url: URL(string: "https://example.invalid/hat.webp")!,
            animated: false,
            zeroWidth: true
        )
        let entry = RecordedChatEntry(
            id: "m1",
            t: 2.0,
            login: "itsdarylg",
            displayName: "itsdarylg",
            color: 0x33CC66,
            fragments: [
                .emote(madge),
                .emote(hat),
                .text("why block ceo man"),
            ]
        )
        #expect(entry.plainText == "rcdMadge SantaHat why block ceo man")

        // renderPieces(showEmotes: true) folds trailing zero-width emote onto preceding base emote
        let visualPieces = entry.renderPieces(showEmotes: true)
        let hasStack = visualPieces.contains { piece in
            if case .emote(let base, let overlays) = piece {
                return base.name == "rcdMadge" && overlays.count == 1 && overlays[0].name == "SantaHat"
            }
            return false
        }
        #expect(hasStack == true)

        // renderPieces(showEmotes: false) falls back to plain words
        let textPieces = entry.renderPieces(showEmotes: false)
        let hasAnyEmote = textPieces.contains { piece in
            if case .emote = piece { return true }
            return false
        }
        #expect(hasAnyEmote == false)
        #expect(textPieces.contains { piece in
            if case .word(let w) = piece { return w == "rcdMadge" }
            return false
        })
    }

    @Test func decodedEmoteAssetRespectsStaticVsAnimatedAndCacheKeyTracksFrames() throws {
        let red = try Self.makeSolidCGImage(r: 240, g: 30, b: 30)
        let green = try Self.makeSolidCGImage(r: 30, g: 240, b: 30)
        let blue = try Self.makeSolidCGImage(r: 30, g: 30, b: 240)

        let staticAsset = DecodedEmoteAsset(frames: [red, green, blue], frameDurations: [0.1, 0.1, 0.1], animated: false)
        #expect(staticAsset.isAnimated == false)
        #expect(staticAsset.frameIndex(at: 0.0) == 0)
        #expect(staticAsset.frameIndex(at: 0.15) == 0)
        #expect(staticAsset.frameIndex(at: 1.25) == 0)

        let animAsset = DecodedEmoteAsset(frames: [red, green, blue], frameDurations: [0.1, 0.1, 0.1], animated: true)
        #expect(animAsset.isAnimated == true)
        #expect(animAsset.frameIndex(at: 0.02) == 0)
        #expect(animAsset.frameIndex(at: 0.12) == 1)
        #expect(animAsset.frameIndex(at: 0.22) == 2)
        // Wraps cleanly after 0.3s total duration
        #expect(animAsset.frameIndex(at: 0.32) == 0)
        #expect(animAsset.frameIndex(at: 0.42) == 1)

        let animURL = URL(string: "https://example.invalid/catjam.webp")!
        let staticURL = URL(string: "https://example.invalid/kekw.webp")!
        let badgeURL = URL(string: "https://example.invalid/badge.png")!

        let entry = RecordedChatEntry(
            id: "line-1",
            t: 1.0,
            login: "cdawg",
            displayName: "cdawg",
            color: 0xFF8844,
            paint: RecordedChatPaint(
                id: "p1",
                name: "Neon",
                kind: "linear",
                angle: 90,
                stops: [
                    RecordedChatPaint.Stop(at: 0, rgba: 0xFF3366FF),
                    RecordedChatPaint.Stop(at: 1, rgba: 0x33CCFFFF),
                ],
                color: nil
            ),
            badges: [RecordedChatBadge(id: "b1", title: "VIP", url: badgeURL, animated: false)],
            fragments: [
                .stack(
                    RecordedChatEmote(id: "e1", name: "catJAM", url: animURL, animated: true, zeroWidth: false),
                    [RecordedChatEmote(id: "e2", name: "KEKW", url: staticURL, animated: false, zeroWidth: true)]
                ),
                .text("lets go"),
            ]
        )

        let assets: [URL: DecodedEmoteAsset] = [
            animURL: animAsset,
            staticURL: staticAsset,
            badgeURL: staticAsset,
        ]
        var cfg = TwitchClipChatConfig()
        cfg.showEmotes = true
        cfg.showBadges = true
        cfg.showPaints = true

        let key0 = TwitchClipRenderer.overlayCacheKey(inGap: false, entries: [entry], config: cfg, at: 0.02, emoteAssets: assets)
        let key1 = TwitchClipRenderer.overlayCacheKey(inGap: false, entries: [entry], config: cfg, at: 0.12, emoteAssets: assets)
        let keyWrap = TwitchClipRenderer.overlayCacheKey(inGap: false, entries: [entry], config: cfg, at: 0.32, emoteAssets: assets)
        #expect(key0 != key1)
        #expect(key0 == keyWrap)

        // When showEmotes is false, animated emote frames don't churn the cache key
        var noEmotesCfg = cfg
        noEmotesCfg.showEmotes = false
        let noEmote0 = TwitchClipRenderer.overlayCacheKey(inGap: false, entries: [entry], config: noEmotesCfg, at: 0.02, emoteAssets: assets)
        let noEmote1 = TwitchClipRenderer.overlayCacheKey(inGap: false, entries: [entry], config: noEmotesCfg, at: 0.12, emoteAssets: assets)
        #expect(noEmote0 == noEmote1)

        // Rasterizing at frame 0 (red) vs frame 1 (green) yields valid non-nil CGImages with distinct pixel content
        let img0 = try #require(TwitchClipRenderer.rasterizeChatOverlay(
            entries: [entry],
            inGap: false,
            config: cfg,
            size: CGSize(width: 600, height: 320),
            at: 0.02,
            emoteAssets: assets
        ))
        let img1 = try #require(TwitchClipRenderer.rasterizeChatOverlay(
            entries: [entry],
            inGap: false,
            config: cfg,
            size: CGSize(width: 600, height: 320),
            at: 0.12,
            emoteAssets: assets
        ))
        #expect(img0.width == 600 && img0.height == 320)
        #expect(img1.width == 600 && img1.height == 320)
        let bytes0 = try #require(img0.dataProvider?.data as Data?)
        let bytes1 = try #require(img1.dataProvider?.data as Data?)
        #expect(bytes0 != bytes1)
    }

    @Test func clipRecorderBackfillsLate7TVEmotesPaintsAndDropsDeletedLines() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("twitch-clip-backfill-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let recorder = TwitchClipRecorder()
        await recorder.reset(for: "cdawg")

        let sps = MPEGTSDemuxerTests.sampleSPS
        let pps = MPEGTSDemuxerTests.samplePPS
        let asc = Data([0x11, 0x90])
        let aacPayload = Data([0x21, 0x10, 0x04, 0x60, 0x8C, 0x1C])
        var idr = Data([0x00, 0x00, 0x20, 0x01, 0x65])
        idr.append(Data(repeating: 0x55, count: 0x2000))

        let base = Date(timeIntervalSince1970: 1_700_000_000)
        for i in 0..<90 {
            let pts = Int64(i) * 3_000
            let isKey = (i % 30 == 0)
            await recorder.ingestSamples([
                .video(DemuxedVideoFrame(avccData: idr, pts90k: pts, dts90k: pts, isKeyframe: isKey, sps: isKey ? sps : nil, pps: isKey ? pps : nil)),
                .audio(DemuxedAudioFrame(aacData: aacPayload, pts90k: pts, sampleRate: 48_000, channels: 2, audioObjectType: 2, audioSpecificConfig: asc)),
            ], now: base.addingTimeInterval(Double(i) / 30.0))
        }

        // First snapshot arrives BEFORE 7TV resolves: plain text token + a second message that will be deleted
        let lineBefore = TwitchChatLine(
            id: "msg-1",
            channel: "cdawg",
            kind: .message,
            login: "itsdarylg",
            displayName: "itsdarylg",
            color: 0x33CC66,
            badges: [],
            fragments: [.text("rcdMadge why block ceo man")],
            timestamp: base.addingTimeInterval(1.0),
            mentionsMe: false,
            mine: false,
            replyTo: nil
        )
        let doomedLine = TwitchChatLine(
            id: "msg-del",
            channel: "cdawg",
            kind: .message,
            login: "spammer",
            displayName: "spammer",
            color: nil,
            badges: [],
            fragments: [.text("delete me")],
            timestamp: base.addingTimeInterval(1.2),
            mentionsMe: false,
            mine: false,
            replyTo: nil
        )
        var snap1 = TwitchChatSnapshot(channel: "cdawg")
        snap1.status = .joined(canSend: true)
        snap1.lines = [lineBefore, doomedLine]
        await recorder.ingestChatSnapshot(snap1, now: base.addingTimeInterval(1.3))

        // Second snapshot arrives AFTER 7TV backfills animated emote + paint + 7TV badge and mod deletes `msg-del`
        let resolvedEmote = ChatEmote(
            id: "7tv:madge",
            name: "rcdMadge",
            url: URL(string: "https://example.invalid/rcdMadge.webp")!,
            animated: true,
            zeroWidth: false,
            source: .sevenTv
        )
        let lineAfter = TwitchChatLine(
            id: "msg-1",
            channel: "cdawg",
            kind: .message,
            login: "itsdarylg",
            displayName: "itsdarylg",
            color: 0x33CC66,
            badges: [],
            fragments: [.emote(resolvedEmote), .text("why block ceo man")],
            timestamp: base.addingTimeInterval(1.0),
            mentionsMe: false,
            mine: false,
            replyTo: nil
        )
        var deletedDoomed = doomedLine
        deletedDoomed.deleted = true
        let paint = SevenTvPaint(
            id: "p1",
            name: "Gold",
            kind: .linear,
            angle: 45,
            stops: [SevenTvPaint.Stop(at: 0, rgba: 0xFFD700FF), SevenTvPaint.Stop(at: 1, rgba: 0xFF8800FF)],
            color: nil
        )
        let sevenTvBadge = ChatBadge(
            id: "7tv:sub",
            title: "7TV",
            url: URL(string: "https://example.invalid/7tv.webp")!,
            animated: true
        )
        var snap2 = TwitchChatSnapshot(channel: "cdawg")
        snap2.status = .joined(canSend: true)
        snap2.lines = [lineAfter, deletedDoomed]
        snap2.paints = ["itsdarylg": paint]
        snap2.sevenTvBadges = ["itsdarylg": sevenTvBadge]
        await recorder.ingestChatSnapshot(snap2, now: base.addingTimeInterval(2.5))

        let saved = try await recorder.saveInstantClip(
            requestedSeconds: 10,
            channel: "cdawg",
            title: "backfill test",
            destinationDir: tempDir,
            now: base.addingTimeInterval(3.0)
        )
        let chatURL = tempDir.appendingPathComponent(saved.draft.chatFileName)
        let chatLog = try JSONDecoder().decode(RecordedChatLog.self, from: Data(contentsOf: chatURL))
        #expect(chatLog.entries.count == 1)
        let recorded = try #require(chatLog.entries.first)
        #expect(recorded.id == "msg-1")
        #expect(recorded.paint?.id == "p1")
        #expect(recorded.badges.contains(where: { $0.id == "7tv:sub" && $0.animated == true }))
        #expect(recorded.fragments.first == .emote(RecordedChatEmote(resolvedEmote)))
        #expect(recorded.plainText == "rcdMadge why block ceo man")
    }

    // MARK: - Interactive Region Reframing (Move, 4-Corner Resize, Slot Pan, Zoom, PiP)

    @Test func movedTargetClampsWithoutEdgeDeadZone() {
        let config = TwitchClipEditConfig(
            layout: .split,
            splitRatio: 0.40,
            regionA: TwitchClipRegionTarget(cx: 0.99, cy: 0.01, w: 0.30)
        )
        let startCrop = TwitchClipTimelineBridge.cropRect(for: .a, config: config, sourceAspect: 16.0 / 9.0)
        // Resolved crop is clamped to the right/top edges (maxX == 1.0, y == 0.0)
        #expect(abs(startCrop.maxX - 1.0) < 0.0001)
        #expect(abs(startCrop.y - 0.0) < 0.0001)

        // Dragging slightly left/down from an edge responds immediately (zero dead zone)
        let moved = TwitchClipTimelineBridge.movedTarget(
            from: startCrop,
            preservingWidth: config.regionA.w,
            deltaX: -0.05,
            deltaY: 0.06
        )
        var updated = config
        updated.regionA = moved
        let movedCrop = TwitchClipTimelineBridge.cropRect(for: .a, config: updated, sourceAspect: 16.0 / 9.0)
        #expect(abs(movedCrop.maxX - 0.95) < 0.0001)
        #expect(abs(movedCrop.y - 0.06) < 0.0001)
        #expect(abs(moved.w - 0.30) < 0.0001)

        // Overshooting past edges clamps cleanly inside [0, 1]
        let clamped = TwitchClipTimelineBridge.movedTarget(
            from: startCrop,
            preservingWidth: config.regionA.w,
            deltaX: -2.0,
            deltaY: 2.0
        )
        updated.regionA = clamped
        let clampedCrop = TwitchClipTimelineBridge.cropRect(for: .a, config: updated, sourceAspect: 16.0 / 9.0)
        #expect(abs(clampedCrop.x - 0.0) < 0.0001)
        #expect(abs(clampedCrop.maxY - 1.0) < 0.0001)
    }

    @Test func pannedSlotTargetTracksFingerNaturalDirectionOneToOne() {
        let config = TwitchClipEditConfig(
            layout: .split,
            splitRatio: 0.40,
            regionB: TwitchClipRegionTarget(cx: 0.50, cy: 0.50, w: 0.40)
        )
        let startCrop = TwitchClipTimelineBridge.cropRect(for: .b, config: config, sourceAspect: 16.0 / 9.0)
        // Dragging content right (+25% of slot width) and down (+10% of slot height) shifts source crop left & up 1:1
        let next = TwitchClipTimelineBridge.pannedSlotTarget(
            from: startCrop,
            preservingWidth: config.regionB.w,
            translationX: 50,
            translationY: 20,
            slotWidth: 200,
            slotHeight: 200
        )
        let expectedCX = startCrop.midX - 0.25 * startCrop.w
        let expectedCY = startCrop.midY - 0.10 * startCrop.h
        #expect(abs(next.cx - expectedCX) < 0.0001)
        #expect(abs(next.cy - expectedCY) < 0.0001)
        #expect(abs(next.w - config.regionB.w) < 0.0001)
    }

    @Test func zoomedTargetScalesAroundCenterAndLocksAspect() {
        let sourceAspect = 16.0 / 9.0
        let config = TwitchClipEditConfig(
            layout: .split,
            splitRatio: 0.50,
            regionB: TwitchClipRegionTarget(cx: 0.50, cy: 0.50, w: 0.50)
        )
        let startCrop = TwitchClipTimelineBridge.cropRect(for: .b, config: config, sourceAspect: sourceAspect)
        let expectedAspect = TwitchClipTimelineBridge.slotAspect(for: .b, config: config)

        // Zoom in 2x -> half the source width, centered at same point
        let zoomedIn = TwitchClipTimelineBridge.zoomedTarget(
            from: startCrop,
            scale: 2.0,
            region: .b,
            config: config,
            sourceAspect: sourceAspect
        )
        var inConfig = config
        inConfig.regionB = zoomedIn
        let inCrop = TwitchClipTimelineBridge.cropRect(for: .b, config: inConfig, sourceAspect: sourceAspect)
        #expect(abs(inCrop.w - startCrop.w / 2.0) < 0.001)
        #expect(abs(inCrop.midX - startCrop.midX) < 0.001)
        #expect(abs(inCrop.midY - startCrop.midY) < 0.001)
        #expect(abs((inCrop.w * sourceAspect) / inCrop.h - expectedAspect) < 0.01)

        // Extreme zoom in respects minRegionWidth; extreme zoom out respects frame bounds
        let maxZoomIn = TwitchClipTimelineBridge.zoomedTarget(
            from: startCrop,
            scale: 20.0,
            region: .b,
            config: config,
            sourceAspect: sourceAspect
        )
        #expect(maxZoomIn.w >= TwitchClipTimelineBridge.minRegionWidth - 0.0001)

        let maxZoomOut = TwitchClipTimelineBridge.zoomedTarget(
            from: startCrop,
            scale: 0.1,
            region: .b,
            config: config,
            sourceAspect: sourceAspect
        )
        var outConfig = config
        outConfig.regionB = maxZoomOut
        let outCrop = TwitchClipTimelineBridge.cropRect(for: .b, config: outConfig, sourceAspect: sourceAspect)
        #expect(outCrop.x >= -0.0001 && outCrop.y >= -0.0001)
        #expect(outCrop.maxX <= 1.0001 && outCrop.maxY <= 1.0001)
        #expect(abs((outCrop.w * sourceAspect) / outCrop.h - expectedAspect) < 0.01)
    }

    @Test func resizedTargetSupportsAllFourCornersWithOppositeCornerAnchored() {
        let sourceAspect = 16.0 / 9.0
        let config = TwitchClipEditConfig(
            layout: .split,
            splitRatio: 0.40,
            regionA: TwitchClipRegionTarget(cx: 0.50, cy: 0.50, w: 0.30)
        )
        let startCrop = TwitchClipTimelineBridge.cropRect(for: .a, config: config, sourceAspect: sourceAspect)
        let expectedAspect = TwitchClipTimelineBridge.slotAspect(for: .a, config: config)

        let cases: [(TwitchClipResizeCorner, Double, Double, Double, Double)] = [
            // (corner, deltaX, deltaY, expectedAnchoredX, expectedAnchoredY)
            (.bottomRight, 0.10, 0.02, startCrop.x, startCrop.y),
            (.bottomLeft, -0.10, 0.02, startCrop.maxX, startCrop.y),
            (.topRight, 0.10, -0.02, startCrop.x, startCrop.maxY),
            (.topLeft, -0.10, -0.02, startCrop.maxX, startCrop.maxY),
        ]

        for (corner, dx, dy, anchorX, anchorY) in cases {
            let next = TwitchClipTimelineBridge.resizedTarget(
                from: startCrop,
                corner: corner,
                deltaX: dx,
                deltaY: dy,
                region: .a,
                config: config,
                sourceAspect: sourceAspect
            )
            var updated = config
            updated.regionA = next
            let nextCrop = TwitchClipTimelineBridge.cropRect(for: .a, config: updated, sourceAspect: sourceAspect)
            #expect(nextCrop.w > startCrop.w + 0.05, "corner=\(corner) should grow")
            #expect(abs((nextCrop.w * sourceAspect) / nextCrop.h - expectedAspect) < 0.01)

            // Verify opposite corner remained anchored
            switch corner {
            case .bottomRight:
                #expect(abs(nextCrop.x - anchorX) < 0.001)
                #expect(abs(nextCrop.y - anchorY) < 0.001)
            case .bottomLeft:
                #expect(abs(nextCrop.maxX - anchorX) < 0.001)
                #expect(abs(nextCrop.y - anchorY) < 0.001)
            case .topRight:
                #expect(abs(nextCrop.x - anchorX) < 0.001)
                #expect(abs(nextCrop.maxY - anchorY) < 0.001)
            case .topLeft:
                #expect(abs(nextCrop.maxX - anchorX) < 0.001)
                #expect(abs(nextCrop.maxY - anchorY) < 0.001)
            }
        }

        // Pure vertical drag on bottomRight also resizes smoothly via dominant axis
        let verticalGrow = TwitchClipTimelineBridge.resizedTarget(
            from: startCrop,
            corner: .bottomRight,
            deltaX: 0,
            deltaY: 0.15,
            region: .a,
            config: config,
            sourceAspect: sourceAspect
        )
        #expect(verticalGrow.w > startCrop.w + 0.05)

        // Shrinking beyond minRegionWidth clamps cleanly
        let tiny = TwitchClipTimelineBridge.resizedTarget(
            from: startCrop,
            corner: .topLeft,
            deltaX: 0.9,
            deltaY: 0.9,
            region: .a,
            config: config,
            sourceAspect: sourceAspect
        )
        #expect(abs(tiny.w - TwitchClipTimelineBridge.minRegionWidth) < 0.001)
    }

    @Test func movedPiPBoxClampsWithinVideoAreaAcrossOrientationsAndChatBands() {
        // Portrait with bottom chat band (vh = 0.80)
        var portraitBand = TwitchClipEditConfig(orientation: .portrait, layout: .pip)
        portraitBand.chat.enabled = true
        portraitBand.chat.placement = .band
        let movedDown = TwitchClipTimelineBridge.movedPiPBox(
            from: portraitBand.pip,
            deltaX: 0.9,
            deltaY: 0.9,
            config: portraitBand
        )
        var updatedPortrait = portraitBand
        updatedPortrait.pip = movedDown
        let portraitPiPSlot = TwitchClipTimelineBridge.slots(for: updatedPortrait).first(where: { $0.isPiP })
        #expect(portraitPiPSlot != nil)
        #expect((portraitPiPSlot?.rect.maxY ?? 1.0) <= 0.80 - 0.019)
        #expect((portraitPiPSlot?.rect.maxX ?? 1.0) <= 0.981)

        // Landscape with right chat sidebar (vw = 0.74)
        var landscapeBand = TwitchClipEditConfig(orientation: .landscape, layout: .pip)
        landscapeBand.chat.enabled = true
        landscapeBand.chat.placement = .band
        let movedRight = TwitchClipTimelineBridge.movedPiPBox(
            from: landscapeBand.pip,
            deltaX: 0.9,
            deltaY: 0.9,
            config: landscapeBand
        )
        var updatedLandscape = landscapeBand
        updatedLandscape.pip = movedRight
        let landscapePiPSlot = TwitchClipTimelineBridge.slots(for: updatedLandscape).first(where: { $0.isPiP })
        #expect(landscapePiPSlot != nil)
        #expect((landscapePiPSlot?.rect.maxX ?? 1.0) <= 0.74 - 0.019)
    }

    // MARK: - Live Stream Audio Suppression Gate (Clip Editor Muting)

    @Test func audioSuppressionGatePreservesUserMuteAndRefcountsTokens() {
        var gate = TwitchAudioSuppressionGate(userMuted: false)
        #expect(gate.isEffectivelyMuted == false)
        #expect(gate.isSuppressed == false)

        // Opening clip editor mutes live stream without flipping userMuted
        let token1 = UUID()
        #expect(gate.beginSuppression(token: token1) == true)
        #expect(gate.userMuted == false)
        #expect(gate.isSuppressed == true)
        #expect(gate.isEffectivelyMuted == true)

        // Nested / overlapping suppression keeps effective mute unchanged
        let token2 = UUID()
        #expect(gate.beginSuppression(token: token2) == false)
        #expect(gate.suppressionCount == 2)

        // Releasing first token keeps audio suppressed until all tokens release
        #expect(gate.endSuppression(token: token1) == false)
        #expect(gate.isEffectivelyMuted == true)

        // Unknown token release is safe and idempotent
        #expect(gate.endSuppression(token: UUID()) == false)
        #expect(gate.isEffectivelyMuted == true)

        // Releasing final token restores unmuted audio
        #expect(gate.endSuppression(token: token2) == true)
        #expect(gate.isSuppressed == false)
        #expect(gate.isEffectivelyMuted == false)

        // If user had already muted stream before editing, closing editor keeps stream muted
        #expect(gate.setUserMuted(true) == true)
        let token3 = UUID()
        #expect(gate.beginSuppression(token: token3) == false)
        #expect(gate.isEffectivelyMuted == true)
        #expect(gate.endSuppression(token: token3) == false)
        #expect(gate.userMuted == true)
        #expect(gate.isEffectivelyMuted == true)

        // User toggling mute off while suppressed updates userMuted but waits until suppression ends to unmute
        let token4 = UUID()
        #expect(gate.beginSuppression(token: token4) == false)
        #expect(gate.setUserMuted(false) == false)
        #expect(gate.userMuted == false)
        #expect(gate.isEffectivelyMuted == true)
        #expect(gate.endSuppression(token: token4) == true)
        #expect(gate.isEffectivelyMuted == false)
    }

    // MARK: - Composite MP4 Renderer (Multi-Track Interleaving & Cancellation)

    /// Synthesizes a genuine H.264 + AAC MP4 with both video and stereo 48kHz audio tracks.
    /// Using >= 4 seconds ensures `AVAssetWriter` crosses its internal interleaving threshold,
    /// covering the historical 5% interleaving deadlock regression.
    private static func makeSampleVideoWithAudioMP4(
        at url: URL,
        durationSeconds: Double = 5.0,
        width: Int = 640,
        height: Int = 360,
        fps: Int = 30
    ) async throws {
        try? FileManager.default.removeItem(at: url)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)

        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: 1_500_000,
                AVVideoMaxKeyFrameIntervalKey: fps,
            ],
        ])
        videoInput.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: videoInput,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
            ]
        )
        #expect(writer.canAdd(videoInput))
        writer.add(videoInput)

        let audioInput = AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 2,
            AVEncoderBitRateKey: 128_000,
        ])
        audioInput.expectsMediaDataInRealTime = false
        #expect(writer.canAdd(audioInput))
        writer.add(audioInput)

        #expect(writer.startWriting())
        writer.startSession(atSourceTime: .zero)

        let totalVideoFrames = Int((durationSeconds * Double(fps)).rounded())
        let sampleRate = 48_000
        let channels = 2
        let samplesPerBuffer = 1024
        let totalAudioBuffers = Int((durationSeconds * Double(sampleRate)).rounded()) / samplesPerBuffer

        var asbd = AudioStreamBasicDescription(
            mSampleRate: Float64(sampleRate),
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: UInt32(channels * 2),
            mFramesPerPacket: 1,
            mBytesPerFrame: UInt32(channels * 2),
            mChannelsPerFrame: UInt32(channels),
            mBitsPerChannel: 16,
            mReserved: 0
        )
        var audioFormatDesc: CMAudioFormatDescription?
        let fmtStatus = CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            asbd: &asbd,
            layoutSize: 0,
            layout: nil,
            magicCookieSize: 0,
            magicCookie: nil,
            extensions: nil,
            formatDescriptionOut: &audioFormatDesc
        )
        #expect(fmtStatus == noErr)
        let formatDesc = try #require(audioFormatDesc)

        final class PumpBox: @unchecked Sendable {
            let videoInput: AVAssetWriterInput
            let adaptor: AVAssetWriterInputPixelBufferAdaptor
            let audioInput: AVAssetWriterInput
            let formatDesc: CMAudioFormatDescription
            var videoFrame = 0
            var audioBufferIndex = 0
            var videoDone = false
            var audioDone = false
            init(
                videoInput: AVAssetWriterInput,
                adaptor: AVAssetWriterInputPixelBufferAdaptor,
                audioInput: AVAssetWriterInput,
                formatDesc: CMAudioFormatDescription
            ) {
                self.videoInput = videoInput
                self.adaptor = adaptor
                self.audioInput = audioInput
                self.formatDesc = formatDesc
            }
        }
        let box = PumpBox(videoInput: videoInput, adaptor: adaptor, audioInput: audioInput, formatDesc: formatDesc)
        let vq = DispatchQueue(label: "test.mp4.video")
        let aq = DispatchQueue(label: "test.mp4.audio")
        let group = DispatchGroup()

        group.enter()
        videoInput.requestMediaDataWhenReady(on: vq) {
            while box.videoInput.isReadyForMoreMediaData && !box.videoDone {
                if box.videoFrame >= totalVideoFrames {
                    box.videoDone = true
                    box.videoInput.markAsFinished()
                    group.leave()
                    return
                }
                autoreleasepool {
                    if let pool = box.adaptor.pixelBufferPool {
                        var pb: CVPixelBuffer?
                        if CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pb) == kCVReturnSuccess, let pb {
                            CVPixelBufferLockBaseAddress(pb, [])
                            if let base = CVPixelBufferGetBaseAddress(pb) {
                                let bytesPerRow = CVPixelBufferGetBytesPerRow(pb)
                                memset(base, Int32((box.videoFrame * 7) % 255), bytesPerRow * height)
                            }
                            CVPixelBufferUnlockBaseAddress(pb, [])
                            let pts = CMTime(value: CMTimeValue(box.videoFrame), timescale: CMTimeScale(fps))
                            box.adaptor.append(pb, withPresentationTime: pts)
                        }
                    }
                    box.videoFrame += 1
                }
            }
        }

        group.enter()
        audioInput.requestMediaDataWhenReady(on: aq) {
            while box.audioInput.isReadyForMoreMediaData && !box.audioDone {
                if box.audioBufferIndex >= totalAudioBuffers {
                    box.audioDone = true
                    box.audioInput.markAsFinished()
                    group.leave()
                    return
                }
                autoreleasepool {
                    let byteCount = samplesPerBuffer * channels * MemoryLayout<Int16>.size
                    var blockBuffer: CMBlockBuffer?
                    let bbStatus = CMBlockBufferCreateWithMemoryBlock(
                        allocator: kCFAllocatorDefault,
                        memoryBlock: nil,
                        blockLength: byteCount,
                        blockAllocator: kCFAllocatorDefault,
                        customBlockSource: nil,
                        offsetToData: 0,
                        dataLength: byteCount,
                        flags: 0,
                        blockBufferOut: &blockBuffer
                    )
                    if bbStatus == kCMBlockBufferNoErr, let blockBuffer {
                        CMBlockBufferFillDataBytes(with: 0, blockBuffer: blockBuffer, offsetIntoDestination: 0, dataLength: byteCount)
                        let sampleOffset = Int64(box.audioBufferIndex * samplesPerBuffer)
                        let pts = CMTime(value: sampleOffset, timescale: CMTimeScale(sampleRate))
                        var sampleBuffer: CMSampleBuffer?
                        let sbStatus = CMAudioSampleBufferCreateReadyWithPacketDescriptions(
                            allocator: kCFAllocatorDefault,
                            dataBuffer: blockBuffer,
                            formatDescription: box.formatDesc,
                            sampleCount: samplesPerBuffer,
                            presentationTimeStamp: pts,
                            packetDescriptions: nil,
                            sampleBufferOut: &sampleBuffer
                        )
                        if sbStatus == noErr, let sampleBuffer {
                            box.audioInput.append(sampleBuffer)
                        }
                    }
                    box.audioBufferIndex += 1
                }
            }
        }

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            group.notify(queue: DispatchQueue.global(qos: .userInitiated)) {
                continuation.resume()
            }
        }

        await writer.finishWriting()
        #expect(writer.status == .completed, "fixture writer failed: \(writer.error?.localizedDescription ?? "unknown")")
    }

    @Test func renderCompositeMP4CompletesMultiTrackVideoAndAudioWithoutDeadlock() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("twitch-clip-render-5s-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let sourceURL = tempDir.appendingPathComponent("source.mp4")
        let outputURL = tempDir.appendingPathComponent("rendered.mp4")
        try await Self.makeSampleVideoWithAudioMP4(at: sourceURL, durationSeconds: 5.0)

        var config = TwitchClipEditConfig(orientation: .portrait, layout: .split, splitRatio: 0.45)
        config.chat.enabled = true
        config.chat.placement = .bottom
        let log = RecordedChatLog(
            channel: "gigguk",
            duration: 5.0,
            entries: [
                RecordedChatEntry(id: "c1", t: 0.5, login: "viewer1", displayName: "Viewer1", color: 0x33CCFF, fragments: [.text("hello chat")]),
                RecordedChatEntry(id: "c2", t: 2.5, login: "viewer2", displayName: "Viewer2", color: 0xFF6699, fragments: [.text("no more 5% freeze!")]),
            ],
            gaps: []
        )

        let progressSamples = Mutex<[Double]>([])
        let stats = try await TwitchClipRenderer.renderCompositeMP4(
            videoURL: sourceURL,
            log: log,
            config: config,
            duration: 5.0,
            outputURL: outputURL,
            progress: { frac in
                progressSamples.withLock { $0.append(frac) }
            }
        )

        let samples = progressSamples.withLock { $0 }
        #expect(samples.contains(where: { $0 > 0.25 && $0 < 0.99 }))
        #expect(samples.last == 1.0)
        #expect(stats.chatEntries == 2)
        #expect(FileManager.default.fileExists(atPath: outputURL.path))

        let outAsset = AVURLAsset(url: outputURL)
        let videoTracks = try await outAsset.loadTracks(withMediaType: .video)
        let audioTracks = try await outAsset.loadTracks(withMediaType: .audio)
        let outDuration = try await outAsset.load(.duration).seconds
        #expect(videoTracks.count == 1)
        #expect(audioTracks.count == 1)
        #expect(outDuration >= 4.5 && outDuration <= 5.5)
        let naturalSize = try await videoTracks[0].load(.naturalSize)
        #expect(Int(naturalSize.width.rounded()) == 1080)
        #expect(Int(naturalSize.height.rounded()) == 1920)
    }

    @Test func renderCompositeMP4CancellationStopsPromptlyAndCleansPartialFile() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("twitch-clip-render-cancel-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let sourceURL = tempDir.appendingPathComponent("source.mp4")
        let outputURL = tempDir.appendingPathComponent("cancelled.mp4")
        try await Self.makeSampleVideoWithAudioMP4(at: sourceURL, durationSeconds: 5.0)

        let config = TwitchClipEditConfig(orientation: .portrait, layout: .split, splitRatio: 0.50)
        let log = RecordedChatLog(channel: "cdawg", duration: 5.0, entries: [], gaps: [])
        let firstProgress = Gate()

        let task = Task {
            try await TwitchClipRenderer.renderCompositeMP4(
                videoURL: sourceURL,
                log: log,
                config: config,
                duration: 5.0,
                outputURL: outputURL,
                progress: { frac in
                    if frac > 0.02 {
                        Task { await firstProgress.open() }
                    }
                }
            )
        }

        await firstProgress.wait()
        task.cancel()

        var caughtCancellation = false
        do {
            _ = try await task.value
        } catch is CancellationError {
            caughtCancellation = true
        }
        #expect(caughtCancellation == true)
        #expect(!FileManager.default.fileExists(atPath: outputURL.path))
    }

    // MARK: - Background Render Queue + UnifiedQueue & ActivityModel Integration

    @Test @MainActor func backgroundRenderQueueIntegratesWithUnifiedQueueAndActivityModel() async throws {
        let h = Harness(.shortClip)
        let client = h.ctx.client
        let app = AppModel(context: h.ctx, library: LibraryModel(context: h.ctx), makeClient: { _ in client })
        let store = app.twitchClips

        // Seed two local drafts with dummy video files on disk
        try FileManager.default.createDirectory(at: store.directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: store.directory) }

        let draft1 = TwitchClipDraft(
            id: "draft-1",
            channel: "gigguk",
            title: "anime tier list moment",
            kind: .clip,
            duration: 12.0,
            videoFileName: "draft-1.mp4",
            chatFileName: "draft-1.chat.json",
            chatLineCount: 4
        )
        let draft2 = TwitchClipDraft(
            id: "draft-2",
            channel: "cdawg",
            title: "monke scream",
            kind: .recording,
            duration: 8.0,
            videoFileName: "draft-2.mp4",
            chatFileName: "draft-2.chat.json",
            chatLineCount: 2
        )
        try Data([0x00, 0x01, 0x02]).write(to: store.videoURL(for: draft1))
        try Data([0x00, 0x01, 0x02]).write(to: store.videoURL(for: draft2))

        let gate1 = Gate()
        let started1 = Gate()
        let shouldFail = Mutex<Bool>(false)

        store.renderMP4 = { _, _, _, _, outURL, progress in
            progress?(0.35)
            await started1.open()
            await gate1.wait()
            try Task.checkCancellation()
            if shouldFail.withLock({ $0 }) {
                throw TwitchClipRendererError.exportFailed("simulated encoder error")
            }
            try Data("fake-mp4".utf8).write(to: outURL)
            progress?(1.0)
            return TwitchClipRenderStats(
                renderMs: 420,
                chatEntries: 4,
                emotesPrefetched: 0,
                animatedEmotes: 0,
                badgesPrefetched: 0,
                overlayRasterizations: 2
            )
        }

        var telemetryJobs: [TwitchClipRenderJob] = []
        store.onRenderTelemetry = { job in telemetryJobs.append(job) }

        // Enqueue both renders: first starts rendering immediately, second waits in line
        let job1 = store.enqueueRender(draft: draft1)
        let job2 = store.enqueueRender(draft: draft2)
        await started1.wait()

        #expect(store.activeRenderCount == 2)
        #expect(app.activity.activeCount == 2)
        #expect(app.unifiedQueue.badgeCount == 2)

        let queueItems = app.unifiedQueue.items
        #expect(queueItems.contains { $0.id == "clip-render:\(job1.id)" && $0.section == .now })
        #expect(queueItems.contains { $0.id == "clip-render:\(job2.id)" && $0.section == .waiting })

        let waitingStatus = try #require(app.activity.status("clip-render:\(job2.id)"))
        #expect(waitingStatus.stage == .queued(ahead: 1))
        #expect(waitingStatus.canCancel == true)

        // Cancel the waiting job through ActivityModel
        await app.activity.perform(.cancel, on: waitingStatus.id)
        #expect(store.activeRenderCount == 1)
        #expect(app.activity.activeCount == 1)
        #expect(app.activity.status("clip-render:\(job2.id)") == nil)

        // Complete the active render (drive Harness virtual clock through PreviewCobaltClient.upload)
        await gate1.open()
        await h.drive(until: { store.activeRenderCount == 0 })
        await store.waitForRenderQueue()

        let finishedJob = try #require(store.renderJobs.first(where: { $0.id == job1.id }))
        #expect(finishedJob.isDone == true)
        #expect(app.activity.activeCount == 0)
        #expect(telemetryJobs.count == 1)
        #expect(telemetryJobs.first?.isDone == true)

        let settledStatus = try #require(app.activity.status("clip-render:\(job1.id)"))
        #expect(settledStatus.bucket == .settled)
        #expect(settledStatus.canDismiss == true)

        // Dismiss through ActivityModel
        await app.activity.perform(.dismiss, on: settledStatus.id)
        #expect(store.renderJobs.isEmpty)
        #expect(app.activity.status("clip-render:\(job1.id)") == nil)

        // Verify failure -> attention -> retry -> success flow
        shouldFail.withLock { $0 = true }
        let failJob = store.enqueueRender(draft: draft2)
        await h.drive(until: { store.activeRenderCount == 0 })
        await store.waitForRenderQueue()

        let failedStatus = try #require(app.activity.status("clip-render:\(failJob.id)"))
        #expect(failedStatus.needsAttention == true)
        #expect(failedStatus.canRetry == true)
        #expect(app.activity.attentionCount == 1)

        shouldFail.withLock { $0 = false }
        await app.activity.perform(.retry, on: failedStatus.id)
        await h.drive(until: { store.activeRenderCount == 0 })
        await store.waitForRenderQueue()

        let retriedJob = try #require(store.renderJobs.first(where: { $0.id == failJob.id }))
        #expect(retriedJob.isDone == true)
        #expect(app.activity.attentionCount == 0)
    }

    // MARK: - Clip Render Live Activity

    @Test @MainActor func clipRenderLiveActivitySingleJobProgressThrottleAndDone() async {
        var clockNow = Date(timeIntervalSince1970: 1_700_000_000)
        let adapter = FakeClipRenderLiveAdapter(clock: { clockNow })
        let manager = ClipRenderLiveManager(adapter: adapter, now: { clockNow })

        let draft = TwitchClipDraft(
            id: "d-live-1",
            channel: "esfandtv",
            title: "big clutch play",
            kind: .clip,
            duration: 30,
            videoFileName: "d-live-1.mp4",
            chatFileName: "d-live-1.chat.json",
            chatLineCount: 12,
            edit: TwitchClipEditConfig(orientation: .portrait)
        )

        // Start rendering -> requests one Live Activity on step 0 ("render")
        let jStart = TwitchClipRenderJob(
            id: "r1",
            draft: draft,
            state: .rendering(progress: 0.05),
            createdAt: clockNow,
            startedAt: clockNow,
            updatedAt: clockNow
        )
        await manager.observe([jStart])
        #expect(adapter.requests.count == 1)
        let handle = adapter.handles[0]
        #expect(handle.attributes.id == "clip-render")
        #expect(handle.attributes.kind == "clip-render")
        #expect(handle.attributes.title == "clip render")
        #expect(handle.attributes.open == JobLiveLinks.jobs)
        #expect(handle.state.phase == .working)
        #expect(handle.state.steps == ["render", "upload"])
        #expect(handle.state.step == 0)
        #expect(handle.state.headline == "rendering big clutch play")
        #expect(handle.state.detail == "esfandtv · 9:16")
        #expect(handle.state.compact == "4%")

        let initialUpdates = handle.updates.count

        // Small 1% tick within 0.1s -> throttled (no ActivityKit spam)
        clockNow = clockNow.addingTimeInterval(0.1)
        var jTiny = jStart
        jTiny.state = .rendering(progress: 0.06)
        jTiny.updatedAt = clockNow
        await manager.observe([jTiny])
        #expect(handle.updates.count == initialUpdates)

        // Larger jump (>= 5% overall fraction) -> pushed immediately
        clockNow = clockNow.addingTimeInterval(0.2)
        var jMid = jStart
        jMid.state = .rendering(progress: 0.50)
        jMid.updatedAt = clockNow
        await manager.observe([jMid])
        #expect(handle.updates.count == initialUpdates + 1)
        #expect(handle.state.compact == "43%")

        // Transition to upload step -> pushed immediately even within 0.1s
        clockNow = clockNow.addingTimeInterval(0.1)
        var jUpload = jStart
        jUpload.state = .uploading(progress: 0.20)
        jUpload.updatedAt = clockNow
        await manager.observe([jUpload])
        #expect(handle.updates.count == initialUpdates + 2)
        #expect(handle.state.step == 1)
        #expect(handle.state.headline == "uploading big clutch play")
        #expect(handle.state.detail == "saving to library (private)")
        #expect(handle.state.compact == "88%")

        // Finish -> ends cleanly with done summary and 60s dismissal
        clockNow = clockNow.addingTimeInterval(2.0)
        var jDone = jStart
        jDone.state = .done(itemID: "item-99", finishedAt: clockNow)
        jDone.updatedAt = clockNow
        await manager.observe([jDone])
        #expect(handle.isEnded)
        #expect(handle.end?.state.phase == .done)
        #expect(handle.end?.state.step == 2)
        #expect(handle.end?.state.headline == "clip saved to library")
        #expect(handle.end?.state.result == "esfandtv · 9:16 · private")
        #expect(handle.end?.dismissAt == clockNow.addingTimeInterval(JobLiveTimes.doneSeconds))
    }

    @Test @MainActor func clipRenderLiveActivityBatchAndCancellation() async {
        var clockNow = Date(timeIntervalSince1970: 1_700_001_000)
        let adapter = FakeClipRenderLiveAdapter(clock: { clockNow })
        let manager = ClipRenderLiveManager(adapter: adapter, now: { clockNow })

        let d1 = TwitchClipDraft(
            id: "b1", channel: "cdawg", title: "clip one", kind: .clip, duration: 15,
            videoFileName: "b1.mp4", chatFileName: "b1.chat.json", chatLineCount: 0
        )
        let d2 = TwitchClipDraft(
            id: "b2", channel: "cdawg", title: "clip two", kind: .clip, duration: 20,
            videoFileName: "b2.mp4", chatFileName: "b2.chat.json", chatLineCount: 0,
            edit: TwitchClipEditConfig(orientation: .landscape)
        )

        // Two clips queued/rendering -> ONE grouped Live Activity
        let j1 = TwitchClipRenderJob(id: "r1", draft: d1, state: .rendering(progress: 0.50), createdAt: clockNow, startedAt: clockNow, updatedAt: clockNow)
        let j2 = TwitchClipRenderJob(id: "r2", draft: d2, state: .queued, createdAt: clockNow, updatedAt: clockNow)
        await manager.observe([j1, j2])

        #expect(adapter.requests.count == 1)
        let batchHandle = adapter.handles[0]
        #expect(batchHandle.state.headline == "rendering clips · 0 of 2")
        #expect(batchHandle.state.detail == "clip one")
        #expect(batchHandle.state.compact == "0/2")

        // First clip finishes, second starts rendering
        clockNow = clockNow.addingTimeInterval(4)
        var j1Done = j1
        j1Done.state = .done(itemID: "item-1", finishedAt: clockNow)
        var j2Run = j2
        j2Run.state = .rendering(progress: 0.25)
        await manager.observe([j1Done, j2Run])
        #expect(adapter.requests.count == 1)
        #expect(batchHandle.state.headline == "rendering clips · 1 of 2")
        #expect(batchHandle.state.detail == "clip two")
        #expect(batchHandle.state.compact == "1/2")

        // Second fails -> ends with mixed summary and failedSeconds dismissal
        clockNow = clockNow.addingTimeInterval(3)
        var j2Fail = j2
        j2Fail.state = .failed(message: "upload timed out", failedAt: clockNow)
        await manager.observe([j1Done, j2Fail])
        #expect(batchHandle.isEnded)
        #expect(batchHandle.end?.state.phase == .done)
        #expect(batchHandle.end?.state.headline == "1 saved · 1 failed")
        #expect(batchHandle.end?.state.compact == "1/2")
        #expect(batchHandle.end?.dismissAt == clockNow.addingTimeInterval(JobLiveTimes.failedSeconds))

        // Cancelling a solo clip dismisses the Live Activity immediately with no terminal banner
        clockNow = clockNow.addingTimeInterval(5)
        let jCancel = TwitchClipRenderJob(id: "r3", draft: d1, state: .rendering(progress: 0.30), createdAt: clockNow, startedAt: clockNow, updatedAt: clockNow)
        await manager.observe([jCancel])
        #expect(adapter.requests.count == 2)
        let cancelHandle = adapter.handles[1]
        #expect(!cancelHandle.isEnded)

        clockNow = clockNow.addingTimeInterval(1)
        await manager.observe([])
        #expect(cancelHandle.isEnded)
        #expect(cancelHandle.end?.dismissAt == nil)
    }

    @Test @MainActor func clipRenderLiveActivityWiresThroughAppModel() async throws {
        let h = Harness(.shortClip)
        let client = h.ctx.client
        let app = AppModel(context: h.ctx, library: LibraryModel(context: h.ctx), makeClient: { _ in client })
        let adapter = FakeClipRenderLiveAdapter(clock: { h.ctx.clock.now() })
        let live = ClipRenderLiveManager(adapter: adapter, now: { h.ctx.clock.now() })
        app.clipRenderLive = live

        let store = app.twitchClips
        try FileManager.default.createDirectory(at: store.directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: store.directory) }

        let draft = TwitchClipDraft(
            id: "d-app-1",
            channel: "gigguk",
            title: "live activity clip",
            kind: .clip,
            duration: 10.0,
            videoFileName: "d-app-1.mp4",
            chatFileName: "d-app-1.chat.json",
            chatLineCount: 0
        )
        try Data([0x00, 0x01, 0x02]).write(to: store.videoURL(for: draft))

        let started = Gate()
        let finishGate = Gate()
        store.renderMP4 = { _, _, _, _, outURL, progress in
            progress?(0.40)
            await started.open()
            await finishGate.wait()
            try Data("fake-mp4".utf8).write(to: outURL)
            progress?(1.0)
            return TwitchClipRenderStats(
                renderMs: 120,
                chatEntries: 0,
                emotesPrefetched: 0,
                animatedEmotes: 0,
                badgesPrefetched: 0,
                overlayRasterizations: 0
            )
        }

        _ = store.enqueueRender(draft: draft)
        await started.wait()
        await live.waitForScheduled()

        #expect(adapter.requests.count == 1)
        let handle = adapter.handles[0]
        #expect(!handle.isEnded)
        #expect(handle.attributes.kind == "clip-render")
        #expect(handle.state.headline == "rendering live activity clip")

        await finishGate.open()
        await h.drive(until: { store.activeRenderCount == 0 })
        await store.waitForRenderQueue()
        await live.waitForScheduled()

        #expect(handle.isEnded)
        #expect(handle.end?.state.phase == .done)
        #expect(handle.end?.state.headline == "clip saved to library")
    }

    // MARK: - Preview-vs-Render Chat Layout & Band Parity

    @Test func chatLayoutMetricsAreStrictlyScaleInvariantAcrossPreviewGifAndMP4() {
        let orientations: [TwitchClipOrientation] = [.portrait, .landscape]
        let placements: [TwitchClipChatPlacement] = [.band, .bottom, .seam, .top]
        let looks: [TwitchClipChatLook] = [.liquidGlass, .clearText]
        let scales: [Double] = [0.8, 1.0, 1.3, 1.6]

        for orientation in orientations {
            for placement in placements {
                var edit = TwitchClipEditConfig()
                edit.orientation = orientation
                edit.chat.enabled = true
                edit.chat.placement = placement
                let rect = TwitchClipTimelineBridge.chatOverlayRect(for: edit)
                let mp4Canvas = TwitchClipTimelineBridge.canvasSize(for: edit)

                // Three viewport scales: ~22.7% iPad preview, 50% Studio GIF, 100% 1080p MP4
                let previewFactor = 245.5 / Double(mp4Canvas.w)
                let gifFactor = 0.5
                let boxMP4 = (w: rect.w * Double(mp4Canvas.w), h: rect.h * Double(mp4Canvas.h))
                let boxGIF = (w: boxMP4.w * gifFactor, h: boxMP4.h * gifFactor)
                let boxPreview = (w: boxMP4.w * previewFactor, h: boxMP4.h * previewFactor)

                for look in looks {
                    for scale in scales {
                        var chat = edit.chat
                        chat.look = look
                        chat.scale = scale

                        let mMP4 = TwitchClipTimelineBridge.chatLayoutMetrics(boxWidth: boxMP4.w, boxHeight: boxMP4.h, orientation: orientation, chat: chat)
                        let mGIF = TwitchClipTimelineBridge.chatLayoutMetrics(boxWidth: boxGIF.w, boxHeight: boxGIF.h, orientation: orientation, chat: chat)
                        let mPre = TwitchClipTimelineBridge.chatLayoutMetrics(boxWidth: boxPreview.w, boxHeight: boxPreview.h, orientation: orientation, chat: chat)

                        #expect(mMP4.usePerRowPills == (look == .liquidGlass && placement != .band))
                        #expect(mGIF.usePerRowPills == mMP4.usePerRowPills)
                        #expect(mPre.usePerRowPills == mMP4.usePerRowPills)

                        // Every spatial metric must keep the exact same proportion to box width across all resolutions
                        #expect(abs((mPre.fontSize / mPre.boxWidth) - (mMP4.fontSize / mMP4.boxWidth)) < 1e-6)
                        #expect(abs((mGIF.fontSize / mGIF.boxWidth) - (mMP4.fontSize / mMP4.boxWidth)) < 1e-6)
                        #expect(abs((mPre.padX / mPre.boxWidth) - (mMP4.padX / mMP4.boxWidth)) < 1e-6)
                        #expect(abs((mPre.padY / mPre.boxHeight) - (mMP4.padY / mMP4.boxHeight)) < 1e-6)
                        #expect(abs((mPre.maxTextWidth / mPre.boxWidth) - (mMP4.maxTextWidth / mMP4.boxWidth)) < 1e-6)
                        #expect(abs((mPre.rowSpacing / mPre.fontSize) - (mMP4.rowSpacing / mMP4.fontSize)) < 1e-6)
                        #expect(abs((mPre.badgeSide / mPre.fontSize) - (mMP4.badgeSide / mMP4.fontSize)) < 1e-6)
                        #expect(abs((mPre.emoteHeight / mPre.fontSize) - (mMP4.emoteHeight / mMP4.fontSize)) < 1e-6)
                        #expect(abs((mPre.pillPadX / mPre.fontSize) - (mMP4.pillPadX / mMP4.fontSize)) < 1e-6)
                        #expect(abs((mPre.pillPadY / mPre.fontSize) - (mMP4.pillPadY / mMP4.fontSize)) < 1e-6)
                    }
                }
            }
        }

        // Verify 160% scale on 1080p portrait band is NOT clamped at the legacy 42px cap
        var highScale = TwitchClipChatConfig()
        highScale.placement = .band
        highScale.scale = 1.6
        let m100 = TwitchClipTimelineBridge.chatLayoutMetrics(boxWidth: 1080, boxHeight: 384, orientation: .portrait, chat: TwitchClipChatConfig(placement: .band, scale: 1.0))
        let m160 = TwitchClipTimelineBridge.chatLayoutMetrics(boxWidth: 1080, boxHeight: 384, orientation: .portrait, chat: highScale)
        #expect(abs(m100.fontSize - 43.2) < 1e-6)
        #expect(abs(m160.fontSize - 69.12) < 1e-6)
        #expect(abs((m160.fontSize / m100.fontSize) - 1.6) < 1e-6)

        // Verify PiP corner radius scales linearly with canvas short side (28px at 1080p)
        #expect(abs(TwitchClipTimelineBridge.pipCornerRadius(canvasWidth: 1080, canvasHeight: 1920) - 28.0) < 1e-6)
        #expect(abs(TwitchClipTimelineBridge.pipCornerRadius(canvasWidth: 540, canvasHeight: 960) - 14.0) < 1e-6)
        #expect(abs(TwitchClipTimelineBridge.pipCornerRadius(canvasWidth: 1920, canvasHeight: 1080) - 28.0) < 1e-6)
    }

    @Test func maxVisibleChatLinesSupportsHeightBasedBandFilling() {
        var cfg = TwitchClipEditConfig()
        cfg.orientation = .portrait
        cfg.chat.placement = .band
        #expect(TwitchClipTimelineBridge.maxVisibleChatLines(for: cfg) == 8)
        cfg.chat.placement = .bottom
        #expect(TwitchClipTimelineBridge.maxVisibleChatLines(for: cfg) == 10)

        cfg.orientation = .landscape
        cfg.chat.placement = .band
        #expect(TwitchClipTimelineBridge.maxVisibleChatLines(for: cfg) == 18)
        cfg.chat.placement = .seam
        #expect(TwitchClipTimelineBridge.maxVisibleChatLines(for: cfg) == 18)
        cfg.chat.placement = .bottom
        #expect(TwitchClipTimelineBridge.maxVisibleChatLines(for: cfg) == 10)
    }

    private static func readRGBAPixels(from image: CGImage) throws -> (width: Int, height: Int, bytes: [UInt8]) {
        let w = image.width
        let h = image.height
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let ctx = try #require(CGContext(
            data: &bytes,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w * 4,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return (w, h, bytes)
    }

    @Test func bandRasterizerFillsUpperBandAndPlacesOrientationAwareSeparator() throws {
        let entries: [RecordedChatEntry] = (1...8).map { idx in
            RecordedChatEntry(
                id: "b-\(idx)",
                t: Double(idx),
                login: "viewer\(idx)",
                displayName: "Viewer\(idx)",
                color: 0x66CCFF,
                fragments: [.text("hello chat message number \(idx) in the band")]
            )
        }

        // 1. Portrait 1080×384 band: separator on TOP edge, chat fills into upper half (no 32% top void)
        var portraitChat = TwitchClipChatConfig()
        portraitChat.placement = .band
        portraitChat.look = .liquidGlass
        portraitChat.scale = 1.0

        let portraitImg = try #require(TwitchClipRenderer.rasterizeChatOverlay(
            entries: entries,
            inGap: false,
            config: portraitChat,
            size: CGSize(width: 1080, height: 384),
            orientation: .portrait
        ))
        let p = try Self.readRGBAPixels(from: portraitImg)
        let fillR = Int((TwitchClipChatLayoutMetrics.bandFillRGB.r * 255.0).rounded())
        let sepR = Int((TwitchClipChatLayoutMetrics.bandSeparatorRGB.r * 255.0).rounded())

        // Row y=0 (top edge of image) should be the horizontal separator
        let topMidIdx = (0 * p.width + p.width / 2) * 4
        #expect(abs(Int(p.bytes[topMidIdx]) - sepR) <= 4)

        // Find topmost row containing bright chat text pixels (below separator)
        var minTextY = p.height
        var maxTextY = -1
        for y in 4..<p.height {
            for x in 0..<p.width {
                let i = (y * p.width + x) * 4
                let r = Int(p.bytes[i])
                let g = Int(p.bytes[i + 1])
                let b = Int(p.bytes[i + 2])
                if max(r, max(g, b)) > fillR + 40 {
                    minTextY = min(minTextY, y)
                    maxTextY = max(maxTextY, y)
                    break
                }
            }
        }
        // With 8 messages available at 100%, text should reach well into the upper half (top < 30% of band height)
        // and stay below top padding (padY ≈ 15px)
        #expect(minTextY >= 12)
        #expect(minTextY < 115)
        #expect(maxTextY > 340)

        // 2. Landscape 499×1080 sidebar band: separator on LEFT edge, NOT top edge
        let landscapeImg = try #require(TwitchClipRenderer.rasterizeChatOverlay(
            entries: entries,
            inGap: false,
            config: portraitChat,
            size: CGSize(width: 499, height: 1080),
            orientation: .landscape
        ))
        let l = try Self.readRGBAPixels(from: landscapeImg)
        let leftEdgeIdx = (540 * l.width + 0) * 4
        let topMiddleIdx = (0 * l.width + 250) * 4
        #expect(abs(Int(l.bytes[leftEdgeIdx]) - sepR) <= 4)
        #expect(abs(Int(l.bytes[topMiddleIdx]) - fillR) <= 4)
    }

    @Test func rasterizerScalesAboveLegacyCapAndDrawsTallNewestRow() throws {
        let shortEntry = RecordedChatEntry(
            id: "s-1",
            t: 1.0,
            login: "tester",
            displayName: "Tester",
            color: 0xFFAA33,
            fragments: [.text("hello world")]
        )

        func nonTransparentBounds(_ img: CGImage) throws -> (minY: Int, maxY: Int, count: Int) {
            let px = try Self.readRGBAPixels(from: img)
            var minY = px.height
            var maxY = -1
            var count = 0
            for y in 0..<px.height {
                for x in 0..<px.width {
                    if px.bytes[(y * px.width + x) * 4 + 3] > 24 {
                        minY = min(minY, y)
                        maxY = max(maxY, y)
                        count += 1
                    }
                }
            }
            return (minY, maxY, count)
        }

        let img100 = try #require(TwitchClipRenderer.rasterizeChatOverlay(
            entries: [shortEntry],
            inGap: false,
            config: TwitchClipChatConfig(placement: .bottom, look: .clearText, scale: 1.0),
            size: CGSize(width: 1080, height: 384),
            orientation: .portrait
        ))
        let img160 = try #require(TwitchClipRenderer.rasterizeChatOverlay(
            entries: [shortEntry],
            inGap: false,
            config: TwitchClipChatConfig(placement: .bottom, look: .clearText, scale: 1.6),
            size: CGSize(width: 1080, height: 384),
            orientation: .portrait
        ))
        let b100 = try nonTransparentBounds(img100)
        let b160 = try nonTransparentBounds(img160)
        let h100 = max(1, b100.maxY - b100.minY)
        let h160 = max(1, b160.maxY - b160.minY)
        // At 160% vs 100%, rendered text height must grow substantially (legacy 42px cap froze growth at ~1.08x)
        #expect(Double(h160) / Double(h100) > 1.35)

        // Single very tall wrapped message at 160% in a short box must still render non-empty pixels
        let tallEntry = RecordedChatEntry(
            id: "tall-1",
            t: 2.0,
            login: "longwriter",
            displayName: "LongWriter",
            color: 0x33FFAA,
            fragments: [.text("this is a deliberately long chat message that wraps across multiple lines even at 160 percent scale")]
        )
        let tallImg = try #require(TwitchClipRenderer.rasterizeChatOverlay(
            entries: [tallEntry],
            inGap: false,
            config: TwitchClipChatConfig(placement: .bottom, look: .liquidGlass, scale: 1.6),
            size: CGSize(width: 1080, height: 150),
            orientation: .portrait
        ))
        let tallBounds = try nonTransparentBounds(tallImg)
        #expect(tallBounds.count > 1000)
    }
}

@MainActor
private final class FakeClipRenderLiveAdapter: ClipRenderLiveAdapter {
    var isAvailable = true
    var handles: [FakeLiveHandle] = []
    var requests: [JobLiveJob] = []
    let clock: @MainActor () -> Date

    init(clock: @escaping @MainActor () -> Date) {
        self.clock = clock
    }

    var activities: [any JobActivityHandle] { handles }

    func request(_ job: JobLiveJob, staleDate: Date, push: Bool) throws -> any JobActivityHandle {
        requests.append(job)
        let h = FakeLiveHandle(job: job, staleDate: staleDate, clock: clock)
        handles.append(h)
        return h
    }
}

