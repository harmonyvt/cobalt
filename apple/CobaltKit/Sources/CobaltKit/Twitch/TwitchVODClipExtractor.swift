@preconcurrency import AVFoundation
import CoreGraphics
import CoreMedia
import Foundation
import ImageIO
import UniformTypeIdentifiers

// Off-main VOD clip slice extractor (Swift 6 strict concurrency, apple/ARCHITECTURE.md rule 1).
//
// Strategy:
//   1. Primary fast path (H.264 MPEG-TS / CMAF fMP4): parses the active variant's `.m3u8` (cached per session),
//      downloads only the segments overlapping `[startSeconds, endSeconds]` concurrently (4 workers), demuxes
//      with `MPEGTSDemuxer` / `FMP4Demuxer`, and remuxes via `TwitchClipRecorder.writePassthroughMP4` with zero
//      re-encoding (typically 1–3 s for a 30–60 s clip). Exact second precision is preserved via `edit.trimIn`
//      and `edit.trimOut` relative to the preceding IDR keyframe anchor.
//   2. Automatic fallback (HEVC / non-H.264 / tricky discontinuities): exports `[startSeconds, endSeconds]` via
//      `AVAssetExportSession` on the variant `AVURLAsset`.
//   3. Builds a clip-relative `RecordedChatLog` (with 7TV emotes, zero-width combos, badges & paints) anchored to
//      `actualKeyframeStartSec`, generates a 640×360 JPEG thumbnail, and returns a `TwitchClipSaveResult` that
//      drops straight into `TwitchClipDraftStore` -> `TwitchClipEditorView` -> `TwitchClipRenderer`.

public enum TwitchVODClipExtractorError: Error, Sendable, Equatable, LocalizedError {
    case invalidRange
    case playlistUnavailable
    case noSegmentsInRange
    case downloadFailed(String)
    case exportFailed(String)

    public var errorDescription: String? {
        switch self {
        case .invalidRange:
            return "choose a clip range of at least 1 second"
        case .playlistUnavailable:
            return "couldn't read vod playlist for clipping"
        case .noSegmentsInRange:
            return "no video segments found for that range"
        case .downloadFailed(let msg):
            return msg.isEmpty ? "couldn't download vod clip segments" : msg
        case .exportFailed(let msg):
            return msg.isEmpty ? "couldn't build vod clip" : msg
        }
    }
}

