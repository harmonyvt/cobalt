import CobaltKit
import Foundation
import QuartzCore
import UIKit

/// Writes `Library/Caches/launch-ok` once per process when the first tvOS window appears, matching iOS `LaunchMarker`.
enum TVLaunchMarker {
    static let fileName = "launch-ok"
    @MainActor private static var written = false

    @MainActor static func firstWindowAppeared() {
        guard !written else { return }
        written = true
        let stamp = ISO8601DateFormatter().string(from: .now)
        Task.detached(priority: .utility) {
            guard let caches = try? FileManager.default.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            else { return }
            try? Data(stamp.utf8).write(to: caches.appendingPathComponent(fileName), options: .atomic)
        }
    }
}

/// Automated and manual performance driver for Apple TV (`CobaltTV`).
///
/// Activated only when `-perfRun <id>` is present in launch arguments (`PerfHarness.shared.isActive`).
/// Drives deterministic Apple TV navigation and scroll sweeps while timing frames via `CADisplayLink`,
/// capturing `HangSampler` stalls, `EngineClock` intervals, and Mach energy/memory footprints.
@MainActor
enum TVPerfDriver {
    private static var started = false

    static func runIfRequested(
        selectTab: @escaping @MainActor (TVTab) -> Void,
        currentScreen: @escaping @MainActor () -> String
    ) async {
        guard !started, let config = PerfHarness.shared.config else { return }
        started = true

        // Let the initial tvOS scene attach and settle its first frame.
        try? await Task.sleep(for: .milliseconds(350))
        PerfHarness.shared.noteFirstFrame()

        switch config.suite.lowercased() {
        case "manual":
            await runManual(durationSeconds: config.durationSeconds, currentScreen: currentScreen)
        case "gallery":
            await runGallerySuite(selectTab: selectTab)
        case "seventv", "7tv":
            await runSevenTvSuite(selectTab: selectTab)
        case "wallpaper":
            await runWallpaperSuite(selectTab: selectTab, durationSeconds: max(6.0, config.durationSeconds))
        case "watch":
            await runWatchSuite(selectTab: selectTab)
        case "tabs":
            await runTabsSuite(selectTab: selectTab)
        default:
            await runGoldenSuite(selectTab: selectTab)
        }

        _ = await PerfHarness.shared.finishAndWrite()
    }

    // MARK: - Suites

    private static func runGoldenSuite(selectTab: @escaping @MainActor (TVTab) -> Void) async {
        await measurePhase("launch.settle", screen: "tv.wallpaper") {
            try? await Task.sleep(for: .milliseconds(1000))
        }

        await measurePhase("tab.wallpaper", screen: "tv.wallpaper") {
            selectTab(.wallpaper)
            try? await Task.sleep(for: .milliseconds(1400))
            PerfHarness.shared.sampleMemory()
        }

        await measurePhase("tab.gallery", screen: "tv.gallery") {
            selectTab(.gallery)
            try? await Task.sleep(for: .milliseconds(800))
            await scrollActiveSurface(passes: 2, durationPerPass: 1.2)
        }

        await measurePhase("tab.sevenTv", screen: "tv.sevenTv") {
            selectTab(.sevenTv)
            try? await Task.sleep(for: .milliseconds(800))
            await scrollActiveSurface(passes: 2, durationPerPass: 1.2)
        }

        await measurePhase("tab.watch", screen: "tv.watch") {
            selectTab(.watch)
            try? await Task.sleep(for: .milliseconds(800))
            await scrollActiveSurface(passes: 1, durationPerPass: 0.9)
        }

        await measurePhase("tab.account", screen: "tv.account") {
            selectTab(.account)
            try? await Task.sleep(for: .milliseconds(700))
        }

        await measurePhase("tabs.rapid_switch", screen: "tv.tabs") {
            let sequence: [TVTab] = [.gallery, .sevenTv, .watch, .wallpaper, .account, .gallery]
            for tab in sequence {
                selectTab(tab)
                try? await Task.sleep(for: .milliseconds(500))
                PerfHarness.shared.sampleMemory()
            }
        }
    }

    private static func runGallerySuite(selectTab: @escaping @MainActor (TVTab) -> Void) async {
        selectTab(.gallery)
        try? await Task.sleep(for: .milliseconds(900))
        await measurePhase("tv.gallery.scroll_stress", screen: "tv.gallery") {
            await scrollActiveSurface(passes: 4, durationPerPass: 1.2)
        }
    }

    private static func runSevenTvSuite(selectTab: @escaping @MainActor (TVTab) -> Void) async {
        selectTab(.sevenTv)
        try? await Task.sleep(for: .milliseconds(900))
        await measurePhase("tv.seventv.scroll_stress", screen: "tv.sevenTv") {
            await scrollActiveSurface(passes: 4, durationPerPass: 1.2)
        }
    }

    private static func runWallpaperSuite(
        selectTab: @escaping @MainActor (TVTab) -> Void,
        durationSeconds: Double
    ) async {
        selectTab(.wallpaper)
        try? await Task.sleep(for: .milliseconds(800))
        let steps = max(4, Int(min(durationSeconds, 120.0).rounded()))
        await measurePhase("tv.wallpaper.soak", screen: "tv.wallpaper") {
            for _ in 0..<steps {
                try? await Task.sleep(for: .seconds(1))
                PerfHarness.shared.sampleMemory()
            }
        }
    }

