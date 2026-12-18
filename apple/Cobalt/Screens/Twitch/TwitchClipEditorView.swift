@preconcurrency import AVFoundation
import CobaltKit
import CoreMedia
import SwiftUI
#if os(macOS)
import AppKit
#endif

// Fable Station 3: Interactive Split-Frame (Region A / B) + Synced Chat Editor.
//
// Lets Harmony frame 16:9 Region A & B into a 9:16 portrait edit with live synced chat,
// then either:
//   1. `send to studio` (NO RENDER — uploads unrendered 16:9 clip + lightweight transparent chat GIF
//      and opens a real Cobalt Editor v2 project with Lane 0 = B, Lane 1 = A, Lane 2 = Chat), OR
//   2. `render` (exports a 9:16 1080×1920 composite MP4 straight to the Private Library).

struct TwitchClipEditorView: View {
    let model: AppModel
    let draftID: String
    /// Optional callback for VOD clips: closes the editor and reopens the VOD Range drawer at `(start, end)`.
    var onAdjustRange: ((Double, Double) -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @State private var player: AVPlayer?
    @State private var chatLog: RecordedChatLog?
    @State private var playhead: Double = 0
    @State private var isPlaying = false
    private enum ActiveDrag {
        case moveRegion(region: TwitchClipRegionID, startRect: NormalizedRect, preservingWidth: Double)
        case resizeRegion(region: TwitchClipRegionID, corner: TwitchClipResizeCorner, startRect: NormalizedRect)
        case panSlot(region: TwitchClipRegionID, startRect: NormalizedRect, preservingWidth: Double)
        case movePiP(startBox: TwitchClipPiPBox)
        case splitSeam
    }

    private static let sourceFrameSpace = "twitch.clip.sourceFrame"
    private static let canvasPreviewSpace = "twitch.clip.canvasPreview"

    @State private var selectedRegion: TwitchClipRegionID = .a
    @State private var activeDrag: ActiveDrag?
    @State private var activeZoom: (region: TwitchClipRegionID, startRect: NormalizedRect)?
    @State private var isScrubbing = false
    @State private var renaming = false
    @State private var renameText = ""
    @State private var localNotice: String?
    @State private var localError: String?
    @State private var localExportProgress: Double?
    @State private var shareFileURLs: [URL] = []
    @State private var lastExportedURL: URL?
    @State private var timeObserver: Any?
    @State private var endObserver: NSObjectProtocol?
    @State private var audioSuppressionToken: UUID?
    @State private var vodAudioSuppressionToken: UUID?
    @State private var audioSessionClaimID = "twitch.clip.editor.\(UUID().uuidString)"

    private var store: TwitchClipDraftStore { model.twitchClips }
    private var draft: TwitchClipDraft? { store.draft(id: draftID) }

    private var isDraggingSeam: Bool {
        if case .splitSeam = activeDrag { return true }
        return false
    }

    private var isInteractingWithCanvas: Bool {
        activeDrag != nil || activeZoom != nil
    }

    private func isActivelyEditingSlot(_ region: TwitchClipRegionID) -> Bool {
        if case .panSlot(let activeRegion, _, _) = activeDrag, activeRegion == region {
            return true
        }
        return activeZoom?.region == region
    }

    var body: some View {
        Group {
            if let draft {
                editorContent(draft)
            } else {
                VStack(spacing: 12) {
                    Text(Copy.Twitch.draftsEmptyTitle)
                        .font(CobaltType.bodySemibold)
                        .foregroundStyle(CobaltColor.text)
                    Button(Copy.Twitch.close) { dismiss() }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(CobaltColor.bg)
            }
        }
        .interactiveDismissDisabled(isInteractingWithCanvas || isScrubbing)
        .onAppear {
            if audioSuppressionToken == nil {
                audioSuppressionToken = TwitchPlayerHost.shared.beginAudioSuppression()
            }
            if vodAudioSuppressionToken == nil {
                vodAudioSuppressionToken = TwitchVODPlayerHost.shared.beginAudioSuppression()
            }
            AudioSessionCoordinator.shared.claim(audioSessionClaimID, kind: .playback(allowsPiP: false))
        }
        .onChange(of: draftID) { _, _ in
            activeDrag = nil
            activeZoom = nil
        }
        .task(id: draftID) {
            await loadDraftMedia()
        }
        .onDisappear {
            activeDrag = nil
            activeZoom = nil
            tearDownPlayer()
            AudioSessionCoordinator.shared.release(audioSessionClaimID)
            if let token = audioSuppressionToken {
                audioSuppressionToken = nil
                TwitchPlayerHost.shared.endAudioSuppression(token: token)
            }
            if let token = vodAudioSuppressionToken {
                vodAudioSuppressionToken = nil
                TwitchVODPlayerHost.shared.endAudioSuppression(token: token)
            }
            if let url = lastExportedURL {
                lastExportedURL = nil
                store.cleanupExportFile(at: url)
            }
            store.flushPendingSave()
        }
        .alert(Copy.Twitch.renameDraftTitle, isPresented: $renaming) {
            TextField(Copy.Editor.renamePlaceholder, text: $renameText)
            Button(Copy.Editor.rename.replacingOccurrences(of: "…", with: "")) {
                store.rename(draftID: draftID, to: renameText)
            }
            Button(Copy.Editor.cancel, role: .cancel) {}
        }
    }

    // MARK: - Main Editor Layout

    private func editorContent(_ draft: TwitchClipDraft) -> some View {
        GeometryReader { geo in
            let isWide = geo.size.width >= 820
            let isLandscape = draft.edit.orientation == .landscape
            VStack(spacing: 0) {
                topBar(draft)
                    .zIndex(10)
                Divider().overlay(CobaltColor.border.opacity(0.6))

                statusBanner(for: draft)
                    .zIndex(9)

                if isWide {
                    HStack(alignment: .top, spacing: 16) {
                        if isLandscape {
                            ScrollView {
                                VStack(alignment: .leading, spacing: 14) {
                                    canvasPreviewColumn(draft, maxHeight: max(280, geo.size.height - 280))
                                    presetStrip(draft)
                                    if draft.edit.layout != .single {
                                        sourceFrameSection(draft)
                                    }
                                }
                                .padding(14)
                            }
                            .scrollDisabled(isInteractingWithCanvas)
                            .frame(maxWidth: .infinity)
                        } else {
                            ScrollView {
                                VStack(alignment: .leading, spacing: 14) {
                                    sourceFrameSection(draft)
                                    presetStrip(draft)
                                }
                                .padding(14)
                            }
                            .scrollDisabled(isInteractingWithCanvas)
                            .frame(maxWidth: .infinity)

                            canvasPreviewColumn(draft, maxHeight: max(320, geo.size.height - 220))
                                .frame(width: min(300, max(230, geo.size.width * 0.28)))
                                .padding(.vertical, 12)
                        }

                        ScrollView {
                            chatInspector(draft)
                                .padding(14)
                        }
                        .frame(width: min(320, max(260, geo.size.width * 0.28)))
                    }
                    .frame(maxHeight: .infinity)
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 16) {
                            if isLandscape {
                                canvasPreviewColumn(draft, maxHeight: 240)
                                presetStrip(draft)
                                if draft.edit.layout != .single {
                                    sourceFrameSection(draft)
                                }
                            } else if geo.size.width < 520 {
                                canvasPreviewColumn(draft, maxHeight: 330)
                                    .frame(maxWidth: .infinity)
                                sourceFrameSection(draft)
                                presetStrip(draft)
                            } else {
                                HStack(alignment: .top, spacing: 12) {
                                    canvasPreviewColumn(draft, maxHeight: 330)
                                        .frame(width: min(210, geo.size.width * 0.40))
                                    VStack(alignment: .leading, spacing: 10) {
                                        sourceFrameSection(draft)
                                    }
                                    .frame(maxWidth: .infinity)
                                }
                                presetStrip(draft)
                            }
                            chatInspector(draft)
                        }
                        .padding(12)
                    }
                    .scrollDisabled(isInteractingWithCanvas)
                }

                Divider().overlay(CobaltColor.border.opacity(0.6))
                timelineDock(draft)
                    .zIndex(8)
            }
            .background(CobaltColor.bg)
        }
        #if os(macOS)
        .frame(minWidth: 940, minHeight: 680)
        #endif
    }

    // MARK: - Top Bar (Title + Send to Studio + Render)

