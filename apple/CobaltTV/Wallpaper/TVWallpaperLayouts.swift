import CobaltKit
import CoreGraphics
import Foundation
import SwiftUI

// 11 curated Apple TV 4K wallpaper layouts & transitions inspired by Apple TV Aerial/Photos screensavers
// and Capystore's gallery showcase. `.scatter` continues to render via `StageAmbientEngine` in
// `TVWallpaperScreen.swift`; all other 11 styles render here using `TVRemoteImage`, `TVRemoteVideoStill`,
// and `TVAmbientVideoLayerView` with strict hardware video decoder caps (<= 4 AVPlayers multi-tile, 1 hero).

struct TVWallpaperLayoutStage: View {
    let wallpaper: TVWallpaperModel
    let paused: Bool

    @Environment(\.lifecycle) private var lifecycle
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var effectivePaused: Bool {
        paused || !lifecycle.isForeground
    }

    var body: some View {
        let items = wallpaper.poolItems
        let cadence = max(3, wallpaper.tileSeconds)
        let soundOn = wallpaper.spotlightSoundEnabled
        let seed = wallpaper.slideSeed
        let step = wallpaper.slideStep
        let onVideoError: (String, String, Int) -> Void = { source, domain, code in
            wallpaper.reportVideoError(role: wallpaper.layoutStyle.rawValue, source: source, domain: domain, code: code)
        }

        ZStack {
            Color.black.ignoresSafeArea()

            if !items.isEmpty {
                switch wallpaper.layoutStyle {
                case .scatter:
                    EmptyView()
                case .kenBurns:
                    KenBurnsCinemaLayout(
                        items: items,
                        cadenceSeconds: cadence,
                        paused: effectivePaused,
                        reduceMotion: reduceMotion,
                        soundEnabled: soundOn,
                        seed: seed,
                        step: step,
                        onVideoError: onVideoError
                    )
                case .origami:
                    OrigamiMosaicLayout(
                        items: items,
                        cadenceSeconds: cadence,
                        paused: effectivePaused,
                        reduceMotion: reduceMotion,
                        seed: seed,
                        step: step,
                        onVideoError: onVideoError
                    )
                case .slidingPanels:
                    SlidingPanelsLayout(
                        items: items,
                        cadenceSeconds: cadence,
                        paused: effectivePaused,
                        reduceMotion: reduceMotion,
                        seed: seed,
                        step: step,
                        onVideoError: onVideoError
                    )
                case .floatingReflections:
                    FloatingReflectionsLayout(
                        items: items,
                        cadenceSeconds: cadence,
                        paused: effectivePaused,
                        reduceMotion: reduceMotion,
                        seed: seed,
                        step: step,
                        onVideoError: onVideoError
                    )
                case .polaroid:
                    PolaroidTabletopLayout(
                        items: items,
                        cadenceSeconds: cadence,
                        paused: effectivePaused,
                        reduceMotion: reduceMotion,
                        seed: seed,
                        step: step,
                        onVideoError: onVideoError
                    )
                case .bento:
                    BentoShowcaseLayout(
                        items: items,
                        cadenceSeconds: cadence,
                        paused: effectivePaused,
                        soundEnabled: soundOn,
                        seed: seed,
                        step: step,
                        onVideoError: onVideoError
                    )
                case .filmstrip:
                    FilmstripRibbonsLayout(
                        items: items,
                        cadenceSeconds: cadence,
                        paused: effectivePaused,
                        reduceMotion: reduceMotion,
                        seed: seed,
                        step: step,
                        onVideoError: onVideoError
                    )
                case .spotlightHero:
                    SpotlightHeroLayout(
                        items: items,
                        cadenceSeconds: cadence,
                        paused: effectivePaused,
                        soundEnabled: soundOn,
                        seed: seed,
                        step: step,
                        onVideoError: onVideoError
                    )
                case .duoSplit:
                    DuoSplitLayout(
                        items: items,
                        cadenceSeconds: cadence,
                        paused: effectivePaused,
                        soundEnabled: soundOn,
                        seed: seed,
                        step: step,
                        onVideoError: onVideoError
                    )
                case .quadWall:
                    QuadWallLayout(
                        items: items,
                        cadenceSeconds: cadence,
                        paused: effectivePaused,
                        seed: seed,
                        step: step,
                        onVideoError: onVideoError
                    )
                case .masonryWall:
                    MasonryWallLayout(
                        items: items,
                        cadenceSeconds: cadence,
                        paused: effectivePaused,
                        reduceMotion: reduceMotion,
                        seed: seed,
                        step: step,
                        onVideoError: onVideoError
                    )
                }
            }
        }
        .ignoresSafeArea()
    }
}

// MARK: - Shared Helpers

private struct TVWallpaperDriftClock {
    private var accumulated: Double = 0
    private var resumedAt: Date?

    init(paused: Bool) {
        self.resumedAt = paused ? nil : Date()
    }

    mutating func sync(paused: Bool, now: Date = Date()) {
        if paused {
            if let start = resumedAt {
                accumulated += max(0, now.timeIntervalSince(start))
                resumedAt = nil
            }
        } else if resumedAt == nil {
            resumedAt = now
        }
    }

    mutating func reset(paused: Bool, now: Date = Date()) {
        accumulated = 0
        resumedAt = paused ? nil : now
    }

    func elapsed(at now: Date) -> Double {
        if let start = resumedAt {
            return accumulated + max(0, now.timeIntervalSince(start))
        }
        return accumulated
    }
}

private enum TVWallpaperDeck {
    static func item(in items: [StageItem], index: Int, seed: Int) -> StageItem? {
        guard !items.isEmpty else { return nil }
        let count = items.count
        let offset = seed == 0 ? index : (index &+ mix(seed, 0x9E37_79B9))
        let wrapped = ((offset % count) + count) % count
        return items[wrapped]
    }

    static func slotItem(in items: [StageItem], slot: Int, generation: Int, seed: Int) -> StageItem? {
        guard !items.isEmpty else { return nil }
        let count = items.count
        if count == 1 { return items[0] }
        let stride = max(1, (count > 7 ? 7 : 1))
        let raw = slot &+ generation &* stride &+ (seed == 0 ? 0 : mix(seed &+ slot, 0x517C_C1B7))
        let wrapped = ((raw % count) + count) % count
        return items[wrapped]
    }

    static func aspectRatio(for item: StageItem, clamped range: ClosedRange<CGFloat> = 0.65...1.85) -> CGFloat {
        guard let w = item.width, let h = item.height, w > 0, h > 0 else { return 16.0 / 9.0 }
        let raw = CGFloat(w) / CGFloat(h)
        return min(max(raw, range.lowerBound), range.upperBound)
    }

