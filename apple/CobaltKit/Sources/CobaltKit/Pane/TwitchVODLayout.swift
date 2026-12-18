import CoreGraphics
import Foundation

/// Pure, platform-agnostic layout geometry and peak-navigation helpers for `TwitchVODPage`
/// (Direction A · Theater: dark cinema surface, iPhone Duo rail clearance, collision-thinned
/// emote peak pins, and Chat Peaks sheet prev/next stepping).
public enum TwitchVODLayout {

    // MARK: - iPhone Duo Vertical Controls Rail Clearance

    /// Resolved trailing reservations so interactive controls on `TwitchVODPage` never collide
    /// with iPhone Duo's floating trailing Vertical Controls rail (Outer Portrait and Inner Landscape).
    public struct RailClearance: Equatable, Sendable {
        /// Horizontal leading margin for content rows.
        public let leadingInset: CGFloat
        /// Trailing clearance for upper portrait rows (identity header, video transport, scrubber rail,
        /// storyboard preview clamping, expanded-chat header, and video error card).
        public let portraitRailTrailing: CGFloat
        /// Trailing clearance for the rightmost pane in wide/side-by-side layout when content
        /// extends beneath a trailing Vertical Controls rail.
        public let wideTrailingGutter: CGFloat
        /// True when a floating trailing Vertical Controls rail is active over portrait rows.
        public let hasFloatingPortraitRail: Bool

        public static let standard = RailClearance(
            leadingInset: 16,
            portraitRailTrailing: 16,
            wideTrailingGutter: 16,
            hasFloatingPortraitRail: false
        )

        public init(
            leadingInset: CGFloat,
            portraitRailTrailing: CGFloat,
            wideTrailingGutter: CGFloat,
            hasFloatingPortraitRail: Bool
        ) {
            self.leadingInset = leadingInset
            self.portraitRailTrailing = portraitRailTrailing
            self.wideTrailingGutter = wideTrailingGutter
            self.hasFloatingPortraitRail = hasFloatingPortraitRail
        }
    }

    /// Standard horizontal content margin when no trailing rail intrudes.
    public static let standardInset: CGFloat = 16
    /// Minimum trailing clearance for iPhone Duo's floating Vertical Controls pill
    /// (46 pt pill + 10 pt edge offset + 12 pt breathing room).
    public static let floatingRailMinTrailing: CGFloat = 68
    /// Maximum portrait width where iPhone Duo uses the Outer floating Vertical Controls rail
    /// rather than Inner Portrait's horizontal top navigation bar (matching `TwitchStreamPage`).
    public static let outerPortraitRailMaxWidth: CGFloat = 500
    /// Horizontal threshold for detecting a top-trailing Duo punch-hole / status orb occlusion.
    public static let trailingOcclusionMidXFraction: CGFloat = 0.65

    /// Resolves rail clearance from measured container geometry, safe-area insets, and hardware
    /// reserved regions (Rule 14: never branches on `userInterfaceIdiom`).
    public static func railClearance(
        containerSize: CGSize,
        localTrailingSafeArea: CGFloat,
        hostTrailingSafeArea: CGFloat,
        occlusion: CGRect?,
        anyDivision: CGRect?,
        ownsGlassHUD: Bool,
        isFullscreen: Bool,
        isTabletop: Bool,
        isWideSideBySide: Bool,
        isMac: Bool
    ) -> RailClearance {
        guard !isMac, ownsGlassHUD, !isFullscreen, containerSize.width > 0 else {
            return .standard
        }

        let localRailInset: CGFloat = localTrailingSafeArea >= DuoStatusAdjacentBarLayout.verticalRailSafeAreaThreshold
            ? max(floatingRailMinTrailing, (localTrailingSafeArea + 14).rounded())
            : 0

        if isWideSideBySide {
            // Media column sits on the leading half away from the right-edge rail.
            // Only reserve a trailing gutter on the rightmost chat/range column if local safe area
            // indicates content extends behind the trailing rail (avoids double-insetting when
            // `PaneHost` already respected `hostTrailingSafeArea`).
            let gutter = localRailInset > 0
                ? localRailInset
                : (localTrailingSafeArea > 0 ? max(standardInset, (localTrailingSafeArea + 12).rounded()) : standardInset)
            return RailClearance(
                leadingInset: standardInset,
                portraitRailTrailing: standardInset,
                wideTrailingGutter: gutter,
                hasFloatingPortraitRail: false
            )
        }

        guard !isTabletop else {
            // Tabletop places transport and scrubber below the horizontal fold crease.
            let trailing = localRailInset > 0 ? localRailInset : standardInset
            return RailClearance(
                leadingInset: standardInset,
                portraitRailTrailing: trailing,
                wideTrailingGutter: trailing,
                hasFloatingPortraitRail: localRailInset > 0
            )
        }

        // Portrait / stacked postures:
        // 1. Direct local trailing safe area from the system Vertical Controls rail.
        // 2. iPhone Duo Outer Portrait: window trailing safe area is 0 while a top-trailing
        //    `.occlusion` orb (midX > 65% width) on a narrow (< 500 pt) single-screen portrait
        //    indicates iOS 27.1's floating trailing Vertical Controls rail overlays the right edge.
        let isPortrait = containerSize.height >= containerSize.width
        let hasTrailingCornerOcclusion: Bool = {
            guard let occ = occlusion, !occ.isNull, !occ.isInfinite, occ.width > 0, occ.height > 0 else {
                return false
            }
            let nearTop = occ.minY < 96 && occ.maxY <= 120
            return nearTop && (occ.midX / containerSize.width) > trailingOcclusionMidXFraction
        }()

        let isOuterDuoPortrait = isPortrait
            && containerSize.width < outerPortraitRailMaxWidth
            && anyDivision == nil
            && hostTrailingSafeArea < DuoStatusAdjacentBarLayout.verticalRailSafeAreaThreshold
            && hasTrailingCornerOcclusion

        if localRailInset > 0 {
            return RailClearance(
                leadingInset: standardInset,
                portraitRailTrailing: localRailInset,
                wideTrailingGutter: standardInset,
                hasFloatingPortraitRail: true
            )
        }

        if isOuterDuoPortrait {
            return RailClearance(
                leadingInset: standardInset,
                portraitRailTrailing: floatingRailMinTrailing,
                wideTrailingGutter: standardInset,
                hasFloatingPortraitRail: true
            )
        }

        return .standard
    }

