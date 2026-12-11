import CobaltKit
import Observation
import SwiftUI

// Clear Liquid Glass over media, edge legibility vignettes, and unified floating media headers
// (Apple iOS 26–27 Liquid Glass over media HIG).
//
// Rules:
//   - Over video/photo/map/stream canvases, prefer Clear Liquid Glass (`.glassEffect(.clear.interactive())`)
//     paired with subtle top/bottom edge vignettes instead of opaque dark slabs.
//   - Group related floating media buttons inside `MediaGlassGroup` (`GlassEffectContainer`) so
//     adjacent pills morph and share specular highlights cohesively.
//   - Keep floating HUD controls inside system safe areas so they never collide with iPhone Duo's
//     asymmetric vertical rail or `.occlusion` camera cutout.
//   - In `.lowPower` / `.extreme` power tiers (`!PowerPolicy.allowLiveMediaGlass`), fall back to a flat
//     translucent shape fill + subtle hairline stroke so Core Animation does not run continuous backdrop
//     blur compositing over live video streams.

/// Process-wide reactive mirror of `PowerPolicy.allowLiveMediaGlass` backed by `AppLifecycle` (CobaltKit),
/// so `Cobalt/Design/MediaGlass.swift` works across the app and all extensions including `CobaltWidgets`.
@MainActor @Observable
private final class MediaGlassPowerObserver: LifecycleAware {
    static let shared = MediaGlassPowerObserver()

    private(set) var allowLiveMediaGlass: Bool

    private init() {
        self.allowLiveMediaGlass = AppLifecycle.currentPowerPolicy().allowLiveMediaGlass
        AppLifecycle.shared.register(self, order: .screens)
    }

    func lifecycle(_ event: LifecycleEvent, snapshot: LifecycleSnapshot) {
        let next = snapshot.power.allowLiveMediaGlass
        if next != allowLiveMediaGlass {
            allowLiveMediaGlass = next
        }
    }
}

/// Subtle gradient scrim placed along the top or bottom edge of a media canvas behind Clear Liquid Glass
/// controls so icons and labels stay legible over bright skies and dark frames alike.
struct MediaEdgeVignette: View {
    enum Edge { case top, bottom }

    let edge: Edge
    var height: CGFloat = 104
    var intensity: Double = 0.44