    static func mix(_ a: Int, _ b: Int) -> Int {
        var x = UInt64(bitPattern: Int64(a ^ b))
        x = (x ^ (x >> 30)) &* 0xBF58_476D_1CE4_E5B9
        x = (x ^ (x >> 27)) &* 0x94D0_49BB_1331_11EB
        x = x ^ (x >> 31)
        return Int(truncatingIfNeeded: x & 0x7FFF_FFFF)
    }
}

/// Reusable media surface for all 11 curated layouts: supports still images, animated WebP/GIFs,
/// and hardware-capped looping videos with seamless poster backing and zero black flashes.
private struct TVWallpaperMediaSurface: View, Equatable {
    let item: StageItem
    let playVideo: Bool
    let muted: Bool
    let paused: Bool
    var maxPixel: Int = 960
    var contentMode: ContentMode = .fill
    var onVideoError: (String, String, Int) -> Void

    @State private var videoFailed = false

    nonisolated static func == (lhs: TVWallpaperMediaSurface, rhs: TVWallpaperMediaSurface) -> Bool {
        lhs.item == rhs.item
            && lhs.playVideo == rhs.playVideo
            && lhs.muted == rhs.muted
            && lhs.paused == rhs.paused
            && lhs.maxPixel == rhs.maxPixel
            && lhs.contentMode == rhs.contentMode
    }

    private var posterURL: URL? {
        item.posterURL ?? item.thumbURL
    }

    var body: some View {
        ZStack {
            Color(tvHex: 0x0A0A0D)

            if item.kind == .video && playVideo && !videoFailed, let url = item.url {
                if let poster = posterURL {
                    TVRemoteImage(
                        url: poster,
                        maxPixel: maxPixel,
                        contentMode: contentMode,
                        animateIfSupported: false,
                        paused: paused,
                        showPlaceholder: false
                    )
                } else {
                    TVRemoteVideoStill(
                        url: url,
                        maxPixel: min(maxPixel, 720),
                        contentMode: contentMode
                    )
                }
                TVAmbientVideoLayerView(
                    url: url,
                    muted: muted,
                    paused: paused,
                    onReady: {},
                    onNaturalSize: { _ in },
                    onEnded: {},
                    onFailed: { videoFailed = true },
                    onVideoError: onVideoError
                )
            } else if item.kind == .video {
                if let poster = posterURL {
                    TVRemoteImage(
                        url: poster,
                        maxPixel: maxPixel,
                        contentMode: contentMode,
                        animateIfSupported: false,
                        paused: paused,
                        showPlaceholder: false
                    )
                } else if let videoURL = item.url {
                    TVRemoteVideoStill(
                        url: videoURL,
                        maxPixel: min(maxPixel, 720),
                        contentMode: contentMode
                    )
                }
            } else if let imageURL = item.url ?? posterURL {
                TVRemoteImage(
                    url: imageURL,
                    maxPixel: maxPixel,
                    contentMode: contentMode,
                    animateIfSupported: true,
                    paused: paused,
                    showPlaceholder: false
                )
            }
        }
        .clipped()
        .onChange(of: item.id) { _, _ in
            videoFailed = false
        }
    }
}

private struct TVWallpaperAmbientBackdrop: View {
    let item: StageItem
    var opacity: Double = 0.45

    private var backdropURL: URL? {
        item.posterURL ?? item.thumbURL ?? (item.kind == .image ? item.url : nil)
    }

    var body: some View {
        ZStack {
            LinearGradient(
                colors: [Color(tvHex: 0x0D111A), Color.black],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            if let url = backdropURL {
                TVRemoteImage(
                    url: url,
                    maxPixel: 420,
                    contentMode: .fill,
                    animateIfSupported: false,
                    paused: true,
                    showPlaceholder: false
                )
                .blur(radius: 68)
                .scaleEffect(1.22)
                .opacity(opacity)
            }
            Color.black.opacity(0.32)
        }
        .clipped()
    }
}

// MARK: - 1. Ken Burns Cinema

private struct KenBurnsCinemaLayout: View {
    let items: [StageItem]
    let cadenceSeconds: Int
    let paused: Bool
    let reduceMotion: Bool
    let soundEnabled: Bool
    let seed: Int
    let step: Int
    let onVideoError: (String, String, Int) -> Void

    @State private var index = 0
    @State private var clock = TVWallpaperDriftClock(paused: false)

    private var activeIndex: Int {
        index + step
    }

    private var currentItem: StageItem? {
        TVWallpaperDeck.item(in: items, index: activeIndex, seed: seed)
    }

    private var slideDuration: Double {
        Double(max(5, cadenceSeconds))
    }

    var body: some View {
        GeometryReader { geo in
            if let item = currentItem {
                let slideKey = "\(item.id)-\(activeIndex)-\(seed)"
                let dirX: CGFloat = (activeIndex % 2 == 0) ? 1 : -1
                let dirY: CGFloat = (activeIndex % 3 == 0) ? -1 : 1
                let zoomIn = activeIndex % 2 == 0

                ZStack {
                    TVWallpaperAmbientBackdrop(item: item, opacity: 0.48)
                        .frame(width: geo.size.width, height: geo.size.height)
                        .id("bg-\(slideKey)")
                        .transition(.opacity)

                    TimelineView(.animation(minimumInterval: 1.0 / 60.0, paused: paused || reduceMotion)) { timeline in
                        let progress = reduceMotion ? 0.5 : min(1.0, clock.elapsed(at: timeline.date) / slideDuration)
                        let scale: CGFloat = zoomIn
                            ? (1.02 + 0.11 * CGFloat(progress))
                            : (1.13 - 0.11 * CGFloat(progress))
                        let offsetX = dirX * (CGFloat(progress) - 0.5) * 44
                        let offsetY = dirY * (CGFloat(progress) - 0.5) * 24

                        TVWallpaperMediaSurface(
                            item: item,
                            playVideo: true,
                            muted: !soundEnabled,
                            paused: paused,
                            maxPixel: 1920,
                            contentMode: .fill,
                            onVideoError: onVideoError
                        )
                        .equatable()
                        .frame(width: geo.size.width, height: geo.size.height)
                        .scaleEffect(scale)
                        .offset(x: offsetX, y: offsetY)
                    }
                    .id(slideKey)
                    .transition(.opacity)

                    // Subtle bottom cinema vignette + minimal caption
                    VStack {
                        Spacer()
                        HStack {
                            if !item.title.isEmpty {
                                Text(item.title)
                                    .font(TVFont.mono(20, weight: .medium))
                                    .foregroundStyle(TVColor.text.opacity(0.86))
                                    .lineLimit(1)
                                    .padding(.horizontal, 20)
                                    .padding(.vertical, 10)
                                    .background(.black.opacity(0.45), in: Capsule())
                            }
                            Spacer()
                        }
                        .padding(.horizontal, 56)
                        .padding(.bottom, 44)
                    }
                    .allowsHitTesting(false)
                }
                .animation(.easeInOut(duration: 1.2), value: slideKey)
            }
        }
        .onAppear {
            clock.reset(paused: paused)
        }
        .onChange(of: paused) { _, next in
            clock.sync(paused: next)
        }
        .onChange(of: activeIndex) { _, _ in
            clock.reset(paused: paused)
        }
        .onChange(of: seed) { _, _ in
            index = 0
            clock.reset(paused: paused)
        }
        .task(id: "\(paused)-\(cadenceSeconds)-\(seed)-\(items.count)") {
            guard !paused, items.count > 1 else { return }
            let interval = max(4, cadenceSeconds)
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(interval))
                guard !Task.isCancelled else { return }
                index += 1
            }
        }
    }
}

