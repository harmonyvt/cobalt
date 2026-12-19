import CobaltKit
import CoreGraphics
import SwiftUI

/// Inline editor for the VOD already on screen. The player shows the current trim
/// frame and auditions the exact selected range before any media is extracted.
struct TwitchVODRangeDrawer: View {
    let duration: Double
    let playhead: Double
    let storyboard: TwitchVODStoryboard?
    let hype: TwitchVODHypeSnapshot
    let mutedSegments: [TwitchVODMutedSegment]
    @Binding var rangeStart: Double
    @Binding var rangeEnd: Double
    let extractionState: TwitchVODStore.ClipExtractionState
    let onApplyPreset: (Double) -> Void
    let onReset: () -> Void
    let onSeekPlayhead: (Double) -> Void
    let onMarkIn: () -> Void
    let onMarkOut: () -> Void
    let onEditClip: () -> Void
    let onCancelExtract: () -> Void
    let onClose: () -> Void

    private static let gold = Color(hex: 0xFFC25C)
    private static let coral = Color(hex: 0xFF756C)
    private static let accent = Color(hex: 0xC7A5FF)
    private static let gripWidth: CGFloat = 14
    private static let stripHeight: CGFloat = 64

    private enum Target { case start, end, playhead }

    private struct Drag {
        let target: Target
        let selection: ClosedRange<Double>
        let window: ClosedRange<Double>
    }

    private struct StripRequest: Equatable {
        let storyboard: TwitchVODStoryboard?
        let window: ClosedRange<Double>
        let count: Int
    }

    @State private var frames: [CGImage?] = []
    @State private var drag: Drag?
    @GestureState private var dragging = false

    private var window: ClosedRange<Double> {
        drag?.window ?? TwitchVODLayout.trimWindow(start: rangeStart, end: rangeEnd, duration: duration)
    }

    private var isExtracting: Bool {
        if case .extracting = extractionState { return true }
        return false
    }

    private var muteWarning: String? {
        if mutedSegments.contains(where: { $0.offset <= rangeStart && $0.end >= rangeEnd }) {
            return Copy.TwitchVOD.clipFullyMuted
        }
        return mutedSegments.contains { $0.overlaps(start: rangeStart, end: rangeEnd) }
            ? Copy.TwitchVOD.clipMuted : nil
    }

