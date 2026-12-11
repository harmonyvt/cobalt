import CobaltKit
import SwiftUI
#if os(iOS)
import UIKit
#endif

// The activity pill (apple 03-PHASE3 3.4.1): the one way into what capystore is doing and how it is connected, on every iPhone and
// iPad screen that has a toolbar. It replaces the queue button and its count (`QueueToolbarItem` keeps its name and init, so the
// screens that mount it change nothing).
//
// What it says is `ActivityPillState.resolve`: the six rows of the priority table (CobaltKit, tested). This file only draws the
// result: a symbol, a few lowercase words, an ink. Every number on it is `model.activity`'s: the same count the sheet, the island
// and the Mac's sidebar, dock and menu bar read, so they cannot disagree. A tap opens the activity and health sheet
// (`AppModel.showQueue()`) on the segment the state points at (`ActivitySheetRoute`).

/// Which segment the sheet opens on. The pill sets it just before `AppModel.showQueue()`; the sheet takes it once. Every other way into
/// the sheet (the tray's header, a toast's "view") leaves it on activity.
@MainActor
@Observable
final class ActivitySheetRoute {
    static let shared = ActivitySheetRoute()

    var segment: ActivityPillState.Segment = .activity

    /// The segment the sheet should open on; the next open goes back to activity unless a pill asks again.
    func take() -> ActivityPillState.Segment {
        defer { segment = .activity }
        return segment
    }
}

/// The colours the pill and the sheet's health cards use. Amber is the app's one warm accent (`CobaltColor.collection`); red is its
/// error ink; the rest are the monochrome text and caption inks.
enum ActivityInk {
    static let warn = CobaltColor.collection
    static let bad = CobaltColor.errorText
    static let ok = CobaltColor.success
    static let info = CobaltColor.linkBlue
}

#if os(iOS)
/// The queue button as a toolbar item, trailing. Add it to a screen's `.toolbar` (`QueueToolbarItem` in `QueueToolbarButton.swift`).
struct ActivityPill: View {
    let model: AppModel

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let summary = model.activity.summary
        let state = ActivityPillSource.state(model: model, summary: summary)
        Button {
            ActivitySheetRoute.shared.segment = state.segment
            model.showQueue()
        } label: {
            pillImage(state)
                .foregroundStyle(ink(state))
        }
        .accessibilityIdentifier("activity.pill")
        .accessibilityLabel(Copy.Activity.pillA11yLabel)
        .accessibilityValue(Copy.Activity.pillValue(state))
        .accessibilityHint(Copy.Activity.pillHint)
        .help(Copy.Activity.pillValue(state))
        // what is waking is read off the activity list while a pill is on screen (never asked of the server)
        .onChange(of: summary.items, initial: true) { _, items in
            model.health.sample(items, now: Date())
        }
    }

    /// Always a pure fixed-size `Image` (plain SF Symbol or cached 22×22pt `@3x` rasterized `UIImage`) with zero
    /// SwiftUI `Circle()`/`ZStack`/`.overlay` layout inside the `ToolbarItem` button. On iPhone Duo's Vertical Controls
    /// side rail, custom SwiftUI shapes or overlay stacks inside `.topBarTrailing` cause UIKit's `FloatingBarHostingView`
    /// Liquid Glass platter to expand across the canvas and displace the button content.
    private func pillImage(_ state: ActivityPillState) -> Image {
        let isDark = colorScheme == .dark
        switch state {
        case .active(let count, let fraction?):
            return Image(
                uiImage: ActivityPillIconRenderer.progressRing(count: count, fraction: fraction, isDark: isDark)
            )
            .renderingMode(.original)
        case .attention(let retries, _) where retries > 0:
            return Image(
                uiImage: ActivityPillIconRenderer.badgedSymbol(.attention, count: retries, isDark: isDark)
            )
            .renderingMode(.original)
        case .offline(let pending) where pending > 0:
            return Image(
                uiImage: ActivityPillIconRenderer.badgedSymbol(.offline, count: pending, isDark: isDark)
            )
            .renderingMode(.original)
        case .active(let count, nil) where count > 0:
            return Image(
                uiImage: ActivityPillIconRenderer.badgedSymbol(.active, count: count, isDark: isDark)
            )
            .renderingMode(.original)
        case .syncing(let pending) where pending > 0:
            return Image(
                uiImage: ActivityPillIconRenderer.badgedSymbol(.syncing, count: pending, isDark: isDark)
            )
            .renderingMode(.original)
        case .attention:
            return Image(systemName: "exclamationmark.triangle.fill")
        case .offline:
            return Image(systemName: "wifi.slash")
        case .active:
            return Image(systemName: "arrow.down.circle")
        case .syncing:
            return Image(systemName: "arrow.triangle.2.circlepath")
        case .waking:
            return Image(systemName: "circle.lefthalf.filled")
        case .idle:
            // zero noise: a quiet check, nothing to read
            return Image(systemName: "checkmark.circle")
        }
    }

    private func ink(_ state: ActivityPillState) -> Color {
        switch state {
        case .attention(let retries, _): return retries > 0 ? ActivityInk.bad : ActivityInk.warn
        case .offline: return ActivityInk.bad
        case .active: return CobaltColor.text
        case .syncing: return ActivityInk.info
        case .waking: return ActivityInk.warn
        case .idle: return CobaltColor.caption
        }
    }
}