// MARK: - 2. Origami Mosaic

private struct OrigamiMosaicLayout: View {
    let items: [StageItem]
    let cadenceSeconds: Int
    let paused: Bool
    let reduceMotion: Bool
    let seed: Int
    let step: Int
    let onVideoError: (String, String, Int) -> Void

    private static let cols = 3
    private static let rows = 2
    private static let cellCount = cols * rows
    // Cap live video decoders to 2 diagonal cells so Origami stays locked at 60fps during 3D flips.
    private static let videoSlots: Set<Int> = [0, 4]

    @State private var cellGenerations: [Int] = Array(repeating: 0, count: cellCount)
    @State private var cursor = 0

    var body: some View {
        GeometryReader { geo in
            let seam: CGFloat = 3
            let cellW = (geo.size.width - seam * CGFloat(Self.cols - 1)) / CGFloat(Self.cols)
            let cellH = (geo.size.height - seam * CGFloat(Self.rows - 1)) / CGFloat(Self.rows)

            VStack(spacing: seam) {
                ForEach(0..<Self.rows, id: \.self) { r in
                    HStack(spacing: seam) {
                        ForEach(0..<Self.cols, id: \.self) { c in
                            let slot = r * Self.cols + c
                            let gen = cellGenerations[slot]
                            if let item = TVWallpaperDeck.slotItem(in: items, slot: slot, generation: gen, seed: seed) {
                                OrigamiCellView(
                                    item: item,
                                    generation: gen,
                                    horizontalFold: (slot + gen) % 2 == 0,
                                    playVideo: Self.videoSlots.contains(slot),
                                    paused: paused,
                                    reduceMotion: reduceMotion,
                                    onVideoError: onVideoError
                                )
                                .frame(width: cellW, height: cellH)
                            }
                        }
                    }
                }
            }
            .background(Color.black)
        }
        .onChange(of: seed) { _, _ in
            cellGenerations = Array(repeating: 0, count: Self.cellCount)
            cursor = 0
        }
        .onChange(of: step) { _, _ in
            flipNextCell()
        }
        .task(id: "\(paused)-\(cadenceSeconds)-\(seed)-\(items.count)") {
            guard !paused, items.count > 1 else { return }
            let interval = max(2, cadenceSeconds / 2)
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(interval))
                guard !Task.isCancelled else { return }
                flipNextCell()
            }
        }
    }

    private func flipNextCell() {
        let order = [0, 4, 2, 3, 1, 5]
        let slot = order[cursor % order.count]
        cursor += 1
        withAnimation(.easeInOut(duration: 0.72)) {
            cellGenerations[slot] += 1
        }
    }
}

private struct OrigamiFlipModifier: ViewModifier {
    let angle: Double
    let horizontal: Bool
    let opacity: Double

    func body(content: Content) -> some View {
        content
            .opacity(opacity)
            .rotation3DEffect(
                .degrees(angle),
                axis: horizontal ? (x: 0, y: 1, z: 0) : (x: 1, y: 0, z: 0),
                perspective: 0.45
            )
    }
}

private struct OrigamiCellView: View {
    let item: StageItem
    let generation: Int
    let horizontalFold: Bool
    let playVideo: Bool
    let paused: Bool
    let reduceMotion: Bool
    let onVideoError: (String, String, Int) -> Void

    private var flipTransition: AnyTransition {
        if reduceMotion { return .opacity }
        return .asymmetric(
            insertion: .modifier(
                active: OrigamiFlipModifier(angle: -78, horizontal: horizontalFold, opacity: 0),
                identity: OrigamiFlipModifier(angle: 0, horizontal: horizontalFold, opacity: 1)
            ),
            removal: .modifier(
                active: OrigamiFlipModifier(angle: 78, horizontal: horizontalFold, opacity: 0),
                identity: OrigamiFlipModifier(angle: 0, horizontal: horizontalFold, opacity: 1)
            )
        )
    }

    var body: some View {
        let key = "\(item.id)-\(generation)"
        ZStack {
            TVWallpaperMediaSurface(
                item: item,
                playVideo: playVideo,
                muted: true,
                paused: paused,
                maxPixel: 840,
                contentMode: .fill,
                onVideoError: onVideoError
            )
            .equatable()
            .id(key)
            .transition(flipTransition)
        }
        .clipped()
        .animation(.easeInOut(duration: 0.72), value: key)
    }
}

// MARK: - 3. Sliding Panels

private struct SlidingPanelsLayout: View {
    let items: [StageItem]
    let cadenceSeconds: Int
    let paused: Bool
    let reduceMotion: Bool
    let seed: Int
    let step: Int
    let onVideoError: (String, String, Int) -> Void

    private static let columnCount = 4
    private static let speeds: [CGFloat] = [22, -28, 25, -20]

    @State private var clock = TVWallpaperDriftClock(paused: false)

    private var speedScale: CGFloat {
        CGFloat(10.0 / Double(max(4, cadenceSeconds)))
    }