    private func topBar(_ draft: TwitchClipDraft) -> some View {
        HStack(spacing: 10) {
            Button {
                dismiss()
            } label: {
                Image(systemName: Symbol.Twitch.close)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(CobaltColor.text)
                    .frame(width: 32, height: 32)
                    .background(CobaltColor.elevated, in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Copy.Twitch.close)

            Button {
                renameText = draft.title
                renaming = true
            } label: {
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 5) {
                        Text(draft.title)
                            .font(CobaltType.bodySemibold)
                            .foregroundStyle(CobaltColor.text)
                            .lineLimit(1)
                        Image(systemName: "pencil")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(CobaltColor.caption)
                    }
                    Text("\(draft.channel) · \(TwitchClipDraftsSheet.clock(draft.effectiveDuration)) · \(Copy.Twitch.chatLines(draft.chatLineCount))")
                        .font(CobaltType.captionSmall)
                        .foregroundStyle(CobaltColor.caption)
                        .lineLimit(1)
                }
            }
            .buttonStyle(.plain)

            Spacer(minLength: 8)

            if draft.sourceVodID != nil,
               let onAdjustRange,
               let vodStart = draft.vodStartSeconds,
               let vodEnd = draft.vodEndSeconds {
                Button {
                    player?.pause()
                    isPlaying = false
                    onAdjustRange(vodStart, vodEnd)
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: Symbol.Twitch.adjustRange)
                            .font(.system(size: 11.5, weight: .semibold))
                        Text(Copy.TwitchVOD.adjustRange)
                            .font(CobaltType.captionSmall)
                            .fontWeight(.semibold)
                            .lineLimit(1)
                    }
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 7)
                    .background(CobaltColor.elevated, in: Capsule())
                    .foregroundStyle(CobaltColor.text)
                }
                .buttonStyle(.plain)
                .disabled(store.isExporting || localExportProgress != nil)
                .accessibilityIdentifier("twitch.clip.adjustRange")
            }

            if model.editor.isAvailable {
                Button {
                    triggerSendToStudio(draft)
                } label: {
                    HStack(spacing: 6) {
                        if case .sendingToStudio(let id, _) = store.exportState, id == draft.id {
                            ProgressView().controlSize(.mini)
                        } else {
                            Image(systemName: Symbol.Twitch.sendToStudio)
                                .font(.system(size: 12, weight: .semibold))
                        }
                        Text(Copy.Twitch.sendToStudio)
                            .font(CobaltType.captionSmall)
                            .fontWeight(.semibold)
                            .lineLimit(1)
                    }
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(TwitchClipPalette.chatPurple.opacity(0.20), in: Capsule())
                    .overlay(Capsule().stroke(TwitchClipPalette.chatPurple.opacity(0.55), lineWidth: 1))
                    .foregroundStyle(TwitchClipPalette.chatPurple)
                }
                .buttonStyle(.plain)
                .disabled(store.isExporting || localExportProgress != nil)
                .help(Copy.Twitch.sendToStudioSub)
                .accessibilityIdentifier("twitch.clip.sendToStudio")
            }

            Menu {
                #if os(iOS)
                Button(Copy.TwitchVOD.saveToPhotos, systemImage: Symbol.Twitch.photos) {
                    triggerSaveToPhotos(draft)
                }
                Button(Copy.TwitchVOD.shareClip, systemImage: Symbol.Twitch.share) {
                    triggerShareMP4(draft)
                }
                #else
                Button(Copy.TwitchVOD.saveToFiles, systemImage: Symbol.Twitch.photos) {
                    triggerSaveToFilesMac(draft)
                }
                Button(Copy.TwitchVOD.shareClip, systemImage: Symbol.Twitch.share) {
                    triggerShareMP4(draft)
                }
                #endif
            } label: {
                Image(systemName: Symbol.Twitch.share)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(CobaltColor.text)
                    .frame(width: 32, height: 32)
                    .background(CobaltColor.elevated, in: Circle())
            }
            .buttonStyle(.plain)
            .disabled(store.isExporting || localExportProgress != nil)
            .background(GalleryFileShare(fileURLs: $shareFileURLs))
            .accessibilityLabel(Copy.TwitchVOD.shareClip)
            .accessibilityIdentifier("twitch.clip.exportMenu")

            Button {
                triggerRender(draft)
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: Symbol.Twitch.renderExport)
                        .font(.system(size: 12, weight: .semibold))
                    Text(Copy.Twitch.renderVideo)
                        .font(CobaltType.captionSmall)
                        .fontWeight(.semibold)
                        .lineLimit(1)
                }
                .fixedSize(horizontal: true, vertical: false)
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .background(CobaltColor.linkBlue, in: Capsule())
                .foregroundStyle(.white)
            }
            .buttonStyle(.plain)
            .disabled(store.isExporting || localExportProgress != nil)
            .accessibilityIdentifier("twitch.clip.render")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    @ViewBuilder
    private func statusBanner(for draft: TwitchClipDraft) -> some View {
        if let activeJob = store.activeRenderJob(for: draft.id) {
            VStack(spacing: 4) {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(Self.renderStageLabel(activeJob))
                        .font(CobaltType.captionSmall)
                        .foregroundStyle(CobaltColor.text)
                    Spacer()
                    if let frac = activeJob.fraction {
                        Text("\(Int((frac * 100).rounded()))%")
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .foregroundStyle(CobaltColor.linkBlue)
                    }
                    Button(Copy.Editor.cancel) {
                        store.cancelRender(id: activeJob.id)
                    }
                    .font(CobaltType.captionSmall)
                    .foregroundStyle(CobaltColor.caption)
                    .buttonStyle(.plain)
                }
                if let frac = activeJob.fraction {
                    ProgressView(value: frac)
                        .tint(CobaltColor.linkBlue)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
            .background(CobaltColor.linkBlue.opacity(0.10))
        }

        switch store.exportState {
        case .sendingToStudio(let id, let stage) where id == draft.id:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(stage)
                    .font(CobaltType.captionSmall)
                    .foregroundStyle(TwitchClipPalette.chatPurple)
                Spacer()
                Text(Copy.Twitch.sendToStudioSub)
                    .font(CobaltType.captionSmall)
                    .foregroundStyle(CobaltColor.caption)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
            .background(TwitchClipPalette.chatPurple.opacity(0.12))

        case .failed(let id, let message) where id == draft.id:
            HStack(spacing: 8) {
                Image(systemName: Symbol.Twitch.warn)
                    .foregroundStyle(CobaltColor.errorText)
                Text(message)
                    .font(CobaltType.captionSmall)
                    .foregroundStyle(CobaltColor.errorText)
                Spacer()
                Button(Copy.Twitch.close) { store.clearExportState() }
                    .font(CobaltType.captionSmall)
                    .buttonStyle(.plain)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
            .background(CobaltColor.errorText.opacity(0.12))

        case .done(let id, let message) where id == draft.id:
            HStack(spacing: 8) {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(CobaltColor.success)
                Text(message)
                    .font(CobaltType.captionSmall)
                    .foregroundStyle(CobaltColor.success)
                Spacer()
                Button(Copy.Twitch.close) { store.clearExportState() }
                    .font(CobaltType.captionSmall)
                    .buttonStyle(.plain)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
            .background(CobaltColor.success.opacity(0.12))

        default:
            if let prog = localExportProgress {
                VStack(spacing: 4) {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(Copy.TwitchVOD.exportingLocal)
                            .font(CobaltType.captionSmall)
                            .foregroundStyle(CobaltColor.text)
                        Spacer()
                        Text("\(Int((prog * 100).rounded()))%")
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .foregroundStyle(CobaltColor.linkBlue)
                    }
                    ProgressView(value: prog)
                        .tint(CobaltColor.linkBlue)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .background(CobaltColor.linkBlue.opacity(0.10))
            } else if let localError {
                HStack(spacing: 8) {
                    Image(systemName: Symbol.Twitch.warn)
                        .foregroundStyle(CobaltColor.errorText)
                    Text(localError)
                        .font(CobaltType.captionSmall)
                        .foregroundStyle(CobaltColor.errorText)
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .background(CobaltColor.errorText.opacity(0.12))
            } else if let localNotice {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(CobaltColor.success)
                    Text(localNotice)
                        .font(CobaltType.captionSmall)
                        .foregroundStyle(CobaltColor.success)
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .background(CobaltColor.success.opacity(0.12))
            }
        }
    }

    // MARK: - 16:9 Source Frame Picker (Region A & B Aspect-Locked Boxes)

    private func sourceFrameSection(_ draft: TwitchClipDraft) -> some View {
        let srcAspect = max(0.5, draft.sourceAspect)
        let showsA = draft.edit.layout != .single
        let effectiveSelected: TwitchClipRegionID = showsA ? selectedRegion : .b
        let handleBleed: CGFloat = 14
        let regions: [TwitchClipRegionID] = showsA ? [.b, .a] : [.b]

        return VStack(alignment: .leading, spacing: 6) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    if showsA {
                        regionLegendChip(.a, label: Copy.Twitch.regionALabel, color: TwitchClipPalette.regionA)
                    }
                    regionLegendChip(.b, label: Copy.Twitch.regionBLabel, color: TwitchClipPalette.regionB)
                }
            }

            Color.clear
                .aspectRatio(srcAspect, contentMode: .fit)
                .padding(handleBleed)
                .overlay {
                    GeometryReader { geo in
                        let outerSize = geo.size
                        let videoSize = CGSize(
                            width: max(1, outerSize.width - handleBleed * 2),
                            height: max(1, outerSize.height - handleBleed * 2)
                        )
                        let selectedCrop = TwitchClipTimelineBridge.cropRect(
                            for: effectiveSelected,
                            config: draft.edit,
                            sourceAspect: srcAspect
                        )

                        ZStack(alignment: .topLeading) {
                            Group {
                                if let player {
                                    EditorPlayerView(player: player)
                                } else {
                                    TwitchClipDraftThumbnail(model: model, draft: draft, maxPixel: 720)
                                }
                            }
                            .frame(width: videoSize.width, height: videoSize.height)
                            .clipShape(.rect(cornerRadius: 10))
                            .overlay(
                                RoundedRectangle(cornerRadius: 10)
                                    .stroke(CobaltColor.border.opacity(0.8), lineWidth: 1)
                            )
                            .offset(x: handleBleed, y: handleBleed)
                            .allowsHitTesting(false)
                            .zIndex(0)

                            // Stable ForEach order keeps active drag gestures alive when selection switches;
                            // zIndex raises the selected region cleanly above the unselected region.
                            ForEach(regions, id: \.self) { region in
                                let crop = TwitchClipTimelineBridge.cropRect(
                                    for: region,
                                    config: draft.edit,
                                    sourceAspect: srcAspect
                                )
                                regionBox(
                                    region: region,
                                    crop: crop,
                                    videoSize: videoSize,
                                    handleBleed: handleBleed,
                                    draft: draft,
                                    isSelected: effectiveSelected == region
                                )
                                .zIndex(effectiveSelected == region ? 2 : 1)
                            }

                            // 4 unclipped 44pt aspect-locked corner handles on the selected region.
                            ForEach(TwitchClipResizeCorner.allCases, id: \.self) { corner in
                                cornerResizeHandle(
                                    corner: corner,
                                    region: effectiveSelected,
                                    crop: selectedCrop,
                                    videoSize: videoSize,
                                    outerSize: outerSize,
                                    handleBleed: handleBleed,
                                    srcAspect: srcAspect,
                                    draft: draft
                                )
                                .zIndex(4)
                            }
                        }
                        .frame(width: outerSize.width, height: outerSize.height, alignment: .topLeading)
                        .coordinateSpace(.named(Self.sourceFrameSpace))
                    }
                }

            Text(Copy.Twitch.sourcePickerHint)
                .font(CobaltType.captionSmall)
                .foregroundStyle(CobaltColor.caption)
        }
    }

    private func regionLegendChip(_ region: TwitchClipRegionID, label: String, color: Color) -> some View {
        let active = selectedRegion == region
        return Button {
            selectedRegion = region
        } label: {
            HStack(spacing: 5) {
                Circle()
                    .fill(color)
                    .frame(width: 7, height: 7)
                Text(label)
                    .font(CobaltType.captionSmall)
                    .fontWeight(active ? .semibold : .regular)
                    .foregroundStyle(active ? CobaltColor.text : CobaltColor.caption)
                    .lineLimit(1)
            }
            .fixedSize(horizontal: true, vertical: false)
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(active ? color.opacity(0.18) : CobaltColor.elevated.opacity(0.65), in: Capsule())
            .overlay(Capsule().stroke(active ? color.opacity(0.75) : .clear, lineWidth: 1))
        }
        .buttonStyle(.plain)
    }

    private func regionBox(
        region: TwitchClipRegionID,
        crop: NormalizedRect,
        videoSize: CGSize,
        handleBleed: CGFloat,
        draft: TwitchClipDraft,
        isSelected: Bool
    ) -> some View {
        let color = region == .a ? TwitchClipPalette.regionA : TwitchClipPalette.regionB
        let boxW = max(24, CGFloat(crop.w) * videoSize.width)
        let boxH = max(24, CGFloat(crop.h) * videoSize.height)
        let boxX = handleBleed + CGFloat(crop.x) * videoSize.width
        let boxY = handleBleed + CGFloat(crop.y) * videoSize.height

        return ZStack(alignment: .topLeading) {
            Rectangle()
                .fill(color.opacity(isSelected ? 0.18 : 0.08))
                .overlay(
                    Rectangle()
                        .stroke(color, lineWidth: isSelected ? 2.5 : 1.5)
                )

            // Corner badge A / B
            Text(region.rawValue)
                .font(.system(size: 11, weight: .bold, design: .rounded))
                .foregroundStyle(.black)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(color, in: .rect(cornerRadius: 4))
                .padding(4)
                .allowsHitTesting(false)
        }
        .frame(width: boxW, height: boxH)
        .contentShape(Rectangle())
        .highPriorityGesture(
            DragGesture(minimumDistance: 0, coordinateSpace: .named(Self.sourceFrameSpace))
                .onChanged { value in
                    selectedRegion = region
                    let startRect: NormalizedRect
                    let preservingWidth: Double
                    if case .moveRegion(let activeRegion, let rect, let width) = activeDrag, activeRegion == region {
                        startRect = rect
                        preservingWidth = width
                    } else {
                        startRect = crop
                        preservingWidth = draft.edit.target(for: region).w
                        activeDrag = .moveRegion(region: region, startRect: crop, preservingWidth: preservingWidth)
                    }
                    guard value.translation.width != 0 || value.translation.height != 0 else { return }
                    let dx = Double(value.translation.width) / max(1, Double(videoSize.width))
                    let dy = Double(value.translation.height) / max(1, Double(videoSize.height))
                    let nextTarget = TwitchClipTimelineBridge.movedTarget(
                        from: startRect,
                        preservingWidth: preservingWidth,
                        deltaX: dx,
                        deltaY: dy
                    )
                    store.updateEdit(draftID: draft.id) { edit in
                        edit.setTarget(nextTarget, for: region)
                    }
                }
                .onEnded { _ in
                    activeDrag = nil
                }
        )
        .offset(x: boxX, y: boxY)
    }

    private func cornerResizeHandle(
        corner: TwitchClipResizeCorner,
        region: TwitchClipRegionID,
        crop: NormalizedRect,
        videoSize: CGSize,
        outerSize: CGSize,
        handleBleed: CGFloat,
        srcAspect: Double,
        draft: TwitchClipDraft
    ) -> some View {
        let color = region == .a ? TwitchClipPalette.regionA : TwitchClipPalette.regionB
        let isRight = corner == .topRight || corner == .bottomRight
        let isBottom = corner == .bottomLeft || corner == .bottomRight
        let cornerX = handleBleed + CGFloat(isRight ? crop.maxX : crop.x) * videoSize.width
        let cornerY = handleBleed + CGFloat(isBottom ? crop.maxY : crop.y) * videoSize.height
        let biasX: CGFloat = isRight ? 8 : -8
        let biasY: CGFloat = isBottom ? 8 : -8
        let hitCenterX = min(max(22, cornerX + biasX), max(22, outerSize.width - 22))
        let hitCenterY = min(max(22, cornerY + biasY), max(22, outerSize.height - 22))
        let isActiveCorner: Bool = {
            if case .resizeRegion(let activeRegion, let activeCorner, _) = activeDrag {
                return activeRegion == region && activeCorner == corner
            }
            return false
        }()

        return ZStack {
            Circle()
                .fill(color)
                .overlay(Circle().stroke(.black.opacity(0.75), lineWidth: 1.5))
                .frame(width: isActiveCorner ? 18 : 14, height: isActiveCorner ? 18 : 14)
                .shadow(color: .black.opacity(0.45), radius: 2, y: 1)
                .offset(x: cornerX - hitCenterX, y: cornerY - hitCenterY)
                .allowsHitTesting(false)
        }
        .frame(width: 44, height: 44)
        .contentShape(Rectangle())
        .highPriorityGesture(
            DragGesture(minimumDistance: 0, coordinateSpace: .named(Self.sourceFrameSpace))
                .onChanged { value in
                    selectedRegion = region
                    let startRect: NormalizedRect
                    if case .resizeRegion(let activeRegion, let activeCorner, let rect) = activeDrag,
                       activeRegion == region, activeCorner == corner {
                        startRect = rect
                    } else {
                        startRect = crop
                        activeDrag = .resizeRegion(region: region, corner: corner, startRect: crop)
                    }
                    guard value.translation.width != 0 || value.translation.height != 0 else { return }
                    let dx = Double(value.translation.width) / max(1, Double(videoSize.width))
                    let dy = Double(value.translation.height) / max(1, Double(videoSize.height))
                    let nextTarget = TwitchClipTimelineBridge.resizedTarget(
                        from: startRect,
                        corner: corner,
                        deltaX: dx,
                        deltaY: dy,
                        region: region,
                        config: draft.edit,
                        sourceAspect: srcAspect
                    )
                    store.updateEdit(draftID: draft.id) { edit in
                        edit.setTarget(nextTarget, for: region)
                    }
                }
                .onEnded { _ in
                    activeDrag = nil
                }
        )
        .offset(x: hitCenterX - 22, y: hitCenterY - 22)
    }

    // MARK: - Orientation + Layout Preset Strip + Remove Split / Swap A ⇅ B

    private func presetStrip(_ draft: TwitchClipDraft) -> some View {
        let edit = draft.edit
        let isLandscape = edit.orientation == .landscape
        return VStack(alignment: .leading, spacing: 8) {
            // Canvas Orientation: 9:16 Portrait vs 16:9 Landscape
            HStack(spacing: 6) {
                orientationChip(
                    Copy.Twitch.orientationPortrait,
                    icon: "rectangle.portrait",
                    active: !isLandscape
                ) {
                    store.updateEdit(draftID: draft.id) { cfg in
                        cfg.orientation = .portrait
                    }
                }
                orientationChip(
                    Copy.Twitch.orientationLandscape,
                    icon: "rectangle",
                    active: isLandscape
                ) {
                    store.updateEdit(draftID: draft.id) { cfg in
                        cfg.orientation = .landscape
                        cfg.layout = .single
                        cfg.regionB = TwitchClipRegionTarget(cx: 0.5, cy: 0.5, w: 1.0)
                    }
                    selectedRegion = .b
                }
            }

            // Wrapped layout chips so Single / Remove Split are always visible without horizontal clipping.
            TwitchFlow(spacing: 6, lineSpacing: 6) {
                presetChip(
                    isLandscape ? Copy.Twitch.layoutFullFrame : Copy.Twitch.layoutSingle,
                    active: edit.layout == .single
                ) {
                    store.updateEdit(draftID: draft.id) { cfg in
                        cfg.layout = .single
                        if cfg.orientation == .landscape {
                            cfg.regionB = TwitchClipRegionTarget(cx: 0.5, cy: 0.5, w: 1.0)
                        }
                    }
                    selectedRegion = .b
                }
                presetChip(
                    Copy.Twitch.layoutSplit5050,
                    active: edit.layout == .split && abs(edit.splitRatio - 0.50) < 0.01
                ) {
                    store.updateEdit(draftID: draft.id) {
                        $0.layout = .split
                        $0.splitRatio = 0.50
                    }
                }
                if !isLandscape {
                    presetChip(
                        Copy.Twitch.layoutSplit4060,
                        active: edit.layout == .split && abs(edit.splitRatio - 0.40) < 0.01
                    ) {
                        store.updateEdit(draftID: draft.id) {
                            $0.layout = .split
                            $0.splitRatio = 0.40
                        }
                    }
                    presetChip(
                        Copy.Twitch.layoutSplit3565,
                        active: edit.layout == .split && abs(edit.splitRatio - 0.35) < 0.01
                    ) {
                        store.updateEdit(draftID: draft.id) {
                            $0.layout = .split
                            $0.splitRatio = 0.35
                        }
                    }
                }
                presetChip(
                    Copy.Twitch.layoutPiP,
                    active: edit.layout == .pip
                ) {
                    store.updateEdit(draftID: draft.id) { $0.layout = .pip }
                }

                if edit.layout == .split {
                    Button {
                        store.updateEdit(draftID: draft.id) { $0.topRegion = $0.topRegion.other }
                    } label: {
                        Label(Copy.Twitch.swapRegions, systemImage: Symbol.Twitch.swapVertical)
                            .font(CobaltType.captionSmall)
                            .fontWeight(.semibold)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(CobaltColor.elevated, in: Capsule())
                            .foregroundStyle(CobaltColor.text)
                    }
                    .buttonStyle(.plain)

                    Button {
                        store.updateEdit(draftID: draft.id) { $0.layout = .single }
                        selectedRegion = .b
                    } label: {
                        Label(Copy.Twitch.removeSplit, systemImage: "xmark")
                            .font(CobaltType.captionSmall)
                            .fontWeight(.semibold)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(CobaltColor.elevated, in: Capsule())
                            .foregroundStyle(CobaltColor.caption)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("twitch.clip.removeSplit")
                }
            }
        }
    }

    private func orientationChip(_ title: String, icon: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 11, weight: .semibold))
                Text(title)
                    .font(CobaltType.captionSmall)
                    .fontWeight(active ? .semibold : .regular)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(active ? CobaltColor.linkBlue.opacity(0.22) : CobaltColor.elevated, in: .rect(cornerRadius: 9))
            .overlay(RoundedRectangle(cornerRadius: 9).stroke(active ? CobaltColor.linkBlue : .clear, lineWidth: 1))
            .foregroundStyle(active ? CobaltColor.linkBlue : CobaltColor.text)
        }
        .buttonStyle(.plain)
    }

    private func presetChip(_ title: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(CobaltType.captionSmall)
                .fontWeight(active ? .semibold : .regular)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(active ? CobaltColor.linkBlue.opacity(0.22) : CobaltColor.elevated, in: Capsule())
                .overlay(Capsule().stroke(active ? CobaltColor.linkBlue : .clear, lineWidth: 1))
                .foregroundStyle(active ? CobaltColor.linkBlue : CobaltColor.text)
        }
        .buttonStyle(.plain)
    }

    // MARK: - Live Canvas Preview (9:16 Portrait or 16:9 Landscape + Synced Chat)

    private func canvasPreviewColumn(_ draft: TwitchClipDraft, maxHeight: CGFloat) -> some View {
        let isLandscape = draft.edit.orientation == .landscape
        let aspect = CGFloat(TwitchClipTimelineBridge.canvasAspect(for: draft.edit))

        return VStack(spacing: 6) {
            GeometryReader { geo in
                let size = geo.size
                let edit = draft.edit
                let slots = TwitchClipTimelineBridge.slots(for: edit)
                let bandH = TwitchClipTimelineBridge.bandHeight(for: edit)
                let bandW = TwitchClipTimelineBridge.bandWidth(for: edit)
                let videoAreaH = size.height * CGFloat(1.0 - bandH)
                let videoAreaW = size.width * CGFloat(1.0 - bandW)
                let pipRadius = CGFloat(TwitchClipTimelineBridge.pipCornerRadius(
                    canvasWidth: Double(size.width),
                    canvasHeight: Double(size.height)
                ))

                ZStack(alignment: .topLeading) {
                    Color.black

                    // Render each live cropped video slot (B then A)
                    ForEach(slots, id: \.region) { slot in
                        let crop = TwitchClipTimelineBridge.cropRect(
                            for: slot.region,
                            config: edit,
                            sourceAspect: draft.sourceAspect
                        )
                        let slotW = CGFloat(slot.rect.w) * size.width
                        let slotH = CGFloat(slot.rect.h) * size.height
                        let slotX = CGFloat(slot.rect.x) * size.width
                        let slotY = CGFloat(slot.rect.y) * size.height

                        croppedVideoSlot(
                            crop: crop,
                            slotSize: CGSize(width: slotW, height: slotH),
                            draft: draft
                        )
                        .clipShape(.rect(cornerRadius: slot.isPiP ? pipRadius : 0))
                        .overlay {
                            if slot.isPiP {
                                RoundedRectangle(cornerRadius: pipRadius)
                                    .stroke(TwitchClipPalette.regionA, lineWidth: selectedRegion == .a ? 2.5 : 1.5)
                                    .allowsHitTesting(false)
                            } else if isActivelyEditingSlot(slot.region) {
                                let color = slot.region == .a ? TwitchClipPalette.regionA : TwitchClipPalette.regionB
                                Rectangle()
                                    .stroke(color.opacity(0.9), lineWidth: 2)
                                    .allowsHitTesting(false)
                            }
                        }
                        .highPriorityGesture(
                            DragGesture(minimumDistance: 0, coordinateSpace: .named(Self.canvasPreviewSpace))
                                .onChanged { value in
                                    if slot.isPiP {
                                        selectedRegion = .a
                                        let startBox: TwitchClipPiPBox
                                        if case .movePiP(let box) = activeDrag {
                                            startBox = box
                                        } else {
                                            startBox = edit.pip
                                            activeDrag = .movePiP(startBox: edit.pip)
                                        }
                                        guard value.translation.width != 0 || value.translation.height != 0 else { return }
                                        let dx = Double(value.translation.width) / max(1, Double(size.width))
                                        let dy = Double(value.translation.height) / max(1, Double(size.height))
                                        let nextPiP = TwitchClipTimelineBridge.movedPiPBox(
                                            from: startBox,
                                            deltaX: dx,
                                            deltaY: dy,
                                            config: edit
                                        )
                                        store.updateEdit(draftID: draft.id) { cfg in
                                            cfg.pip = nextPiP
                                        }
                                    } else {
                                        guard activeZoom == nil else { return }
                                        selectedRegion = slot.region
                                        let startRect: NormalizedRect
                                        let preservingWidth: Double
                                        if case .panSlot(let activeRegion, let rect, let width) = activeDrag,
                                           activeRegion == slot.region {
                                            startRect = rect
                                            preservingWidth = width
                                        } else {
                                            startRect = crop
                                            preservingWidth = edit.target(for: slot.region).w
                                            activeDrag = .panSlot(
                                                region: slot.region,
                                                startRect: crop,
                                                preservingWidth: preservingWidth
                                            )
                                        }
                                        guard value.translation.width != 0 || value.translation.height != 0 else { return }
                                        let nextTarget = TwitchClipTimelineBridge.pannedSlotTarget(
                                            from: startRect,
                                            preservingWidth: preservingWidth,
                                            translationX: Double(value.translation.width),
                                            translationY: Double(value.translation.height),
                                            slotWidth: Double(slotW),
                                            slotHeight: Double(slotH)
                                        )
                                        store.updateEdit(draftID: draft.id) { cfg in
                                            cfg.setTarget(nextTarget, for: slot.region)
                                        }
                                    }
                                }
                                .onEnded { _ in
                                    activeDrag = nil
                                }
                        )
                        .simultaneousGesture(
                            MagnifyGesture()
                                .onChanged { value in
                                    guard !slot.isPiP else { return }
                                    selectedRegion = slot.region
                                    let startRect: NormalizedRect
                                    if let zoom = activeZoom, zoom.region == slot.region {
                                        startRect = zoom.startRect
                                    } else {
                                        startRect = crop
                                        activeZoom = (region: slot.region, startRect: crop)
                                        activeDrag = nil
                                    }
                                    let nextTarget = TwitchClipTimelineBridge.zoomedTarget(
                                        from: startRect,
                                        scale: Double(value.magnification),
                                        region: slot.region,
                                        config: edit,
                                        sourceAspect: draft.sourceAspect
                                    )
                                    store.updateEdit(draftID: draft.id) { cfg in
                                        cfg.setTarget(nextTarget, for: slot.region)
                                    }
                                }
                                .onEnded { _ in
                                    activeZoom = nil
                                }
                        )
                        .offset(x: slotX, y: slotY)
                        .zIndex(slot.isPiP ? 3 : 1)
                    }

                    // Dedicated bottom chat band (portrait) or right chat sidebar (landscape)
                    if bandH > 0 {
                        let bandSize = CGSize(width: size.width, height: max(1, size.height - videoAreaH))
                        let bandFill = TwitchClipChatLayoutMetrics.bandFillRGB
                        let bandSep = TwitchClipChatLayoutMetrics.bandSeparatorRGB
                        let sepW = CGFloat(TwitchClipTimelineBridge.chatLayoutMetrics(
                            boxWidth: Double(bandSize.width),
                            boxHeight: Double(bandSize.height),
                            orientation: edit.orientation,
                            chat: edit.chat
                        ).bandSeparatorWidth)
                        Rectangle()
                            .fill(Color(red: bandFill.r, green: bandFill.g, blue: bandFill.b))
                            .overlay(alignment: .top) {
                                Rectangle()
                                    .fill(Color(red: bandSep.r, green: bandSep.g, blue: bandSep.b))
                                    .frame(height: sepW)
                            }
                            .frame(width: bandSize.width, height: bandSize.height)
                            .offset(y: videoAreaH)
                            .allowsHitTesting(false)
                            .zIndex(2)
                    } else if bandW > 0 {
                        let bandSize = CGSize(width: max(1, size.width - videoAreaW), height: size.height)
                        let bandFill = TwitchClipChatLayoutMetrics.bandFillRGB
                        let bandSep = TwitchClipChatLayoutMetrics.bandSeparatorRGB
                        let sepW = CGFloat(TwitchClipTimelineBridge.chatLayoutMetrics(
                            boxWidth: Double(bandSize.width),
                            boxHeight: Double(bandSize.height),
                            orientation: edit.orientation,
                            chat: edit.chat
                        ).bandSeparatorWidth)
                        Rectangle()
                            .fill(Color(red: bandFill.r, green: bandFill.g, blue: bandFill.b))
                            .overlay(alignment: .leading) {
                                Rectangle()
                                    .fill(Color(red: bandSep.r, green: bandSep.g, blue: bandSep.b))
                                    .frame(width: sepW)
                            }
                            .frame(width: bandSize.width, height: bandSize.height)
                            .offset(x: videoAreaW)
                            .allowsHitTesting(false)
                            .zIndex(2)
                    }

                    // Interactive Split Seam (horizontal in portrait, vertical in landscape)
                    if edit.layout == .split {
                        if isLandscape {
                            let seamX = videoAreaW * CGFloat(edit.splitRatio)
                            ZStack {
                                Rectangle()
                                    .fill(.white.opacity(isDraggingSeam ? 0.95 : 0.45))
                                    .frame(width: isDraggingSeam ? 2.5 : 1.5, height: size.height)
                                Image(systemName: "line.3.horizontal")
                                    .rotationEffect(.degrees(90))
                                    .font(.system(size: 9, weight: .bold))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 4)
                                    .padding(.vertical, 8)
                                    .background(.black.opacity(0.72), in: Capsule())
                            }
                            .frame(width: 44, height: size.height)
                            .contentShape(Rectangle())
                            .highPriorityGesture(
                                DragGesture(minimumDistance: 0, coordinateSpace: .named(Self.canvasPreviewSpace))
                                    .onChanged { value in
                                        activeDrag = .splitSeam
                                        let raw = Double(value.location.x) / max(1, Double(videoAreaW))
                                        let snapped = TwitchClipTimelineBridge.snapSplitRatio(raw)
                                        store.updateEdit(draftID: draft.id) { $0.splitRatio = snapped }
                                    }
                                    .onEnded { _ in
                                        activeDrag = nil
                                    }
                            )
                            .offset(x: seamX - 22)
                            .zIndex(5)
                        } else {
                            let seamY = videoAreaH * CGFloat(edit.splitRatio)
                            ZStack {
                                Rectangle()
                                    .fill(.white.opacity(isDraggingSeam ? 0.95 : 0.45))
                                    .frame(width: size.width, height: isDraggingSeam ? 2.5 : 1.5)

                                HStack(spacing: 4) {
                                    Image(systemName: "line.3.horizontal")
                                        .font(.system(size: 9, weight: .bold))
                                    if isDraggingSeam {
                                        let pct = Int((edit.splitRatio * 100).rounded())
                                        Text("\(pct)/\(100 - pct)")
                                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                                    }
                                }
                                .foregroundStyle(.white)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(.black.opacity(0.72), in: Capsule())
                            }
                            .frame(width: size.width, height: 44)
                            .contentShape(Rectangle())
                            .highPriorityGesture(
                                DragGesture(minimumDistance: 0, coordinateSpace: .named(Self.canvasPreviewSpace))
                                    .onChanged { value in
                                        activeDrag = .splitSeam
                                        let raw = Double(value.location.y) / max(1, Double(videoAreaH))
                                        let snapped = TwitchClipTimelineBridge.snapSplitRatio(raw)
                                        store.updateEdit(draftID: draft.id) { $0.splitRatio = snapped }
                                    }
                                    .onEnded { _ in
                                        activeDrag = nil
                                    }
                            )
                            .offset(y: seamY - 22)
                            .zIndex(5)
                        }
                    }

                    // Live Synced Chat Overlay
                    if edit.chat.enabled {
                        let chatRect = TwitchClipTimelineBridge.chatOverlayRect(for: edit)
                        let chatBoxSize = CGSize(
                            width: max(1, CGFloat(chatRect.w) * size.width),
                            height: max(1, CGFloat(chatRect.h) * size.height)
                        )
                        liveChatOverlay(draft: draft, config: edit.chat, boxSize: chatBoxSize)
                            .frame(
                                width: chatBoxSize.width,
                                height: chatBoxSize.height,
                                alignment: .bottomLeading
                            )
                            .clipped()
                            .offset(
                                x: CGFloat(chatRect.x) * size.width,
                                y: CGFloat(chatRect.y) * size.height
                            )
                            .allowsHitTesting(false)
                            .zIndex(6)
                    }
                }
                .frame(width: size.width, height: size.height, alignment: .topLeading)
                .coordinateSpace(.named(Self.canvasPreviewSpace))
                .clipShape(.rect(cornerRadius: 16))
                .contentShape(.rect(cornerRadius: 16))
                .overlay(
                    RoundedRectangle(cornerRadius: 16)
                        .stroke(CobaltColor.border.opacity(0.9), lineWidth: 1)
                        .allowsHitTesting(false)
                )
            }
            .aspectRatio(aspect, contentMode: .fit)
            .frame(maxHeight: maxHeight)

            if draft.edit.layout == .split {
                Text(Copy.Twitch.seamHint)
                    .font(.system(size: 10))
                    .foregroundStyle(CobaltColor.caption)
                    .multilineTextAlignment(.center)
            }
        }
    }

    @ViewBuilder
    private func croppedVideoSlot(crop: NormalizedRect, slotSize: CGSize, draft: TwitchClipDraft) -> some View {
        let safeW = max(0.01, crop.w)
        let safeH = max(0.01, crop.h)
        let fullW = slotSize.width / CGFloat(safeW)
        let fullH = slotSize.height / CGFloat(safeH)
        let offsetX = -CGFloat(crop.x) * fullW
        let offsetY = -CGFloat(crop.y) * fullH

        ZStack(alignment: .topLeading) {
            if let player {
                EditorPlayerView(player: player)
                    .allowsHitTesting(false)
                    .frame(width: fullW, height: fullH)
                    .offset(x: offsetX, y: offsetY)
            } else {
                TwitchClipDraftThumbnail(model: model, draft: draft, maxPixel: 720)
                    .allowsHitTesting(false)
                    .frame(width: fullW, height: fullH)
                    .offset(x: offsetX, y: offsetY)
            }
        }
        .frame(width: max(1, slotSize.width), height: max(1, slotSize.height), alignment: .topLeading)
        .clipped()
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private func liveChatOverlay(draft: TwitchClipDraft, config: TwitchClipChatConfig, boxSize: CGSize) -> some View {
        let log = chatLog ?? RecordedChatLog(channel: draft.channel, duration: draft.duration, entries: [])
        let tt = playhead - config.syncOffset
        let inGap = log.isInGap(at: tt)
        let maxLines = TwitchClipTimelineBridge.maxVisibleChatLines(for: draft.edit)
        let entries = inGap ? [] : log.visibleEntries(at: playhead, syncOffset: config.syncOffset, maxLines: maxLines)
        let metrics = TwitchClipTimelineBridge.chatLayoutMetrics(
            boxWidth: Double(boxSize.width),
            boxHeight: Double(boxSize.height),
            orientation: draft.edit.orientation,
            chat: config
        )
        let fontSize = CGFloat(metrics.fontSize)
        let padX = CGFloat(metrics.padX)
        let padY = CGFloat(metrics.padY)

        BottomUpChatStack(spacing: CGFloat(metrics.rowSpacing)) {
            if inGap {
                let accent = TwitchClipChatLayoutMetrics.gapAccentRGB
                let accentColor = Color(red: accent.r, green: accent.g, blue: accent.b)
                HStack(spacing: max(2, fontSize * 0.24)) {
                    Circle()
                        .fill(accentColor)
                        .frame(width: max(4, fontSize * 0.45), height: max(4, fontSize * 0.45))
                    Text(Copy.Twitch.chatDroppedHere)
                        .font(.system(size: fontSize * 0.90, weight: .semibold))
                        .foregroundStyle(accentColor)
                }
                .padding(.horizontal, CGFloat(metrics.pillPadX))
                .padding(.vertical, CGFloat(metrics.pillPadY))
                .background(.black.opacity(0.65), in: Capsule())
            } else {
                ForEach(entries) { entry in
                    chatOverlayLine(entry: entry, config: config, metrics: metrics)
                }
            }
        }
        .padding(.horizontal, padX)
        .padding(.vertical, padY)
        .frame(width: boxSize.width, height: boxSize.height, alignment: .bottomLeading)
    }

    @ViewBuilder
    private func chatOverlayLine(
        entry: RecordedChatEntry,
        config: TwitchClipChatConfig,
        metrics: TwitchClipChatLayoutMetrics
    ) -> some View {
        let rgb = entry.resolvedColorRGB
        let nameColor = Color(rgb24: rgb)
        let fallbackRGBA = SevenTvRGBA(
            r: Float((rgb >> 16) & 0xFF) / 255.0,
            g: Float((rgb >> 8) & 0xFF) / 255.0,
            b: Float(rgb & 0xFF) / 255.0,
            a: 1.0
        )
        let fontSize = CGFloat(metrics.fontSize)
        let badgeSide = CGFloat(metrics.badgeSide)
        let emoteHeight = CGFloat(metrics.emoteHeight)
        let pieces = entry.renderPieces(showEmotes: config.showEmotes)

        let flow = TwitchFlow(
            spacing: CGFloat(metrics.wordSpacing),
            lineSpacing: CGFloat(metrics.wrappedLineSpacing),
            shrinkWrap: metrics.usePerRowPills
        ) {
            if config.showBadges && !entry.badges.isEmpty {
                HStack(spacing: CGFloat(metrics.badgeSpacing)) {
                    ForEach(Array(entry.badges.prefix(3).enumerated()), id: \.offset) { _, badge in
                        EmotePicture(url: badge.url, animated: badge.animated, side: badgeSide)
                            .frame(width: badgeSide, height: badgeSide)
                    }
                }
            }

            HStack(spacing: 0) {
                if config.showPaints, let paint = entry.paint?.asSevenTvPaint {
                    SevenTvPaintedLabel(
                        text: entry.displayName,
                        font: .system(size: fontSize, weight: .bold),
                        paint: paint,
                        fallback: fallbackRGBA
                    )
                } else {
                    Text(entry.displayName)
                        .font(.system(size: fontSize, weight: .bold))
                        .foregroundStyle(nameColor)
                }

                if !entry.isAction {
                    Text(":")
                        .font(.system(size: fontSize, weight: .bold))
                        .foregroundStyle(.white.opacity(0.65))
                }
            }

            ForEach(Array(pieces.enumerated()), id: \.offset) { _, piece in
                chatOverlayPiece(piece, isAction: entry.isAction, nameColor: nameColor, fontSize: fontSize, emoteHeight: emoteHeight)
            }
        }

        if metrics.usePerRowPills {
            let fill = TwitchClipChatLayoutMetrics.pillFillRGBA
            let pillRadius = CGFloat(metrics.pillCornerRadius)
            flow
                .padding(.horizontal, CGFloat(metrics.pillPadX))
                .padding(.vertical, CGFloat(metrics.pillPadY))
                .background(
                    RoundedRectangle(cornerRadius: pillRadius)
                        .fill(Color(red: fill.r, green: fill.g, blue: fill.b, opacity: fill.a))
                        .overlay(
                            RoundedRectangle(cornerRadius: pillRadius)
                                .stroke(.white.opacity(TwitchClipChatLayoutMetrics.pillStrokeAlpha), lineWidth: CGFloat(metrics.pillStrokeWidth))
                        )
                )
        } else {
            let shadowOffset = max(0.5, fontSize * 0.04)
            let shadowRadius = max(0.75, fontSize * 0.08)
            flow
                .frame(maxWidth: .infinity, alignment: .leading)
                .shadow(
                    color: config.look == .clearText ? .black.opacity(0.95) : .black.opacity(0.45),
                    radius: shadowRadius,
                    x: 0,
                    y: shadowOffset
                )
        }
    }

    @ViewBuilder
    private func chatOverlayPiece(
        _ piece: ChatRenderPiece,
        isAction: Bool,
        nameColor: Color,
        fontSize: CGFloat,
        emoteHeight: CGFloat
    ) -> some View {
        switch piece {
        case .word(let word):
            Text(word)
                .font(.system(size: fontSize, weight: .medium))
                .foregroundStyle(isAction ? nameColor : .white)
        case .mention(let name):
            Text("@\(name)")
                .font(.system(size: fontSize, weight: .semibold))
                .foregroundStyle(.white)
        case .link(let url):
            Text(url.host() ?? url.absoluteString)
                .font(.system(size: fontSize, weight: .medium))
                .foregroundStyle(CobaltColor.linkBlue)
                .lineLimit(1)
        case .emote(let base, let overlays):
            TwitchEmoteView(emote: base, over: overlays, height: emoteHeight)
        }
    }

    // MARK: - Chat Inspector

    private func chatInspector(_ draft: TwitchClipDraft) -> some View {
        let chat = draft.edit.chat
        let gapSeconds = Int(draft.totalChatGapSeconds.rounded())

        return VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label(Copy.Twitch.chatLayer, systemImage: Symbol.Twitch.chat)
                    .font(CobaltType.bodySemibold)
                    .foregroundStyle(CobaltColor.text)
                Spacer()
                Toggle("", isOn: Binding(
                    get: { chat.enabled },
                    set: { enabled in store.updateEdit(draftID: draft.id) { $0.chat.enabled = enabled } }
                ))
                .labelsHidden()
            }

            if gapSeconds > 0 {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: Symbol.Twitch.warn)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(TwitchClipPalette.recRed)
                    Text(Copy.Twitch.chatDroppedWarning(gapSeconds))
                        .font(CobaltType.captionSmall)
                        .foregroundStyle(TwitchClipPalette.recRed)
                }
                .padding(8)
                .background(TwitchClipPalette.recRed.opacity(0.12), in: .rect(cornerRadius: 8))
            }

            Group {
                // Placement: bottom / seam / top / band
                VStack(alignment: .leading, spacing: 6) {
                    Text("placement")
                        .font(CobaltType.captionSmall)
                        .foregroundStyle(CobaltColor.caption)
                    let isLandscape = draft.edit.orientation == .landscape
                    HStack(spacing: 5) {
                        placementChip(draft, .bottom, Copy.Twitch.chatPlacementBottom)
                        placementChip(draft, .seam, isLandscape ? Copy.Twitch.chatPlacementRightOverlay : Copy.Twitch.chatPlacementSeam)
                        placementChip(draft, .top, Copy.Twitch.chatPlacementTop)
                        placementChip(draft, .band, isLandscape ? Copy.Twitch.chatPlacementSidebar : Copy.Twitch.chatPlacementBand)
                    }
                }

                // Look: liquid glass / clear text
                VStack(alignment: .leading, spacing: 6) {
                    Text("look")
                        .font(CobaltType.captionSmall)
                        .foregroundStyle(CobaltColor.caption)
                    HStack(spacing: 6) {
                        lookChip(draft, .liquidGlass, Copy.Twitch.chatLookGlass)
                        lookChip(draft, .clearText, Copy.Twitch.chatLookClear)
                    }
                }

                // Size slider (80% – 160%)
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(Copy.Twitch.chatSize)
                            .font(CobaltType.captionSmall)
                            .foregroundStyle(CobaltColor.caption)
                        Spacer()
                        Text("\(Int((chat.scale * 100).rounded()))%")
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .foregroundStyle(CobaltColor.text)
                    }
                    Slider(
                        value: Binding(
                            get: { chat.scale },
                            set: { v in store.updateEdit(draftID: draft.id) { $0.chat.scale = v } }
                        ),
                        in: 0.8...1.6,
                        step: 0.05
                    )
                    .tint(TwitchClipPalette.chatPurple)
                }

                // 7TV emotes / badges / paints chips (flow layout prevents "7tv emo..." truncation)
                TwitchFlow(spacing: 6, lineSpacing: 6) {
                    featureChip(Copy.Twitch.chatEmotes, active: chat.showEmotes) {
                        store.updateEdit(draftID: draft.id) { $0.chat.showEmotes.toggle() }
                    }
                    featureChip(Copy.Twitch.chatBadges, active: chat.showBadges) {
                        store.updateEdit(draftID: draft.id) { $0.chat.showBadges.toggle() }
                    }
                    featureChip(Copy.Twitch.chatPaints, active: chat.showPaints) {
                        store.updateEdit(draftID: draft.id) { $0.chat.showPaints.toggle() }
                    }
                }

                // Sync Nudge (±0.5 s)
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Label(Copy.Twitch.chatSyncNudge, systemImage: Symbol.Twitch.syncNudge)
                            .font(CobaltType.captionSmall)
                            .foregroundStyle(CobaltColor.caption)
                        Spacer()
                        Button {
                            store.updateEdit(draftID: draft.id) { $0.chat.syncOffset = 0 }
                        } label: {
                            Text(Self.signedSeconds(chat.syncOffset))
                                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                .foregroundStyle(abs(chat.syncOffset) < 0.01 ? CobaltColor.caption : TwitchClipPalette.chatPurple)
                        }
                        .buttonStyle(.plain)
                    }
                    HStack(spacing: 8) {
                        Button {
                            store.updateEdit(draftID: draft.id) {
                                $0.chat.syncOffset = max(-5.0, (($0.chat.syncOffset - 0.5) * 2).rounded() / 2)
                            }
                        } label: {
                            Text("-0.5 s")
                                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 6)
                                .background(CobaltColor.elevated, in: .rect(cornerRadius: 8))
                                .foregroundStyle(CobaltColor.text)
                        }
                        .buttonStyle(.plain)

                        Button {
                            store.updateEdit(draftID: draft.id) {
                                $0.chat.syncOffset = min(5.0, (($0.chat.syncOffset + 0.5) * 2).rounded() / 2)
                            }
                        } label: {
                            Text("+0.5 s")
                                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 6)
                                .background(CobaltColor.elevated, in: .rect(cornerRadius: 8))
                                .foregroundStyle(CobaltColor.text)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .disabled(!chat.enabled)
            .opacity(chat.enabled ? 1 : 0.45)
        }
        .padding(12)
        .background(CobaltColor.surface, in: .rect(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(CobaltColor.border.opacity(0.6), lineWidth: 1))
    }

    private func placementChip(_ draft: TwitchClipDraft, _ placement: TwitchClipChatPlacement, _ label: String) -> some View {
        let active = draft.edit.chat.placement == placement
        return Button {
            store.updateEdit(draftID: draft.id) { $0.chat.placement = placement }
        } label: {
            Text(label)
                .font(CobaltType.captionSmall)
                .fontWeight(active ? .semibold : .regular)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .padding(.horizontal, 4)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 5)
                .background(active ? TwitchClipPalette.chatPurple.opacity(0.22) : CobaltColor.elevated, in: .rect(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(active ? TwitchClipPalette.chatPurple : .clear, lineWidth: 1))
                .foregroundStyle(active ? TwitchClipPalette.chatPurple : CobaltColor.text)
        }
        .buttonStyle(.plain)
    }

    private func lookChip(_ draft: TwitchClipDraft, _ look: TwitchClipChatLook, _ label: String) -> some View {
        let active = draft.edit.chat.look == look
        return Button {
            store.updateEdit(draftID: draft.id) { $0.chat.look = look }
        } label: {
            Text(label)
                .font(CobaltType.captionSmall)
                .fontWeight(active ? .semibold : .regular)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .padding(.horizontal, 6)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 5)
                .background(active ? TwitchClipPalette.chatPurple.opacity(0.22) : CobaltColor.elevated, in: .rect(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(active ? TwitchClipPalette.chatPurple : .clear, lineWidth: 1))
                .foregroundStyle(active ? TwitchClipPalette.chatPurple : CobaltColor.text)
        }
        .buttonStyle(.plain)
    }

    private func featureChip(_ title: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11, weight: active ? .semibold : .regular))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(active ? TwitchClipPalette.chatPurple.opacity(0.20) : CobaltColor.elevated, in: Capsule())
                .foregroundStyle(active ? TwitchClipPalette.chatPurple : CobaltColor.caption)
        }
        .buttonStyle(.plain)
    }

    // MARK: - 3-Lane Scrubbable Timeline (Chat + A + B)

    private func timelineDock(_ draft: TwitchClipDraft) -> some View {
        let trim = draft.edit.resolvedTrimRange(sourceDuration: draft.duration)
        let trimStart = trim.start
        let trimEnd = trim.end
        let trimDuration = max(0.5, trimEnd - trimStart)
        let elapsed = min(trimDuration, max(0, playhead - trimStart))
        let frac = min(1, max(0, elapsed / trimDuration))

        return VStack(spacing: 8) {
            // Transport row
            HStack(spacing: 10) {
                Button {
                    togglePlayback(trimStart: trimStart, trimEnd: trimEnd)
                } label: {
                    Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 30, height: 30)
                        .background(CobaltColor.linkBlue, in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isPlaying ? Copy.Twitch.pause : Copy.Twitch.play)

                Text("\(Self.preciseClock(elapsed)) / \(Self.preciseClock(trimDuration))")
                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                    .foregroundStyle(CobaltColor.text)

                Spacer()

                Button("-5s") { seek(to: max(trimStart, playhead - 5), trimStart: trimStart, trimEnd: trimEnd) }
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .buttonStyle(.plain)
                    .foregroundStyle(CobaltColor.caption)

                Button("+5s") { seek(to: min(trimEnd, playhead + 5), trimStart: trimStart, trimEnd: trimEnd) }
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .buttonStyle(.plain)
                    .foregroundStyle(CobaltColor.caption)
            }

            // 3 Lanes: Lane 2 Chat, Lane 1 A, Lane 0 B + draggable playhead
            HStack(spacing: 8) {
                VStack(alignment: .trailing, spacing: 4) {
                    Text(Copy.Twitch.laneChat)
                        .foregroundStyle(draft.edit.chat.enabled ? TwitchClipPalette.chatPurple : CobaltColor.caption.opacity(0.4))
                    Text(Copy.Twitch.regionA)
                        .foregroundStyle(draft.edit.layout == .single ? CobaltColor.caption.opacity(0.35) : TwitchClipPalette.regionA)
                    Text(Copy.Twitch.regionB)
                        .foregroundStyle(TwitchClipPalette.regionB)
                }
                .font(.system(size: 10, weight: .bold, design: .monospaced))
                .frame(width: 32)

                GeometryReader { geo in
                    let w = max(1, geo.size.width)
                    ZStack(alignment: .leading) {
                        VStack(spacing: 4) {
                            // Lane 2: Chat heat strip + gap stripes
                            TwitchClipHeatStrip(
                                density: draft.density,
                                gaps: draft.chatGaps,
                                duration: max(0.5, draft.duration),
                                height: 16
                            )
                            .opacity(draft.edit.chat.enabled ? 1 : 0.3)

                            // Lane 1: Region A bar
                            RoundedRectangle(cornerRadius: 4)
                                .fill(TwitchClipPalette.regionA.opacity(draft.edit.layout == .single ? 0.14 : 0.42))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 4)
                                        .stroke(TwitchClipPalette.regionA.opacity(draft.edit.layout == .single ? 0.25 : 0.8), lineWidth: 1)
                                )
                                .frame(height: 14)

                            // Lane 0: Region B bar
                            RoundedRectangle(cornerRadius: 4)
                                .fill(TwitchClipPalette.regionB.opacity(0.42))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 4)
                                        .stroke(TwitchClipPalette.regionB.opacity(0.85), lineWidth: 1)
                                )
                                .frame(height: 14)
                        }

                        // Playhead needle
                        Rectangle()
                            .fill(.white)
                            .frame(width: 2)
                            .shadow(color: .black.opacity(0.6), radius: 2)
                            .offset(x: CGFloat(frac) * (w - 2))
                    }
                    .contentShape(Rectangle())
                    .highPriorityGesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { value in
                                isScrubbing = true
                                let targetFrac = min(1, max(0, Double(value.location.x) / Double(w)))
                                seek(to: trimStart + targetFrac * trimDuration, trimStart: trimStart, trimEnd: trimEnd)
                            }
                            .onEnded { _ in
                                isScrubbing = false
                            }
                    )
                }
                .frame(height: 52)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(CobaltColor.surface)
    }

    // MARK: - Playback & Export Actions

    private func loadDraftMedia() async {
        await store.boot()
        guard let draft = store.draft(id: draftID) else { return }
        if draft.edit.layout == .single {
            selectedRegion = .b
        }
        store.markSeen(draftID: draft.id)
        chatLog = await store.loadChatLog(for: draft)

        tearDownPlayer()
        let trim = draft.edit.resolvedTrimRange(sourceDuration: draft.duration)
        let trimStart = trim.start
        let trimEnd = trim.end
        let hasCustomEnd = trimEnd < draft.duration - 0.05

        let url = store.videoURL(for: draft)
        let item = AVPlayerItem(url: url)
        let newPlayer = AVPlayer(playerItem: item)
        newPlayer.actionAtItemEnd = .pause
        if trimStart > 0.01 {
            let startCM = CMTime(seconds: trimStart, preferredTimescale: 600)
            await newPlayer.seek(to: startCM, toleranceBefore: .zero, toleranceAfter: .zero)
        }
        playhead = trimStart

        let interval = CMTime(seconds: 1.0 / 20.0, preferredTimescale: 600)
        timeObserver = newPlayer.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak newPlayer] time in
            Task { @MainActor in
                guard !isScrubbing else { return }
                let sec = time.seconds
                if sec.isFinite, sec >= 0 {
                    if hasCustomEnd, sec >= trimEnd - 0.03, let p = newPlayer, p.rate > 0.01 {
                        p.pause()
                        playhead = trimEnd
                        isPlaying = false
                        return
                    }
                    playhead = min(trimEnd, max(trimStart, sec))
                }
                if let p = newPlayer {
                    isPlaying = p.rate > 0.01
                }
            }
        }
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { _ in
            Task { @MainActor in
                isPlaying = false
            }
        }
        player = newPlayer
    }

    private func tearDownPlayer() {
        if let obs = timeObserver, let player {
            player.removeTimeObserver(obs)
        }
        timeObserver = nil
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
        }
        endObserver = nil
        player?.pause()
        player = nil
        isPlaying = false
    }

    private func togglePlayback(trimStart: Double, trimEnd: Double) {
        guard let player else { return }
        if isPlaying {
            player.pause()
            isPlaying = false
        } else {
            if playhead >= trimEnd - 0.1 || playhead < trimStart - 0.05 {
                seek(to: trimStart, trimStart: trimStart, trimEnd: trimEnd)
            }
            player.play()
            isPlaying = true
        }
    }

    private func seek(to seconds: Double, trimStart: Double, trimEnd: Double) {
        let clamped = min(trimEnd, max(trimStart, seconds))
        playhead = clamped
        let cm = CMTime(seconds: clamped, preferredTimescale: 600)
        player?.seek(to: cm, toleranceBefore: .zero, toleranceAfter: .zero)
    }

    #if os(iOS)
    private func triggerSaveToPhotos(_ draft: TwitchClipDraft) {
        localError = nil
        localNotice = nil
        localExportProgress = 0.02
        player?.pause()
        isPlaying = false
        Task {
            do {
                try await store.saveRenderedClipToPhotos(draft: draft) { frac in
                    localExportProgress = frac
                }
                localExportProgress = nil
                localNotice = Copy.TwitchVOD.savedToPhotos
            } catch {
                localExportProgress = nil
                localError = error.localizedDescription
            }
        }
    }
    #endif

    private func triggerShareMP4(_ draft: TwitchClipDraft) {
        localError = nil
        localNotice = nil
        localExportProgress = 0.02
        player?.pause()
        isPlaying = false
        Task {
            do {
                let previous = lastExportedURL
                let outURL = try await store.renderLocalMP4(draft: draft) { frac in
                    localExportProgress = frac
                }
                if let previous, previous != outURL {
                    store.cleanupExportFile(at: previous)
                }
                lastExportedURL = outURL
                localExportProgress = nil
                shareFileURLs = [outURL]
            } catch {
                localExportProgress = nil
                localError = error.localizedDescription
            }
        }
    }

    #if os(macOS)
    private func triggerSaveToFilesMac(_ draft: TwitchClipDraft) {
        localError = nil
        localNotice = nil
        localExportProgress = 0.02
        player?.pause()
        isPlaying = false
        Task {
            do {
                let outURL = try await store.renderLocalMP4(draft: draft) { frac in
                    localExportProgress = frac
                }
                localExportProgress = nil
                let panel = NSSavePanel()
                panel.nameFieldStringValue = outURL.lastPathComponent
                panel.canCreateDirectories = true
                if panel.runModal() == .OK, let destination = panel.url {
                    try await store.copyExportFile(from: outURL, to: destination)
                    localNotice = "saved \(destination.lastPathComponent)"
                }
                store.cleanupExportFile(at: outURL)
            } catch {
                localExportProgress = nil
                localError = error.localizedDescription
            }
        }
    }
    #endif

    private func triggerSendToStudio(_ draft: TwitchClipDraft) {
        localError = nil
        localNotice = nil
        player?.pause()
        isPlaying = false
        let edit = draft.edit
        let chatCount = chatLog?.entries.count ?? 0
        Task {
            do {
                _ = try await store.sendToStudio(draft: draft, editor: model.editor, openImmediately: true)
                Analytics.event("twitch_clip_studio_handoff", values: [
                    "ok": .bool(true),
                    "layout": .string(edit.layout.rawValue),
                    "chat_enabled": .bool(edit.chat.enabled),
                    "chat_entries": .int(chatCount),
                    "show_emotes": .bool(edit.chat.showEmotes),
                    "show_badges": .bool(edit.chat.showBadges),
                    "show_paints": .bool(edit.chat.showPaints),
                ])
                dismiss()
            } catch {
                Analytics.event("twitch_clip_studio_handoff", values: [
                    "ok": .bool(false),
                    "layout": .string(edit.layout.rawValue),
                    "chat_enabled": .bool(edit.chat.enabled),
                    "chat_entries": .int(chatCount),
                ])
                localError = error.localizedDescription
            }
        }
    }

    private func triggerRender(_ draft: TwitchClipDraft) {
        localError = nil
        localNotice = nil
        player?.pause()
        isPlaying = false
        store.enqueueRender(draft: draft)
        dismiss()
    }

    private static func renderStageLabel(_ job: TwitchClipRenderJob) -> String {
        switch job.state {
        case .queued:
            return "queued to render…"
        case .rendering:
            return "rendering \(job.orientation.outputWidth)×\(job.orientation.outputHeight)…"
        case .uploading:
            return "uploading to library…"
        case .done:
            return Copy.Twitch.savedPrivate
        case .failed(let message, _):
            return message
        }
    }

    private static func preciseClock(_ seconds: Double) -> String {
        let clamped = max(0, seconds)
        let m = Int(clamped) / 60
        let s = clamped - Double(m * 60)
        return String(format: "%d:%04.1f", m, s)
    }

    private static func signedSeconds(_ s: Double) -> String {
        if abs(s) < 0.01 { return "0.0 s" }
        return String(format: "%+.1f s", s)
    }
}

