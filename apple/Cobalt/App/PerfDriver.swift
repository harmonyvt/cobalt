import CobaltKit
import Foundation
import QuartzCore
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// Automated and manual performance driver for the `Cobalt` app (iOS / iPadOS / macOS).
///
/// Activated only when `-perfRun <id>` is supplied in launch arguments (`PerfHarness.shared.isActive`).
/// Drives deterministic scenarios (tab switches, smooth scroll sweeps over `LazyVGrid`/`List` views, rapid
/// transitions) while timing every frame via `CADisplayLink` and sampling Mach energy & memory counters.
@MainActor
enum PerfDriver {
    private static var started = false

    static func runIfRequested(_ model: AppModel) async {
        guard !started, let config = PerfHarness.shared.config else { return }
        started = true

        // Wait one beat for the initial window scene and root SwiftUI view tree to attach.
        try? await Task.sleep(for: .milliseconds(350))
        PerfHarness.shared.noteFirstFrame()

        switch config.suite.lowercased() {
        case "manual":
            await runManual(durationSeconds: config.durationSeconds)
        case "library":
            await runLibrarySuite(model)
        case "seventv", "7tv":
            await runSevenTvSuite(model)
        case "tabs":
            await runTabsSuite(model)
        default:
            await runGoldenSuite(model)
        }

        _ = await PerfHarness.shared.finishAndWrite()
    }

    // MARK: - Suites

    private static func runGoldenSuite(_ model: AppModel) async {
        await measurePhase("launch.settle", screen: model.selectedTab.rawValue) {
            try? await Task.sleep(for: .milliseconds(1000))
        }

        await measurePhase("tab.library", screen: "library") {
            model.selectedTab = .library
            try? await Task.sleep(for: .milliseconds(750))
            await scrollActiveSurface(passes: 2, durationPerPass: 1.1)
        }

        await measurePhase("tab.sevenTv", screen: "sevenTv") {
            model.selectedTab = .sevenTv
            try? await Task.sleep(for: .milliseconds(800))
            await scrollActiveSurface(passes: 2, durationPerPass: 1.1)
        }

        await measurePhase("tab.twitch", screen: "twitch") {
            model.selectedTab = .twitch
            try? await Task.sleep(for: .milliseconds(750))
            await scrollActiveSurface(passes: 1, durationPerPass: 0.9)
        }

        await measurePhase("tab.chat", screen: "chat") {
            model.selectedTab = .chat
            try? await Task.sleep(for: .milliseconds(700))
            await scrollActiveSurface(passes: 1, durationPerPass: 0.8)
        }

        await measurePhase("tab.capture", screen: "save") {
            model.selectedTab = .save
            try? await Task.sleep(for: .milliseconds(700))
        }

        await measurePhase("tabs.rapid_switch", screen: "tabs") {
            let sequence: [AppTab] = [.library, .sevenTv, .twitch, .chat, .save, .library]
            for tab in sequence {
                model.selectedTab = tab
                try? await Task.sleep(for: .milliseconds(450))
                PerfHarness.shared.sampleMemory()
            }
        }
    }

    private static func runLibrarySuite(_ model: AppModel) async {
        model.selectedTab = .library
        try? await Task.sleep(for: .milliseconds(900))
        await measurePhase("library.scroll_stress", screen: "library") {
            await scrollActiveSurface(passes: 4, durationPerPass: 1.1)
        }
    }

    private static func runSevenTvSuite(_ model: AppModel) async {
        model.selectedTab = .sevenTv
        try? await Task.sleep(for: .milliseconds(900))
        await measurePhase("seventv.scroll_stress", screen: "sevenTv") {
            await scrollActiveSurface(passes: 4, durationPerPass: 1.1)
        }
    }

    private static func runTabsSuite(_ model: AppModel) async {
        await measurePhase("tabs.switch_stress", screen: "tabs") {
            let sequence: [AppTab] = [
                .library, .sevenTv, .twitch, .chat, .save,
                .library, .sevenTv, .twitch, .chat, .save, .library,
            ]
            for tab in sequence {
                model.selectedTab = tab
                try? await Task.sleep(for: .milliseconds(450))
                PerfHarness.shared.sampleMemory()
            }
        }
    }

    private static func runManual(durationSeconds: Double) async {
        let clamped = max(2.0, min(durationSeconds, 600.0))
        await measurePhase("manual", screen: Analytics.currentScreen) {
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
        let link = PhaseDisplayLink()
        PerfHarness.shared.beginPhase(name, screen: screen)
        link.start()
        await body()
        let stats = link.stop()
        PerfHarness.shared.endPhase(frames: stats)
    }

    // MARK: - Programmatic smooth scrolling

    private static func scrollActiveSurface(passes: Int, durationPerPass: Double) async {
        #if os(iOS)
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
            try? await Task.sleep(for: .milliseconds(450))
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
                // Smoothstep easing mirrors natural scroll velocity without instant jumps.
                let eased = t * t * (3 - 2 * t)
                let y = fromY + (toY - fromY) * eased
                scrollView.setContentOffset(CGPoint(x: scrollView.contentOffset.x, y: y), animated: false)
                if i % 20 == 0 { PerfHarness.shared.sampleMemory() }
                try? await Task.sleep(nanoseconds: stepNs)
            }
            try? await Task.sleep(for: .milliseconds(160))
        }
        // Return cleanly to top after scroll sweeps.
        scrollView.setContentOffset(CGPoint(x: scrollView.contentOffset.x, y: minY), animated: false)
        #else
        try? await Task.sleep(for: .milliseconds(Int(durationPerPass * Double(max(1, passes)) * 500)))
        #endif
    }

    #if os(iOS)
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
                !sv.isHidden && sv.alpha > 0.01 && sv.bounds.width >= 200 && sv.bounds.height >= 200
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
    #endif
}

// MARK: - Phase Display Link

@MainActor
private final class PhaseDisplayLink {
    private static var active: PhaseDisplayLink?
    private static let target = PhaseLinkTarget()

    private var stats = FrameStats()
    private var link: CADisplayLink?

    func start() {
        stats = FrameStats()
        Self.active = self
        #if os(iOS)
        let dl = CADisplayLink(target: Self.target, selector: #selector(PhaseLinkTarget.tick(_:)))
        dl.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        dl.add(to: .main, forMode: .common)
        link = dl
        #else
        guard let view = NSApp.keyWindow?.contentView ?? NSApp.mainWindow?.contentView else { return }
        let dl = view.displayLink(target: Self.target, selector: #selector(PhaseLinkTarget.tick(_:)))
        dl.add(to: .main, forMode: .common)
        link = dl
        #endif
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

private final class PhaseLinkTarget: NSObject {
    @objc func tick(_ link: CADisplayLink) {
        let ts = link.timestamp
        let targetTs = link.targetTimestamp
        MainActor.assumeIsolated {
            PhaseDisplayLink.handleTick(timestamp: ts, target: targetTs)
        }
    }
}