    var body: some View {
        GeometryReader { geo in
            let gap: CGFloat = 5
            let colW = (geo.size.width - gap * CGFloat(Self.columnCount - 1)) / CGFloat(Self.columnCount)
            let tileH = max(320, geo.size.height * 0.46)
            let unit = tileH + gap
            let visibleSlots = Int(ceil(geo.size.height / unit)) + 2

            TimelineView(.animation(minimumInterval: 1.0 / 60.0, paused: paused || reduceMotion)) { timeline in
                let elapsed = CGFloat(clock.elapsed(at: timeline.date))

                HStack(spacing: gap) {
                    ForEach(0..<Self.columnCount, id: \.self) { col in
                        let velocity = Self.speeds[col] * speedScale
                        let travel = reduceMotion ? 0 : (elapsed * velocity)
                        let baseIndex = Int(floor(travel / unit))
                        let fractional = travel - CGFloat(baseIndex) * unit

                        ZStack(alignment: .top) {
                            Color.black
                            ForEach(-1..<(visibleSlots + 1), id: \.self) { slotOffset in
                                let virtualIdx = baseIndex + slotOffset + step
                                let yPos = CGFloat(slotOffset) * unit - fractional
                                if let item = TVWallpaperDeck.slotItem(
                                    in: items,
                                    slot: col * 31 + virtualIdx,
                                    generation: col,
                                    seed: seed
                                ) {
                                    TVWallpaperMediaSurface(
                                        item: item,
                                        playVideo: col < 3 && slotOffset == 1,
                                        muted: true,
                                        paused: paused,
                                        maxPixel: 680,
                                        contentMode: .fill,
                                        onVideoError: onVideoError
                                    )
                                    .equatable()
                                    .frame(width: colW, height: tileH)
                                    .offset(y: yPos)
                                }
                            }
                        }
                        .frame(width: colW, height: geo.size.height, alignment: .top)
                        .clipped()
                    }
                }
            }
        }
        .onAppear {
            clock.sync(paused: paused)
        }
        .onChange(of: paused) { _, next in
            clock.sync(paused: next)
        }
        .onChange(of: seed) { _, _ in
            clock.reset(paused: paused)
        }
    }
}

// MARK: - 4. Floating Cards (Floating Reflections)

private struct FloatingReflectionsLayout: View {
    let items: [StageItem]
    let cadenceSeconds: Int
    let paused: Bool
    let reduceMotion: Bool
    let seed: Int
    let step: Int
    let onVideoError: (String, String, Int) -> Void

    private struct CardSpec {
        let xFraction: CGFloat
        let width: CGFloat
        let height: CGFloat
        let speed: CGFloat
        let phaseOffset: CGFloat
        let tiltDegrees: Double
        let depthScale: CGFloat
        let opacity: Double
        let zIndex: Double
        let allowsVideo: Bool
    }

    private static let specs: [CardSpec] = [
        CardSpec(xFraction: 0.11, width: 390, height: 260, speed: 24, phaseOffset: 0.05, tiltDegrees: -5.5, depthScale: 0.84, opacity: 0.72, zIndex: 1, allowsVideo: false),
        CardSpec(xFraction: 0.34, width: 420, height: 280, speed: 28, phaseOffset: 0.42, tiltDegrees: 4.0, depthScale: 0.88, opacity: 0.76, zIndex: 2, allowsVideo: false),
        CardSpec(xFraction: 0.62, width: 380, height: 270, speed: 22, phaseOffset: 0.74, tiltDegrees: -4.2, depthScale: 0.82, opacity: 0.70, zIndex: 1, allowsVideo: false),
        CardSpec(xFraction: 0.86, width: 410, height: 260, speed: 26, phaseOffset: 0.22, tiltDegrees: 6.2, depthScale: 0.86, opacity: 0.74, zIndex: 2, allowsVideo: false),
        CardSpec(xFraction: 0.22, width: 480, height: 310, speed: 36, phaseOffset: 0.64, tiltDegrees: 3.4, depthScale: 0.96, opacity: 0.92, zIndex: 4, allowsVideo: true),
        CardSpec(xFraction: 0.50, width: 520, height: 330, speed: 42, phaseOffset: 0.14, tiltDegrees: -2.8, depthScale: 1.04, opacity: 1.0, zIndex: 6, allowsVideo: true),
        CardSpec(xFraction: 0.77, width: 490, height: 310, speed: 38, phaseOffset: 0.85, tiltDegrees: -4.8, depthScale: 0.98, opacity: 0.94, zIndex: 5, allowsVideo: true),
        CardSpec(xFraction: 0.40, width: 440, height: 290, speed: 32, phaseOffset: 0.93, tiltDegrees: 5.0, depthScale: 0.92, opacity: 0.86, zIndex: 3, allowsVideo: false),
        CardSpec(xFraction: 0.68, width: 450, height: 295, speed: 34, phaseOffset: 0.35, tiltDegrees: -3.2, depthScale: 0.93, opacity: 0.88, zIndex: 3, allowsVideo: false),
    ]

    @State private var clock = TVWallpaperDriftClock(paused: false)

    private var speedScale: CGFloat {
        CGFloat(10.0 / Double(max(4, cadenceSeconds)))
    }

    var body: some View {
        GeometryReader { geo in
            ZStack {
                RadialGradient(
                    colors: [Color(tvHex: 0x111724), Color(tvHex: 0x050608), Color.black],
                    center: .center,
                    startRadius: 80,
                    endRadius: max(geo.size.width, geo.size.height) * 0.75
                )

                TimelineView(.animation(minimumInterval: 1.0 / 60.0, paused: paused || reduceMotion)) { timeline in
                    let elapsed = CGFloat(clock.elapsed(at: timeline.date))

                    ZStack {
                        ForEach(Array(Self.specs.enumerated()), id: \.offset) { idx, spec in
                            let travelHeight = geo.size.height + spec.height + 240
                            let rawTravel = (reduceMotion ? 0 : elapsed * spec.speed * speedScale) + spec.phaseOffset * travelHeight
                            let cycle = Int(floor(rawTravel / travelHeight))
                            let progress = (rawTravel - CGFloat(cycle) * travelHeight) / travelHeight
                            let yPos = (geo.size.height + spec.height * 0.6) - progress * travelHeight
                            let xPos = geo.size.width * spec.xFraction

                            if let item = TVWallpaperDeck.slotItem(
                                in: items,
                                slot: idx,
                                generation: cycle + step,
                                seed: seed
                            ) {
                                TVWallpaperMediaSurface(
                                    item: item,
                                    playVideo: spec.allowsVideo,
                                    muted: true,
                                    paused: paused,
                                    maxPixel: 760,
                                    contentMode: .fill,
                                    onVideoError: onVideoError
                                )
                                .equatable()
                                .frame(width: spec.width, height: spec.height)
                                .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                                        .strokeBorder(Color.white.opacity(0.16), lineWidth: 1.5)
                                )
                                .shadow(color: .black.opacity(0.68), radius: 28, x: 0, y: 18)
                                .scaleEffect(spec.depthScale)
                                .rotationEffect(.degrees(spec.tiltDegrees))
                                .opacity(spec.opacity)
                                .position(x: xPos, y: yPos)
                                .zIndex(spec.zIndex)
                            }
                        }
                    }
                }
            }
        }
        .onAppear {
            clock.sync(paused: paused)
        }
        .onChange(of: paused) { _, next in
            clock.sync(paused: next)
        }
        .onChange(of: seed) { _, _ in
            clock.reset(paused: paused)
        }
    }
}

