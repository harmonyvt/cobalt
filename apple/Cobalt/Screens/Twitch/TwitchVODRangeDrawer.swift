import CobaltKit
import CoreGraphics
import SwiftUI

// Direction A · Theater temporary precision Range Drawer (`range` button in Theater dock).
//
// Replaces the chat area temporarily while trimming (or occupies the right pane in wide/Book mode):
//   - Elevated dark cinema card (`#27242F -> #19181E`, 24 pt corners, subtle top specular rim).
//   - Header: `clip range` + gold duration readout, `30s` / `60s` presets, reset-to-playhead, close (44 pt targets).
//   - 70 pt zoomed storyboard filmstrip (8 tiles loaded off-main via `TwitchVODStoryboardLoader`) + gold local hype
//     waveform + coral muted-audio stripe + dimmed outside masks + draggable gold In/Out handles + playhead needle.
//   - Two balanced pill edge steppers: `−` | `IN H:MM:SS` (marks at playhead) | `+` and `−` | `OUT H:MM:SS` | `+`.
//   - Coral muted-audio warning whenever `[start, end]` overlaps any `mutedSegments`, or subtle drag hint otherwise.
//   - Equal-width 46 pt bottom actions: `preview` / `stop loop` + luminous lavender `edit clip (Ns) →` handoff CTA.

struct TwitchVODRangeDrawer: View {
    let duration: Double
    let playhead: Double
    let storyboard: TwitchVODStoryboard?
    let hype: TwitchVODHypeSnapshot
    let mutedSegments: [TwitchVODMutedSegment]
    @Binding var rangeStart: Double
    @Binding var rangeEnd: Double
    let isPreviewLooping: Bool
    let extractionState: TwitchVODStore.ClipExtractionState
    let onApplyPreset: (Double) -> Void
    let onResetToPlayhead: () -> Void
    let onSeekPlayhead: (Double) -> Void
    let onTogglePreviewLoop: () -> Void
    let onEditClip: () -> Void
    let onCancelExtract: () -> Void
    let onClose: () -> Void

    private static let gold = Color(hex: 0xFFC25C)
    private static let goldGrip = Color(hex: 0x483213)
    private static let coral = Color(hex: 0xFF756C)
    private static let mutedInk = Color(hex: 0xADAAB9)
    private static let clipInk = Color(hex: 0x211239)
    private static let clipGradient = LinearGradient(
        colors: [Color(hex: 0xE2D1FF), Color(hex: 0xBC98FF)],
        startPoint: .topLeading,
        endPoint: .bottomTrailing
    )
    private static let cardGradient = LinearGradient(
        colors: [Color(hex: 0x27242F), Color(hex: 0x19181E)],
        startPoint: .topLeading,
        endPoint: .bottomTrailing
    )
    private static let minLength: Double = 1.0
    private static let maxLength: Double = EditValidation.maxSeconds

    @State private var filmstripImages: [CGImage?] = []
    @State private var activeDragHandle: DragHandle?
    @State private var dragInitialStart: Double = 0
    @State private var dragInitialEnd: Double = 0

    private enum DragHandle { case start, end }

    private var safeDuration: Double { max(1, duration) }

    /// Zoomed window around the current selection so 1-second handle adjustments feel tactile.
    private var windowSpan: Double {
        min(safeDuration, max(62, (rangeEnd - rangeStart) + 32))
    }

    private var windowLow: Double {
        let center = (rangeStart + rangeEnd) * 0.5
        return max(0, min(safeDuration - windowSpan, floor(center - windowSpan * 0.5)))
    }

    private var windowHigh: Double {
        min(safeDuration, windowLow + windowSpan)
    }

    private var clipLengthSeconds: Int {
        max(1, Int((rangeEnd - rangeStart).rounded()))
    }

    private var includesMutedAudio: Bool {
        mutedSegments.contains { $0.overlaps(start: rangeStart, end: rangeEnd) }
    }

