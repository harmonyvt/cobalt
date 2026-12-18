import CoreGraphics
import Foundation
import ImageIO

// Off-main storyboard sprite sheet fetcher & frame cropper for Twitch VOD scrubbing and Range Drawer filmstrips
// (apple/ARCHITECTURE.md rules 1 & 4: zero `CGImageSource*` calls on `@MainActor`).

public actor TwitchVODStoryboardLoader {
    public static let shared: TwitchVODStoryboardLoader = {
        let loader = TwitchVODStoryboardLoader()
        Task { @MainActor [weak loader] in
            PurgeHook.register { [weak loader] level in
                guard let loader else { return }
                Task { await loader.purge(level) }
            }
        }
        return loader
    }()

    private let session: URLSession
    private var sheetCache: [URL: CGImage] = [:]
    private var sheetOrder: [URL] = []
    private var inFlight: [URL: Task<CGImage?, Never>] = [:]
    private let maxCachedSheets = 8

    public init(session: URLSession = TwitchStreamResolver.defaultSession) {
        self.session = session
    }

    /// Returns a cropped `CGImage` storyboard frame for `seconds` in `storyboard`, downloading and caching its
    /// sprite sheet off-main.
    public func frame(for storyboard: TwitchVODStoryboard, at seconds: Double) async -> CGImage? {
        MainThreadGuard.assertOffMain("TwitchVODStoryboardLoader.frame")
        guard let spec = storyboard.frame(at: seconds) else { return nil }
        guard let sheet = await loadSheet(url: spec.sheetURL) else { return nil }
        return Self.crop(sheet: sheet, spec: spec)
    }

    /// Batch-loads `count` evenly spaced storyboard frames across `[startSeconds, endSeconds]` for the Range Drawer filmstrip.
    public func stripFrames(
        for storyboard: TwitchVODStoryboard,
        startSeconds: Double,
        endSeconds: Double,
        count: Int = 8
    ) async -> [CGImage?] {
        MainThreadGuard.assertOffMain("TwitchVODStoryboardLoader.stripFrames")
        let n = max(1, min(16, count))
        let span = max(1, endSeconds - startSeconds)
        var out = Array<CGImage?>(repeating: nil, count: n)
        for i in 0..<n {
            if Task.isCancelled { break }
            let frac = n == 1 ? 0.5 : (Double(i) + 0.5) / Double(n)
            let t = startSeconds + span * frac
            out[i] = await frame(for: storyboard, at: t)
        }
        return out
    }

    public func purge(_ level: PurgeLevel) {
        switch level {
        case .background, .memoryWarning:
            sheetCache.removeAll()
            sheetOrder.removeAll()
            for t in inFlight.values { t.cancel() }
            inFlight.removeAll()
        }
    }

    private func loadSheet(url: URL) async -> CGImage? {
        if let hit = sheetCache[url] { return hit }
        if let existing = inFlight[url] { return await existing.value }

        let session = self.session
        let task = Task<CGImage?, Never> {
            var req = URLRequest(url: url, timeoutInterval: 10)
            req.cachePolicy = .returnCacheDataElseLoad
            guard let (data, response) = try? await session.data(for: req),
                  let http = response as? HTTPURLResponse,
                  (200..<300).contains(http.statusCode),
                  let source = CGImageSourceCreateWithData(data as CFData, nil)
            else { return nil }
            let opts: [CFString: Any] = [
                kCGImageSourceShouldCacheImmediately: true,
            ]
            return CGImageSourceCreateImageAtIndex(source, 0, opts as CFDictionary)
        }
        inFlight[url] = task
        let decoded = await task.value
        inFlight[url] = nil

        if let decoded {
            sheetCache[url] = decoded
            sheetOrder.append(url)
            if sheetOrder.count > maxCachedSheets {
                let oldest = sheetOrder.removeFirst()
                sheetCache.removeValue(forKey: oldest)
            }
        }
        return decoded
    }

    public static func crop(sheet: CGImage, spec: TwitchVODStoryboard.FrameSpec) -> CGImage? {
        let w = Double(sheet.width)
        let h = Double(sheet.height)
        guard w >= 2, h >= 2 else { return nil }
        let norm = spec.normalizedRect
        let rect = CGRect(
            x: (norm.origin.x * w).rounded(.down),
            y: (norm.origin.y * h).rounded(.down),
            width: max(2, (norm.size.width * w).rounded(.down)),
            height: max(2, (norm.size.height * h).rounded(.down))
        ).intersection(CGRect(x: 0, y: 0, width: w, height: h))
        guard rect.width >= 2, rect.height >= 2 else { return nil }
        return sheet.cropping(to: rect)
    }
}