// MARK: - 5. Polaroid Tabletop

private struct PolaroidTabletopLayout: View {
    let items: [StageItem]
    let cadenceSeconds: Int
    let paused: Bool
    let reduceMotion: Bool
    let seed: Int
    let step: Int
    let onVideoError: (String, String, Int) -> Void

    private struct LandedPrint: Identifiable, Equatable {
        let id: Int
        let item: StageItem
        let xFraction: CGFloat
        let yFraction: CGFloat
        let angle: Double
    }

    private static let maxVisible = 7
    private static let anchorSpots: [(x: CGFloat, y: CGFloat, angle: Double)] = [
        (0.24, 0.34, -8.5),
        (0.54, 0.44, 5.2),
        (0.76, 0.36, -4.4),
        (0.32, 0.66, 7.6),
        (0.66, 0.68, -6.8),
        (0.46, 0.30, 3.8),
        (0.50, 0.56, -2.5),
        (0.22, 0.54, 9.2),
        (0.78, 0.58, -9.0),
    ]

    @State private var prints: [LandedPrint] = []
    @State private var nextSerial = 0

    var body: some View {
        GeometryReader { geo in
            ZStack {
                LinearGradient(
                    colors: [Color(tvHex: 0x161920), Color(tvHex: 0x0A0B0F)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )

                ForEach(Array(prints.enumerated()), id: \.element.id) { idx, print in
                    let isRecent = idx >= prints.count - 2
                    let photoWidth: CGFloat = min(500, geo.size.width * 0.27)
                    let photoHeight: CGFloat = photoWidth * 0.82

                    VStack(alignment: .leading, spacing: 0) {
                        TVWallpaperMediaSurface(
                            item: print.item,
                            playVideo: isRecent,
                            muted: true,
                            paused: paused,
                            maxPixel: 760,
                            contentMode: .fill,
                            onVideoError: onVideoError
                        )
                        .equatable()
                        .frame(width: photoWidth, height: photoHeight)
                        .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))

                        HStack {
                            Text(print.item.title.isEmpty ? "Capystore" : print.item.title)
                                .font(TVFont.mono(17, weight: .medium))
                                .foregroundStyle(Color(tvHex: 0x1E1F24))
                                .lineLimit(1)
                            Spacer(minLength: 0)
                        }
                        .frame(height: 46)
                        .padding(.top, 8)
                    }
                    .padding(.top, 16)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 10)
                    .frame(width: photoWidth + 32)
                    .background(Color(tvHex: 0xF3F1EA), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .shadow(color: .black.opacity(0.62), radius: 28, x: 0, y: 16)
                    .rotationEffect(.degrees(print.angle))
                    .position(x: geo.size.width * print.xFraction, y: geo.size.height * print.yFraction)
                    .zIndex(Double(print.id))
                    .transition(
                        reduceMotion
                            ? .opacity
                            : .asymmetric(
                                insertion: .scale(scale: 1.18).combined(with: .opacity),
                                removal: .opacity
                            )
                    )
                }
            }
            .animation(.spring(response: 0.72, dampingFraction: 0.82), value: prints.map(\.id))
        }
        .onAppear {
            seedTabletop()
        }
        .onChange(of: seed) { _, _ in
            seedTabletop()
        }
        .onChange(of: step) { _, _ in
            dropNextPrint()
        }
        .task(id: "\(paused)-\(cadenceSeconds)-\(seed)-\(items.count)") {
            guard !paused, !items.isEmpty else { return }
            let interval = max(3, cadenceSeconds / 2)
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(interval))
                guard !Task.isCancelled else { return }
                dropNextPrint()
            }
        }
    }

    private func seedTabletop() {
        prints = []
        nextSerial = 0
        let initialCount = min(4, max(1, items.count))
        for _ in 0..<initialCount {
            dropNextPrint()
        }
    }

    private func dropNextPrint() {
        guard let item = TVWallpaperDeck.item(in: items, index: nextSerial, seed: seed) else { return }
        let spot = Self.anchorSpots[nextSerial % Self.anchorSpots.count]
        let jitterX = CGFloat((TVWallpaperDeck.mix(nextSerial, seed + 17) % 100) - 50) / 1400.0
        let jitterY = CGFloat((TVWallpaperDeck.mix(nextSerial, seed + 53) % 100) - 50) / 1400.0
        let entry = LandedPrint(
            id: nextSerial,
            item: item,
            xFraction: min(max(spot.x + jitterX, 0.18), 0.82),
            yFraction: min(max(spot.y + jitterY, 0.26), 0.74),
            angle: spot.angle
        )
        nextSerial += 1
        prints.append(entry)
        if prints.count > Self.maxVisible {
            prints.removeFirst(prints.count - Self.maxVisible)
        }
    }
}

// MARK: - 6. Bento Showcase

private struct BentoShowcaseLayout: View {
    let items: [StageItem]
    let cadenceSeconds: Int
    let paused: Bool
    let soundEnabled: Bool
    let seed: Int
    let step: Int
    let onVideoError: (String, String, Int) -> Void

    @State private var slotGenerations = [0, 0, 0, 0, 0]
    @State private var tick = 0

