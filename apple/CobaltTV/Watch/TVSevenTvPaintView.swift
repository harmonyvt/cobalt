import CobaltKit
import SwiftUI

// GPU-accelerated 7TV name-paint renderer for Apple TV (`SevenTvPaintShader.metal`), with full parity to iOS
// `Cobalt/Screens/Twitch/SevenTvPaintView.swift`.
//
// Performance & architecture contract (`apple/ARCHITECTURE.md`):
// - Pure procedural paints (single or multi-layer linear/radial/repeating/plain) render in 1 `colorEffect` pass
//   plus 1 `layerEffect` pass (`sevenTvDropShadows`) for drop shadows — no `.mask` double-draw.
// - Static paints mount zero `TimelineView`, `MotionTicket`, or scroll-visibility observers.
// - Animated GPU paints isolate their 15 fps `TimelineView` to a tiny leaf gated by `MotionBudget.shader`,
//   `\.accessibilityReduceMotion`, `\.lifecycle`, and `.onScrollVisibilityChange(threshold: 0.1)`.
// - Remote `URL` image paints stay on `TVEmotePicture` (off-main `MediaPipeline` + `EmoteCache` + `MotionBudget.shared`).

@MainActor
private enum TVSevenTvUniformCache {
    private static var cache: [String: SevenTvPaintShaderUniforms] = [:]

    static func uniforms(for paint: SevenTvPaint) -> SevenTvPaintShaderUniforms {
        if let hit = cache[paint.id] { return hit }
        if cache.count >= 256 { cache.removeAll(keepingCapacity: true) }
        let built = SevenTvPaintShaderUniforms(paint: paint)
        cache[paint.id] = built
        return built
    }
}

/// Shared 7TV / Twitch username color contrast, hue-avoidance, and ShapeStyle palette for Apple TV chat.
enum TVSevenTvPalette {
    static func rgbaValues(_ rgb: UInt32?, login: String, dark: Bool = true, avoiding accentHues: [Double] = []) -> SevenTvRGBA {
        let raw = rgb ?? TwitchUsernameColorShifter.defaultTwitchColor(for: login)
        let threshold: Double = accentHues.count >= 3 ? 18 : 24
        let safeDistance: Double = accentHues.count >= 3 ? 24 : 32
        let value = accentHues.isEmpty
            ? raw
            : TwitchUsernameColorShifter.shiftedIfColliding(
                raw,
                avoiding: accentHues,
                threshold: threshold,
                safeDistance: safeDistance
            )
        var r = Double((value >> 16) & 0xFF) / 255
        var g = Double((value >> 8) & 0xFF) / 255
        var b = Double(value & 0xFF) / 255
        let luma = 0.2126 * r + 0.7152 * g + 0.0722 * b
        // Match Twitch / iOS: lift dark names so they stay legible on OLED dark surfaces.
        if dark, luma < 0.35 {
            let t = 0.45
            r += (1 - r) * t
            g += (1 - g) * t
            b += (1 - b) * t
        } else if !dark, luma > 0.75 {
            let t = 0.4
            r *= 1 - t
            g *= 1 - t
            b *= 1 - t
        }
        return SevenTvRGBA(r: Float(r), g: Float(g), b: Float(b), a: 1)
    }

    static func color(_ rgb: UInt32?, login: String, dark: Bool = true, avoiding accentHues: [Double] = []) -> Color {
        let c = rgbaValues(rgb, login: login, dark: dark, avoiding: accentHues)
        return Color(.sRGB, red: Double(c.r), green: Double(c.g), blue: Double(c.b), opacity: Double(c.a))
    }

    static func rgba(_ v: UInt32) -> Color {
        Color(
            .sRGB,
            red: Double((v >> 24) & 0xFF) / 255,
            green: Double((v >> 16) & 0xFF) / 255,
            blue: Double((v >> 8) & 0xFF) / 255,
            opacity: max(0.35, Double(v & 0xFF) / 255)
        )
    }

    static func solidFallbackColor(paint: SevenTvPaint, fallback: SevenTvRGBA) -> Color {
        let packed: UInt32? = paint.color
            ?? paint.resolvedLayers.last(where: { $0.color != nil })?.color
            ?? paint.resolvedLayers.last(where: { !$0.stops.isEmpty })?.stops.first?.rgba
            ?? paint.stops.first?.rgba
        let rgba = packed.map { SevenTvRGBA.unpack($0, minAlpha: 0.35) } ?? fallback
        return Color(.sRGB, red: Double(rgba.r), green: Double(rgba.g), blue: Double(rgba.b), opacity: Double(rgba.a))
    }

