import AVFoundation
import CobaltKit
import CoreGraphics
import Foundation
import ImageIO
import Observation
import SwiftUI

// Off-main image, animated WebP/GIF, and video-still loader/cache for Apple TV wallpaper tiles and stream thumbnails
// (`apple/ARCHITECTURE.md` rules 1 & 4).
// All network fetches, `CGImageSource` inspection/downsampling, and `AVAssetImageGenerator` frame extraction happen
// inside `TVImageLoader` off the main thread; views only draw `CGImage`.

public final class TVLoadedImage: @unchecked Sendable {
    public let image: CGImage
    public let isAnimated: Bool
    /// Orientation-corrected pixel size of the decoded image (useful for aspect-ratio refit when server metadata omits w/h).
    public let pixelSize: CGSize

    public init(image: CGImage, isAnimated: Bool, pixelSize: CGSize) {
        self.image = image
        self.isAnimated = isAnimated
        self.pixelSize = pixelSize
    }
}

public actor TVImageLoader {
    public static let shared = TVImageLoader()

    /// Dedicated motion budget for animated WebP/GIF wallpaper tiles on Apple TV 4K so Chaos mode (100 tiles) stays
    /// locked at 60 fps alongside hardware-decoded H.264/HEVC video tiles.
    @MainActor static let wallpaperAnimationBudget = MotionBudget(limit: 8)

    private let session: URLSession
    private nonisolated(unsafe) let memoryCache: NSCache<NSString, TVLoadedImage>
    private nonisolated(unsafe) let animatedDataCache: NSCache<NSString, NSData>
    private var inFlight: [String: Task<TVLoadedImage?, Never>] = [:]
    private var inFlightVideoStill: [String: Task<TVLoadedImage?, Never>] = [:]

    private init() {
        let config = URLSessionConfiguration.default
        config.urlCache = URLCache(memoryCapacity: 16 * 1024 * 1024, diskCapacity: 150 * 1024 * 1024)
        config.requestCachePolicy = .returnCacheDataElseLoad
        config.timeoutIntervalForRequest = 20
        self.session = URLSession(configuration: config)

        let cache = NSCache<NSString, TVLoadedImage>()
        cache.countLimit = 120
        cache.totalCostLimit = 48 * 1024 * 1024
        self.memoryCache = cache

        let animCache = NSCache<NSString, NSData>()
        animCache.countLimit = 24
        animCache.totalCostLimit = 24 * 1024 * 1024
        self.animatedDataCache = animCache

        Task { @MainActor [weak self] in
            PurgeHook.register { [weak self] _ in
                self?.purgeMemory()
            }
        }
    }

    nonisolated func cachedImage(url: URL, maxPixel: Int) -> CGImage? {
        memoryCache.object(forKey: Self.cacheKey(url: url, maxPixel: maxPixel))?.image
    }

    nonisolated func cachedEntry(url: URL, maxPixel: Int) -> TVLoadedImage? {
        memoryCache.object(forKey: Self.cacheKey(url: url, maxPixel: maxPixel))
    }

    nonisolated func cachedVideoStill(url: URL, maxPixel: Int) -> TVLoadedImage? {
        memoryCache.object(forKey: Self.videoStillKey(url: url, maxPixel: maxPixel))
    }

    nonisolated func cachedAnimatedData(url: URL) -> Data? {
        animatedDataCache.object(forKey: url.absoluteString as NSString) as Data?
    }

    nonisolated func purgeMemory() {
        memoryCache.removeAllObjects()
        animatedDataCache.removeAllObjects()
        session.configuration.urlCache?.removeAllCachedResponses()
    }

    func image(for url: URL, maxPixel: Int) async -> CGImage? {
        await load(for: url, maxPixel: maxPixel)?.image
    }

    /// Loads and downsamples an image off-main, detecting multi-frame animated WebP/GIF/APNG assets and retaining
    /// their compressed bitstream in `animatedDataCache` so animation can start immediately without a second fetch.
    func load(for url: URL, maxPixel: Int) async -> TVLoadedImage? {
        MainThreadGuard.assertOffMain()
        let key = Self.cacheKey(url: url, maxPixel: maxPixel)
        if let hit = memoryCache.object(forKey: key) { return hit }
        let keyStr = key as String
        if let existing = inFlight[keyStr] {
            return await existing.value
        }

        let task = Task<TVLoadedImage?, Never> { [session, animatedDataCache] in
            guard let data = await Self.fetchBytes(from: url, session: session) else {
                return nil
            }
            guard let decoded = Self.decodeEntry(data: data, maxPixel: maxPixel) else {
                return nil
            }
            if decoded.isAnimated {
                animatedDataCache.setObject(data as NSData, forKey: url.absoluteString as NSString, cost: data.count)
            }
            return decoded
        }
        inFlight[keyStr] = task
        let decoded = await task.value
        inFlight[keyStr] = nil
        if let decoded {
            let cost = decoded.image.bytesPerRow * decoded.image.height
            memoryCache.setObject(decoded, forKey: key, cost: cost)
        }
        return decoded
    }

    /// Returns compressed bytes for an animated WebP/GIF/APNG asset (from memory cache, disk URLCache, or network).
    func animatedData(for url: URL) async -> Data? {
        MainThreadGuard.assertOffMain()
        let key = url.absoluteString as NSString
        if let hit = animatedDataCache.object(forKey: key) {
            return hit as Data
        }
        guard let data = await Self.fetchBytes(from: url, session: session), !data.isEmpty else {
            return nil
        }
        animatedDataCache.setObject(data as NSData, forKey: key, cost: data.count)
        return data
    }

    /// Fetches bytes for public URLs or private `cobalt-stream://` library items using the signed-in session key.
    private nonisolated static func fetchBytes(from url: URL, session: URLSession) async -> Data? {
        do {
            if let itemID = KeyedStream.itemID(of: url) {
                let request: URLRequest? = await MainActor.run {
                    guard let requests = KeyedStream.requests?() else { return nil }
                    return try? requests.urlRequest(for: .libraryItem(id: itemID))
                }
                guard let request else { return nil }
                let (data, response) = try await session.data(for: request)
                if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                    return nil
                }
                return data
            }
            let (data, response) = try await session.data(from: url)
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                return nil
            }
            return data
        } catch {
            return nil
        }
    }

    /// Extracts a downsampled still frame from a video URL off-main (for video tiles that exceed the hardware
    /// `AVPlayer` cap and have no server-supplied poster/thumbnail URL). Supports both public and private keyed videos.
    func videoStill(for url: URL, maxPixel: Int) async -> TVLoadedImage? {
        MainThreadGuard.assertOffMain()
        let key = Self.videoStillKey(url: url, maxPixel: maxPixel)
        if let hit = memoryCache.object(forKey: key) { return hit }
        let keyStr = key as String
        if let existing = inFlightVideoStill[keyStr] {
            return await existing.value
        }

        let clampedPixel = max(128, maxPixel)
        let task = Task<TVLoadedImage?, Never> {
            let asset: AVURLAsset
            if KeyedStream.itemID(of: url) != nil {
                asset = await MainActor.run { KeyedStream.asset(url) }
            } else {
                asset = AVURLAsset(url: url)
            }
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: clampedPixel, height: clampedPixel)
            generator.requestedTimeToleranceBefore = .positiveInfinity
            generator.requestedTimeToleranceAfter = .positiveInfinity
            do {
                let (cgImage, _) = try await generator.image(at: .zero)
                let size = CGSize(width: cgImage.width, height: cgImage.height)
                return TVLoadedImage(image: cgImage, isAnimated: false, pixelSize: size)
            } catch {
                return nil
            }
        }
        inFlightVideoStill[keyStr] = task
        let decoded = await task.value
        inFlightVideoStill[keyStr] = nil
        if let decoded {
            let cost = decoded.image.bytesPerRow * decoded.image.height
            memoryCache.setObject(decoded, forKey: key, cost: cost)
        }
        return decoded
    }

    private nonisolated static func cacheKey(url: URL, maxPixel: Int) -> NSString {
        let bucket = max(128, ((maxPixel + 63) / 64) * 64)
        return "\(bucket)|\(url.absoluteString)" as NSString
    }

    private nonisolated static func videoStillKey(url: URL, maxPixel: Int) -> NSString {
        let bucket = max(128, ((maxPixel + 63) / 64) * 64)
        return "vstill|\(bucket)|\(url.absoluteString)" as NSString
    }

    private nonisolated static func decodeEntry(data: Data, maxPixel: Int) -> TVLoadedImage? {
        let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions as CFDictionary) else {
            return nil
        }
        let frameCount = CGImageSourceGetCount(source)
        guard frameCount > 0 else { return nil }
        let thumbOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(128, maxPixel),
        ]
        guard let firstFrame = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary) else {
            return nil
        }
        return TVLoadedImage(
            image: firstFrame,
            isAnimated: frameCount > 1,
            pixelSize: CGSize(width: firstFrame.width, height: firstFrame.height)
        )
    }
}