private extension Color {
    init(rgb24 rgb: UInt32) {
        self.init(
            red: Double((rgb >> 16) & 0xFF) / 255.0,
            green: Double((rgb >> 8) & 0xFF) / 255.0,
            blue: Double(rgb & 0xFF) / 255.0
        )
    }
}

/// Stacks chat rows from bottom (newest) to top (oldest), matching `TwitchClipRenderer.rasterizeChatOverlay`:
/// always displays at least the newest row, and omits whole older rows that would overflow the top edge
/// instead of half-clipping or bleeding them upward over the video canvas.
private struct BottomUpChatStack: Layout {
    var spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxW = proposal.width ?? .infinity
        let maxH = proposal.height ?? .infinity
        let childProposal = ProposedViewSize(width: maxW.isFinite ? maxW : nil, height: nil)
        var totalH: CGFloat = 0
        var widest: CGFloat = 0
        var placed = 0

        for subview in subviews.reversed() {
            let s = subview.sizeThatFits(childProposal)
            let nextH = placed == 0 ? s.height : totalH + spacing + s.height
            if placed > 0 && maxH.isFinite && nextH > maxH + 0.5 {
                break
            }
            totalH = nextH
            widest = max(widest, s.width)
            placed += 1
        }

        return CGSize(
            width: maxW.isFinite ? maxW : widest,
            height: maxH.isFinite ? maxH : totalH
        )
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let childProposal = ProposedViewSize(width: bounds.width, height: nil)
        var yCursor = bounds.maxY
        var placed = 0
        var origins: [Int: CGPoint] = [:]

        for idx in subviews.indices.reversed() {
            let s = subviews[idx].sizeThatFits(childProposal)
            let topY = placed == 0 ? (yCursor - s.height) : (yCursor - spacing - s.height)
            if placed > 0 && topY < bounds.minY - 0.5 {
                break
            }
            origins[idx] = CGPoint(x: bounds.minX, y: topY)
            yCursor = topY
            placed += 1
        }

        let offscreenY = bounds.minY - max(10_000, bounds.height * 2)
        for idx in subviews.indices {
            if let origin = origins[idx] {
                subviews[idx].place(at: origin, anchor: .topLeading, proposal: childProposal)
            } else {
                subviews[idx].place(
                    at: CGPoint(x: bounds.minX, y: offscreenY),
                    anchor: .bottomLeading,
                    proposal: ProposedViewSize(width: bounds.width, height: 0)
                )
            }
        }
    }
}