/// Renders crisp 22×22pt `@3x` rasterized toolbar icons for badged and progress-ring `ActivityPill` states,
/// cached by quantized key so UIKit's toolbar / iPhone Duo Vertical Controls rail receives a plain fixed-size `UIImage`.
@MainActor
enum ActivityPillIconRenderer {
    static let iconPoints: CGFloat = 22
    static let iconScale: CGFloat = 3
    /// 2% quantization buckets across `0...1` so smooth progress updates reuse cached bitmaps.
    static let progressSteps = 50

    enum BadgedKind: Hashable {
        case attention
        case offline
        case active
        case syncing

        var symbolName: String {
            switch self {
            case .attention: return "exclamationmark.triangle.fill"
            case .offline: return "wifi.slash"
            case .active: return "arrow.down.circle"
            case .syncing: return "arrow.triangle.2.circlepath"
            }
        }

        var symbolColor: Color {
            switch self {
            case .attention, .offline: return ActivityInk.bad
            case .active: return CobaltColor.text
            case .syncing: return ActivityInk.info
            }
        }

        var badgeFill: Color {
            switch self {
            case .attention, .offline: return ActivityInk.bad
            case .active: return CobaltColor.text
            case .syncing: return ActivityInk.info
            }
        }

        var badgeInk: Color {
            switch self {
            case .attention, .offline, .syncing: return .white
            case .active: return CobaltColor.onText
            }
        }
    }

    private enum CacheKey: Hashable {
        case progressRing(displayCount: Int, step: Int, isDark: Bool)
        case badgedSymbol(kind: BadgedKind, displayCount: Int, isDark: Bool)
    }

    private static var cache: [CacheKey: UIImage] = [:]
    private static let maxCacheEntries = 128

    static func progressRing(count: Int, fraction: Double, isDark: Bool) -> UIImage {
        let displayCount = min(10, max(1, count))
        let clamped = max(0.08, min(1.0, fraction.isFinite ? fraction : 0.08))
        let step = max(4, min(progressSteps, Int((clamped * Double(progressSteps)).rounded())))
        let key = CacheKey.progressRing(displayCount: displayCount, step: step, isDark: isDark)
        if let cached = cache[key] { return cached }

        let image = renderProgressRing(
            displayCount: displayCount,
            fraction: Double(step) / Double(progressSteps),
            isDark: isDark
        )
        store(image, for: key)
        return image
    }

    static func badgedSymbol(_ kind: BadgedKind, count: Int, isDark: Bool) -> UIImage {
        let displayCount = min(10, max(1, count))
        let key = CacheKey.badgedSymbol(kind: kind, displayCount: displayCount, isDark: isDark)
        if let cached = cache[key] { return cached }

        let image = renderBadgedSymbol(kind, displayCount: displayCount, isDark: isDark)
        store(image, for: key)
        return image
    }