public actor TwitchVODClipExtractor {
    public typealias Fetch = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

    public struct SelectedSegment: Sendable, Equatable {
        public let segment: TwitchSegment
        public let startOffset: Double
        public let endOffset: Double

        public init(segment: TwitchSegment, startOffset: Double, endOffset: Double) {
            self.segment = segment
            self.startOffset = startOffset
            self.endOffset = endOffset
        }
    }

    private enum InternalError: Error {
        case needsExportFallback(String)
    }

    private let fetch: Fetch
    private let resolver: TwitchVODResolver
    /// Cached parsed media playlists keyed by variant URL so repeated clips from the same VOD skip `.m3u8` parsing.
    private var cachedPlaylists: [URL: TwitchMediaPlaylist] = [:]

    public init(session: URLSession = TwitchStreamResolver.defaultSession) {
        let f: Fetch = { request in
            MainThreadGuard.assertOffMain("TwitchVODClipExtractor.fetch")
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw TwitchVODClipExtractorError.downloadFailed("invalid response")
            }
            return (data, http)
        }
        self.fetch = f
        self.resolver = TwitchVODResolver(fetch: f)
    }

    public init(fetch: @escaping Fetch) {
        self.fetch = fetch
        self.resolver = TwitchVODResolver(fetch: fetch)
    }

    /// Pure segment selection covering `[startSeconds, endSeconds]` from a parsed VOD media playlist.
    public static func selectSegments(
        in playlist: TwitchMediaPlaylist,
        startSeconds: Double,
        endSeconds: Double
    ) -> [SelectedSegment] {
        guard endSeconds > startSeconds, !playlist.segments.isEmpty else { return [] }
        var cursor: Double = 0
        var selected: [SelectedSegment] = []
        for seg in playlist.segments {
            let dur = max(0.05, seg.duration)
            let segStart = cursor
            let segEnd = cursor + dur
            cursor = segEnd
            if segEnd > startSeconds && segStart < endSeconds {
                selected.append(SelectedSegment(segment: seg, startOffset: segStart, endOffset: segEnd))
            }
        }
        return selected
    }

    /// Computes exact `(trimIn, trimOut)` inside the written passthrough `.mp4` relative to `keyframeAnchorSeconds`.
    /// Returns `(nil, nil)` when the written file already aligns within `0.08 s` of the requested boundaries.
    public static func computeExactTrim(
        requestedStart: Double,
        requestedEnd: Double,
        keyframeAnchor: Double,
        writtenDuration: Double
    ) -> (trimIn: Double?, trimOut: Double?) {
        let relStart = max(0, requestedStart - keyframeAnchor)
        let relEnd = min(writtenDuration, max(relStart + 0.5, requestedEnd - keyframeAnchor))
        let needsStartTrim = relStart > 0.08
        let needsEndTrim = (writtenDuration - relEnd) > 0.15
        if !needsStartTrim && !needsEndTrim {
            return (nil, nil)
        }
        return (
            trimIn: (relStart * 1000).rounded() / 1000,
            trimOut: (relEnd * 1000).rounded() / 1000
        )
    }

    /// Extracts `[startSeconds, endSeconds]` from `vod` (using `variant`), fetches clip-relative synced VOD chat,
    /// writes `<id>.mp4`, `<id>.chat.json`, and `<id>.jpg` into `directory`, and returns a ready `TwitchClipSaveResult`.
    public func extractClip(
        vod: TwitchResolvedVOD,
        variant: TwitchVariant,
        startSeconds rawStart: Double,
        endSeconds rawEnd: Double,
        chatEngine: TwitchVODChatEngine?,
        directory: URL,
        title: String? = nil,
        progress: (@Sendable (Double, String) -> Void)? = nil
    ) async throws -> TwitchClipSaveResult {
        try await EngineClock.measure("twitch.vod.clip.extract") {
            MainThreadGuard.assertOffMain("TwitchVODClipExtractor.extractClip")

            let vodDuration = max(1, vod.info.durationSeconds)
            let start = max(0, min(vodDuration - 1, rawStart))
            let maxEnd = min(vodDuration, start + EditValidation.maxSeconds)
            let end = max(start, min(maxEnd, rawEnd))
            let requestedDuration = end - start
            guard requestedDuration >= 1.0 else {
                throw TwitchVODClipExtractorError.invalidRange
            }

            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

            let id = Self.mintDraftID()
            let videoFileName = "\(id).mp4"
            let chatFileName = "\(id).chat.json"
            let thumbFileName = "\(id).jpg"
            let videoURL = directory.appendingPathComponent(videoFileName)
            let chatURL = directory.appendingPathComponent(chatFileName)
            let thumbURL = directory.appendingPathComponent(thumbFileName)
            // Canceled or failed exports have no draft to own their partial files.
            var finished = false
            defer {
                if !finished {
                    for url in [videoURL, chatURL, thumbURL] {
                        try? FileManager.default.removeItem(at: url)
                    }
                }
            }

            progress?(0.05, "reading vod playlist…")

            // 1. Extract MP4 via fast HLS segment passthrough, with automatic AVAssetExportSession fallback.
            let extraction: (size: PixelSize, keyframeAnchor: Double, writtenDuration: Double)
            do {
                extraction = try await extractPassthroughHLS(
                    variant: variant,
                    startSeconds: start,
                    endSeconds: end,
                    outputURL: videoURL,
                    progress: progress
                )
            } catch InternalError.needsExportFallback {
                progress?(0.35, "exporting vod slice…")
                extraction = try await extractWithExportSession(
                    variantURL: variant.url,
                    startSeconds: start,
                    endSeconds: end,
                    outputURL: videoURL,
                    progress: progress
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // Retry once through AVAssetExportSession if direct demux hit a playlist quirk.
                try Task.checkCancellation()
                do {
                    progress?(0.40, "exporting vod slice…")
                    extraction = try await extractWithExportSession(
                        variantURL: variant.url,
                        startSeconds: start,
                        endSeconds: end,
                        outputURL: videoURL,
                        progress: progress
                    )
                } catch {
                    throw error
                }
            }

            try Task.checkCancellation()

            // 2. Collect synced VOD chat anchored to `extraction.keyframeAnchor`.
            progress?(0.84, "syncing vod chat & 7tv emotes…")
            let chatLog: RecordedChatLog
            if let chatEngine {
                chatLog = await chatEngine.fetchCommentsForClip(
                    startSeconds: start,
                    endSeconds: end,
                    keyframeAnchorSeconds: extraction.keyframeAnchor
                )
            } else {
                chatLog = RecordedChatLog(
                    channel: vod.info.channelLogin,
                    duration: extraction.writtenDuration,
                    entries: []
                )
            }

            try Task.checkCancellation()
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let chatData = try encoder.encode(chatLog)
            try chatData.write(to: chatURL, options: .atomic)

            // 3. Exact trim metadata (if keyframe started ahead of `start` or ended past `end`).
            let (trimIn, trimOut) = Self.computeExactTrim(
                requestedStart: start,
                requestedEnd: end,
                keyframeAnchor: extraction.keyframeAnchor,
                writtenDuration: extraction.writtenDuration
            )
            var editConfig = TwitchClipEditConfig()
            editConfig.trimIn = trimIn
            editConfig.trimOut = trimOut

            // 4. Generate 640x360 thumbnail JPEG.
            progress?(0.94, "creating thumbnail…")
            let thumbTime = (trimIn ?? 0) + max(0.2, ((trimOut ?? extraction.writtenDuration) - (trimIn ?? 0)) * 0.45)
            let wroteThumb = await Self.generateThumbnail(videoURL: videoURL, to: thumbURL, at: thumbTime)

            let cleanTitle = (title?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
                ?? Self.defaultTitle(
                    channel: vod.info.channelDisplayName.isEmpty ? vod.info.channelLogin : vod.info.channelDisplayName,
                    start: start,
                    duration: requestedDuration
                )

            let now = Date()
            let draft = TwitchClipDraft(
                id: id,
                channel: vod.info.channelLogin,
                title: cleanTitle,
                kind: .vodClip,
                createdAt: now,
                updatedAt: now,
                duration: (extraction.writtenDuration * 1000).rounded() / 1000,
                width: extraction.size.w,
                height: extraction.size.h,
                videoFileName: videoFileName,
                chatFileName: chatFileName,
                thumbnailFileName: wroteThumb ? thumbFileName : nil,
                chatLineCount: chatLog.entries.count,
                chatGaps: [],
                density: chatLog.densityBuckets(maxBuckets: 48),
                isFresh: true,
                sourceVodID: vod.info.id,
                vodStartSeconds: (start * 1000).rounded() / 1000,
                vodEndSeconds: (end * 1000).rounded() / 1000,
                edit: editConfig
            )

            try Task.checkCancellation()
            finished = true
            progress?(1.0, "ready")
            return TwitchClipSaveResult(
                draft: draft,
                wasPartialBuffer: false,
                requestedSeconds: requestedDuration
            )
        }
    }

    // MARK: - Primary Path: Direct HLS Segment Fetch + Demux + Passthrough MP4

    private func extractPassthroughHLS(
        variant: TwitchVariant,
        startSeconds: Double,
        endSeconds: Double,
        outputURL: URL,
        progress: (@Sendable (Double, String) -> Void)?
    ) async throws -> (size: PixelSize, keyframeAnchor: Double, writtenDuration: Double) {
        if !variant.isNativeCompatible || variant.isAudioOnly {
            throw InternalError.needsExportFallback("non-h264 or audio-only variant")
        }

        let playlist: TwitchMediaPlaylist
        if let cached = cachedPlaylists[variant.url] {
            playlist = cached
        } else {
            do {
                let fetched = try await resolver.fetchMediaPlaylist(url: variant.url)
                cachedPlaylists[variant.url] = fetched
                playlist = fetched
            } catch {
                throw TwitchVODClipExtractorError.playlistUnavailable
            }
        }

        let selected = Self.selectSegments(in: playlist, startSeconds: startSeconds, endSeconds: endSeconds)
        guard !selected.isEmpty else {
            throw TwitchVODClipExtractorError.noSegmentsInRange
        }

        // Download any unique CMAF `#EXT-X-MAP` init sections first.
        var initMapData: [URL: Data] = [:]
        let uniqueInitMaps: [(url: URL, range: TwitchByteRange?)] = {
            var seen = Set<URL>()
            var out: [(URL, TwitchByteRange?)] = []
            for item in selected {
                if let mapURL = item.segment.initMapURL, seen.insert(mapURL).inserted {
                    out.append((mapURL, item.segment.initMapByteRange))
                }
            }
            return out
        }()

        for mapEntry in uniqueInitMaps {
            try Task.checkCancellation()
            var req = URLRequest(url: mapEntry.url, timeoutInterval: 15)
            if let range = mapEntry.range {
                req.setValue(range.httpRangeHeader, forHTTPHeaderField: "Range")
            }
            let (data, http) = try await fetch(req)
            guard (200..<300).contains(http.statusCode), !data.isEmpty else {
                throw InternalError.needsExportFallback("init map download failed")
            }
            initMapData[mapEntry.url] = data
        }

        // Concurrently download media segments (up to 4 workers).
        progress?(0.12, "downloading \(selected.count) segments…")
        var segmentBytes = Array<Data?>(repeating: nil, count: selected.count)
        let fetchClosure = self.fetch
        let totalSegs = selected.count

        try await withThrowingTaskGroup(of: (Int, Data).self) { group in
            var nextIdx = 0
            let maxConcurrent = 4

            func enqueue() {
                guard nextIdx < totalSegs else { return }
                let idx = nextIdx
                let url = selected[idx].segment.url
                nextIdx += 1
                group.addTask {
                    try Task.checkCancellation()
                    let req = URLRequest(url: url, timeoutInterval: 20)
                    let (data, http) = try await fetchClosure(req)
                    guard (200..<300).contains(http.statusCode), !data.isEmpty else {
                        throw TwitchVODClipExtractorError.downloadFailed("segment http \(http.statusCode)")
                    }
                    return (idx, data)
                }
            }

            for _ in 0..<min(maxConcurrent, totalSegs) {
                enqueue()
            }

            var completed = 0
            for try await (idx, data) in group {
                segmentBytes[idx] = data
                completed += 1
                let frac = 0.12 + 0.56 * (Double(completed) / Double(totalSegs))
                progress?(frac, "downloading \(completed)/\(totalSegs) segments…")
                enqueue()
            }
        }

        try Task.checkCancellation()
        progress?(0.70, "remuxing clip…")

        // Demux segments sequentially in playlist order.
        var tsDemuxer = MPEGTSDemuxer()
        var fmp4Demuxer = FMP4Demuxer()
        var activeInitURL: URL?
        var videoFrames: [DemuxedVideoFrame] = []
        var audioFrames: [DemuxedAudioFrame] = []

        for (i, item) in selected.enumerated() {
            guard let bytes = segmentBytes[i] else { continue }
            if let mapURL = item.segment.initMapURL {
                if item.segment.isDiscontinuity {
                    for s in fmp4Demuxer.beginDiscontinuity() {
                        switch s {
                        case .video(let v): videoFrames.append(v)
                        case .audio(let a): audioFrames.append(a)
                        }
                    }
                }
                if activeInitURL != mapURL, let initBytes = initMapData[mapURL] {
                    _ = fmp4Demuxer.loadInitSegment(initBytes)
                    activeInitURL = mapURL
                }
                if let bad = fmp4Demuxer.unsupportedVideoCodec {
                    throw InternalError.needsExportFallback("unsupported fmp4 codec \(bad)")
                }
                let samples = fmp4Demuxer.push(bytes) + fmp4Demuxer.flushSegment()
                for s in samples {
                    switch s {
                    case .video(let v): videoFrames.append(v)
                    case .audio(let a): audioFrames.append(a)
                    }
                }
            } else {
                if item.segment.isDiscontinuity {
                    for s in tsDemuxer.beginDiscontinuity() {
                        switch s {
                        case .video(let v): videoFrames.append(v)
                        case .audio(let a): audioFrames.append(a)
                        }
                    }
                }
                let samples = tsDemuxer.push(bytes) + tsDemuxer.flushSegment()
                if let bad = tsDemuxer.unsupportedVideoCodec {
                    throw InternalError.needsExportFallback("unsupported ts codec \(bad)")
                }
                for s in samples {
                    switch s {
                    case .video(let v): videoFrames.append(v)
                    case .audio(let a): audioFrames.append(a)
                    }
                }
            }
        }

        guard let firstVideo = videoFrames.first else {
            throw InternalError.needsExportFallback("no demuxed video frames")
        }

        // Map demuxed 90kHz timestamps onto VOD wall seconds using the first selected segment's start offset.
        let firstSegOffset = selected[0].startOffset
        let originPTS90k = firstVideo.pts90k
        let targetStartPTS90k = originPTS90k + Int64(max(0, startSeconds - firstSegOffset) * 90_000.0)
        let targetEndPTS90k = originPTS90k + Int64(max(0.5, endSeconds - firstSegOffset + 0.35) * 90_000.0)

        // Choose the latest IDR keyframe at or before `targetStartPTS90k` (or the very first keyframe).
        var chosenKeyIdx: Int?
        for (idx, frame) in videoFrames.enumerated() where frame.isKeyframe {
            if frame.pts90k <= targetStartPTS90k + 13_500 { // +0.15s tolerance
                chosenKeyIdx = idx
            } else if chosenKeyIdx == nil {
                chosenKeyIdx = idx
                break
            } else {
                break
            }
        }
        guard let keyIdx = chosenKeyIdx else {
            throw InternalError.needsExportFallback("no IDR keyframe found")
        }

        let keyPTS90k = videoFrames[keyIdx].pts90k
        let keyframeAnchor = firstSegOffset + Double(keyPTS90k - originPTS90k) / 90_000.0

        // Ensure first sliced frame carries SPS/PPS (inherited from demuxer if needed).
        let slicedVideo: [DemuxedVideoFrame] = videoFrames[keyIdx...]
            .filter { $0.pts90k <= targetEndPTS90k }
            .enumerated()
            .map { offset, frame in
                if offset == 0 && (frame.sps == nil || frame.pps == nil) {
                    return DemuxedVideoFrame(
                        avccData: frame.avccData,
                        pts90k: frame.pts90k,
                        dts90k: frame.dts90k,
                        isKeyframe: frame.isKeyframe,
                        sps: frame.sps ?? tsDemuxer.latestSPS ?? fmp4Demuxer.latestSPS,
                        pps: frame.pps ?? tsDemuxer.latestPPS ?? fmp4Demuxer.latestPPS
                    )
                }
                return frame
            }

        guard slicedVideo.count >= 2, let lastVideo = slicedVideo.last else {
            throw InternalError.needsExportFallback("too few video frames in slice")
        }

        let slicedAudio = audioFrames.filter { $0.pts90k >= keyPTS90k && $0.pts90k <= targetEndPTS90k }

        let size = try await TwitchClipRecorder.writePassthroughMP4(
            videoFrames: slicedVideo,
            audioFrames: slicedAudio,
            basePTS90k: keyPTS90k,
            to: outputURL
        )

        let writtenDuration = max(0.5, Double(lastVideo.pts90k - keyPTS90k) / 90_000.0)
        return (size: size, keyframeAnchor: max(0, keyframeAnchor), writtenDuration: writtenDuration)
    }

    // MARK: - Fallback Path: AVAssetExportSession on HLS Variant

    private func extractWithExportSession(
        variantURL: URL,
        startSeconds: Double,
        endSeconds: Double,
        outputURL: URL,
        progress: (@Sendable (Double, String) -> Void)?
    ) async throws -> (size: PixelSize, keyframeAnchor: Double, writtenDuration: Double) {
        let asset = AVURLAsset(url: variantURL)
        let clipDur = max(0.5, endSeconds - startSeconds)
        let timeRange = CMTimeRange(
            start: CMTime(seconds: startSeconds, preferredTimescale: 600),
            duration: CMTime(seconds: clipDur, preferredTimescale: 600)
        )

        let fm = FileManager.default
        if fm.fileExists(atPath: outputURL.path) {
            try? fm.removeItem(at: outputURL)
        }

        let presets = [AVAssetExportPresetPassthrough, AVAssetExportPresetHighestQuality]
        var lastError: String = "export failed"
        var succeeded = false

        for preset in presets {
            guard let session = AVAssetExportSession(asset: asset, presetName: preset) else { continue }
            session.timeRange = timeRange
            session.shouldOptimizeForNetworkUse = true
            if fm.fileExists(atPath: outputURL.path) { try? fm.removeItem(at: outputURL) }
            do {
                try await session.export(to: outputURL, as: .mp4)
                succeeded = true
                break
            } catch {
                lastError = error.localizedDescription
            }
        }

        guard succeeded else {
            throw TwitchVODClipExtractorError.exportFailed(lastError)
        }

        progress?(0.78, "finalizing clip…")
        let exportedAsset = AVURLAsset(url: outputURL)
        let actualDur = (try? await exportedAsset.load(.duration).seconds) ?? clipDur
        var width = 1920
        var height = 1080
        if let track = try? await exportedAsset.loadTracks(withMediaType: .video).first,
           let nat = try? await track.load(.naturalSize),
           let tf = try? await track.load(.preferredTransform) {
            let t = nat.applying(tf)
            width = max(2, Int(abs(t.width).rounded()))
            height = max(2, Int(abs(t.height).rounded()))
        }
        return (
            size: PixelSize(w: width, h: height),
            keyframeAnchor: startSeconds,
            writtenDuration: max(0.5, actualDur.isFinite ? actualDur : clipDur)
        )
    }

    // MARK: - Thumbnail & Helpers

    private static func generateThumbnail(videoURL: URL, to thumbURL: URL, at seconds: Double) async -> Bool {
        let asset = AVURLAsset(url: videoURL)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 640, height: 360)
        let time = CMTime(seconds: max(0, seconds), preferredTimescale: 600)
        do {
            let (cgImage, _) = try await generator.image(at: time)
            guard let dest = CGImageDestinationCreateWithURL(thumbURL as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else {
                return false
            }
            let props: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.82]
            CGImageDestinationAddImage(dest, cgImage, props as CFDictionary)
            return CGImageDestinationFinalize(dest)
        } catch {
            return false
        }
    }

    private static func defaultTitle(channel: String, start: Double, duration: Double) -> String {
        let secs = max(1, Int(duration.rounded()))
        let stamp = TwitchVODAddress.formatClock(start)
        return "\(channel) · \(stamp) (\(secs)s)"
    }

    private static func mintDraftID() -> String {
        let alphabet = Array("ABCDEFGHJKLMNPQRSTUVWXYZabcdefghkmnpqrstuvwxyz23456789")
        var out = "tv"
        out.reserveCapacity(16)
        for _ in 0..<14 {
            out.append(alphabet[Int.random(in: 0..<alphabet.count)])
        }
        return out
    }
}
