import CobaltKit
import SwiftUI

/// One 7TV tile. A still emote stays on the single frame. An animated one plays the webp, which `AsyncImage` never does:
/// it decodes frame 0 and stops. The `animated` flag is the one on the search result.
///
/// Everything goes through `MediaPipeline` (8.17): the still is downsampled to the tile's own pixels off the main thread
/// and kept in the shared cache, and a moving emote plays only while `MotionBudget` gives it a slot (on screen, within the
/// device's limit), its frames shrunk to the same size off the main thread and gated one at a time. An emote off screen
/// or over the budget shows its first frame. 8.16's emotes skipped all of that: the 7TV tab hitched 401 ms per second.
struct EmotePicture: View {
    let url: URL?
    var animated: Bool
    var side: CGFloat = 64
    var fill: Bool = false
    /// Temporarily pauses animation (e.g. while actively scrolling chat or the emote picker) without flipping view
    /// identity or destroying `@State` — holds the current frame and releases the shared motion slot until resumed.
    var paused: Bool = false
    /// When `false`, skips pinning `.frame(width: side, height: side)` so wide emotes can clamp decode `side`
    /// while letting the caller size the display frame independently.
    var fixedFrame: Bool = true

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.displayScale) private var displayScale
    @Environment(\.lifecycle) private var lifecycle

    /// Pixels on the tile's side: the still and every frame are decoded to this, never the 7TV file's own size.
    private var maxPixel: Int { MediaPipeline.maxPixel(points: side, scale: displayScale) }

    // Session replay (APP-API-CONTRACT 58): media is always masked.
    var body: some View { mediaBody.mediaMask() }

    @ViewBuilder private var mediaBody: some View {
        // Static badges/emotes (the vast majority of chat rows) render `EmoteStill` directly with zero
        // `MotionTicket` or `.onScrollVisibilityChange` observers, avoiding AttributeGraph storms on rotation.
        if animated && !reduceMotion && lifecycle.isForeground && lifecycle.power.allowAnimatedEmotes, let url {
            AnimatedEmotePicture(url: url, side: side, maxPixel: maxPixel, fill: fill, paused: paused, fixedFrame: fixedFrame)
        } else {
            EmoteStill(url: url, maxPixel: EmoteAnimationKey.quantizedPixel(maxPixel), fill: fill)
                .frame(width: (fill || !fixedFrame) ? nil : side, height: (fill || !fixedFrame) ? nil : side)
        }
    }
}

private struct AnimatedEmotePicture: View {
    let url: URL
    let side: CGFloat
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
            // The still leaves once a live animation frame is ready. An emote's frames are transparent, so a first
            // frame left underneath shows as a second, frozen copy.
            if let frame = displayFrame {
                if fill {
                    Color.clear
                        .overlay {
                            Image(decorative: frame.image, scale: 1)
                                .resizable()
                                .aspectRatio(contentMode: .fill)
                        }
                        .clipped()
                } else {
                    Image(decorative: frame.image, scale: 1)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                }
            } else {
                EmoteStill(url: url, maxPixel: EmoteAnimationKey.quantizedPixel(maxPixel), fill: fill)
            }
        }
        .frame(width: (fill || !fixedFrame) ? nil : side, height: (fill || !fixedFrame) ? nil : side)
        .onChange(of: url) { _, _ in
            frozenFrame = nil
            syncLease()
        }
        .onChange(of: maxPixel) { _, _ in
            frozenFrame = nil
            syncLease()
        }
        .onChange(of: paused) { _, isPaused in
            if isPaused {
                if let frame = liveFrame {
                    frozenFrame = frame
                }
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
        // a lazy grid keeps a few rows past the edge alive: those give their slot back too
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

/// The first frame at the tile's size, from `MediaPipeline` (the shared cache at once when it is there, else `EmoteCache`
/// bytes decoded off the main thread). Replaces `AsyncImage`, which kept nothing between launches.
private struct EmoteStill: View {
    let url: URL?
    let maxPixel: Int
    var fill: Bool = false
    @State private var still: ImageBox?
    @State private var shown: Key?

    private struct Key: Hashable {
        let url: URL
        let maxPixel: Int
    }

    private var key: Key? { url.map { Key(url: $0, maxPixel: maxPixel) } }

    var body: some View {
        Group {
            if fill {
                Color.clear
                    .overlay {
                        if let frame = current {
                            Image(decorative: frame.image, scale: 1).resizable().scaledToFill()
                        }
                    }
                    .clipped()
            } else if let frame = current {
                Image(decorative: frame.image, scale: 1).resizable().scaledToFit()
            } else {
                Color.clear
            }
        }
        .task(id: key) {
            guard let key else { still = nil; shown = nil; return }
            if shown == key, still != nil { return }
            if let cached = MediaPipeline.cachedEmoteStill(key.url, maxPixel: key.maxPixel) {
                still = cached
                shown = key
                return
            }
            let frame = await MediaPipeline.emoteStill(key.url, maxPixel: key.maxPixel)
            guard !Task.isCancelled else { return }
            still = frame
            shown = key
        }
    }

    /// The still for this url: the one this tile decoded, else one decoded before (no blank first frame on scroll back).
    private var current: ImageBox? {
        if let still, shown == key { return still }
        guard let key else { return nil }
        return MediaPipeline.cachedEmoteStill(key.url, maxPixel: key.maxPixel)
    }
}