    private static func store(_ image: UIImage, for key: CacheKey) {
        if cache.count >= maxCacheEntries {
            cache.removeAll(keepingCapacity: true)
        }
        cache[key] = image
    }

    private static func rendererFormat() -> UIGraphicsImageRendererFormat {
        let format = UIGraphicsImageRendererFormat()
        format.scale = iconScale
        format.opaque = false
        format.preferredRange = .standard
        return format
    }

    private static func roundedBoldFont(size: CGFloat) -> UIFont {
        let base = UIFont.systemFont(ofSize: size, weight: .bold)
        if let descriptor = base.fontDescriptor.withDesign(.rounded) {
            return UIFont(descriptor: descriptor, size: size)
        }
        return base
    }

    private static func renderProgressRing(displayCount: Int, fraction: Double, isDark: Bool) -> UIImage {
        let size = CGSize(width: iconPoints, height: iconPoints)
        let traits = UITraitCollection(userInterfaceStyle: isDark ? .dark : .light)
        let ink = UIColor(CobaltColor.text).resolvedColor(with: traits)
        let track = ink.withAlphaComponent(0.22)
        let label = displayCount > 9 ? "9+" : "\(displayCount)"

        let rendered = UIGraphicsImageRenderer(size: size, format: rendererFormat()).image { _ in
            let center = CGPoint(x: iconPoints / 2, y: iconPoints / 2)
            let lineWidth: CGFloat = 2.2
            let radius: CGFloat = 10.0 - lineWidth / 2

            let trackPath = UIBezierPath(
                arcCenter: center,
                radius: radius,
                startAngle: 0,
                endAngle: .pi * 2,
                clockwise: true
            )
            trackPath.lineWidth = lineWidth
            track.setStroke()
            trackPath.stroke()

            let startAngle = -CGFloat.pi / 2
            let endAngle = startAngle + .pi * 2 * CGFloat(fraction)
            let arcPath = UIBezierPath(
                arcCenter: center,
                radius: radius,
                startAngle: startAngle,
                endAngle: endAngle,
                clockwise: true
            )
            arcPath.lineWidth = lineWidth
            arcPath.lineCapStyle = .round
            ink.setStroke()
            arcPath.stroke()

            let font = roundedBoldFont(size: displayCount > 9 ? 8.0 : 9.5)
            let text = NSAttributedString(
                string: label,
                attributes: [
                    .font: font,
                    .foregroundColor: ink,
                ]
            )
            let textSize = text.size()
            let origin = CGPoint(
                x: (iconPoints - textSize.width) / 2,
                y: (iconPoints - textSize.height) / 2
            )
            text.draw(at: origin)
        }
        return rendered.withRenderingMode(.alwaysOriginal)
    }

