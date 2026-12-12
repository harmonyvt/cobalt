import CobaltKit
import CoreGraphics
import Foundation
import ImageIO
import SwiftUI

// Off-main image loader and cache for Apple TV wallpaper tiles and stream thumbnails (`apple/ARCHITECTURE.md` rules 1 & 4).
// All network fetches and `CGImageSource` downsampling happen inside the `TVImageLoader` actor; views only draw `CGImage`.

public actor TVImageLoader {
    public static let shared = TVImageLoader()

    private let session: URLSession
    private nonisolated(unsafe) let memoryCache: NSCache<NSString, CGImage>
    private var inFlight: [String: Task<CGImage?, Never>] = [:]

    private init() {
        let config = URLSessionConfiguration.default
        config.urlCache = URLCache(memoryCapacity: 32 * 1024 * 1024, diskCapacity: 250 * 1024 * 1024)
        config.requestCachePolicy = .returnCacheDataElseLoad
        config.timeoutIntervalForRequest = 20
        self.session = URLSession(configuration: config)

        let cache = NSCache<NSString, CGImage>()
        cache.countLimit = 220
        cache.totalCostLimit = 140 * 1024 * 1024
        self.memoryCache = cache

        Task { @MainActor [weak self] in
            PurgeHook.register { [weak self] _ in
                self?.purgeMemory()
            }
        }
    }

    nonisolated func cachedImage(url: URL, maxPixel: Int) -> CGImage? {
        memoryCache.object(forKey: Self.cacheKey(url: url, maxPixel: maxPixel))
    }

    nonisolated func purgeMemory() {
        memoryCache.removeAllObjects()
    }

    func image(for url: URL, maxPixel: Int) async -> CGImage? {
        MainThreadGuard.assertOffMain()
        let key = Self.cacheKey(url: url, maxPixel: maxPixel)
        if let hit = memoryCache.object(forKey: key) { return hit }
        let keyStr = key as String
        if let existing = inFlight[keyStr] {
            return await existing.value
        }

        let task = Task<CGImage?, Never> { [session] in
            do {
                let (data, response) = try await session.data(from: url)
                if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                    return nil
                }
                return Self.downsample(data: data, maxPixel: maxPixel)
            } catch {
                return nil
            }
        }
        inFlight[keyStr] = task
        let decoded = await task.value
        inFlight[keyStr] = nil
        if let decoded {
            let cost = decoded.bytesPerRow * decoded.height
            memoryCache.setObject(decoded, forKey: key, cost: cost)
        }
        return decoded
    }

    private nonisolated static func cacheKey(url: URL, maxPixel: Int) -> NSString {
        let bucket = max(128, ((maxPixel + 63) / 64) * 64)
        return "\(bucket)|\(url.absoluteString)" as NSString
    }

    private nonisolated static func downsample(data: Data, maxPixel: Int) -> CGImage? {
        let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions as CFDictionary) else {
            return nil
        }
        let thumbOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(128, maxPixel),
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary)
    }
}

/// Pure view that loads and renders a downsampled remote image off-main.
struct TVRemoteImage: View {
    let url: URL?
    var maxPixel: Int = 720
    var contentMode: ContentMode = .fill
    var onLoaded: (() -> Void)? = nil
    var onFailed: (() -> Void)? = nil

    @State private var image: CGImage?
    @State private var failed = false

    var body: some View {
        ZStack {
            if let image = image ?? cached {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .aspectRatio(contentMode: contentMode)
            } else {
                Color(tvHex: 0x0B0B0D)
            }
        }
        .task(id: url) {
            guard let url else {
                image = nil
                return
            }
            if let hit = TVImageLoader.shared.cachedImage(url: url, maxPixel: maxPixel) {
                image = hit
                failed = false
                onLoaded?()
                return
            }
            let loaded = await TVImageLoader.shared.image(for: url, maxPixel: maxPixel)
            guard !Task.isCancelled else { return }
            if let loaded {
                image = loaded
                failed = false
                onLoaded?()
            } else {
                failed = true
                onFailed?()
            }
        }
    }

    private var cached: CGImage? {
        guard let url else { return nil }
        return TVImageLoader.shared.cachedImage(url: url, maxPixel: maxPixel)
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