    /// A 7TV paint as a SwiftUI ShapeStyle (used for `/me` action message text; usernames use `TVSevenTvPaintedLabel`).
    static func style(for paint: SevenTvPaint) -> AnyShapeStyle? {
        let primary = paint.resolvedLayers.last(where: { $0.kind != .image }) ?? paint.resolvedLayers.last
        let kind = primary?.kind ?? paint.kind
        let angle = primary?.angle ?? paint.angle
        let shape = primary?.shape ?? paint.shape
        let rawStops = primary.map { SevenTvPaint.resolveStops($0.stops, repeats: $0.repeats) } ?? paint.resolvedStops
        let stops = rawStops.map { Gradient.Stop(color: rgba($0.rgba), location: $0.at) }
        switch kind {
        case .plain:
            guard let c = primary?.color ?? paint.color else { return nil }
            return AnyShapeStyle(rgba(c))
        case .linear:
            guard !stops.isEmpty else { return (primary?.color ?? paint.color).map { AnyShapeStyle(rgba($0)) } }
            // CSS angles: 0 points up, 90 right
            let a = angle * .pi / 180
            let dx = sin(a) / 2
            let dy = -cos(a) / 2
            return AnyShapeStyle(LinearGradient(
                stops: stops,
                startPoint: UnitPoint(x: 0.5 - dx, y: 0.5 - dy),
                endPoint: UnitPoint(x: 0.5 + dx, y: 0.5 + dy)
            ))
        case .radial:
            guard !stops.isEmpty else { return (primary?.color ?? paint.color).map { AnyShapeStyle(rgba($0)) } }
            if shape == .circle {
                return AnyShapeStyle(RadialGradient(stops: stops, center: .center, startRadius: 0, endRadius: 48))
            }
            return AnyShapeStyle(EllipticalGradient(stops: stops, center: .center, startRadiusFraction: 0, endRadiusFraction: 0.5))
        case .image:
            return (primary?.color ?? paint.color).map { AnyShapeStyle(rgba($0)) }
        }
    }
}

/// Renders a Twitch username (or any short label) with a 7TV paint powered by `SevenTvPaintShader.metal`.
struct TVSevenTvPaintedLabel: View {
    let text: String
    let font: Font
    let paint: SevenTvPaint
    let fallback: SevenTvRGBA

    @Environment(\.lifecycle) private var lifecycle

    private var uniforms: SevenTvPaintShaderUniforms {
        TVSevenTvUniformCache.uniforms(for: paint)
    }

    var body: some View {
        let power = lifecycle.power
        if !power.allowPaintShaders {
            Text(text)
                .font(font)
                .foregroundStyle(TVSevenTvPalette.solidFallbackColor(paint: paint, fallback: fallback))
        } else {
            let packed = uniforms
            if paint.hasAnimatedShader && power.allowAnimatedPaints {
                TVAnimatedSevenTvPaintLeaf(text: text, font: font, paint: paint, uniforms: packed, fallback: fallback)
            } else {
                TVStaticSevenTvPaintLeaf(text: text, font: font, paint: paint, uniforms: packed, fallback: fallback)
            }
        }
    }
}

/// Zero-overhead leaf for static procedural paints and pure URL image paints (no `TimelineView` or `MotionTicket`).
private struct TVStaticSevenTvPaintLeaf: View {
    let text: String
    let font: Font
    let paint: SevenTvPaint
    let uniforms: SevenTvPaintShaderUniforms
    let fallback: SevenTvRGBA

    @Environment(\.lifecycle) private var lifecycle

    var body: some View {
        TVSevenTvPaintCanvas(
            text: text,
            font: font,
            paint: paint,
            uniforms: uniforms,
            fallback: fallback,
            phase: 0,
            allowsImageMotion: lifecycle.isForeground && lifecycle.power.allowAnimatedEmotes
        )
    }
}

/// Budget-gated animated leaf for drifting repeating gradients, metallic shimmers, and iridescent paints.
private struct TVAnimatedSevenTvPaintLeaf: View {
    let text: String
    let font: Font
    let paint: SevenTvPaint
    let uniforms: SevenTvPaintShaderUniforms
    let fallback: SevenTvRGBA

    @Environment(\.lifecycle) private var lifecycle

    var body: some View {
        TVAnimatedSevenTvPaintContent { phase in
            TVSevenTvPaintCanvas(
                text: text,
                font: font,
                paint: paint,
                uniforms: uniforms,
                fallback: fallback,
                phase: phase,
                allowsImageMotion: lifecycle.isForeground && lifecycle.power.allowAnimatedEmotes
            )
        }
    }
}

/// Shared clock gate for animated GPU paints: pauses cleanly on Reduce Motion, Low Power Mode, backgrounding,
/// thermal/memory throttling, or when scrolled off screen.
private struct TVAnimatedSevenTvPaintContent<Content: View>: View {
    @ViewBuilder let content: (Float) -> Content

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.lifecycle) private var lifecycle

    @State private var ticket = MotionTicket()
    @State private var onScreen = false

    private var wantsSlot: Bool {
        onScreen && !reduceMotion && lifecycle.isForeground && lifecycle.power.allowAnimatedPaints
    }

    private var shouldAnimate: Bool {
        wantsSlot && ticket.granted
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 15.0, paused: !shouldAnimate)) { context in
            // Keep phase bounded in [0, 3600) so 32-bit Float never loses sub-frame precision.
            let phase: Float = shouldAnimate
                ? Float(context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 3600))
                : 0
            content(phase)
        }
        .onAppear {
            onScreen = true
            syncBudget()
        }
        .onDisappear {
            onScreen = false
            syncBudget()
        }
        .onScrollVisibilityChange(threshold: 0.1) { visible in
            guard visible != onScreen else { return }
            onScreen = visible
            syncBudget()
        }
        .onChange(of: wantsSlot) { _, _ in
            syncBudget()
        }
    }

    private func syncBudget() {
        MotionBudget.shader.want(ticket, wantsSlot)
    }
}