    // MARK: - Peak Pin Collision Thinning

    /// Selects a non-overlapping subset of `peaks` to render directly on the timeline rail,
    /// prioritizing higher emote counts while returning indices in chronological order.
    /// Every peak remains reachable via the Chat Peaks sheet even when thinned here.
    public static func visiblePeakIndices(
        peaks: [TwitchVODHypePeak],
        duration: Double,
        trackWidth: CGFloat,
        minSpacing: CGFloat = 30
    ) -> [Int] {
        guard !peaks.isEmpty, duration > 0, trackWidth > 0 else { return [] }
        let safeSpacing = max(16, minSpacing)
        let edgePad: CGFloat = 14
        let usableMax = max(edgePad, trackWidth - edgePad)

        func xPos(for peak: TwitchVODHypePeak) -> CGFloat {
            let frac = max(0, min(1, peak.offsetSeconds / duration))
            return max(edgePad, min(usableMax, CGFloat(frac) * trackWidth))
        }

        // Prioritize strongest reaction peaks so dense clusters keep the standout emote.
        let prioritized = peaks.indices.sorted { a, b in
            if peaks[a].count != peaks[b].count {
                return peaks[a].count > peaks[b].count
            }
            if peaks[a].messagesPerMinute != peaks[b].messagesPerMinute {
                return peaks[a].messagesPerMinute > peaks[b].messagesPerMinute
            }
            return peaks[a].offsetSeconds < peaks[b].offsetSeconds
        }

        var accepted: [(index: Int, x: CGFloat)] = []
        for idx in prioritized {
            let x = xPos(for: peaks[idx])
            if accepted.allSatisfy({ abs($0.x - x) >= safeSpacing }) {
                accepted.append((idx, x))
            }
        }
        return accepted.map(\.index).sorted { peaks[$0].offsetSeconds < peaks[$1].offsetSeconds }
    }

    // MARK: - Previous / Next Peak Stepping (Chat Peaks Sheet)

    public enum PeakStepDirection: Sendable {
        case previous
        case next
    }

    /// Steps from `playhead` to the previous or next chronological chat peak, wrapping cleanly at ends.
    /// Uses a small `tolerance` so tapping Previous shortly after landing on a peak moves to the prior one.
    public static func adjacentPeak(
        in peaks: [TwitchVODHypePeak],
        from playhead: Double,
        direction: PeakStepDirection,
        tolerance: Double = 1.5
    ) -> TwitchVODHypePeak? {
        guard !peaks.isEmpty else { return nil }
        let sorted = peaks.sorted { $0.offsetSeconds < $1.offsetSeconds }
        switch direction {
        case .next:
            return sorted.first(where: { $0.offsetSeconds > playhead + tolerance }) ?? sorted.first
        case .previous:
            return sorted.last(where: { $0.offsetSeconds < playhead - tolerance }) ?? sorted.last
        }
    }

    /// Returns the ID of the peak closest to `playhead` within `threshold` seconds, if any.
    public static func nearestPeakID(
        in peaks: [TwitchVODHypePeak],
        to playhead: Double,
        threshold: Double = 45
    ) -> String? {
        peaks
            .map { (id: $0.id, delta: abs($0.offsetSeconds - playhead)) }
            .filter { $0.delta <= threshold }
            .min(by: { $0.delta < $1.delta })?
            .id
    }

    // MARK: - Compact Relative Age

    /// Compact lowercase relative age string for VOD identity headers (`"2d ago"`, `"5h ago"`, `"just now"`).
    public static func formatRelativeAge(from date: Date, now: Date = Date()) -> String {
        let delta = max(0, Int(now.timeIntervalSince(date).rounded(.down)))
        if delta < 60 { return "just now" }
        let minutes = delta / 60
        if minutes < 60 { return "\(minutes)m ago" }
        let hours = minutes / 60
        if hours < 24 { return "\(hours)h ago" }
        let days = hours / 24
        if days < 7 { return "\(days)d ago" }
        let weeks = days / 7
        if days < 30 { return "\(weeks)w ago" }
        let months = max(1, days / 30)
        if days < 365 { return "\(months)mo ago" }
        let years = max(1, days / 365)
        return "\(years)y ago"
    }
}