    private static func runWatchSuite(selectTab: @escaping @MainActor (TVTab) -> Void) async {
        selectTab(.watch)
        try? await Task.sleep(for: .milliseconds(900))
        await measurePhase("tv.watch.lobby", screen: "tv.watch") {
            await scrollActiveSurface(passes: 2, durationPerPass: 1.0)
        }
    }

    private static func runTabsSuite(selectTab: @escaping @MainActor (TVTab) -> Void) async {
        await measurePhase("tv.tabs.switch_stress", screen: "tv.tabs") {
            let sequence: [TVTab] = [
                .wallpaper, .gallery, .sevenTv, .watch, .account,
                .wallpaper, .gallery, .sevenTv, .watch, .account, .gallery,
            ]
            for tab in sequence {
                selectTab(tab)
                try? await Task.sleep(for: .milliseconds(500))
                PerfHarness.shared.sampleMemory()
            }
        }
    }

    private static func runManual(
        durationSeconds: Double,
        currentScreen: @escaping @MainActor () -> String
    ) async {
        let clamped = max(2.0, min(durationSeconds, 600.0))
        await measurePhase("manual", screen: currentScreen()) {
            let steps = max(1, Int(clamped.rounded()))
            for _ in 0..<steps {
                try? await Task.sleep(for: .seconds(1))
                PerfHarness.shared.sampleMemory()
            }
        }
    }

    // MARK: - Phase timing with CADisplayLink

    private static func measurePhase(
        _ name: String,
        screen: String,
        body: () async -> Void
    ) async {
        let link = TVPhaseDisplayLink()
        PerfHarness.shared.beginPhase(name, screen: screen)
        link.start()
        await body()
        let stats = link.stop()
        PerfHarness.shared.endPhase(frames: stats)
    }

    // MARK: - Programmatic smooth scrolling

    private static func scrollActiveSurface(passes: Int, durationPerPass: Double) async {
        guard let scrollView = findPrimaryScrollView() else {
            try? await Task.sleep(for: .milliseconds(Int(durationPerPass * 1000)))
            return
        }

        let insetTop = scrollView.adjustedContentInset.top
        let insetBottom = scrollView.adjustedContentInset.bottom
        let minY = -insetTop
        let contentSpan = scrollView.contentSize.height + insetBottom - scrollView.bounds.height
        let maxY = max(minY, contentSpan)
        guard maxY - minY > 24 else {
            try? await Task.sleep(for: .milliseconds(500))
            return
        }

        let steps = max(20, Int((durationPerPass * 60).rounded()))
        let stepNs = UInt64((durationPerPass / Double(steps)) * 1_000_000_000)

        for pass in 0..<max(1, passes) {
            let goingDown = pass % 2 == 0
            let fromY = goingDown ? minY : maxY
            let toY = goingDown ? maxY : minY
            for i in 1...steps {
                let t = Double(i) / Double(steps)
                let eased = t * t * (3 - 2 * t)
                let y = fromY + (toY - fromY) * eased
                scrollView.setContentOffset(CGPoint(x: scrollView.contentOffset.x, y: y), animated: false)
                if i % 20 == 0 { PerfHarness.shared.sampleMemory() }
                try? await Task.sleep(nanoseconds: stepNs)
            }
            try? await Task.sleep(for: .milliseconds(160))
        }
        scrollView.setContentOffset(CGPoint(x: scrollView.contentOffset.x, y: minY), animated: false)
    }

    private static func findPrimaryScrollView() -> UIScrollView? {
        let windows = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .filter { !$0.isHidden && $0.alpha > 0.01 }

        var candidates: [UIScrollView] = []
        for window in windows {
            collectScrollViews(in: window, into: &candidates)
        }
        return candidates
            .filter { sv in
                !sv.isHidden && sv.alpha > 0.01 && sv.bounds.width >= 300 && sv.bounds.height >= 200
                    && sv.contentSize.height > sv.bounds.height + 24
            }
            .max { lhs, rhs in
                (lhs.bounds.width * lhs.bounds.height) < (rhs.bounds.width * rhs.bounds.height)
            }
    }

    private static func collectScrollViews(in view: UIView, into result: inout [UIScrollView]) {
        guard !view.isHidden, view.alpha > 0.01 else { return }
        if let sv = view as? UIScrollView {
            result.append(sv)
        }
        for subview in view.subviews {
            collectScrollViews(in: subview, into: &result)
        }
    }
}

// MARK: - Phase Display Link

@MainActor
private final class TVPhaseDisplayLink {
    private static var active: TVPhaseDisplayLink?
    private static let target = TVPhaseLinkTarget()

    private var stats = FrameStats()
    private var link: CADisplayLink?

    func start() {
        stats = FrameStats()
        Self.active = self
        let dl = CADisplayLink(target: Self.target, selector: #selector(TVPhaseLinkTarget.tick(_:)))
        dl.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
        dl.add(to: .main, forMode: .common)
        link = dl
    }

    func stop() -> FrameStats {
        link?.invalidate()
        link = nil
        if Self.active === self { Self.active = nil }
        return stats
    }

    fileprivate static func handleTick(timestamp: CFTimeInterval, target: CFTimeInterval) {
        active?.stats.tick(timestamp: timestamp, refresh: target - timestamp)
    }
}

private final class TVPhaseLinkTarget: NSObject {
    @objc func tick(_ link: CADisplayLink) {
        let ts = link.timestamp
        let targetTs = link.targetTimestamp
        MainActor.assumeIsolated {
            TVPhaseDisplayLink.handleTick(timestamp: ts, target: targetTs)
        }
    }
}