/// Pure render body executing the Metal fill + optional hybrid image layers + single-pass Metal drop shadows.
private struct TVSevenTvPaintCanvas: View {
    let text: String
    let font: Font
    let paint: SevenTvPaint
    let uniforms: SevenTvPaintShaderUniforms
    let fallback: SevenTvRGBA
    let phase: Float
    let allowsImageMotion: Bool

    private var underlay: SevenTvRGBA {
        paint.color.map { SevenTvRGBA.unpack($0, minAlpha: 0.35) } ?? fallback
    }

    var body: some View {
        TVSevenTvShadowWrap(uniforms: uniforms) {
            if uniforms.isPureProcedural {
                pureProceduralFill
            } else {
                hybridLayeredFill
            }
        }
    }

    /// Single-pass `colorEffect` directly over rasterized white glyphs (no `.mask` double render).
    private var pureProceduralFill: some View {
        let base = underlay
        let layerFloats = uniforms.layerFloats
        let stopFloats = uniforms.stopFloats
        let intensity = uniforms.animIntensity
        let currentPhase = phase

        return Text(text)
            .font(font)
            .foregroundStyle(.white)
            .visualEffect { content, proxy in
                content.colorEffect(
                    ShaderLibrary.sevenTvPaintFill(
                        .float2(proxy.size),
                        .float(currentPhase),
                        .float4(base.r, base.g, base.b, base.a),
                        .float(intensity),
                        .floatArray(layerFloats),
                        .floatArray(stopFloats)
                    )
                )
            }
    }

    /// Bottom-to-top compositing for URL image paints and multi-layer paints that combine gradients with images.
    private var hybridLayeredFill: some View {
        let label = Text(text).font(font)
        let baseColor = Color(
            .sRGB,
            red: Double(underlay.r),
            green: Double(underlay.g),
            blue: Double(underlay.b),
            opacity: Double(underlay.a)
        )
        let animMode = uniforms.animMode
        let animSpeed = uniforms.animSpeed
        let animIntensity = uniforms.animIntensity
        let currentPhase = phase

        return label
            .foregroundStyle(.clear)
            .overlay {
                ZStack {
                    baseColor
                    ForEach(Array(uniforms.steps.enumerated()), id: \.offset) { _, step in
                        switch step {
                        case let .procedural(layerFloats, stopFloats, _):
                            Color.white.visualEffect { content, proxy in
                                content.colorEffect(
                                    ShaderLibrary.sevenTvPaintFill(
                                        .float2(proxy.size),
                                        .float(currentPhase),
                                        .float4(0, 0, 0, 0),
                                        .float(animIntensity),
                                        .floatArray(layerFloats),
                                        .floatArray(stopFloats)
                                    )
                                )
                            }
                        case let .image(url, _, opacity, animated):
                            TVEmotePicture(
                                url: url,
                                animated: animated && allowsImageMotion,
                                height: 48,
                                fill: true
                            )
                            .visualEffect { content, proxy in
                                content.colorEffect(
                                    ShaderLibrary.sevenTvImagePaintOverlay(
                                        .float2(proxy.size),
                                        .float(currentPhase),
                                        .float(animMode),
                                        .float(animSpeed),
                                        .float(animIntensity),
                                        .float(Float(opacity))
                                    ),
                                    isEnabled: opacity < 0.999 || (animMode >= 1.5 && currentPhase > 0)
                                )
                            }
                        }
                    }
                }
                .clipped()
            }
            .mask { label }
    }
}

/// Applies up to 10 crisp or glowing 7TV shadows in one GPU `layerEffect` pass while keeping the text's layout bounds
/// completely unchanged (symmetric positive/negative padding lets shadows bleed past tight glyph boxes unclipped).
private struct TVSevenTvShadowWrap<Content: View>: View {
    let uniforms: SevenTvPaintShaderUniforms
    @ViewBuilder let content: () -> Content
    @Environment(\.lifecycle) private var lifecycle

    var body: some View {
        if uniforms.hasShadows && lifecycle.power.allowPaintShadows {
            let padX = CGFloat(uniforms.shadowPadX)
            let padY = CGFloat(uniforms.shadowPadY)
            let shadowFloats = uniforms.shadowFloats
            content()
                .padding(.horizontal, padX)
                .padding(.vertical, padY)
                .layerEffect(
                    ShaderLibrary.sevenTvDropShadows(.floatArray(shadowFloats)),
                    maxSampleOffset: CGSize(width: padX, height: padY)
                )
                .padding(.horizontal, -padX)
                .padding(.vertical, -padY)
        } else {
            content()
        }
    }
}