    var body: some View {
        LinearGradient(
            colors: edge == .top
                ? [.black.opacity(intensity), .black.opacity(intensity * 0.25), .clear]
                : [.clear, .black.opacity(intensity * 0.25), .black.opacity(intensity)],
            startPoint: .top,
            endPoint: .bottom
        )
        .frame(height: height)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// Cohesive container for adjacent Clear Liquid Glass media controls.
struct MediaGlassGroup<Content: View>: View {
    var spacing: CGFloat = 8
    @ViewBuilder let content: () -> Content

    var body: some View {
        if MediaGlassPowerObserver.shared.allowLiveMediaGlass {
            GlassEffectContainer(spacing: spacing) {
                content()
            }
        } else {
            content()
        }
    }
}

/// Compact floating glass header pill merging a status indicator, title, and optional trailing affordance
/// (e.g. inline edit/visibility popover) into one clean surface over media.
struct MediaUnifiedHeaderPill<Trailing: View>: View {
    let title: String
    var statusColor: Color? = nil
    var subtitle: String? = nil
    @ViewBuilder let trailing: () -> Trailing

    init(
        title: String,
        statusColor: Color? = nil,
        subtitle: String? = nil,
        @ViewBuilder trailing: @escaping () -> Trailing = { EmptyView() }
    ) {
        self.title = title
        self.statusColor = statusColor
        self.subtitle = subtitle
        self.trailing = trailing
    }

    var body: some View {
        HStack(spacing: 8) {
            if let statusColor {
                Circle()
                    .fill(statusColor)
                    .frame(width: 8, height: 8)
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(CobaltType.buttonSmall)
                    .foregroundStyle(.white)
                    .lineLimit(1)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(CobaltType.captionSmall)
                        .foregroundStyle(.white.opacity(0.75))
                        .lineLimit(1)
                }
            }
            trailing()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(minHeight: Metrics.hit)
        .mediaGlassCapsule(interactive: false)
    }
}

private struct MediaGlassCapsuleModifier: ViewModifier {
    let interactive: Bool
    let tint: Color?

    func body(content: Content) -> some View {
        let rim = Color.white.opacity(tint == nil ? 0.22 : 0.28)
        if MediaGlassPowerObserver.shared.allowLiveMediaGlass {
            let base: Glass = interactive ? .clear.interactive() : .clear
            let effectiveTint = tint ?? Color.black.opacity(0.44)
            content
                .glassEffect(base.tint(effectiveTint), in: .capsule)
                .overlay {
                    Capsule()
                        .strokeBorder(rim, lineWidth: 0.75)
                        .allowsHitTesting(false)
                }
        } else {
            let fallbackFill = tint ?? Color.black.opacity(0.62)
            content
                .background(fallbackFill, in: Capsule())
                .overlay {
                    Capsule()
                        .strokeBorder(rim, lineWidth: 0.75)
                        .allowsHitTesting(false)
                }
        }
    }
}

private struct MediaGlassCircleModifier: ViewModifier {
    let interactive: Bool
    let tint: Color?

    func body(content: Content) -> some View {
        let rim = Color.white.opacity(tint == nil ? 0.22 : 0.28)
        if MediaGlassPowerObserver.shared.allowLiveMediaGlass {
            let base: Glass = interactive ? .clear.interactive() : .clear
            let effectiveTint = tint ?? Color.black.opacity(0.44)
            content
                .glassEffect(base.tint(effectiveTint), in: .circle)
                .overlay {
                    Circle()
                        .strokeBorder(rim, lineWidth: 0.75)
                        .allowsHitTesting(false)
                }
        } else {
            let fallbackFill = tint ?? Color.black.opacity(0.62)
            content
                .background(fallbackFill, in: Circle())
                .overlay {
                    Circle()
                        .strokeBorder(rim, lineWidth: 0.75)
                        .allowsHitTesting(false)
                }
        }
    }
}

private struct MediaGlassRoundedModifier: ViewModifier {
    let cornerRadius: CGFloat
    let interactive: Bool
    let tint: Color?

    func body(content: Content) -> some View {
        let rim = Color.white.opacity(tint == nil ? 0.20 : 0.26)
        if MediaGlassPowerObserver.shared.allowLiveMediaGlass {
            let base: Glass = interactive ? .clear.interactive() : .clear
            let effectiveTint = tint ?? Color.black.opacity(0.44)
            content
                .glassEffect(base.tint(effectiveTint), in: .rect(cornerRadius: cornerRadius))
                .overlay {
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .strokeBorder(rim, lineWidth: 0.75)
                        .allowsHitTesting(false)
                }
        } else {
            let fallbackFill = tint ?? Color.black.opacity(0.62)
            content
                .background(fallbackFill, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .strokeBorder(rim, lineWidth: 0.75)
                        .allowsHitTesting(false)
                }
        }
    }
}

extension View {
    /// Applies high-legibility Liquid Glass in a capsule over media canvases (photos, videos, streams, maps)
    /// with a subtle dark scrim tint and crisp specular rim so controls pop over bright and dark frames alike.
    func mediaGlassCapsule(interactive: Bool = true, tint: Color? = nil) -> some View {
        modifier(MediaGlassCapsuleModifier(interactive: interactive, tint: tint))
    }

    /// Applies high-legibility Liquid Glass in a circle over media canvases (44 pt+ circular HUD buttons).
    func mediaGlassCircle(interactive: Bool = true, tint: Color? = nil) -> some View {
        modifier(MediaGlassCircleModifier(interactive: interactive, tint: tint))
    }

    /// Applies high-legibility Liquid Glass in a continuous rounded rectangle over media canvases.
    func mediaGlassRounded(cornerRadius: CGFloat = Metrics.thumbRadius, interactive: Bool = true, tint: Color? = nil) -> some View {
        modifier(MediaGlassRoundedModifier(cornerRadius: cornerRadius, interactive: interactive, tint: tint))
    }
}