/// Per-view animated WebP/GIF playback lease backed by `TVImageLoader.wallpaperAnimationBudget` (`MotionBudget`) and
/// `MediaAnimationSlot`, guaranteeing off-main frame decoding and automatic cancellation on teardown.
@MainActor @Observable
private final class TVAnimatedImageLease {
    private(set) var frame: CGImage?

    @ObservationIgnored private let budget: MotionBudget
    @ObservationIgnored private let ticket = MotionTicket()
    @ObservationIgnored private let slot = MediaAnimationSlot()
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var currentURL: URL?
    @ObservationIgnored private var currentMaxPixel: Int = 512
    @ObservationIgnored private var isWanted = false

    init(budget: MotionBudget = TVImageLoader.wallpaperAnimationBudget) {
        self.budget = budget
        self.ticket.onChange = { [weak self] granted in
            self?.handleGrantChanged(granted)
        }
    }

    func update(url: URL?, maxPixel: Int, want: Bool) {
        let clampedPixel = max(128, min(maxPixel, 640))
        if currentURL != url || currentMaxPixel != clampedPixel {
            loadTask?.cancel()
            loadTask = nil
            slot.stop()
            frame = nil
            currentURL = url
            currentMaxPixel = clampedPixel
        }
        isWanted = want && url != nil
        budget.want(ticket, isWanted)
        if isWanted {
            if ticket.granted, slot.animation == nil {
                startPlayback()
            }
        } else {
            loadTask?.cancel()
            loadTask = nil
            slot.stop()
        }
    }