    var body: some View {
        VStack(spacing: 6) {
            header
            filmstrip
                .disabled(isExtracting)
                .allowsHitTesting(!isExtracting)
            if let muteWarning {
                Label(muteWarning, systemImage: Symbol.Twitch.muted)
                    .font(CobaltType.captionSmall)
                    .foregroundStyle(Self.coral)
                    .accessibilityIdentifier("twitch.vod.range.mutedWarning")
            }
            if case .extracting(let progress, let stage) = extractionState {
                HStack {
                    ProgressView(value: progress) { Text(stage).lineLimit(1) }
                        .tint(Self.accent)
                    Button(Copy.Editor.cancel, action: onCancelExtract)
                        .frame(minHeight: Metrics.hit)
                }
                .font(CobaltType.captionSmall)
            } else {
                if case .failed(let message) = extractionState {
                    Text(message)
                        .font(CobaltType.captionSmall)
                        .foregroundStyle(Self.coral)
                        .lineLimit(2)
                }
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 16) {
                        edges.frame(minWidth: 352)
                        editButton.frame(width: 168)
                    }
                    VStack(spacing: 8) {
                        edges
                        editButton
                    }
                }
            }
        }
        .buttonStyle(.plain)
        .foregroundStyle(.white)
        .accessibilityIdentifier("twitch.vod.trim")
    }

    private var header: some View {
        HStack(spacing: 0) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    Text(Copy.TwitchVOD.trimClip)
                        .font(Font.cobalt(15, .semibold))
                    length
                }
                length
            }
            Spacer(minLength: 0)
            ViewThatFits(in: .horizontal) {
                Text(Copy.TwitchVOD.rangeDragHint)
                    .foregroundStyle(Color.white.opacity(0.65))
                    .font(CobaltType.captionSmall)
                Color.clear.frame(width: 0, height: 0)
            }
            Spacer(minLength: 0)
            preset(30)
            preset(60)
            Button(action: onReset) {
                Image(systemName: Symbol.Twitch.resetRange)
                    .frame(width: Metrics.hit, height: Metrics.hit)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("reset selection")
            .disabled(isExtracting)
            Button(action: onClose) {
                Image(systemName: Symbol.Twitch.close)
                    .frame(width: Metrics.hit, height: Metrics.hit)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(Copy.Twitch.close)
        }
        .font(.system(size: 14, weight: .semibold))
        .lineLimit(1)
    }

    private var length: some View {
        Text(Copy.TwitchVOD.trimClock(rangeEnd - rangeStart))
            .font(.system(size: 14, weight: .semibold, design: .monospaced))
            .foregroundStyle(Self.gold)
            .accessibilityLabel("selection length")
            .accessibilityValue(Copy.TwitchVOD.trimClock(rangeEnd - rangeStart))
            .layoutPriority(1)
    }

    private func preset(_ seconds: Int) -> some View {
        let selected = abs(rangeEnd - rangeStart - Double(seconds)) < 0.05
        return Button {
            onApplyPreset(Double(seconds))
        } label: {
            Text("\(seconds)s")
                .foregroundStyle(selected ? Self.gold : Color.white.opacity(0.75))
                .frame(width: Metrics.hit, height: Metrics.hit)
                .contentShape(Rectangle())
        }
        .disabled(isExtracting)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    // MARK: - Storyboard and precise trim

    private var filmstrip: some View {
        GeometryReader { geo in
            let width = max(1, geo.size.width - 2 * Self.gripWidth)
            let count = min(16, max(4, Int(ceil(width / 80))))
            let request = StripRequest(storyboard: storyboard, window: window, count: count)
            let start = x(rangeStart, width: width)
            let end = x(rangeEnd, width: width)
            ZStack(alignment: .leading) {
                tiles(request, width: width)
                    .offset(x: Self.gripWidth)
                Rectangle().fill(Color.black.opacity(0.62)).frame(width: start)
                Rectangle().fill(Color.black.opacity(0.62))
                    .frame(width: max(0, geo.size.width - end))
                    .offset(x: end)
                marks(width: width)
                Rectangle()
                    .strokeBorder(Self.gold, lineWidth: 2)
                    .frame(width: max(1, end - start))
                    .offset(x: start)
                grip(isOut: false).offset(x: start - Self.gripWidth)
                grip(isOut: true).offset(x: end)
                if window.contains(playhead) {
                    Rectangle().fill(.white).frame(width: 2)
                        .shadow(color: .black, radius: 2)
                        .offset(x: x(playhead, width: width) - 1)
                        .accessibilityHidden(true)
                }
            }
            .frame(width: geo.size.width, height: Self.stripHeight, alignment: .leading)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .contentShape(Rectangle())
            .gesture(scrub(width: width))
        }
        .frame(height: Self.stripHeight)
        .onChange(of: dragging) { _, active in
            if !active { drag = nil }
        }
    }

    private func x(_ seconds: Double, width: CGFloat) -> CGFloat {
        let fraction = (seconds - window.lowerBound) / (window.upperBound - window.lowerBound)
        return Self.gripWidth + width * CGFloat(min(1, max(0, fraction)))
    }

    private func tiles(_ request: StripRequest, width: CGFloat) -> some View {
        HStack(spacing: 0) {
            ForEach(0..<request.count, id: \.self) { index in
                Group {
                    if frames.indices.contains(index), let frame = frames[index] {
                        Image(decorative: frame, scale: 1).resizable().scaledToFill()
                    } else {
                        Color.white.opacity(index.isMultiple(of: 2) ? 0.09 : 0.13)
                    }
                }
                .frame(width: width / CGFloat(request.count), height: Self.stripHeight)
                .clipped()
            }
        }
        .frame(width: width, height: Self.stripHeight)
        .clipped()
        .accessibilityHidden(true)
        .task(id: request) {
            guard let storyboard = request.storyboard else {
                frames = []
                return
            }
            let result = await TwitchVODStoryboardLoader.shared.stripFrames(
                for: storyboard, startSeconds: request.window.lowerBound,
                endSeconds: request.window.upperBound, count: request.count
            )
            if !Task.isCancelled { frames = result }
        }
    }

    private func marks(width: CGFloat) -> some View {
        let buckets = hype.buckets(inStart: window.lowerBound, end: window.upperBound)
        return Canvas { context, size in
            for bucket in buckets where bucket.coverage != .unknown {
                let mid = (bucket.startSeconds + bucket.endSeconds) / 2
                guard window.contains(mid) else { continue }
                let height = max(2, CGFloat(bucket.normalizedIntensity) * 16)
                let bar = CGRect(x: x(mid, width: width), y: size.height - height - 4, width: 2, height: height)
                context.fill(Path(bar), with: .color(Self.gold.opacity(0.8)))
            }
            for segment in mutedSegments where segment.overlaps(start: window.lowerBound, end: window.upperBound) {
                let low = x(segment.offset, width: width)
                let stripe = CGRect(x: low, y: size.height - 8, width: max(2, x(segment.end, width: width) - low), height: 5)
                context.fill(Path(stripe), with: .color(Self.coral))
            }
        }
        .accessibilityHidden(true)
    }

    private func grip(isOut: Bool) -> some View {
        RoundedRectangle(cornerRadius: 4, style: .continuous)
            .fill(Self.gold)
            .frame(width: Self.gripWidth)
            .overlay { Capsule().fill(Color.black.opacity(0.76)).frame(width: 3, height: 20) }
            .accessibilityElement()
            .accessibilityLabel(isOut ? Copy.TwitchVOD.markOut : Copy.TwitchVOD.markIn)
            .accessibilityValue(Copy.TwitchVOD.trimClock(isOut ? rangeEnd : rangeStart))
            .accessibilityAdjustableAction { direction in
                let current = isOut ? rangeEnd : rangeStart
                move(isOut: isOut, to: current + (direction == .increment ? 1 : -1))
            }
    }

    /// One fixed coordinate space. Even for a tiny selection, the closest grip wins.
    /// The window and initial times stay fixed until the gesture ends or cancels.
    private func scrub(width: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .updating($dragging) { _, active, _ in active = true }
            .onChanged { value in
                if drag == nil {
                    let distanceIn = abs(value.startLocation.x - x(rangeStart, width: width) + Self.gripWidth / 2)
                    let distanceOut = abs(value.startLocation.x - x(rangeEnd, width: width) - Self.gripWidth / 2)
                    let target: Target = min(distanceIn, distanceOut) > Metrics.hit / 2
                        ? .playhead : (distanceIn < distanceOut ? .start : .end)
                    drag = Drag(target: target, selection: rangeStart...rangeEnd, window: window)
                }
                guard let drag else { return }
                let span = drag.window.upperBound - drag.window.lowerBound
                if drag.target == .playhead {
                    let fraction = min(1, max(0, (value.location.x - Self.gripWidth) / width))
                    onSeekPlayhead(drag.window.lowerBound + Double(fraction) * span)
                } else {
                    let isOut = drag.target == .end
                    let initial = isOut ? drag.selection.upperBound : drag.selection.lowerBound
                    let time = initial + Double(value.translation.width / width) * span
                    let snapped = min(drag.window.upperBound, max(drag.window.lowerBound, (time * 10).rounded() / 10))
                    move(isOut: isOut, to: snapped)
                }
            }
            .onEnded { _ in drag = nil }
    }

    private func move(isOut: Bool, to target: Double) {
        let time = TwitchVODLayout.trimEdge(
            isOut: isOut, target: target, start: rangeStart, end: rangeEnd, duration: duration
        )
        if isOut { rangeEnd = time } else { rangeStart = time }
        onSeekPlayhead(time)
    }

    // MARK: - Mark, audition and edit

    private var edges: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                stepper(isOut: false)
                stepper(isOut: true)
            }
            VStack(spacing: 6) {
                stepper(isOut: false)
                stepper(isOut: true)
            }
        }
    }

    private func stepper(isOut: Bool) -> some View {
        let seconds = isOut ? rangeEnd : rangeStart
        let label = isOut ? Copy.TwitchVOD.markOut : Copy.TwitchVOD.markIn
        return HStack(spacing: 0) {
            Button { move(isOut: isOut, to: seconds - 1) } label: {
                Image(systemName: "minus").frame(width: Metrics.hit, height: Metrics.hit)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("\(label) minus one second")
            Button(action: isOut ? onMarkOut : onMarkIn) {
                VStack(spacing: 1) {
                    Text(label.uppercased())
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(Self.gold)
                    Text(Copy.TwitchVOD.trimClock(seconds))
                        .font(.system(size: 12, weight: .semibold, design: .monospaced))
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, minHeight: Metrics.hit)
                .contentShape(Rectangle())
            }
            .accessibilityHint("set \(label) at playhead")
            Button { move(isOut: isOut, to: seconds + 1) } label: {
                Image(systemName: "plus").frame(width: Metrics.hit, height: Metrics.hit)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("\(label) plus one second")
        }
        .font(.system(size: 13, weight: .medium))
        .background(Color.white.opacity(0.075), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private var editButton: some View {
        Button(action: onEditClip) {
            HStack(spacing: 6) {
                Text(Copy.TwitchVOD.editSelection)
                Image(systemName: "arrow.right")
            }
            .font(Font.cobalt(14, .semibold))
            .foregroundStyle(Color(hex: 0x211239))
            .frame(maxWidth: .infinity, minHeight: Metrics.hit)
            .background(Self.accent, in: Capsule())
        }
        .accessibilityIdentifier("twitch.vod.range.editClip")
    }
}