    private var isExtracting: Bool {
        if case .extracting = extractionState { return true }
        return false
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            headerRow
            filmstripScrubber
            edgeSteppersRow
            noticeRow
            if case .failed(let message) = extractionState {
                Text(message)
                    .font(CobaltType.captionSmall)
                    .foregroundStyle(Self.coral)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .center)
            }
            bottomActions
        }
        .padding(.horizontal, 14)
        .padding(.top, 10)
        .padding(.bottom, 14)
        .background(Self.cardGradient, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.75)
                .allowsHitTesting(false)
        }
        .task(id: "\(storyboard?.baseURL.absoluteString ?? "")-\(Int(windowLow / 10))-\(Int(windowSpan / 10))") {
            guard let storyboard else {
                filmstripImages = []
                return
            }
            let frames = await TwitchVODStoryboardLoader.shared.stripFrames(
                for: storyboard,
                startSeconds: windowLow,
                endSeconds: windowHigh,
                count: 8
            )
            if !Task.isCancelled {
                filmstripImages = frames
            }
        }
    }

    // MARK: - Header

    private var headerRow: some View {
        HStack(spacing: 4) {
            HStack(spacing: 6) {
                Text(Copy.TwitchVOD.clipRange)
                    .font(Font.cobalt(16, .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                Text("\(clipLengthSeconds)s")
                    .font(.system(size: 13.5, weight: .semibold, design: .monospaced).monospacedDigit())
                    .foregroundStyle(Self.gold)
                    .lineLimit(1)
            }
            .fixedSize(horizontal: true, vertical: false)

            Spacer(minLength: 4)

            presetButton(seconds: 30)
            presetButton(seconds: 60)

            Button(action: onResetToPlayhead) {
                Image(systemName: Symbol.Twitch.resetRange)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Self.mutedInk)
                    .frame(width: Metrics.hit, height: Metrics.hit)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("reset range to playhead")
            .accessibilityLabel("reset range to playhead")

            Button(action: onClose) {
                Image(systemName: Symbol.Twitch.close)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.82))
                    .frame(width: Metrics.hit, height: Metrics.hit)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.trailing, -8)
            .accessibilityLabel(Copy.Twitch.close)
        }
    }

    private func presetButton(seconds: Double) -> some View {
        let active = abs((rangeEnd - rangeStart) - seconds) < 0.75
        return Button {
            onApplyPreset(seconds)
        } label: {
            Text("\(Int(seconds))s")
                .font(.system(size: 13, weight: .semibold, design: .monospaced).monospacedDigit())
                .foregroundStyle(active ? Self.gold : Self.mutedInk)
                .padding(.horizontal, 8)
                .frame(minWidth: Metrics.hit, minHeight: Metrics.hit)
                .background {
                    if active {
                        Capsule()
                            .fill(Self.gold.opacity(0.14))
                            .padding(.vertical, 8)
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(active ? .isSelected : [])
    }

    // MARK: - Zoomed Storyboard Filmstrip

    private var filmstripScrubber: some View {
        GeometryReader { geo in
            let w = max(1, geo.size.width)
            let span = max(1, windowHigh - windowLow)
            let startFrac = max(0, min(1, (rangeStart - windowLow) / span))
            let endFrac = max(startFrac, min(1, (rangeEnd - windowLow) / span))
            let headFrac = max(0, min(1, (playhead - windowLow) / span))
            let startX = CGFloat(startFrac) * w
            let endX = CGFloat(endFrac) * w
            let handleW: CGFloat = 14

            ZStack(alignment: .leading) {
                // Background storyboard tiles
                HStack(spacing: 0) {
                    if filmstripImages.isEmpty {
                        ForEach(0..<8, id: \.self) { idx in
                            Rectangle()
                                .fill(Color.white.opacity(idx.isMultiple(of: 2) ? 0.05 : 0.09))
                        }
                    } else {
                        ForEach(Array(filmstripImages.enumerated()), id: \.offset) { _, img in
                            if let img {
                                Image(decorative: img, scale: 1)
                                    .resizable()
                                    .scaledToFill()
                                    .clipped()
                            } else {
                                Rectangle().fill(Color.white.opacity(0.06))
                            }
                        }
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            let f = max(0, min(1, Double(value.location.x / w)))
                            onSeekPlayhead(windowLow + f * span)
                        }
                )

                // Local gold hype waveform inside zoomed window
                localHypeWaveform(width: w, height: geo.size.height)

                // Independent coral copyright-mute stripes
                ForEach(Array(mutedSegments.enumerated()), id: \.offset) { _, seg in
                    if seg.overlaps(start: windowLow, end: windowHigh) {
                        let lo = max(windowLow, seg.offset)
                        let hi = min(windowHigh, seg.end)
                        let x = CGFloat((lo - windowLow) / span) * w
                        let segW = max(3, CGFloat((hi - lo) / span) * w)
                        VStack {
                            Spacer()
                            Capsule()
                                .fill(Self.coral)
                                .frame(width: segW, height: 5)
                                .padding(.bottom, 5)
                        }
                        .offset(x: x)
                        .allowsHitTesting(false)
                    }
                }

                // Dimmed outside masks
                HStack(spacing: 0) {
                    Rectangle().fill(Color(hex: 0x090810).opacity(0.56)).frame(width: max(0, startX))
                    Color.clear.frame(width: max(0, endX - startX))
                    Rectangle().fill(Color(hex: 0x090810).opacity(0.56)).frame(maxWidth: .infinity)
                }
                .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                .allowsHitTesting(false)

                // Selected gold frame border
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Self.gold, lineWidth: 3)
                    .frame(width: max(handleW * 2, endX - startX), height: geo.size.height)
                    .offset(x: startX)
                    .allowsHitTesting(false)

                // Playhead needle
                if playhead >= windowLow && playhead <= windowHigh {
                    Rectangle()
                        .fill(Color.white)
                        .frame(width: 2, height: max(0, geo.size.height - 4))
                        .shadow(color: .black.opacity(0.7), radius: 2)
                        .offset(x: CGFloat(headFrac) * max(0, w - 2))
                        .allowsHitTesting(false)
                }

                // Draggable In handle (44 pt touch width)
                handleKnob(isOut: false)
                    .frame(width: Metrics.hit, height: geo.size.height)
                    .offset(x: max(-15, min(w - 29, startX - 22)))
                    .highPriorityGesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { value in
                                if activeDragHandle != .start {
                                    activeDragHandle = .start
                                    dragInitialStart = rangeStart
                                    dragInitialEnd = rangeEnd
                                }
                                let deltaSec = Double(value.translation.width / w) * span
                                let minAllowed = max(0, dragInitialEnd - Self.maxLength)
                                let maxAllowed = max(0, dragInitialEnd - Self.minLength)
                                let next = max(minAllowed, min(maxAllowed, dragInitialStart + deltaSec))
                                rangeStart = (next * 2).rounded() / 2
                                onSeekPlayhead(rangeStart)
                            }
                            .onEnded { _ in activeDragHandle = nil }
                    )

                // Draggable Out handle (44 pt touch width)
                handleKnob(isOut: true)
                    .frame(width: Metrics.hit, height: geo.size.height)
                    .offset(x: max(-15, min(w - 29, endX - 22)))
                    .highPriorityGesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { value in
                                if activeDragHandle != .end {
                                    activeDragHandle = .end
                                    dragInitialStart = rangeStart
                                    dragInitialEnd = rangeEnd
                                }
                                let deltaSec = Double(value.translation.width / w) * span
                                let minAllowed = min(safeDuration, dragInitialStart + Self.minLength)
                                let maxAllowed = min(safeDuration, dragInitialStart + Self.maxLength)
                                let next = max(minAllowed, min(maxAllowed, dragInitialEnd + deltaSec))
                                rangeEnd = (next * 2).rounded() / 2
                                onSeekPlayhead(rangeEnd)
                            }
                            .onEnded { _ in activeDragHandle = nil }
                    )
            }
        }
        .frame(height: 70)
        .padding(.horizontal, 4)
    }

    private func handleKnob(isOut: Bool) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(Self.gold)
                .frame(width: 14, height: 70)
                .overlay {
                    RoundedRectangle(cornerRadius: 2)
                        .fill(Self.goldGrip)
                        .frame(width: 3, height: 22)
                }
                .shadow(color: .black.opacity(0.45), radius: 3, y: 1)
        }
        .contentShape(Rectangle())
        .accessibilityLabel(isOut ? "out handle" : "in handle")
    }

    private func localHypeWaveform(width: CGFloat, height: CGFloat) -> some View {
        let localBuckets = hype.buckets(inStart: windowLow, end: windowHigh)
        return Canvas { ctx, size in
            guard !localBuckets.isEmpty else { return }
            let span = max(1, windowHigh - windowLow)
            for bucket in localBuckets where bucket.coverage != .unknown {
                let mid = (bucket.startSeconds + bucket.endSeconds) * 0.5
                let x = CGFloat((mid - windowLow) / span) * size.width
                let barH = max(3, CGFloat(bucket.normalizedIntensity) * (size.height * 0.58))
                var path = Path()
                path.move(to: CGPoint(x: x, y: size.height))
                path.addLine(to: CGPoint(x: x, y: size.height - barH))
                ctx.stroke(
                    path,
                    with: .color(Self.gold.opacity(0.70)),
                    style: StrokeStyle(lineWidth: 2.2, lineCap: .round)
                )
            }
        }
        .allowsHitTesting(false)
    }

    // MARK: - Edge Steppers

    private var edgeSteppersRow: some View {
        HStack(spacing: 8) {
            edgeControl(
                label: Copy.TwitchVOD.markIn,
                seconds: rangeStart,
                onStep: { delta in
                    let next = max(max(0, rangeEnd - Self.maxLength), min(rangeEnd - Self.minLength, rangeStart + delta))
                    rangeStart = next
                    onSeekPlayhead(next)
                },
                onMarkAtPlayhead: {
                    let clamped = max(0, min(safeDuration - Self.minLength, playhead))
                    rangeStart = clamped
                    if rangeEnd - rangeStart < Self.minLength {
                        rangeEnd = min(safeDuration, rangeStart + 30)
                    } else if rangeEnd - rangeStart > Self.maxLength {
                        rangeEnd = min(safeDuration, rangeStart + Self.maxLength)
                    }
                }
            )

            edgeControl(
                label: Copy.TwitchVOD.markOut,
                seconds: rangeEnd,
                onStep: { delta in
                    let next = max(rangeStart + Self.minLength, min(min(safeDuration, rangeStart + Self.maxLength), rangeEnd + delta))
                    rangeEnd = next
                    onSeekPlayhead(next)
                },
                onMarkAtPlayhead: {
                    let clamped = max(Self.minLength, min(safeDuration, playhead))
                    rangeEnd = clamped
                    if rangeEnd - rangeStart < Self.minLength {
                        rangeStart = max(0, rangeEnd - 30)
                    } else if rangeEnd - rangeStart > Self.maxLength {
                        rangeStart = max(0, rangeEnd - Self.maxLength)
                    }
                }
            )
        }
    }

    private func edgeControl(
        label: String,
        seconds: Double,
        onStep: @escaping (Double) -> Void,
        onMarkAtPlayhead: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 0) {
            Button { onStep(-1) } label: {
                Image(systemName: "minus")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.9))
                    .frame(width: Metrics.hit, height: Metrics.hit)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(label) minus 1 second")

            Button(action: onMarkAtPlayhead) {
                VStack(spacing: 1) {
                    Text(label.uppercased())
                        .font(.system(size: 9.5, weight: .bold))
                        .tracking(0.8)
                        .foregroundStyle(Color(hex: 0xBEB8CE))
                    Text(TwitchVODAddress.formatClock(seconds))
                        .font(.system(size: 12.5, weight: .semibold, design: .monospaced).monospacedDigit())
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
                .frame(maxWidth: .infinity, minHeight: Metrics.hit)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("mark \(label) at playhead")

            Button { onStep(1) } label: {
                Image(systemName: "plus")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.9))
                    .frame(width: Metrics.hit, height: Metrics.hit)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(label) plus 1 second")
        }
        .frame(maxWidth: .infinity)
        .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    // MARK: - Muted Audio Notice / Hint

    private var noticeRow: some View {
        Group {
            if includesMutedAudio {
                HStack(spacing: 6) {
                    Image(systemName: Symbol.Twitch.muted)
                        .font(.system(size: 12, weight: .semibold))
                    Text(Copy.TwitchVOD.includesMutedSentence)
                        .font(Font.cobalt(12, .medium))
                        .lineLimit(2)
                }
                .foregroundStyle(Self.coral)
                .accessibilityIdentifier("twitch.vod.range.mutedWarning")
            } else {
                Text(Copy.TwitchVOD.rangeDragHint)
                    .font(Font.cobalt(12))
                    .foregroundStyle(Color(hex: 0xC7C2D2))
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 20, alignment: .center)
    }

    // MARK: - Bottom Actions

    @ViewBuilder
    private var bottomActions: some View {
        if case .extracting(let frac, let stage) = extractionState {
            VStack(spacing: 8) {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                        .tint(.white)
                    Text(stage)
                        .font(CobaltType.captionSmall)
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Spacer()
                    Text("\(Int((frac * 100).rounded()))%")
                        .font(.system(size: 11.5, weight: .semibold, design: .monospaced).monospacedDigit())
                        .foregroundStyle(Color(hex: 0xC7A5FF))
                    Button(Copy.Editor.cancel, action: onCancelExtract)
                        .font(Font.cobalt(12, .semibold))
                        .foregroundStyle(Self.mutedInk)
                        .buttonStyle(.plain)
                }
                ProgressView(value: frac)
                    .tint(Color(hex: 0xC7A5FF))
            }
            .padding(.top, 2)
        } else {
            HStack(spacing: 10) {
                Button(action: onTogglePreviewLoop) {
                    Label(
                        isPreviewLooping ? Copy.TwitchVOD.stopPreview : Copy.TwitchVOD.preview,
                        systemImage: isPreviewLooping ? "stop.fill" : Symbol.Twitch.previewLoop
                    )
                    .font(Font.cobalt(13.5, .semibold))
                    .lineLimit(1)
                    .foregroundStyle(isPreviewLooping ? Self.gold : .white)
                    .frame(maxWidth: .infinity)
                    .frame(height: 46)
                    .background(
                        isPreviewLooping ? Self.gold.opacity(0.18) : Color.white.opacity(0.08),
                        in: Capsule()
                    )
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("twitch.vod.range.preview")

                Button(action: onEditClip) {
                    HStack(spacing: 6) {
                        Text(Copy.TwitchVOD.editClip(clipLengthSeconds))
                            .font(Font.cobalt(13.5, .semibold).monospacedDigit())
                            .lineLimit(1)
                        Image(systemName: "arrow.right")
                            .font(.system(size: 12, weight: .bold))
                    }
                    .foregroundStyle(Self.clipInk)
                    .frame(maxWidth: .infinity)
                    .frame(height: 46)
                    .background(Self.clipGradient, in: Capsule())
                    .overlay {
                        Capsule()
                            .strokeBorder(Color.white.opacity(0.42), lineWidth: 0.75)
                            .allowsHitTesting(false)
                    }
                }
                .buttonStyle(.plain)
                .disabled(isExtracting)
                .accessibilityIdentifier("twitch.vod.range.editClip")
            }
        }
    }
}