    func release() {
        isWanted = false
        loadTask?.cancel()
        loadTask = nil
        slot.stop()
        budget.want(ticket, false)
    }

    private func handleGrantChanged(_ granted: Bool) {
        if granted && isWanted {
            startPlayback()
        } else {
            loadTask?.cancel()
            loadTask = nil
            slot.stop()
        }
    }

    private func startPlayback() {
        guard isWanted, ticket.granted, let url = currentURL, slot.animation == nil else { return }
        let pixel = currentMaxPixel
        if let data = TVImageLoader.shared.cachedAnimatedData(url: url) {
            beginAnimation(data: data, maxPixel: pixel)
            return
        }
        loadTask?.cancel()
        loadTask = Task { @MainActor [weak self] in
            let data = await TVImageLoader.shared.animatedData(for: url)
            guard !Task.isCancelled, let self else { return }
            guard self.isWanted, self.ticket.granted, self.currentURL == url, let data else { return }
            self.beginAnimation(data: data, maxPixel: pixel)
        }
    }

    private func beginAnimation(data: Data, maxPixel: Int) {
        let anim = MediaAnimation.play(data: data, maxPixel: maxPixel) { [weak self] box in
            self?.frame = box.image
        }
        slot.set(anim)
    }
}

/// Pure view that loads and renders a downsampled remote image off-main, automatically animating multi-frame WebP/GIF
/// assets within the tvOS motion budget when `animateIfSupported` is enabled.
struct TVRemoteImage: View {
    let url: URL?
    var maxPixel: Int = 720
    var contentMode: ContentMode = .fill
    var animateIfSupported: Bool = false
    var paused: Bool = false
    var showPlaceholder: Bool = true
    var onLoaded: (() -> Void)? = nil
    var onNaturalSize: ((CGSize) -> Void)? = nil
    var onFailed: (() -> Void)? = nil

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.lifecycle) private var lifecycle

    @State private var entry: TVLoadedImage?
    @State private var failed = false
    @State private var animLease = TVAnimatedImageLease()

    private var activeEntry: TVLoadedImage? {
        if let entry { return entry }
        guard let url else { return nil }
        return TVImageLoader.shared.cachedEntry(url: url, maxPixel: maxPixel)
    }

    private var shouldAnimate: Bool {
        animateIfSupported
            && !paused
            && !reduceMotion
            && lifecycle.isForeground
            && lifecycle.power.allowAnimatedEmotes
            && (activeEntry?.isAnimated == true)
    }

    var body: some View {
        ZStack {
            if let cgImage = animLease.frame ?? activeEntry?.image {
                Image(decorative: cgImage, scale: 1)
                    .resizable()
                    .aspectRatio(contentMode: contentMode)
            } else if showPlaceholder {
                Color(tvHex: 0x0B0B0D)
            } else {
                Color.clear
            }
        }
        .task(id: url) {
            guard let url else {
                entry = nil
                animLease.release()
                return
            }
            if let hit = TVImageLoader.shared.cachedEntry(url: url, maxPixel: maxPixel) {
                entry = hit
                failed = false
                onNaturalSize?(hit.pixelSize)
                onLoaded?()
                syncAnimation(entry: hit)
                return
            }
            let loaded = await TVImageLoader.shared.load(for: url, maxPixel: maxPixel)
            guard !Task.isCancelled else { return }
            if let loaded {
                entry = loaded
                failed = false
                onNaturalSize?(loaded.pixelSize)
                onLoaded?()
                syncAnimation(entry: loaded)
            } else {
                failed = true
                animLease.release()
                onFailed?()
            }
        }
        .onChange(of: shouldAnimate) { _, _ in
            syncAnimation(entry: activeEntry)
        }
        .onDisappear {
            animLease.release()
        }
    }

    private func syncAnimation(entry: TVLoadedImage?) {
        let want = animateIfSupported
            && !paused
            && !reduceMotion
            && lifecycle.isForeground
            && lifecycle.power.allowAnimatedEmotes
            && (entry?.isAnimated == true)
        animLease.update(url: url, maxPixel: maxPixel, want: want)
    }
}