    var body: some View {
        GeometryReader { geo in
            let outer: CGFloat = 28
            let gap: CGFloat = 18
            let availW = geo.size.width - outer * 2 - gap
            let heroW = availW * 0.58
            let rightW = availW - heroW
            let fullH = geo.size.height - outer * 2
            let subW = (rightW - gap) / 2
            let subH = (fullH - gap) / 2

            HStack(spacing: gap) {
                // Hero cell (slot 0)
                if let hero = TVWallpaperDeck.slotItem(in: items, slot: 0, generation: slotGenerations[0], seed: seed) {
                    bentoCell(
                        item: hero,
                        generation: slotGenerations[0],
                        playVideo: true,
                        muted: !soundEnabled,
                        maxPixel: 1280,
                        showCaption: true
                    )
                    .frame(width: heroW, height: fullH)
                }

                // 2x2 companion grid (slots 1..4)
                VStack(spacing: gap) {
                    HStack(spacing: gap) {
                        if let item1 = TVWallpaperDeck.slotItem(in: items, slot: 1, generation: slotGenerations[1], seed: seed) {
                            bentoCell(item: item1, generation: slotGenerations[1], playVideo: true, muted: true, maxPixel: 640, showCaption: false)
                                .frame(width: subW, height: subH)
                        }
                        if let item2 = TVWallpaperDeck.slotItem(in: items, slot: 2, generation: slotGenerations[2], seed: seed) {
                            bentoCell(item: item2, generation: slotGenerations[2], playVideo: false, muted: true, maxPixel: 640, showCaption: false)
                                .frame(width: subW, height: subH)
                        }
                    }
                    HStack(spacing: gap) {
                        if let item3 = TVWallpaperDeck.slotItem(in: items, slot: 3, generation: slotGenerations[3], seed: seed) {
                            bentoCell(item: item3, generation: slotGenerations[3], playVideo: false, muted: true, maxPixel: 640, showCaption: false)
                                .frame(width: subW, height: subH)
                        }
                        if let item4 = TVWallpaperDeck.slotItem(in: items, slot: 4, generation: slotGenerations[4], seed: seed) {
                            bentoCell(item: item4, generation: slotGenerations[4], playVideo: true, muted: true, maxPixel: 640, showCaption: false)
                                .frame(width: subW, height: subH)
                        }
                    }
                }
            }
            .padding(outer)
            .background(Color(tvHex: 0x050608))
        }
        .onChange(of: seed) { _, _ in
            slotGenerations = [0, 0, 0, 0, 0]
            tick = 0
        }
        .onChange(of: step) { _, _ in
            advanceNextCell()
        }
        .task(id: "\(paused)-\(cadenceSeconds)-\(seed)-\(items.count)") {
            guard !paused, items.count > 1 else { return }
            let interval = max(3, cadenceSeconds / 2)
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(interval))
                guard !Task.isCancelled else { return }
                advanceNextCell()
            }
        }
    }

    private func advanceNextCell() {
        let sequence = [1, 4, 0, 2, 3, 0]
        let slot = sequence[tick % sequence.count]
        tick += 1
        withAnimation(.easeInOut(duration: 0.8)) {
            slotGenerations[slot] += 1
        }
    }

    private func bentoCell(
        item: StageItem,
        generation: Int,
        playVideo: Bool,
        muted: Bool,
        maxPixel: Int,
        showCaption: Bool
    ) -> some View {
        let key = "\(item.id)-\(generation)"
        return ZStack(alignment: .bottomLeading) {
            TVWallpaperMediaSurface(
                item: item,
                playVideo: playVideo,
                muted: muted,
                paused: paused,
                maxPixel: maxPixel,
                contentMode: .fill,
                onVideoError: onVideoError
            )
            .equatable()
            .id(key)
            .transition(.opacity)

            if showCaption, !item.title.isEmpty {
                Text(item.title)
                    .font(TVFont.mono(19, weight: .medium))
                    .foregroundStyle(TVColor.text)
                    .lineLimit(1)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 9)
                    .background(.ultraThinMaterial, in: Capsule())
                    .padding(22)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .strokeBorder(Color.white.opacity(0.14), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.45), radius: 18, x: 0, y: 10)
        .animation(.easeInOut(duration: 0.8), value: key)
    }
}

// MARK: - 7. Filmstrip Ribbons

private struct FilmstripRibbonsLayout: View {
    let items: [StageItem]
    let cadenceSeconds: Int
    let paused: Bool
    let reduceMotion: Bool
    let seed: Int
    let step: Int
    let onVideoError: (String, String, Int) -> Void

    private static let rowCount = 3
    private static let rowSpeeds: [CGFloat] = [52, -66, 46]

    @State private var clock = TVWallpaperDriftClock(paused: false)

    private var speedScale: CGFloat {
        CGFloat(10.0 / Double(max(4, cadenceSeconds)))
    }

    var body: some View {
        GeometryReader { geo in
            let vPadding: CGFloat = 24
            let rowGap: CGFloat = 18
            let tileGap: CGFloat = 16
            let rowH = (geo.size.height - vPadding * 2 - rowGap * CGFloat(Self.rowCount - 1)) / CGFloat(Self.rowCount)
            let tileW = rowH * 1.48
            let unit = tileW + tileGap
            let visibleSlots = Int(ceil(geo.size.width / unit)) + 2

            ZStack {
                Color.black

                TimelineView(.animation(minimumInterval: 1.0 / 60.0, paused: paused || reduceMotion)) { timeline in
                    let elapsed = CGFloat(clock.elapsed(at: timeline.date))

                    VStack(spacing: rowGap) {
                        ForEach(0..<Self.rowCount, id: \.self) { row in
                            let velocity = Self.rowSpeeds[row] * speedScale
                            let travel = reduceMotion ? 0 : (elapsed * velocity)
                            let baseIndex = Int(floor(travel / unit))
                            let fractional = travel - CGFloat(baseIndex) * unit

                            ZStack(alignment: .leading) {
                                Color.clear
                                ForEach(-1..<(visibleSlots + 1), id: \.self) { slotOffset in
                                    let virtualIdx = baseIndex + slotOffset + step
                                    let xPos = CGFloat(slotOffset) * unit - fractional
                                    if let item = TVWallpaperDeck.slotItem(
                                        in: items,
                                        slot: row * 29 + virtualIdx,
                                        generation: row,
                                        seed: seed
                                    ) {
                                        TVWallpaperMediaSurface(
                                            item: item,
                                            playVideo: slotOffset == 1,
                                            muted: true,
                                            paused: paused,
                                            maxPixel: 640,
                                            contentMode: .fill,
                                            onVideoError: onVideoError
                                        )
                                        .equatable()
                                        .frame(width: tileW, height: rowH)
                                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                                .strokeBorder(Color.white.opacity(0.11), lineWidth: 1)
                                        )
                                        .offset(x: xPos)
                                    }
                                }
                            }
                            .frame(width: geo.size.width, height: rowH, alignment: .leading)
                            .clipped()
                        }
                    }
                    .padding(.vertical, vPadding)
                }

                // Subtle cinema top/bottom edge vignette
                VStack {
                    LinearGradient(colors: [.black.opacity(0.65), .clear], startPoint: .top, endPoint: .bottom)
                        .frame(height: 68)
                    Spacer()
                    LinearGradient(colors: [.clear, .black.opacity(0.65)], startPoint: .top, endPoint: .bottom)
                        .frame(height: 68)
                }
                .allowsHitTesting(false)
            }
        }
        .onAppear {
            clock.sync(paused: paused)
        }
        .onChange(of: paused) { _, next in
            clock.sync(paused: next)
        }
        .onChange(of: seed) { _, _ in
            clock.reset(paused: paused)
        }
    }
}

