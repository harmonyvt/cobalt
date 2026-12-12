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
        config.urlCache = URLCache(memoryCapacity: 32 * 1024 * 1024, diskCapacity: 250 * 1024 * 1024)
        config.requestCachePolicy = .returnCacheDataElseLoad
        config.timeoutIntervalForRequest = 20
        self.session = URLSession(configuration: config)

        let cache = NSCache<NSString, TVLoadedImage>()
        cache.countLimit = 220
        cache.totalCostLimit = 140 * 1024 * 1024
        self.memoryCache = cache

        let animCache = NSCache<NSString, NSData>()
        animCache.countLimit = 48
        animCache.totalCostLimit = 64 * 1024 * 1024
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

/// Renders a Twitch / 7TV / BTTV / FFZ emote or badge on tvOS using CobaltKit's shared off-main
/// `EmoteCache` and `SharedEmoteAnimationHub` (full animated WebP/GIF support at 60fps).
struct TVEmotePicture: View {
    let url: URL?
    var animated: Bool
    var height: CGFloat = 40
    var maxPixelOverride: Int? = nil

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.displayScale) private var displayScale
    @Environment(\.lifecycle) private var lifecycle

    private var maxPixel: Int {
        if let maxPixelOverride { return maxPixelOverride }
        return MediaPipeline.maxPixel(points: height * 1.6, scale: displayScale)
    }

    var body: some View {
        if animated && !reduceMotion && lifecycle.isForeground && lifecycle.power.allowAnimatedEmotes, let url {
            TVAnimatedEmoteLeaf(url: url, height: height, maxPixel: maxPixel)
        } else {
            TVStillEmoteLeaf(url: url, height: height, maxPixel: EmoteAnimationKey.quantizedPixel(maxPixel))
        }
    }
}

private struct TVAnimatedEmoteLeaf: View {
    let url: URL
    let height: CGFloat
    let maxPixel: Int

    @State private var lease = EmoteAnimationLease()

    private var displayFrame: ImageBox? {
        if let active = lease.active, active.isGranted, active.hasFrame {
            return active.image
        }
        return SharedEmoteAnimationHub.shared.cachedFrame(url: url, maxPixel: maxPixel)
    }

    var body: some View {
        Group {
            if let frame = displayFrame {
                Image(decorative: frame.image, scale: 1)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(height: height)
            } else {
                TVStillEmoteLeaf(url: url, height: height, maxPixel: EmoteAnimationKey.quantizedPixel(maxPixel))
            }
        }
        .onAppear {
            lease.update(url: url, maxPixel: maxPixel, want: true)
        }
        .onChange(of: url) { _, next in
            lease.update(url: next, maxPixel: maxPixel, want: true)
        }
        .onDisappear {
            lease.release()
        }
    }
}

private struct TVStillEmoteLeaf: View {
    let url: URL?
    let height: CGFloat
    let maxPixel: Int

    @State private var image: ImageBox?

    private var displayed: ImageBox? {
        if let image { return image }
        guard let url else { return nil }
        return MediaPipeline.cachedEmoteStill(url, maxPixel: maxPixel)
    }

    var body: some View {
        Group {
            if let displayed {
                Image(decorative: displayed.image, scale: 1)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(height: height)
            } else {
                Color.clear
                    .frame(width: height, height: height)
            }
        }
        .task(id: url) {
            guard let url else {
                image = nil
                return
            }
            if let hit = MediaPipeline.cachedEmoteStill(url, maxPixel: maxPixel) {
                image = hit
                return
            }
            let decoded = await MediaPipeline.emoteStill(url, maxPixel: maxPixel)
            if !Task.isCancelled {
                image = decoded
            }
        }
    }
}