/// Extracts and renders a downsampled still frame from a video URL off-main (fallback for video tiles over the
/// hardware `AVPlayer` cap when the server did not provide a poster/thumbnail URL).
struct TVRemoteVideoStill: View {
    let url: URL
    var maxPixel: Int = 720
    var contentMode: ContentMode = .fill
    var onLoaded: (() -> Void)? = nil
    var onNaturalSize: ((CGSize) -> Void)? = nil
    var onFailed: (() -> Void)? = nil

    @State private var entry: TVLoadedImage?

    private var activeEntry: TVLoadedImage? {
        entry ?? TVImageLoader.shared.cachedVideoStill(url: url, maxPixel: maxPixel)
    }

    var body: some View {
        ZStack {
            if let cgImage = activeEntry?.image {
                Image(decorative: cgImage, scale: 1)
                    .resizable()
                    .aspectRatio(contentMode: contentMode)
            } else {
                Color.clear
            }
        }
        .task(id: url) {
            if let hit = TVImageLoader.shared.cachedVideoStill(url: url, maxPixel: maxPixel) {
                entry = hit
                onNaturalSize?(hit.pixelSize)
                onLoaded?()
                return
            }
            let loaded = await TVImageLoader.shared.videoStill(for: url, maxPixel: maxPixel)
            guard !Task.isCancelled else { return }
            if let loaded {
                entry = loaded
                onNaturalSize?(loaded.pixelSize)
                onLoaded?()
            } else {
                onFailed?()
            }
        }
    }
}

/// Renders a Twitch / 7TV / BTTV / FFZ emote, badge, or URL paint texture on tvOS using CobaltKit's shared off-main
/// `EmoteCache` and `SharedEmoteAnimationHub` (full animated WebP/GIF support with off-screen slot release).
struct TVEmotePicture: View {
    let url: URL?
    var animated: Bool
    var height: CGFloat = 40
    var maxPixelOverride: Int? = nil
    var fill: Bool = false
    /// Temporarily pauses animation without flipping view identity or destroying `@State` — holds the current frame
    /// and releases the shared motion slot until resumed.
    var paused: Bool = false
    /// When `false`, skips pinning `.frame(height: height)` so wide emotes can clamp decode pixels while letting the
    /// caller frame the display bounds (`width × height`) independently.
    var fixedFrame: Bool = true

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.displayScale) private var displayScale
    @Environment(\.lifecycle) private var lifecycle

    private var maxPixel: Int {
        if let maxPixelOverride { return maxPixelOverride }
        return MediaPipeline.maxPixel(points: height * 1.6, scale: displayScale)
    }

    var body: some View {
        // Static badges/emotes render `TVStillEmoteLeaf` directly with zero `MotionTicket` or scroll-visibility
        // observers, matching iOS `EmotePicture`.
        if animated && !reduceMotion && lifecycle.isForeground && lifecycle.power.allowAnimatedEmotes, let url {
            TVAnimatedEmoteLeaf(
                url: url,
                height: height,
                maxPixel: maxPixel,
                fill: fill,
                paused: paused,
                fixedFrame: fixedFrame
            )
        } else {
            TVStillEmoteLeaf(
                url: url,
                height: height,
                maxPixel: EmoteAnimationKey.quantizedPixel(maxPixel),
                fill: fill,
                fixedFrame: fixedFrame
            )
        }
    }
}

private struct TVAnimatedEmoteLeaf: View {
    let url: URL
    let height: CGFloat
    let maxPixel: Int
    var fill: Bool = false
    var paused: Bool = false
    var fixedFrame: Bool = true