// MARK: - 8. Spotlight Cinema

private struct SpotlightHeroLayout: View {
    let items: [StageItem]
    let cadenceSeconds: Int
    let paused: Bool
    let soundEnabled: Bool
    let seed: Int
    let step: Int
    let onVideoError: (String, String, Int) -> Void

    @State private var index = 0

    private var activeIndex: Int {
        index + step
    }

    private var currentItem: StageItem? {
        TVWallpaperDeck.item(in: items, index: activeIndex, seed: seed)
    }

    var body: some View {
        GeometryReader { geo in
            if let item = currentItem {
                let key = "\(item.id)-\(activeIndex)-\(seed)"
                let aspect = TVWallpaperDeck.aspectRatio(for: item, clamped: 0.62...2.1)
                let maxW = geo.size.width * 0.80
                let maxH = geo.size.height * 0.80
                let fittedW = min(maxW, maxH * aspect)
                let fittedH = fittedW / aspect

                ZStack {
                    TVWallpaperAmbientBackdrop(item: item, opacity: 0.58)
                        .frame(width: geo.size.width, height: geo.size.height)
                        .id("spot-bg-\(key)")
                        .transition(.opacity)

                    TVWallpaperMediaSurface(
                        item: item,
                        playVideo: true,
                        muted: !soundEnabled,
                        paused: paused,
                        maxPixel: 1920,
                        contentMode: .fill,
                        onVideoError: onVideoError
                    )
                    .equatable()
                    .frame(width: fittedW, height: fittedH)
                    .clipShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 26, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.18), lineWidth: 1.5)
                    )
                    .shadow(color: .black.opacity(0.72), radius: 52, x: 0, y: 26)
                    .id(key)
                    .transition(.opacity.combined(with: .scale(scale: 0.96)))

                    VStack {
                        Spacer()
                        HStack(spacing: 12) {
                            if !item.title.isEmpty {
                                Text(item.title)
                                    .font(TVFont.mono(20, weight: .semibold))
                                    .foregroundStyle(TVColor.text)
                                    .lineLimit(1)
                            }
                            Text("\((((activeIndex % items.count) + items.count) % items.count) + 1) / \(items.count)")
                                .font(TVFont.mono(17))
                                .foregroundStyle(TVColor.caption)
                        }
                        .padding(.horizontal, 22)
                        .padding(.vertical, 11)
                        .background(.ultraThinMaterial, in: Capsule())
                        .overlay(Capsule().strokeBorder(Color.white.opacity(0.14), lineWidth: 1))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 56)
                        .padding(.bottom, 40)
                    }
                    .allowsHitTesting(false)
                }
                .animation(.easeInOut(duration: 0.95), value: key)
            }
        }
        .onChange(of: seed) { _, _ in
            index = 0
        }
        .task(id: "\(paused)-\(cadenceSeconds)-\(seed)-\(items.count)") {
            guard !paused, items.count > 1 else { return }
            let interval = max(4, cadenceSeconds)
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(interval))
                guard !Task.isCancelled else { return }
                index += 1
            }
        }
    }
}

// MARK: - 9. Gallery Diptych (Duo Split)

private struct DuoSplitLayout: View {
    let items: [StageItem]
    let cadenceSeconds: Int
    let paused: Bool
    let soundEnabled: Bool
    let seed: Int
    let step: Int
    let onVideoError: (String, String, Int) -> Void

    @State private var leftGen = 0
    @State private var rightGen = 0
    @State private var nextIsLeft = true
    @State private var activeAudioSide = 0

    var body: some View {
        GeometryReader { geo in
            let outer: CGFloat = 24
            let gutter: CGFloat = 16
            let panelW = (geo.size.width - outer * 2 - gutter) / 2
            let panelH = geo.size.height - outer * 2

            HStack(spacing: gutter) {
                if let leftItem = TVWallpaperDeck.slotItem(in: items, slot: 0, generation: leftGen, seed: seed) {
                    diptychPanel(
                        item: leftItem,
                        generation: leftGen,
                        muted: !(soundEnabled && activeAudioSide == 0)
                    )
                    .frame(width: panelW, height: panelH)
                }
                if let rightItem = TVWallpaperDeck.slotItem(in: items, slot: 1, generation: rightGen, seed: seed) {
                    diptychPanel(
                        item: rightItem,
                        generation: rightGen,
                        muted: !(soundEnabled && activeAudioSide == 1)
                    )
                    .frame(width: panelW, height: panelH)
                }
            }
            .padding(outer)
            .background(Color.black)
        }
        .onChange(of: seed) { _, _ in
            leftGen = 0
            rightGen = 0
            nextIsLeft = true
            activeAudioSide = 0
        }
        .onChange(of: step) { _, _ in
            swapNextSide()
        }
        .task(id: "\(paused)-\(cadenceSeconds)-\(seed)-\(items.count)") {
            guard !paused, items.count > 1 else { return }
            let interval = max(3, cadenceSeconds / 2)
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(interval))
                guard !Task.isCancelled else { return }
                swapNextSide()
            }
        }
    }

    private func swapNextSide() {
        withAnimation(.easeInOut(duration: 0.9)) {
            if nextIsLeft {
                leftGen += 1
                activeAudioSide = 0
            } else {
                rightGen += 1
                activeAudioSide = 1
            }
            nextIsLeft.toggle()
        }
    }

    private func diptychPanel(item: StageItem, generation: Int, muted: Bool) -> some View {
        let key = "\(item.id)-\(generation)"
        return ZStack {
            TVWallpaperMediaSurface(
                item: item,
                playVideo: true,
                muted: muted,
                paused: paused,
                maxPixel: 1280,
                contentMode: .fill,
                onVideoError: onVideoError
            )
            .equatable()
            .id(key)
            .transition(.opacity)
        }
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(Color.white.opacity(0.12), lineWidth: 1)
        )
        .animation(.easeInOut(duration: 0.9), value: key)
    }
}

// MARK: - 10. Quad Showcase

private struct QuadWallLayout: View {
    let items: [StageItem]
    let cadenceSeconds: Int
    let paused: Bool
    let seed: Int
    let step: Int
    let onVideoError: (String, String, Int) -> Void

    @State private var quadGen = [0, 0, 0, 0]
    @State private var cursor = 0