    private static func renderBadgedSymbol(_ kind: BadgedKind, displayCount: Int, isDark: Bool) -> UIImage {
        let size = CGSize(width: iconPoints, height: iconPoints)
        let traits = UITraitCollection(userInterfaceStyle: isDark ? .dark : .light)
        let symbolColor = UIColor(kind.symbolColor).resolvedColor(with: traits)
        let badgeFill = UIColor(kind.badgeFill).resolvedColor(with: traits)
        let badgeInk = UIColor(kind.badgeInk).resolvedColor(with: traits)
        let label = displayCount > 9 ? "9+" : "\(displayCount)"

        let rendered = UIGraphicsImageRenderer(size: size, format: rendererFormat()).image { context in
            let symbolConfig = UIImage.SymbolConfiguration(pointSize: 15, weight: .semibold)
            if let symbol = UIImage(systemName: kind.symbolName, withConfiguration: symbolConfig)?
                .withTintColor(symbolColor, renderingMode: .alwaysOriginal)
            {
                let slot = CGRect(x: 0.5, y: 3.5, width: 17.5, height: 17.5)
                let rawSize = symbol.size
                let fitScale = min(1.0, min(slot.width / max(rawSize.width, 1), slot.height / max(rawSize.height, 1)))
                let drawSize = CGSize(width: rawSize.width * fitScale, height: rawSize.height * fitScale)
                let drawRect = CGRect(
                    x: slot.midX - drawSize.width / 2,
                    y: slot.midY - drawSize.height / 2,
                    width: drawSize.width,
                    height: drawSize.height
                )
                symbol.draw(in: drawRect)
            }

            let badgeFont = roundedBoldFont(size: displayCount > 9 ? 7.5 : 8.5)
            let badgeText = NSAttributedString(
                string: label,
                attributes: [
                    .font: badgeFont,
                    .foregroundColor: badgeInk,
                ]
            )
            let textSize = badgeText.size()
            let pillHeight: CGFloat = 11.5
            let pillWidth = min(16.5, max(pillHeight, ceil(textSize.width) + 4.5))
            let pillRect = CGRect(
                x: iconPoints - pillWidth - 0.5,
                y: 0.5,
                width: pillWidth,
                height: pillHeight
            )

            // Punch a 1pt transparent halo behind the badge so it stays crisp over the underlying symbol on Liquid Glass.
            let haloRect = pillRect.insetBy(dx: -1.0, dy: -1.0)
            let haloPath = UIBezierPath(roundedRect: haloRect, cornerRadius: haloRect.height / 2)
            context.cgContext.saveGState()
            context.cgContext.setBlendMode(.clear)
            UIColor.black.setFill()
            haloPath.fill()
            context.cgContext.restoreGState()

            let pillPath = UIBezierPath(roundedRect: pillRect, cornerRadius: pillRect.height / 2)
            badgeFill.setFill()
            pillPath.fill()

            let textOrigin = CGPoint(
                x: pillRect.midX - textSize.width / 2,
                y: pillRect.midY - textSize.height / 2
            )
            badgeText.draw(at: textOrigin)
        }
        return rendered.withRenderingMode(.alwaysOriginal)
    }
}
#endif

/// Where the pill's inputs come from: the one count (`model.activity`), the network (`capabilities.kind`), the library sync
/// (`library.syncStatus`) and the container wake (`health`). Shared with the Mac's counts so every surface resolves the same.
@MainActor
enum ActivityPillSource {
    static func state(model: AppModel, summary: ActivitySummary) -> ActivityPillState {
        #if DEBUG
        if let forced = ActivityPillDebug.forced { return forced }
        #endif
        let unkernelActive = UnkernelNavStatus.liveActivityCount(for: model.unkernel)
        let totalActive = summary.activeCount + unkernelActive
        let soleFraction: Double? = {
            guard totalActive == 1 else { return nil }
            if summary.activeCount == 1 {
                return summary.items.first(where: \.isActive)?.fraction
            }
            if model.unkernel.downloadState.phase == .downloading {
                return model.unkernel.downloadState.progress
            }
            return nil
        }()
        let isWaking = model.health.isWaking
            || model.unkernel.snapshot.state == .booting
            || model.unkernel.isBootingForCapture
        return ActivityPillState.resolve(
            ActivityPillState.Inputs(
                activeCount: totalActive,
                attentionCount: summary.attentionCount,
                soleFraction: soleFraction,
                offline: model.capabilities.kind == .unreachable,
                sync: model.library.syncStatus,
                waking: isWaking
            )
        )
    }
}

#if DEBUG
/// `-previewPill idle|active|active1|attention|syncerror|offline|syncing|waking`: forces the pill's state so every row of the table can
/// be photographed in the simulator (there is no preview scenario with the network down). The sheet, the counts and everything
/// else keep reading the real model. Debug builds only.
enum ActivityPillDebug {
    static var forced: ActivityPillState? {
        switch UserDefaults.standard.string(forKey: "previewPill") {
        case "idle": return .idle
        case "active": return .active(count: 2, fraction: nil)
        case "active1": return .active(count: 1, fraction: 0.42)
        case "attention": return .attention(retries: 1, sync: false)
        case "syncerror": return .attention(retries: 0, sync: true)
        case "offline": return .offline(pending: 2)
        case "syncing": return .syncing(pending: 3)
        case "waking": return .waking
        default: return nil
        }
    }
}
#endif
