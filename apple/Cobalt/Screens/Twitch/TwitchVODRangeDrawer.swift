import CobaltKit
import CoreGraphics
import SwiftUI

// Watch-First expandable precision Range Drawer (`range` button on `TwitchVODPage`).
//
// Matches Astra's Watch-First mockup:
//   - Header: `clip range`, `30s` / `60s` presets, reset-to-playhead button, close button.
//   - Zoomed storyboard filmstrip (8 tiles loaded off-main via `TwitchVODStoryboardLoader`) + gold local hype
//     waveform + dimmed outside masks + draggable gold In/Out handles + white playhead needle.
//   - Edge steppers: `−1s` | `in H:MM:SS` (marks at playhead) | `+1s` and `−1s` | `out H:MM:SS` | `+1s`.
//   - Coral `includes muted audio` warning whenever `[start, end]` overlaps any `mutedSegments`.
//   - Bottom actions: `preview` loop toggle + prominent `edit clip (Ns)` extraction CTA.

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

    private static let gold = Color(red: 0.96, green: 0.65, blue: 0.14)
    private static let coral = Color(red: 1.0, green: 0.36, blue: 0.34)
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
        VStack(alignment: .leading, spacing: 10) {
            headerRow
            filmstripScrubber
            edgeSteppersRow
            if includesMutedAudio {
                mutedAudioBanner
            }
            if case .failed(let message) = extractionState {
                Text(message)
                    .font(CobaltType.captionSmall)
                    .foregroundStyle(CobaltColor.errorText)
                    .lineLimit(2)
            }
            bottomActions
        }
        .padding(12)
        .background(CobaltColor.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(CobaltColor.hairline, lineWidth: 0.75)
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

    private var headerRow: some View {
        HStack(spacing: 8) {
            Text(Copy.TwitchVOD.clipRange)
                .font(Font.cobalt(12.5, .semibold))
                .foregroundStyle(CobaltColor.text)
            Spacer(minLength: 4)
            presetPill(seconds: 30)
            presetPill(seconds: 60)
            Button(action: onResetToPlayhead) {
                Image(systemName: Symbol.Twitch.resetRange)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(CobaltColor.caption)
                    .frame(width: 28, height: 28)
                    .background(CobaltColor.elevated, in: Circle())
            }
            .buttonStyle(.plain)
            .help("reset range to playhead")
            .accessibilityLabel("reset range to playhead")

            Button(action: onClose) {
                Image(systemName: Symbol.Twitch.close)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(CobaltColor.caption)
                    .frame(width: 28, height: 28)
                    .background(CobaltColor.elevated, in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Copy.Twitch.close)
        }
    }

    private func presetPill(seconds: Double) -> some View {
        let active = abs((rangeEnd - rangeStart) - seconds) < 0.75
        return Button {
            onApplyPreset(seconds)
        } label: {
            Text("\(Int(seconds))s")
                .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(active ? Color.black : CobaltColor.caption)
                .padding(.horizontal, 9)
                .frame(height: 26)
                .background(active ? Self.gold : CobaltColor.elevated, in: Capsule())
        }
        .buttonStyle(.plain)
    }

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
                                .fill(Color.white.opacity(idx.isMultiple(of: 2) ? 0.05 : 0.08))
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
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

                // Gold local hype sparkline inside the zoomed window
                localHypeWaveform(width: w, height: geo.size.height)

                // Muted audio stripes within zoomed window
                ForEach(Array(mutedSegments.enumerated()), id: \.offset) { _, seg in
                    if seg.overlaps(start: windowLow, end: windowHigh) {
                        let lo = max(windowLow, seg.offset)
                        let hi = min(windowHigh, seg.end)
                        let x = CGFloat((lo - windowLow) / span) * w
                        let segW = max(2, CGFloat((hi - lo) / span) * w)
                        VStack {
                            Spacer()
                            Rectangle()
                                .fill(Self.coral.opacity(0.9))
                                .frame(width: segW, height: 3.5)
                        }
                        .offset(x: x)
                        .allowsHitTesting(false)
                    }
                }

                // Dimmed outside masks
                HStack(spacing: 0) {
                    Rectangle().fill(Color.black.opacity(0.58)).frame(width: max(0, startX))
                    Color.clear.frame(width: max(0, endX - startX))
                    Rectangle().fill(Color.black.opacity(0.58)).frame(maxWidth: .infinity)
                }
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .allowsHitTesting(false)

                // Selected gold frame border
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(Self.gold, lineWidth: 2)
                    .frame(width: max(handleW * 2, endX - startX), height: geo.size.height)
                    .offset(x: startX)
                    .allowsHitTesting(false)

                // Playhead needle
                Rectangle()
                    .fill(Color.white)
                    .frame(width: 2, height: geo.size.height)
                    .shadow(color: .black.opacity(0.6), radius: 2)
                    .offset(x: CGFloat(headFrac) * max(0, w - 2))
                    .allowsHitTesting(false)

                // Draggable In handle
                handleKnob(isOut: false)
                    .frame(width: 44, height: geo.size.height)
                    .offset(x: max(-15, min(w - 29, startX - 15)))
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

                // Draggable Out handle
                handleKnob(isOut: true)
                    .frame(width: 44, height: geo.size.height)
                    .offset(x: max(-15, min(w - 29, endX - 29)))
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
        .frame(height: 54)
    }

    private func handleKnob(isOut: Bool) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(Self.gold)
                .frame(width: 14, height: 48)
                .overlay {
                    RoundedRectangle(cornerRadius: 1)
                        .fill(Color.black.opacity(0.65))
                        .frame(width: 2, height: 18)
                }
                .shadow(color: .black.opacity(0.45), radius: 2, y: 1)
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
                let barH = max(3, CGFloat(bucket.normalizedIntensity) * (size.height * 0.65))
                var path = Path()
                path.move(to: CGPoint(x: x, y: size.height))
                path.addLine(to: CGPoint(x: x, y: size.height - barH))
                ctx.stroke(
                    path,
                    with: .color(Self.gold.opacity(0.75)),
                    style: StrokeStyle(lineWidth: 2.2, lineCap: .round)
                )
            }
        }
        .allowsHitTesting(false)
    }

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
            Spacer(minLength: 4)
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
        HStack(spacing: 4) {
            Button { onStep(-1) } label: {
                Image(systemName: "minus")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(CobaltColor.text)
                    .frame(width: 28, height: 28)
                    .background(CobaltColor.elevated, in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(label) minus 1 second")

            Button(action: onMarkAtPlayhead) {
                HStack(spacing: 4) {
                    Text(label)
                        .font(Font.cobalt(11, .medium))
                        .foregroundStyle(CobaltColor.caption)
                    Text(TwitchVODAddress.formatClock(seconds))
                        .font(.system(size: 12, weight: .semibold, design: .monospaced))
                        .foregroundStyle(CobaltColor.text)
                }
                .padding(.horizontal, 9)
                .frame(height: 28)
                .background(CobaltColor.elevated, in: Capsule())
            }
            .buttonStyle(.plain)
            .help("mark \(label) at playhead")

            Button { onStep(1) } label: {
                Image(systemName: "plus")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(CobaltColor.text)
                    .frame(width: 28, height: 28)
                    .background(CobaltColor.elevated, in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(label) plus 1 second")
        }
    }

    private var mutedAudioBanner: some View {
        HStack(spacing: 6) {
            Image(systemName: Symbol.Twitch.muted)
                .font(.system(size: 11.5, weight: .semibold))
            Text(Copy.TwitchVOD.includesMutedAudio)
                .font(Font.cobalt(11.5, .medium))
        }
        .foregroundStyle(Self.coral)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Self.coral.opacity(0.14), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .accessibilityIdentifier("twitch.vod.range.mutedWarning")
    }

    @ViewBuilder
    private var bottomActions: some View {
        if case .extracting(let frac, let stage) = extractionState {
            VStack(spacing: 6) {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(stage)
                        .font(CobaltType.captionSmall)
                        .foregroundStyle(CobaltColor.text)
                        .lineLimit(1)
                    Spacer()
                    Text("\(Int((frac * 100).rounded()))%")
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundStyle(CobaltColor.linkBlue)
                    Button(Copy.Editor.cancel, action: onCancelExtract)
                        .font(CobaltType.captionSmall)
                        .foregroundStyle(CobaltColor.caption)
                        .buttonStyle(.plain)
                }
                ProgressView(value: frac)
                    .tint(CobaltColor.linkBlue)
            }
            .padding(.top, 2)
        } else {
            HStack(spacing: 8) {
                Button(action: onTogglePreviewLoop) {
                    Label(
                        isPreviewLooping ? Copy.TwitchVOD.stopPreview : Copy.TwitchVOD.preview,
                        systemImage: isPreviewLooping ? "stop.fill" : Symbol.Twitch.previewLoop
                    )
                    .font(Font.cobalt(12.5, .semibold))
                    .foregroundStyle(isPreviewLooping ? Self.gold : CobaltColor.text)
                    .padding(.horizontal, 12)
                    .frame(height: 36)
                    .background(
                        isPreviewLooping ? Self.gold.opacity(0.18) : CobaltColor.elevated,
                        in: Capsule()
                    )
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("twitch.vod.range.preview")

                Button(action: onEditClip) {
                    HStack(spacing: 6) {
                        Text(Copy.TwitchVOD.editClip(clipLengthSeconds))
                            .font(Font.cobalt(12.5, .semibold).monospacedDigit())
                        Image(systemName: "arrow.right")
                            .font(.system(size: 11.5, weight: .bold))
                    }
                    .foregroundStyle(CobaltColor.onText)
                    .frame(maxWidth: .infinity)
                    .frame(height: 36)
                    .background(CobaltColor.text, in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(isExtracting)
                .accessibilityIdentifier("twitch.vod.range.editClip")
            }
        }
    }
}