    var body: some View {
        GeometryReader { geo in
            let outer: CGFloat = 20
            let gutter: CGFloat = 12
            let cellW = (geo.size.width - outer * 2 - gutter) / 2
            let cellH = (geo.size.height - outer * 2 - gutter) / 2

            VStack(spacing: gutter) {
                HStack(spacing: gutter) {
                    quadCell(slot: 0, width: cellW, height: cellH)
                    quadCell(slot: 1, width: cellW, height: cellH)
                }
                HStack(spacing: gutter) {
                    quadCell(slot: 2, width: cellW, height: cellH)
                    quadCell(slot: 3, width: cellW, height: cellH)
                }
            }
            .padding(outer)
            .background(Color.black)
        }
        .onChange(of: seed) { _, _ in
            quadGen = [0, 0, 0, 0]
            cursor = 0
        }
        .onChange(of: step) { _, _ in
            rotateNextQuadrant()
        }
        .task(id: "\(paused)-\(cadenceSeconds)-\(seed)-\(items.count)") {
            guard !paused, items.count > 1 else { return }
            let interval = max(3, cadenceSeconds / 2)
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(interval))
                guard !Task.isCancelled else { return }
                rotateNextQuadrant()
            }
        }
    }

    private func rotateNextQuadrant() {
        let clockwise = [0, 1, 3, 2]
        let slot = clockwise[cursor % clockwise.count]
        cursor += 1
        withAnimation(.easeInOut(duration: 0.85)) {
            quadGen[slot] += 1
        }
    }

    @ViewBuilder
    private func quadCell(slot: Int, width: CGFloat, height: CGFloat) -> some View {
        if let item = TVWallpaperDeck.slotItem(in: items, slot: slot, generation: quadGen[slot], seed: seed) {
            let key = "\(item.id)-\(quadGen[slot])"
            ZStack {
                TVWallpaperMediaSurface(
                    item: item,
                    playVideo: true,
                    muted: true,
                    paused: paused,
                    maxPixel: 960,
                    contentMode: .fill,
                    onVideoError: onVideoError
                )
                .equatable()
                .id(key)
                .transition(.opacity)
            }
            .frame(width: width, height: height)
            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.12), lineWidth: 1)
            )
            .animation(.easeInOut(duration: 0.85), value: key)
        }
    }
}

// MARK: - 11. Kinetic Masonry

private struct MasonryWallLayout: View {
    let items: [StageItem]
    let cadenceSeconds: Int
    let paused: Bool
    let reduceMotion: Bool
    let seed: Int
    let step: Int
    let onVideoError: (String, String, Int) -> Void

    private static let colCount = 4
    private static let colSpeeds: [CGFloat] = [16, 22, 18, 24]
    // Deterministic height ratios per column so masonry tiles stay organically staggered with zero jumps.
    private static let heightPattern: [[CGFloat]] = [
        [0.82, 1.24, 0.96, 1.12, 0.78],
        [1.18, 0.84, 1.26, 0.90, 1.04],
        [0.92, 1.16, 0.80, 1.22, 0.94],
        [1.10, 0.78, 1.14, 0.86, 1.20],
    ]

    @State private var clock = TVWallpaperDriftClock(paused: false)

    private var speedScale: CGFloat {
        CGFloat(10.0 / Double(max(4, cadenceSeconds)))
    }

    var body: some View {
        GeometryReader { geo in
            let gap: CGFloat = 10
            let colW = (geo.size.width - gap * CGFloat(Self.colCount + 1)) / CGFloat(Self.colCount)

            TimelineView(.animation(minimumInterval: 1.0 / 60.0, paused: paused || reduceMotion)) { timeline in
                let elapsed = CGFloat(clock.elapsed(at: timeline.date))

                HStack(spacing: gap) {
                    ForEach(0..<Self.colCount, id: \.self) { col in
                        masonryColumn(
                            col: col,
                            colW: colW,
                            viewportH: geo.size.height,
                            gap: gap,
                            elapsed: elapsed
                        )
                    }
                }
                .padding(.horizontal, gap)
                .background(Color.black)
            }
        }
        .onAppear {
            clock.sync(paused: paused)
        }
        .onChange(of: paused) { _, next in
            clock.sync(paused: next)
        }
        .onChange(of: seed) { _, _ in
            clock.reset(paused: paused)
        }
    }

    private func masonryColumn(
        col: Int,
        colW: CGFloat,
        viewportH: CGFloat,
        gap: CGFloat,
        elapsed: CGFloat
    ) -> some View {
        let pattern = Self.heightPattern[col]
        let tileHeights = pattern.map { colW * $0 }
        let cycleHeight = tileHeights.reduce(0, +) + gap * CGFloat(pattern.count)
        let travel = reduceMotion ? 0 : (elapsed * Self.colSpeeds[col] * speedScale)
        let cycleIndex = Int(floor(travel / cycleHeight))
        let offsetInCycle = travel - CGFloat(cycleIndex) * cycleHeight

        return ZStack(alignment: .top) {
            Color.black
            ForEach(0..<2, id: \.self) { pass in
                let passBaseY = CGFloat(pass) * cycleHeight - offsetInCycle
                let passGen = cycleIndex + pass + step
                masonryPass(
                    col: col,
                    colW: colW,
                    gap: gap,
                    tileHeights: tileHeights,
                    baseY: passBaseY,
                    passGen: passGen,
                    viewportH: viewportH
                )
            }
        }
        .frame(width: colW, height: viewportH, alignment: .top)
        .clipped()
    }

    private func masonryPass(
        col: Int,
        colW: CGFloat,
        gap: CGFloat,
        tileHeights: [CGFloat],
        baseY: CGFloat,
        passGen: Int,
        viewportH: CGFloat
    ) -> some View {
        var yOffsets: [CGFloat] = []
        var cursor = baseY
        for h in tileHeights {
            yOffsets.append(cursor)
            cursor += h + gap
        }

        return ForEach(0..<tileHeights.count, id: \.self) { idx in
            let y = yOffsets[idx]
            let h = tileHeights[idx]
            if y + h > -40 && y < viewportH + 40,
               let item = TVWallpaperDeck.slotItem(
                   in: items,
                   slot: col * 19 + idx,
                   generation: passGen,
                   seed: seed
               )
            {
                TVWallpaperMediaSurface(
                    item: item,
                    playVideo: idx == 1 && passGen % 2 == 0,
                    muted: true,
                    paused: paused,
                    maxPixel: 640,
                    contentMode: .fill,
                    onVideoError: onVideoError
                )
                .equatable()
                .frame(width: colW, height: h)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .offset(y: y)
            }
        }
    }
}