    @State private var lease = EmoteAnimationLease()
    @State private var onScreen = false
    @State private var frozenFrame: ImageBox?

    private var active: SharedEmoteAnimation? { lease.active }
    private var liveFrame: ImageBox? {
        guard let active, active.isGranted, active.hasFrame else { return nil }
        return active.image
    }
    /// Synchronous lookup against `SharedEmoteAnimationHub` so newly mounted chat rows repeating an
    /// already-playing emote render its live frame on Frame 1 with zero blank or Frame-0 flicker.
    private var displayFrame: ImageBox? {
        liveFrame ?? frozenFrame ?? SharedEmoteAnimationHub.shared.cachedFrame(url: url, maxPixel: maxPixel)
    }

    var body: some View {
        ZStack {
            // The still leaves once a live animation frame is ready. Emote frames are transparent, so a first
            // frame left underneath would show as a second frozen copy.
            if let frame = displayFrame {
                if fill {
                    Color.clear
                        .overlay {
                            Image(decorative: frame.image, scale: 1)
                                .resizable()
                                .scaledToFill()
                        }
                        .clipped()
                } else {
                    Image(decorative: frame.image, scale: 1)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                }
            } else {
                TVStillEmoteLeaf(
                    url: url,
                    height: height,
                    maxPixel: EmoteAnimationKey.quantizedPixel(maxPixel),
                    fill: fill,
                    fixedFrame: fixedFrame
                )
            }
        }
        .frame(height: (fill || !fixedFrame) ? nil : height)
        .onChange(of: url) { _, _ in
            frozenFrame = nil
            syncLease()
        }
        .onChange(of: maxPixel) { _, _ in
            frozenFrame = nil
            syncLease()
        }
        .onChange(of: paused) { _, isPaused in
            if isPaused, let frame = liveFrame {
                frozenFrame = frame
            }
            syncLease()
        }
        .onChange(of: active?.hasFrame ?? false) { _, hasFrame in
            if hasFrame, !paused, frozenFrame != nil {
                frozenFrame = nil
            }
        }
        .onAppear {
            onScreen = true
            syncLease()
        }
        .onDisappear {
            onScreen = false
            frozenFrame = nil
            lease.release()
        }
        // Release `MotionBudget.shared` slot immediately when scrolled past the viewport edge so newly arriving
        // 7TV emotes at the bottom of live chat are never starved by off-screen rows.
        .onScrollVisibilityChange(threshold: 0.1) { visible in
            guard visible != onScreen else { return }
            onScreen = visible
            if !visible { frozenFrame = nil }
            syncLease()
        }
    }

    private func syncLease() {
        lease.update(url: url, maxPixel: maxPixel, want: onScreen && !paused)
    }
}

private struct TVStillEmoteLeaf: View {
    let url: URL?
    let height: CGFloat
    let maxPixel: Int
    var fill: Bool = false
    var fixedFrame: Bool = true

    @State private var still: ImageBox?
    @State private var shown: Key?

    private struct Key: Hashable {
        let url: URL
        let maxPixel: Int
    }

    private var key: Key? { url.map { Key(url: $0, maxPixel: maxPixel) } }

    /// The still for this url/size: the one this view decoded, else one decoded before (no blank frame on scroll back).
    private var displayed: ImageBox? {
        if let still, shown == key { return still }
        guard let key else { return nil }
        return MediaPipeline.cachedEmoteStill(key.url, maxPixel: key.maxPixel)
    }

    var body: some View {
        Group {
            if fill {
                Color.clear
                    .overlay {
                        if let frame = displayed {
                            Image(decorative: frame.image, scale: 1)
                                .resizable()
                                .scaledToFill()
                        }
                    }
                    .clipped()
            } else if let frame = displayed {
                Image(decorative: frame.image, scale: 1)
                    .resizable()
                    .scaledToFit()
            } else if fixedFrame {
                Color.clear
                    .frame(width: height, height: height)
            } else {
                Color.clear
            }
        }
        .frame(height: (fill || !fixedFrame) ? nil : height)
        .task(id: key) {
            guard let key else { still = nil; shown = nil; return }
            if shown == key, still != nil { return }
            if let hit = MediaPipeline.cachedEmoteStill(key.url, maxPixel: key.maxPixel) {
                still = hit
                shown = key
                return
            }
            let decoded = await MediaPipeline.emoteStill(key.url, maxPixel: key.maxPixel)
            guard !Task.isCancelled else { return }
            still = decoded
            shown = key
        }
    }
}
