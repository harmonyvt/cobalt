@preconcurrency import AVKit
import CobaltKit
import CoreGraphics
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

// VOD playback, synced chat, and source-based clipping share one player.
// A flat unfolded display keeps chat and video above a full-width trim strip.
// Compact and folded panes keep trimming within the secondary region.

struct TwitchVODPage: View {
    let vodID: String
    let model: AppModel

    @Environment(Pane.self) private var pane
    @Environment(\.paneItem) private var paneItem
    @Environment(\.paneShape) private var shape
    @Environment(\.paneHinge) private var hinge
    @Environment(\.paneReservedRegions) private var reservedRegions
    @Environment(\.paneHostSize) private var hostSize
    @Environment(\.paneSafeAreaInsets) private var paneSafeAreaInsets
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.openURL) private var openURL
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var containerSize: CGSize = .zero
    @State private var localTrailingSafeArea: CGFloat = 0
    #if os(macOS)
    @SceneStorage("twitch.mac.hideChat") private var macChatHidden = false
    private var isFullscreen: Bool {
        get { shape != .bar && pane.videoOnly && pane.item == paneItem }
        nonmutating set { pane.setVideoOnly(newValue, for: paneItem) }
    }
    #else
    @State private var isFullscreen = false
    #endif
    @State private var isChatExpanded = false
    @State private var showRangeDrawer = false
    @State private var rangeStart: Double = 0
    @State private var rangeEnd: Double = 30
    @State private var rangePinned = false
    @State private var originalSelection: ClosedRange<Double> = 0...30
    @State private var previewMuted = false
    @State private var watchReturn: (time: Double, playing: Bool)?
    @State private var isScrubbing = false
    @State private var scrubSeconds: Double = 0
    @State private var scrubThumbnail: CGImage?
    @State private var scrubThumbTask: Task<Void, Never>?
    @State private var showingDrafts = false
    @State private var showingPeaksSheet = false
    @State private var showingPlaybackSettings = false
    @State private var showingChannelVODs = false
    @State private var editingDraftID: String?
    @State private var inspectedEmote: TwitchInspectedEmote?
    @State private var addingEmoteToSet: SevenTvAddToSetModel?

    private static let theaterCanvas = Color(hex: 0x101012)
    private static let accent = Color(hex: 0xC7A5FF)
    private static let coral = Color(hex: 0xFF655D)
    private static let gold = Color(hex: 0xFFC25C)
    private static let hypeReviewed = Color(hex: 0xBF98FF)
    private static let hypeSampled = Color(hex: 0x9583AC)
    private static let mutedInk = Color(hex: 0xADAAB9)
    private static let clipInk = Color(hex: 0x211239)

    private var vodStore: TwitchVODStore { model.twitchVOD }
    private var clipStore: TwitchClipDraftStore { model.twitchClips }
    private var host: TwitchVODPlayerHost { .shared }
    private var item: PaneItem { .twitchVOD(vodID) }

    private var resolved: TwitchResolvedVOD? {
        guard vodStore.activeVODID == vodID else { return nil }
        return vodStore.resolvedVOD
    }

    private var vodInfo: TwitchVODInfo? { resolved?.info }
    private var playbackFailure: String? { vodStore.loadError ?? host.playbackError }
    private var hasVideoError: Bool { playbackFailure != nil }

    private var totalDuration: Double {
        let h = host.vodID == vodID ? host.duration : 0
        let m = vodInfo?.durationSeconds ?? 0
        return max(1, max(h, m))
    }

    private var displayPlayhead: Double {
        if isScrubbing { return scrubSeconds }
        return host.vodID == vodID ? host.currentTime : 0
    }

    private var ownsGlassHUD: Bool { shape != .bar && (!Platform.isMac || pane.fillsMacWindow) }

    private var effectiveSize: CGSize {
        containerSize.width > 0 ? containerSize : hostSize
    }

    private var activeFoldAxis: Axis? {
        if let div = reservedRegions.activeDivision {
            return div.width > div.height ? .vertical : .horizontal
        }
        if case .split = shape, let hinge {
            return hinge.axis == .horizontal ? .vertical : .horizontal
        }
        return nil
    }

    /// Horizontal crease (Tabletop): unobstructed video above crease, controls + timeline + chat/range below.
    private var isTabletop: Bool {
        #if os(iOS)
        return !isFullscreen && activeFoldAxis == .vertical
        #else
        return false
        #endif
    }

    /// Vertical crease (Book posture): video + timeline + dock on leading half, chat/range on trailing half.
    private var isBookFold: Bool {
        #if os(iOS)
        return !isFullscreen && activeFoldAxis == .horizontal
        #else
        return false
        #endif
    }

    private var isWideSideBySide: Bool {
        guard !isTabletop, !isBookFold else { return false }
        if case .sideBySide = TwitchWatchLayout.resolve(isWideShape: shape == .wide, size: effectiveSize) {
            return true
        }
        return false
    }

    private var isSideBySidePosture: Bool {
        isWideSideBySide || isBookFold
    }

    private var railClearance: TwitchVODLayout.RailClearance {
        TwitchVODLayout.railClearance(
            containerSize: effectiveSize,
            localTrailingSafeArea: localTrailingSafeArea,
            hostTrailingSafeArea: paneSafeAreaInsets.trailing,
            occlusion: reservedRegions.occlusion,
            anyDivision: reservedRegions.anyDivision,
            ownsGlassHUD: ownsGlassHUD,
            isFullscreen: isFullscreen,
            isTabletop: isTabletop,
            isWideSideBySide: isSideBySidePosture,
            isMac: Platform.isMac,
            hostWidth: hostSize.width
        )
    }

    private var isChatUnavailableOrFailed: Bool {
        switch vodStore.chat.status {
        case .failed, .unavailable:
            return vodStore.chat.lines.isEmpty
        default:
            return false
        }
    }

    private var titleText: String {
        if let info = vodInfo {
            return info.channelDisplayName.isEmpty ? info.title : info.channelDisplayName
        }
        if let hint = vodStore.channelHint, !hint.isEmpty {
            return hint
        }
        return "vod #\(vodID)"
    }

    private var channelLoginForBrowse: String? {
        if let login = vodInfo?.channelLogin, !login.isEmpty { return login }
        if let hint = vodStore.channelHint, !hint.isEmpty { return hint }
        return nil
    }

    private var showsFullscreenButtons: Bool {
        TwitchWatchLayout.shouldShowFullscreenButtons(
            isFullscreen: isFullscreen,
            buttonsVisible: model.settings.twitchFullscreenShowButtons
        )
    }

    private var hidesSystemOverlays: Bool {
        TwitchWatchLayout.shouldHideSystemOverlays(
            isFullscreen: isFullscreen,
            buttonsVisible: model.settings.twitchFullscreenShowButtons
        )
    }

    var body: some View {
        Group {
            switch shape {
            case .bar:
                miniBar
            case .split, .tall, .wide:
                adaptiveWatch
                    .environment(\.colorScheme, .dark)
                    .preferredColorScheme((ownsGlassHUD || isFullscreen) ? .dark : nil)
            }
        }
        .preference(key: PaneMoreKey.self, value: moreActions)
        .preference(key: PaneFloatingHeaderKey.self, value: false)
        .preference(
            key: PaneHidesChromeHeaderKey.self,
            value: TwitchWatchLayout.shouldHideChromeHeader(ownsGlassHUD: ownsGlassHUD, isFullscreen: isFullscreen)
        )
        .preference(
            key: PaneShowsSystemToolbarKey.self,
            value: TwitchWatchLayout.shouldShowSystemToolbar(ownsGlassHUD: ownsGlassHUD, isFullscreen: isFullscreen)
        )
        .toolbar {
            if ownsGlassHUD && !isFullscreen {
                vodToolbar
            }
        }
        .duoToolbarCompression(.prefersToolbarItems)
        #if os(iOS)
        .statusBarHidden(hidesSystemOverlays)
        .persistentSystemOverlays(hidesSystemOverlays ? .hidden : .automatic)
        #endif
        .background { keyboardShortcuts }
        .onChange(of: titleText, initial: true) { pane.reportTitle(titleText, for: paneItem) }
        .task(id: vodID) {
            await loadVODSession()
        }
        .onChange(of: recordingReachedEnd, initial: true) { _, shouldFinish in
            if shouldFinish { finishRecording() }
        }
        .onChange(of: hasVideoError) { _, failed in
            if failed, host.vodID == vodID {
                host.cancelRecording()
                host.setPreviewLoop(nil)
                showRangeDrawer = false
            }
        }
        .onChange(of: shape) { _, next in
            if next == .bar && isFullscreen {
                isFullscreen = false
            }
        }
        .paneKeeps(item) {
            if host.vodID == vodID {
                host.stop()
            }
            if vodStore.activeVODID == vodID {
                vodStore.close()
            }
        }
        .sheet(isPresented: $showingDrafts) {
            TwitchClipDraftsSheet(model: model) { draft in
                editingDraftID = draft.id
            }
            #if os(iOS)
            .presentationDetents([.medium, .large])
            #endif
        }
        .sheet(isPresented: $showingPeaksSheet) {
            hypeAndMutedSheet
            #if os(iOS)
            .presentationDetents([.medium, .large])
            #endif
        }
        .sheet(isPresented: $showingPlaybackSettings) {
            playbackSettingsSheet
            #if os(iOS)
            .presentationDetents([.medium, .large])
            #endif
        }
        .sheet(isPresented: $showingChannelVODs) {
            if let login = channelLoginForBrowse {
                TwitchChannelVODsSheet(
                    model: model,
                    channelLogin: login,
                    channelDisplayName: vodInfo?.channelDisplayName ?? login
                ) { picked in
                    showingChannelVODs = false
                    vodStore.prepareOpen(TwitchVODAddress(videoID: picked.id, channelHint: picked.channelLogin))
                    pane.open(.twitchVOD(picked.id))
                }
                #if os(iOS)
                .presentationDetents([.medium, .large])
                #endif
            }
        }
        .sheet(item: $addingEmoteToSet) { picker in
            SevenTvAddToSetSheet(picker: picker)
        }
        .sheet(item: $inspectedEmote) { inspected in
            TwitchEmoteInspectorSheet(
                inspected: inspected,
                canSend: false,
                canAddToSet: model.sevenTv.isLinked,
                footnote: Copy.TwitchVOD.currentCosmeticsNote,
                onInsert: nil,
                onAddToSet: presentAddEmote
            )
            #if os(iOS)
            .presentationDetents([.height(340), .medium])
            .presentationDragIndicator(.visible)
            #endif
        }
        #if os(iOS)
        .fullScreenCover(isPresented: Binding(
            get: { editingDraftID != nil },
            set: { if !$0 { editingDraftID = nil } }
        )) {
            if let draftID = editingDraftID {
                TwitchClipEditorView(model: model, draftID: draftID, onAdjustRange: handleAdjustRangeFromEditor)
            }
        }
        #else
        .sheet(isPresented: Binding(
            get: { editingDraftID != nil },
            set: { if !$0 { editingDraftID = nil } }
        )) {
            if let draftID = editingDraftID {
                TwitchClipEditorView(model: model, draftID: draftID, onAdjustRange: handleAdjustRangeFromEditor)
            }
        }
        #endif
    }

    // MARK: - Native Toolbar (Rule 15 Compliant: SF Symbols + Survival Priority)

    @ToolbarContentBuilder
    private var vodToolbar: some ToolbarContent {
        #if os(iOS)
        CobaltBackToolbarItem(title: Copy.Twitch.back) {
            pane.close()
        }
        #endif

        ToolbarItemGroup(placement: .primaryAction) {
            #if os(macOS)
            Button(Copy.Twitch.dock, systemImage: Symbol.Twitch.dockPlayer) {
                pane.showPlayback(docked: true)
            }
            .help(Copy.Twitch.dockPlayer)
            .accessibilityIdentifier("pane.span")
            if !showRangeDrawer && !hasVideoError {
                MacTwitchChatToggle(hidden: $macChatHidden)
            }
            macPiPButton
            #else
            if host.isPiPPossible && !hasVideoError {
                DuoToolbarButton(
                    title: host.isPiPActive ? Copy.Twitch.pipExit : Copy.Twitch.pipEnter,
                    systemImage: host.isPiPActive ? Symbol.Twitch.pipExit : Symbol.Twitch.pipEnter
                ) {
                    host.togglePiP()
                }
                .accessibilityIdentifier("twitch.vod.toolbar.pip")
            }
            #endif

            let draftsTitle = clipStore.drafts.isEmpty
                ? Copy.Twitch.drafts
                : "\(Copy.Twitch.drafts) (\(clipStore.drafts.count))"
            DuoToolbarButton(
                title: draftsTitle,
                systemImage: Symbol.Twitch.drafts
            ) {
                showingDrafts = true
            }
            .badge(clipStore.unreadCount > 0 ? clipStore.unreadCount : clipStore.drafts.count)
            .accessibilityIdentifier("twitch.vod.toolbar.drafts")
        }
        .duoVisibilityPriority(.high)

        DuoOverflowToolbarMenu(Copy.Media.more) {
            if channelLoginForBrowse != nil {
                Button(Copy.TwitchVOD.pastBroadcasts, systemImage: Symbol.Twitch.vod) {
                    showingChannelVODs = true
                }
            }
            if !hasVideoError {
                Button(Copy.TwitchVOD.playbackSettings, systemImage: Symbol.Twitch.quality) {
                    showingPlaybackSettings = true
                }
                Button(Copy.TwitchVOD.setClipRange, systemImage: Symbol.Twitch.range) {
                    openRangeDrawer()
                }
                .disabled(host.recording != nil || isExtracting || showRangeDrawer)
                Button(Copy.TwitchVOD.chatPeaksAndMuted, systemImage: Symbol.Twitch.hypePeaks) {
                    showingPeaksSheet = true
                }
                .disabled(host.recording != nil || showRangeDrawer)
                Button(
                    isFullscreen ? Copy.Twitch.fullscreenExit : Copy.Twitch.fullscreenEnter,
                    systemImage: isFullscreen ? Symbol.Twitch.fullscreenExit : Symbol.Twitch.fullscreenEnter
                ) {
                    toggleFullscreen()
                }
            }
            Divider()
            Button(Copy.Twitch.openOnTwitch, systemImage: Symbol.Twitch.open) {
                openURL(TwitchVODAddress(videoID: vodID).webURL(at: displayPlayhead))
            }
            Button(Copy.Twitch.stop, systemImage: Symbol.Twitch.close, role: .destructive) {
                stopAndClose()
            }
        }
    }

    private var moreActions: [PaneAction] {
        var out: [PaneAction] = []
        if channelLoginForBrowse != nil {
            out.append(PaneAction(Copy.TwitchVOD.pastBroadcasts, systemImage: Symbol.Twitch.vod) {
                showingChannelVODs = true
            })
        }
        if !hasVideoError {
            out.append(PaneAction(Copy.TwitchVOD.playbackSettings, systemImage: Symbol.Twitch.quality) {
                showingPlaybackSettings = true
            })
            if host.recording == nil && !showRangeDrawer {
                out.append(PaneAction(Copy.TwitchVOD.setClipRange, systemImage: Symbol.Twitch.range) {
                    openRangeDrawer()
                })
                out.append(PaneAction(Copy.TwitchVOD.chatPeaksAndMuted, systemImage: Symbol.Twitch.hypePeaks) {
                    showingPeaksSheet = true
                })
            }
            out.append(PaneAction(
                isFullscreen ? Copy.Twitch.fullscreenExit : Copy.Twitch.fullscreenEnter,
                systemImage: isFullscreen ? Symbol.Twitch.fullscreenExit : Symbol.Twitch.fullscreenEnter
            ) {
                toggleFullscreen()
            })
        }
        out.append(PaneAction(Copy.Twitch.drafts, systemImage: Symbol.Twitch.drafts) {
            showingDrafts = true
        })
        out.append(PaneAction(Copy.Twitch.openOnTwitch, systemImage: Symbol.Twitch.open) {
            openURL(TwitchVODAddress(videoID: vodID).webURL(at: displayPlayhead))
        })
        out.append(PaneAction(Copy.Twitch.stop, systemImage: Symbol.Twitch.close, role: .destructive) {
            stopAndClose()
        })
        return out
    }

    // MARK: - Adaptive Watch Body

    private var adaptiveWatch: some View {
        Group {
            if isFullscreen {
                fullscreenWatch
            } else if isTabletop {
                // Tabletop (horizontal crease): unobstructed video on top half, controls + timeline + chat/range below.
                DuoSplit(ratio: 0.48, axes: [.vertical]) {
                    videoStage(showTransportOverlay: false, roundedCorners: false)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(Color.black)
                } secondary: {
                    VStack(spacing: 0) {
                        identityHeader(trailingInset: railClearance.portraitRailTrailing)
                        if !hasVideoError {
                            if !showRangeDrawer {
                                transportBar(overVideo: false)
                                    .padding(.leading, railClearance.leadingInset)
                                    .padding(.trailing, railClearance.portraitRailTrailing)
                                    .padding(.bottom, 6)
                            }
                            watchTimeline(
                                slim: isChatExpanded || isChatUnavailableOrFailed,
                                leadingInset: railClearance.leadingInset,
                                trailingInset: railClearance.portraitRailTrailing
                            )
                        }
                        secondaryPane(isSideBySide: false, showExpandToggle: !hasVideoError)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Self.theaterCanvas)
                    .safeAreaInset(edge: .bottom, spacing: 0) {
                        if !hasVideoError && !showRangeDrawer {
                            bottomTheaterDockInset
                        }
                    }
                }
            } else if isBookFold {
                // Book posture (vertical crease): media + timeline + dock on leading half, chat or range on trailing half.
                DuoSplit(ratio: 0.55, axes: [.horizontal]) {
                    wideMediaColumn
                } secondary: {
                    secondaryPane(isSideBySide: true, showExpandToggle: false)
                }
            } else {
                flatAdaptiveWatch
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            Self.theaterCanvas.ignoresSafeArea()
        }
        #if os(iOS)
        .tabletopTV(eligible: !showRangeDrawer && !hasVideoError && !host.isAudioOnly && !host.isPiPActive && host.recording == nil) {
            videoStage(showTransportOverlay: false, roundedCorners: false)
        } remote: {
            transportBar(overVideo: true, includeSpeedInTransport: true, showFullscreen: false)
        }
        .environment(\.roomLightSource, host.vodID == vodID ? .vod(vodID) : .steady)
        #endif
        .onGeometryChange(for: VODContainerMetrics.self) { proxy in
            VODContainerMetrics(size: proxy.size, trailingSafeArea: proxy.safeAreaInsets.trailing)
        } action: { next in
            if containerSize != next.size {
                containerSize = next.size
            }
            if abs(localTrailingSafeArea - next.trailingSafeArea) > 0.5 {
                localTrailingSafeArea = next.trailingSafeArea
            }
        }
        .animation(reduceMotion ? nil : .snappy(duration: 0.22), value: showRangeDrawer)
        .animation(reduceMotion ? nil : .snappy(duration: 0.22), value: isChatExpanded)
    }

    /// Single structural tree under `AnyLayout` keeping `TwitchVODVideoView` and `TwitchVODChatView` identity intact
    /// across portrait/landscape rotations and Duo fold/unfold transitions with zero black flash.
    private var flatAdaptiveWatch: some View {
        let sideBySide = isWideSideBySide
        let rail = sideBySide ? max(0, railClearance.wideTrailingGutter - TwitchVODLayout.standardInset) : 0
        let workspace = TwitchVODLayout.Workspace(
            size: CGSize(width: effectiveSize.width - rail, height: effectiveSize.height),
            trimming: showRangeDrawer && !hasVideoError,
            compactControls: typeSize.isAccessibilitySize
        )
        let below = sideBySide && workspace.trimBelowBothPanes
        let collapseMedia = !sideBySide && isChatExpanded && !hasVideoError && !showRangeDrawer
        let maxVideoH = TwitchWatchLayout.stackedVideoMaxHeight(for: effectiveSize)
        let layout = sideBySide
            ? AnyLayout(HStackLayout(spacing: 0))
            : AnyLayout(VStackLayout(spacing: 0))

        return layout {
            // Leading / top media column
            VStack(alignment: .leading, spacing: 0) {
                if !collapseMedia {
                    identityHeader(
                        trailingInset: sideBySide ? railClearance.leadingInset : railClearance.portraitRailTrailing
                    )
                }

                videoStage(showTransportOverlay: !collapseMedia, roundedCorners: sideBySide)
                    .modifier(VODStageAspectModifier(
                        hasVideoError: hasVideoError,
                        collapseMedia: collapseMedia,
                        sideBySide: sideBySide,
                        stackedMaxHeight: maxVideoH,
                        wideMaxHeight: workspace.videoMaxHeight
                    ))
                    .padding(.horizontal, sideBySide ? 10 : 0)
                    .opacity(collapseMedia ? 0 : 1)
                    .allowsHitTesting(!collapseMedia)
                    .accessibilityHidden(collapseMedia)
                    .clipped()

                if !collapseMedia && !hasVideoError {
                    watchTimeline(
                        slim: isChatUnavailableOrFailed,
                        leadingInset: railClearance.leadingInset,
                        trailingInset: sideBySide ? railClearance.leadingInset : railClearance.portraitRailTrailing
                    )
                    .padding(.top, 6)

                    if sideBySide && !showRangeDrawer {
                        wideDock
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: sideBySide ? .infinity : nil, alignment: sideBySide ? .center : .top)
            .clipped()

            #if os(macOS)
            // Trimming and error recovery also live in this column. Always reveal them.
            MacTwitchChatColumn(
                sideBySide: sideBySide,
                availableWidth: effectiveSize.width,
                hidden: sideBySide && macChatHidden && !showRangeDrawer && !hasVideoError
            ) {
                secondaryPane(
                    isSideBySide: sideBySide,
                    showExpandToggle: !sideBySide && !hasVideoError,
                    trimBelow: below
                )
            }
            #else
            if sideBySide || hasVideoError {
                Rectangle()
                    .fill(Color.white.opacity(0.10))
                    .frame(width: sideBySide ? 1 : nil, height: sideBySide ? nil : 1)
                    .accessibilityHidden(true)
            }

            secondaryPane(
                isSideBySide: sideBySide,
                showExpandToggle: !sideBySide && !hasVideoError,
                trimBelow: below
            )
            .frame(width: sideBySide ? workspace.chatWidth : nil)
            .frame(maxWidth: sideBySide ? workspace.chatWidth : .infinity, maxHeight: .infinity)
            #endif
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if below {
                trimWorkspace
                    .padding(.horizontal, TwitchVODLayout.standardInset)
                    .padding(.bottom, 8)
                    .background(Self.theaterCanvas)
                    .overlay(alignment: .top) { Divider() }
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            } else if !sideBySide && !hasVideoError && !showRangeDrawer {
                bottomTheaterDockInset
            }
        }
        .padding(.trailing, rail)
    }

    private var wideDock: some View {
        VStack(spacing: 6) {
            quickExtractionBanner
            theaterDock
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity)
    }

    private var wideMediaColumn: some View {
        let wideVideoMaxH: CGFloat? = effectiveSize.height > 0
            ? max(150, effectiveSize.height - (hasVideoError ? 96 : 210))
            : nil
        return VStack(alignment: .leading, spacing: 0) {
            identityHeader(trailingInset: railClearance.leadingInset)
            videoStage(showTransportOverlay: true, roundedCorners: true)
                .modifier(VODStageAspectModifier(
                    hasVideoError: hasVideoError,
                    collapseMedia: false,
                    sideBySide: true,
                    stackedMaxHeight: nil,
                    wideMaxHeight: wideVideoMaxH
                ))
                .padding(.horizontal, railClearance.leadingInset)
            if !hasVideoError {
                watchTimeline(
                    slim: isChatUnavailableOrFailed,
                    leadingInset: railClearance.leadingInset,
                    trailingInset: railClearance.leadingInset
                )
                .padding(.top, 6)
                if !showRangeDrawer { wideDock }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
        .background(Self.theaterCanvas)
    }

    // MARK: - Inline trim and chat

    private var trimWorkspace: some View {
        TwitchVODRangeDrawer(
            duration: totalDuration,
            playhead: displayPlayhead,
            storyboard: resolved?.storyboard,
            hype: vodStore.chat.hype,
            mutedSegments: vodInfo?.mutedSegments ?? [],
            rangeStart: $rangeStart,
            rangeEnd: $rangeEnd,
            extractionState: vodStore.clipExtraction,
            onApplyPreset: { applyRangePreset(seconds: $0) },
            onReset: {
                rangeStart = originalSelection.lowerBound
                rangeEnd = originalSelection.upperBound
                inspectTrimFrame(rangeStart)
            },
            onSeekPlayhead: inspectTrimFrame,
            onMarkIn: markInAtPlayhead,
            onMarkOut: markOutAtPlayhead,
            onEditClip: { triggerExtractClip(start: rangeStart, end: rangeEnd) },
            onCancelExtract: vodStore.cancelClipExtraction,
            onClose: closeRangeDrawer
        )
    }

    @ViewBuilder
    private func secondaryPane(isSideBySide: Bool, showExpandToggle: Bool, trimBelow: Bool = false) -> some View {
        // The flat layout already excluded the system rail before sizing both columns.
        let trailingGutter = isBookFold ? railClearance.wideTrailingGutter : railClearance.leadingInset
        let chatHeaderTrailing = (!isSideBySide && isChatExpanded)
            ? railClearance.portraitRailTrailing
            : trailingGutter

        ZStack {
            if hasVideoError {
                videoErrorChatFallback(trailingInset: trailingGutter)
            } else if showRangeDrawer && !trimBelow {
                ScrollView(showsIndicators: false) {
                    trimWorkspace
                        .padding(.leading, 12)
                        .padding(.trailing, max(12, (isSideBySide ? trailingGutter : railClearance.portraitRailTrailing) - 4))
                        .padding(.bottom, 10)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .transition(.opacity)
            } else {
                TwitchVODChatView(
                    snapshot: vodStore.chat,
                    canAddEmotes: model.sevenTv.isLinked,
                    showExpandToggle: showExpandToggle,
                    isChatExpanded: isChatExpanded,
                    leadingInset: railClearance.leadingInset,
                    trailingInset: trailingGutter,
                    headerTrailingInset: chatHeaderTrailing,
                    canSeek: host.recording == nil && !showRangeDrawer,
                    onToggleExpandChat: {
                        withAnimation(reduceMotion ? nil : .snappy(duration: 0.22)) {
                            isChatExpanded.toggle()
                        }
                    },
                    onRetryChat: {
                        vodStore.retryChat(at: displayPlayhead)
                    },
                    onSeekTo: { offset in
                        seekAndSync(to: offset)
                    },
                    onAddEmote: presentAddEmote,
                    onTapEmote: { base, over in
                        inspectedEmote = TwitchInspectedEmote(base: base, over: over)
                    }
                )
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func videoErrorChatFallback(trailingInset: CGFloat) -> some View {
        VStack(spacing: 10) {
            Image(systemName: Symbol.Twitch.chat)
                .font(.system(size: 28, weight: .regular))
                .foregroundStyle(Color(hex: 0xCEC4E8))

            Text(Copy.TwitchVOD.chatUnavailableTitle)
                .font(Font.cobalt(17, .semibold))
                .foregroundStyle(.white)
                .multilineTextAlignment(.center)

            Text(Copy.TwitchVOD.chatUnavailableBody)
                .font(Font.cobalt(13.5))
                .foregroundStyle(Color(hex: 0xC5C0CF))
                .multilineTextAlignment(.center)
                .frame(maxWidth: 280)

            Button {
                showingDrafts = true
            } label: {
                Label(Copy.TwitchVOD.viewDrafts, systemImage: Symbol.Twitch.drafts)
                    .font(Font.cobalt(13.5, .semibold))
                    .foregroundStyle(Self.accent)
                    .padding(.horizontal, 18)
                    .frame(minHeight: Metrics.hit)
                    .mediaGlassCapsule()
            }
            .buttonStyle(.plain)
            .padding(.top, 4)
            .accessibilityIdentifier("twitch.vod.error.viewDrafts")
        }
        .padding(.leading, railClearance.leadingInset)
        .padding(.trailing, trailingInset)
        .padding(.vertical, 20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Channel & Broadcast Identity Header

    private func identityHeader(trailingInset: CGFloat) -> some View {
        let subtitle: String = {
            if let title = vodInfo?.title, !title.isEmpty { return title }
            if vodStore.isLoadingVOD { return Copy.TwitchVOD.loadingVOD }
            return Copy.TwitchVOD.pastBroadcasts
        }()
        let metaText: String? = {
            if let date = vodInfo?.createdAt {
                return TwitchVODLayout.formatRelativeAge(from: date)
            }
            if let views = vodInfo?.viewCount, views > 0 {
                return "\(Copy.Twitch.viewers(views)) views"
            }
            return nil
        }()

        return Button {
            if channelLoginForBrowse != nil {
                showingChannelVODs = true
            }
        } label: {
            HStack(spacing: 10) {
                channelAvatar
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 5) {
                        Text(titleText)
                            .font(Font.cobalt(15.5, .semibold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                        if let metaText {
                            Text("· \(metaText)")
                                .font(Font.cobalt(12, .medium))
                                .foregroundStyle(Self.mutedInk)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                    }
                    Text(subtitle)
                        .font(Font.cobalt(13))
                        .foregroundStyle(Color(hex: 0xC2BFCB))
                        .lineLimit(isWideSideBySide && !showRangeDrawer && effectiveSize.height > 550 ? 2 : 1)
                }
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(channelLoginForBrowse == nil)
        .padding(.leading, railClearance.leadingInset)
        .padding(.trailing, trailingInset)
        .padding(.top, 6)
        .padding(.bottom, 8)
        .accessibilityLabel(
            channelLoginForBrowse != nil
                ? "\(titleText), \(subtitle), \(Copy.TwitchVOD.pastBroadcasts)"
                : "\(titleText), \(subtitle)"
        )
        .accessibilityIdentifier("twitch.vod.identityHeader")
    }

    private var channelAvatar: some View {
        Group {
            if let url = vodInfo?.channelAvatarURL {
                StillImage(url: url)
                    .scaledToFill()
            } else {
                ZStack {
                    Color.white.opacity(0.12)
                    Text(String(titleText.prefix(1)).uppercased())
                        .font(Font.cobalt(15, .semibold))
                        .foregroundStyle(.white)
                }
            }
        }
        .frame(width: 36, height: 36)
        .clipShape(Circle())
        .overlay {
            Circle()
                .strokeBorder(Color.white.opacity(0.18), lineWidth: 0.75)
                .allowsHitTesting(false)
        }
    }

    // MARK: - Fullscreen Mode (DuoMediaOverlay + Clear Liquid Glass — Rules 16 & 18)

    private var fullscreenWatch: some View {
        DuoMediaOverlay(edge: .bottom, axes: [.horizontal, .vertical]) { isSeparated in
            if isSeparated {
                // Partially folded while fullscreen: unobstructed video on one half, theater controls on the other.
                VStack(spacing: 14) {
                    identityHeader(trailingInset: railClearance.leadingInset)
                    Spacer(minLength: 0)
                    watchTimeline(slim: false, leadingInset: 18, trailingInset: 18)
                    if !showRangeDrawer {
                        transportBar(overVideo: false, includeSpeedInTransport: true)
                            .padding(.horizontal, 18)
                        theaterDock
                            .padding(.horizontal, 18)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.vertical, 12)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Self.theaterCanvas)
            } else if showsFullscreenButtons || host.recording != nil {
                VStack(spacing: 0) {
                    HStack(spacing: 10) {
                        MediaUnifiedHeaderPill(
                            title: titleText,
                            statusColor: Self.accent,
                            subtitle: vodInfo?.title
                        )
                        Spacer(minLength: 8)
                        MediaGlassGroup(spacing: 8) {
                            if let recording = host.recording {
                                stopButton(recording, compact: true)
                            } else if !showRangeDrawer {
                                recordButton(labeled: false)
                                    .mediaGlassCircle()
                            }
                            Button {
                                toggleFullscreen()
                            } label: {
                                Image(systemName: Symbol.Twitch.fullscreenExit)
                                    .font(.system(size: 14.5, weight: .semibold))
                                    .foregroundStyle(.white)
                                    .frame(width: Metrics.hit, height: Metrics.hit)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .mediaGlassCircle()
                            .accessibilityLabel(Copy.Twitch.fullscreenExit)
                        }
                    }
                    .padding(.horizontal, 18)
                    .padding(.top, 12)
                    .background(alignment: .top) {
                        MediaEdgeVignette(edge: .top, height: 96, intensity: 0.48)
                    }

                    Spacer(minLength: 0)

                    VStack(spacing: 8) {
                        if !showRangeDrawer {
                            transportBar(overVideo: true, includeSpeedInTransport: true)
                                .padding(.horizontal, 18)
                        }
                        watchTimeline(slim: false, leadingInset: 18, trailingInset: 18)
                    }
                    .padding(.bottom, 16)
                    .background(alignment: .bottom) {
                        MediaEdgeVignette(edge: .bottom, height: 156, intensity: 0.56)
                    }
                }
                .transition(.opacity)
            }
        } media: {
            ZStack {
                Color.black.ignoresSafeArea()
                videoStage(showTransportOverlay: false, roundedCorners: false)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        withAnimation(reduceMotion ? nil : .snappy(duration: 0.2)) {
                            model.settings.twitchFullscreenShowButtons.toggle()
                        }
                    }
            }
        }
    }

    // MARK: - Video Stage & Grouped Clear Liquid Glass Transport

    private func videoStage(showTransportOverlay: Bool, roundedCorners: Bool) -> some View {
        let cornerRadius: CGFloat = roundedCorners ? 16 : 0
        return ZStack {
            Color.black

            if let error = playbackFailure {
                videoErrorStage(error: error)
            } else if vodStore.isLoadingVOD && resolved == nil {
                VStack(spacing: 8) {
                    ProgressView().tint(.white)
                    Text(Copy.TwitchVOD.loadingVOD)
                        .font(Font.cobalt(12.5))
                        .foregroundStyle(.white.opacity(0.78))
                }
            } else if host.isAudioOnly {
                VStack(spacing: 10) {
                    Image(systemName: Symbol.Twitch.audioOnly)
                        .font(.system(size: 26, weight: .medium))
                        .foregroundStyle(Self.accent)
                    Text(Copy.Twitch.audioOnly)
                        .font(Font.cobalt(13.5, .semibold))
                        .foregroundStyle(.white.opacity(0.9))
                    if let videoVariant = resolved?.variants.first(where: { !$0.isAudioOnly }) {
                        Button {
                            host.selectVariant(videoVariant)
                        } label: {
                            Text(Copy.Twitch.restoreVideo)
                                .font(Font.cobalt(12.5, .semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 14)
                                .frame(minHeight: 34)
                                .mediaGlassCapsule()
                        }
                        .buttonStyle(.plain)
                    }
                }
            } else {
                TwitchVODVideoView(host: host)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        togglePlayback()
                    }
            }

            if host.isBuffering && resolved != nil && playbackFailure == nil {
                ProgressView()
                    .tint(.white)
                    .padding(10)
                    .mediaGlassCircle(interactive: false)
                    .allowsHitTesting(false)
            }

            // Unobtrusive coral copyright-mute pill
            if (vodInfo?.isMuted(at: displayPlayhead) ?? host.isInMutedSegment) && !hasVideoError {
                VStack {
                    HStack {
                        HStack(spacing: 5) {
                            Image(systemName: Symbol.Twitch.muted)
                                .font(.system(size: 11, weight: .semibold))
                            Text(Copy.TwitchVOD.audioMuted)
                                .font(Font.cobalt(11.5, .semibold))
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .mediaGlassCapsule(interactive: false, tint: Self.coral.opacity(0.68))
                        Spacer()
                    }
                    .padding(12)
                    Spacer()
                }
                .allowsHitTesting(false)
                .accessibilityIdentifier("twitch.vod.mutedAudioPill")
            }

            if showTransportOverlay && !showRangeDrawer && resolved != nil && !hasVideoError {
                let trailingEdge = (isSideBySidePosture || isFullscreen)
                    ? CGFloat(12)
                    : max(12, railClearance.portraitRailTrailing - 4)
                VStack(spacing: 0) {
                    Spacer(minLength: 0)
                    transportBar(overVideo: true)
                        .padding(.leading, 12)
                        .padding(.trailing, trailingEdge)
                        .padding(.bottom, 10)
                        .background(alignment: .bottom) {
                            MediaEdgeVignette(edge: .bottom, height: 78, intensity: 0.48)
                        }
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
    }

    private func videoErrorStage(error: String) -> some View {
        let extraTrailing = isSideBySidePosture ? CGFloat(0) : max(0, railClearance.portraitRailTrailing - railClearance.leadingInset)
        return ZStack {
            if let thumbURL = vodInfo?.thumbnailURL {
                StillImage(url: thumbURL)
                    .scaledToFill()
                    .blur(radius: 26)
                    .opacity(0.28)
                    .clipped()
                    .allowsHitTesting(false)
            }
            Self.theaterCanvas.opacity(0.88)
                .allowsHitTesting(false)

            VStack(spacing: 8) {
                Image(systemName: Symbol.Twitch.vodUnavailable)
                    .font(.system(size: 30, weight: .regular))
                    .foregroundStyle(Color(hex: 0xCEC4E8))

                Text(Copy.TwitchVOD.replayUnavailableTitle)
                    .font(Font.cobalt(19, .semibold))
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)

                Text(error.isEmpty ? Copy.TwitchVOD.replayUnavailableBody : error)
                    .font(Font.cobalt(13))
                    .foregroundStyle(Color(hex: 0xC5C0CF))
                    .multilineTextAlignment(.center)
                    .lineLimit(3)
                    .frame(maxWidth: 280)

                HStack(spacing: 10) {
                    Button {
                        Task { await loadVODSession(forceReload: true) }
                    } label: {
                        Label(Copy.TwitchVOD.tryAgain, systemImage: Symbol.Twitch.retry)
                            .font(Font.cobalt(13.5, .semibold))
                            .lineLimit(1)
                            .foregroundStyle(Self.clipInk)
                            .padding(.horizontal, 18)
                            .frame(minHeight: Metrics.hit)
                            .background(Self.accent, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("twitch.vod.error.retry")

                    if channelLoginForBrowse != nil {
                        Button {
                            showingChannelVODs = true
                        } label: {
                            HStack(spacing: 4) {
                                Text(Copy.TwitchVOD.pastBroadcasts)
                                    .font(Font.cobalt(13.5, .semibold))
                                    .lineLimit(1)
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 11, weight: .bold))
                            }
                            .foregroundStyle(Self.accent)
                            .padding(.horizontal, 12)
                            .frame(minHeight: Metrics.hit)
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("twitch.vod.error.pastBroadcasts")
                    }
                }
                .padding(.top, 6)
            }
            .padding(.leading, 18)
            .padding(.trailing, 18 + extraTrailing)
            .padding(.vertical, 16)
        }
    }

    private func transportBar(overVideo: Bool, includeSpeedInTransport: Bool = false, showFullscreen: Bool = true) -> some View {
        MediaGlassGroup(spacing: 8) {
            HStack(spacing: 8) {
                // Grouped playback capsule: Play/Pause, -10s, +10s
                HStack(spacing: 0) {
                    transportIconButton(
                        systemImage: host.isPlaying ? "pause.fill" : "play.fill",
                        label: host.isPlaying ? Copy.Twitch.pause : Copy.Twitch.play,
                        accessibilityID: "twitch.vod.playPause"
                    ) {
                        togglePlayback()
                    }
                    transportIconButton(
                        systemImage: Symbol.Twitch.skipBack10,
                        label: Copy.TwitchVOD.skipBack10
                    ) {
                        seekAndSync(to: displayPlayhead - 10)
                    }
                    .disabled(host.recording != nil)
                    transportIconButton(
                        systemImage: Symbol.Twitch.skipForward10,
                        label: Copy.TwitchVOD.skipForward10
                    ) {
                        seekAndSync(to: displayPlayhead + 10)
                    }
                    .disabled(host.recording != nil)
                }
                .padding(.horizontal, 3)
                .modifier(TheaterGlassOrSurfaceCapsule(overVideo: overVideo))

                Spacer(minLength: 8)

                // Grouped utility capsule: optional speed, Mute, Fullscreen
                HStack(spacing: 0) {
                    if includeSpeedInTransport {
                        speedMenuButton(compact: true)
                    }
                    #if os(macOS)
                    if !ownsGlassHUD || isFullscreen {
                        transportIconButton(
                            systemImage: host.isPiPActive ? Symbol.Twitch.pipExit : Symbol.Twitch.pipEnter,
                            label: host.isPiPActive ? Copy.Twitch.pipExit : Copy.Twitch.pipEnter
                        ) {
                            host.togglePiP()
                        }
                        .disabled(!host.isPiPActive && (!host.isPiPPossible || host.isAudioOnly))
                    }
                    #endif
                    transportIconButton(
                        systemImage: host.isMuted ? Symbol.Twitch.muted : Symbol.Twitch.unmuted,
                        label: host.isMuted ? Copy.Twitch.unmute : Copy.Twitch.mute
                    ) {
                        host.toggleMute()
                    }
                    if showFullscreen {
                        transportIconButton(
                            systemImage: isFullscreen ? Symbol.Twitch.fullscreenExit : Symbol.Twitch.fullscreenEnter,
                            label: isFullscreen ? Copy.Twitch.fullscreenExit : Copy.Twitch.fullscreenEnter
                        ) {
                            toggleFullscreen()
                        }
                    }
                }
                .padding(.horizontal, 3)
                .modifier(TheaterGlassOrSurfaceCapsule(overVideo: overVideo))
            }
        }
    }

    private func transportIconButton(
        systemImage: String,
        label: String,
        accessibilityID: String? = nil,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 14.5, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: Metrics.hit, height: Metrics.hit)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .modifier(OptionalAccessibilityID(id: accessibilityID))
    }

    // MARK: - Quiet Integrated Timeline (Hype Sparkline + 7TV Peak Pins + Coral Mutes + 44 pt Scrubber)

    @ViewBuilder
    private func watchTimeline(slim: Bool, leadingInset: CGFloat, trailingInset: CGFloat) -> some View {
        if showRangeDrawer {
            selectionTransport
                .padding(.leading, leadingInset)
                .padding(.trailing, trailingInset)
        } else {
            scrubberAndHypeRail(slim: slim, leadingInset: leadingInset, trailingInset: trailingInset)
        }
    }

    /// The only playback controls visible while trimming. Keep them next to the picture
    /// even if the editor scrolls in a short pane. The filmstrip handles seeking.
    private var selectionTransport: some View {
        let playing = host.previewLoopRange != nil
        let elapsed = max(0, min(displayPlayhead, rangeEnd) - rangeStart)
        let length = max(1, rangeEnd - rangeStart)
        let title = playing ? Copy.TwitchVOD.stopSelection : Copy.TwitchVOD.playSelection
        return HStack(spacing: 0) {
            Button(action: togglePreviewLoop) {
                ViewThatFits(in: .horizontal) {
                    Label(playing || previewMuted ? title : Copy.TwitchVOD.previewSound,
                          systemImage: playing ? "stop.fill" : "play.fill")
                    Label(title, systemImage: playing ? "stop.fill" : "play.fill")
                    Label(playing ? Copy.TwitchVOD.stopClip : Copy.Twitch.play,
                          systemImage: playing ? "stop.fill" : "play.fill")
                    Image(systemName: playing ? "stop.fill" : "play.fill").frame(width: 20)
                }
                .font(.system(size: 14, weight: .semibold))
                .lineLimit(1)
                .foregroundStyle(Color.black)
                .padding(.horizontal, 12)
                .frame(minHeight: Metrics.hit)
                .background(playing ? Self.gold : Color.white, in: Capsule())
            }
            .buttonStyle(.plain)
            .disabled(isExtracting)
            .accessibilityLabel(playing || previewMuted ? title : Copy.TwitchVOD.previewSound)
            .accessibilityIdentifier("twitch.vod.range.preview")

            Spacer(minLength: 4)
            VStack(spacing: 4) {
                Text("\(Copy.TwitchVOD.trimClock(elapsed)) / \(Copy.TwitchVOD.trimClock(length))")
                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                ProgressView(value: elapsed, total: length)
                    .tint(Self.gold)
                    .accessibilityHidden(true)
            }
            .frame(width: 118)
            .layoutPriority(1)
            .padding(.horizontal, 6)
            Spacer(minLength: 0)

            transportIconButton(
                systemImage: previewMuted ? Symbol.Twitch.muted : Symbol.Twitch.unmuted,
                label: previewMuted ? Copy.Twitch.unmute : Copy.Twitch.mute
            ) {
                previewMuted.toggle()
                if playing { host.setMuted(previewMuted) }
            }
            transportIconButton(
                systemImage: isFullscreen ? Symbol.Twitch.fullscreenExit : Symbol.Twitch.fullscreenEnter,
                label: isFullscreen ? Copy.Twitch.fullscreenExit : Copy.Twitch.fullscreenEnter,
                action: toggleFullscreen
            )
        }
        .frame(minHeight: 48)
    }

    private func scrubberAndHypeRail(slim: Bool, leadingInset: CGFloat, trailingInset: CGFloat) -> some View {
        let hype = vodStore.chat.hype
        let muted = vodInfo?.mutedSegments ?? []
        let frac = max(0, min(1, displayPlayhead / totalDuration))
        let showSparkline = !slim && !hype.buckets.isEmpty
        let railHeight: CGFloat = showSparkline ? 84 : 46
        let minPinSpacing: CGFloat = typeSize.isAccessibilitySize ? 44 : 30
        let alwaysShowHours = totalDuration >= 3600

        return GeometryReader { geo in
            let w = max(1, geo.size.width)
            let visiblePeaks = showSparkline
                ? TwitchVODLayout.visiblePeakIndices(
                    peaks: hype.peaks,
                    duration: totalDuration,
                    trackWidth: w,
                    minSpacing: minPinSpacing
                )
                : []

            ZStack(alignment: .bottomLeading) {
                if showSparkline {
                    // Two-tier sparkline (solid purple reviewed vs dotted muted sampled)
                    Canvas { ctx, size in
                        guard !hype.buckets.isEmpty else { return }
                        let count = hype.buckets.count
                        let step = size.width / CGFloat(max(1, count))
                        for (idx, bucket) in hype.buckets.enumerated() where bucket.coverage != .unknown {
                            let x = (CGFloat(idx) + 0.5) * step
                            let h = max(3, CGFloat(bucket.normalizedIntensity) * (size.height - 6))
                            var path = Path()
                            path.move(to: CGPoint(x: x, y: size.height - 2))
                            path.addLine(to: CGPoint(x: x, y: size.height - 2 - h))
                            if bucket.isReviewed {
                                ctx.stroke(
                                    path,
                                    with: .color(Self.hypeReviewed.opacity(0.92)),
                                    style: StrokeStyle(lineWidth: max(1.8, step * 0.62), lineCap: .round)
                                )
                            } else {
                                ctx.stroke(
                                    path,
                                    with: .color(Self.hypeSampled.opacity(0.84)),
                                    style: StrokeStyle(lineWidth: max(1.6, step * 0.56), lineCap: .round, dash: [1.8, 3.6])
                                )
                            }
                        }
                    }
                    .frame(height: 46)
                    .padding(.bottom, 30)
                    .allowsHitTesting(false)

                    // Collision-thinned clickable 7TV emote peak pins (full 44 pt tap targets)
                    ForEach(visiblePeaks, id: \.self) { idx in
                        let peak = hype.peaks[idx]
                        let px = max(14, min(w - 14, CGFloat(peak.offsetSeconds / totalDuration) * w))
                        Button {
                            seekAndSync(to: peak.offsetSeconds)
                        } label: {
                            EmotePicture(url: peak.emote.url, animated: false, side: 18)
                                .frame(width: 24, height: 24)
                                .background(Color(hex: 0x282332).opacity(0.94), in: Circle())
                                .overlay {
                                    Circle().strokeBorder(Color(hex: 0xA479DC).opacity(0.62), lineWidth: 1)
                                }
                                .frame(width: Metrics.hit, height: Metrics.hit)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("\(TwitchVODAddress.formatClock(peak.offsetSeconds)) · \(peak.emote.name) ×\(peak.count)")
                        .accessibilityLabel("\(peak.emote.name) times \(peak.count) at \(TwitchVODAddress.formatClock(peak.offsetSeconds))")
                        .offset(x: px - Metrics.hit * 0.5, y: -(railHeight - Metrics.hit))
                        .zIndex(2)
                    }
                }

                // Integrated timestamps cleanly under the track (current bold white, total muted)
                HStack {
                    Text(TwitchVODAddress.formatClock(displayPlayhead, alwaysShowHours: alwaysShowHours))
                        .font(.system(size: 11.5, weight: .semibold, design: .monospaced).monospacedDigit())
                        .foregroundStyle(.white)
                    Spacer(minLength: 8)
                    Text(TwitchVODAddress.formatClock(totalDuration, alwaysShowHours: alwaysShowHours))
                        .font(.system(size: 11.5, weight: .medium, design: .monospaced).monospacedDigit())
                        .foregroundStyle(Self.mutedInk)
                }
                .allowsHitTesting(false)

                // 44 pt tall scrub target with progress track + independent coral muted segments + thumb
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.white.opacity(0.22))
                        .frame(height: 5)

                    Capsule()
                        .fill(Self.accent)
                        .frame(width: max(4, CGFloat(frac) * w), height: 5)

                    // Independent coral copyright-mute stripes always visible regardless of playback progress
                    ForEach(Array(muted.enumerated()), id: \.offset) { _, seg in
                        let x = CGFloat(seg.offset / totalDuration) * w
                        let segW = max(4, CGFloat(seg.duration / totalDuration) * w)
                        Capsule()
                            .fill(Self.coral)
                            .frame(width: min(max(0, w - x), segW), height: 5)
                            .offset(x: x)
                    }

                    Circle()
                        .fill(Color.white)
                        .frame(width: isScrubbing ? 15 : 12, height: isScrubbing ? 15 : 12)
                        .shadow(color: .black.opacity(0.55), radius: 3, y: 1)
                        .offset(x: max(0, min(w - 12, CGFloat(frac) * w - 6)))
                }
                .frame(height: Metrics.hit)
                .contentShape(Rectangle())
                .offset(y: -4)
                .highPriorityGesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            let f = max(0, min(1, Double(value.location.x / w)))
                            let target = f * totalDuration
                            isScrubbing = true
                            scrubSeconds = target
                            vodStore.seekChat(to: target, immediate: false)
                            loadScrubThumbnail(at: target)
                        }
                        .onEnded { value in
                            let f = max(0, min(1, Double(value.location.x / w)))
                            let target = f * totalDuration
                            isScrubbing = false
                            scrubThumbnail = nil
                            scrubThumbTask?.cancel()
                            seekAndSync(to: target)
                        }
                )
            }
            .frame(height: railHeight, alignment: .bottom)
            .overlay(alignment: .topLeading) {
                if isScrubbing {
                    let bubbleW: CGFloat = 118
                    let bubbleX = max(0, min(w - bubbleW, CGFloat(scrubSeconds / totalDuration) * w - bubbleW * 0.5))
                    VStack(spacing: 4) {
                        Group {
                            if let scrubThumbnail {
                                Image(decorative: scrubThumbnail, scale: 1)
                                    .resizable()
                                    .scaledToFill()
                            } else {
                                Color.black.opacity(0.85)
                            }
                        }
                        .frame(width: bubbleW, height: 64)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        Text(TwitchVODAddress.formatClock(scrubSeconds, alwaysShowHours: alwaysShowHours))
                            .font(.system(size: 11.5, weight: .semibold, design: .monospaced).monospacedDigit())
                            .foregroundStyle(.white)
                    }
                    .padding(4)
                    .mediaGlassRounded(cornerRadius: 12, interactive: false)
                    .offset(x: bubbleX, y: -96)
                    .allowsHitTesting(false)
                }
            }
        }
        .frame(height: railHeight)
        .disabled(host.recording != nil)
        .allowsHitTesting(host.recording == nil)
        .padding(.leading, leadingInset)
        .padding(.trailing, trailingInset)
    }

    // MARK: - Floating Liquid Glass Theater Dock

    private var bottomTheaterDockInset: some View {
        VStack(spacing: 8) {
            quickExtractionBanner
                .padding(.horizontal, railClearance.leadingInset)
            theaterDock
                .padding(.horizontal, 14)
        }
        .padding(.top, 6)
        .padding(.bottom, 8)
    }

    private var theaterDock: some View {
        MediaGlassGroup(spacing: 4) {
            Group {
                if let recording = host.recording {
                    HStack(spacing: 8) {
                        Button(Copy.Editor.cancel, action: host.cancelRecording)
                            .font(Font.cobalt(13, .medium))
                            .foregroundStyle(.white)
                            .frame(minHeight: Metrics.hit)
                            .padding(.leading, 10)
                            .accessibilityLabel(Copy.TwitchVOD.cancelRecording)
                        Spacer(minLength: 0)
                        stopButton(recording, compact: false)
                    }
                } else {
                    ViewThatFits(in: .horizontal) {
                        dockControls(labeled: true, compact: false)
                        dockControls(labeled: false, compact: false)
                        dockControls(labeled: false, compact: true)
                    }
                }
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .frame(maxWidth: 480)
            .mediaGlassCapsule(interactive: true)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("twitch.vod.theaterDock")
    }

    private func dockControls(labeled: Bool, compact: Bool) -> some View {
        HStack(spacing: compact ? 0 : 4) {
            speedMenuButton(compact: compact)
            Button {
                showingPlaybackSettings = true
            } label: {
                Image(systemName: Symbol.Twitch.quality)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.92))
                    .frame(width: Metrics.hit, height: Metrics.hit)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(Copy.TwitchVOD.playbackSettings)
            .accessibilityIdentifier("twitch.vod.playbackSettings")

            Spacer(minLength: 0)

            recordButton(labeled: labeled)
            Button(action: toggleRangeDrawer) {
                HStack(spacing: 5) {
                    Image(systemName: Symbol.Twitch.range)
                    if !compact { Text(Copy.Editor.trim) }
                }
                .font(Font.cobalt(13, .semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, compact ? 0 : 10)
                .frame(minWidth: Metrics.hit, minHeight: Metrics.hit)
                .contentShape(Rectangle())
            }
            .disabled(isExtracting || resolved == nil)
            .accessibilityLabel(Copy.TwitchVOD.trimClip)
            .accessibilityIdentifier("twitch.vod.rangeToggle")

            Button(action: triggerQuickClip30s) {
                HStack(spacing: 5) {
                    Image(systemName: Symbol.Twitch.clip)
                    Text(compact ? "30s" : Copy.TwitchVOD.clip30s)
                }
                .font(Font.cobalt(13.5, .semibold))
                .foregroundStyle(Self.clipInk)
                .padding(.horizontal, compact ? 10 : 14)
                .frame(minHeight: Metrics.hit)
                .background(Self.accent, in: Capsule())
                .contentShape(Rectangle())
            }
            .disabled(resolved == nil || isExtracting)
            .accessibilityLabel(Copy.TwitchVOD.clip30s)
            .accessibilityIdentifier("twitch.vod.clip30s")
        }
        .lineLimit(1)
    }

    private func recordButton(labeled: Bool) -> some View {
        Button {
            guard !isExtracting, !isScrubbing, resolved != nil, host.vodID == vodID else { return }
            vodStore.clearClipExtractionError()
            host.startRecording()
        } label: {
            HStack(spacing: 5) {
                Image(systemName: Symbol.Twitch.record)
                    .font(.system(size: 19, weight: .semibold))
                    .foregroundStyle(Self.coral)
                if labeled {
                    Text(Copy.Twitch.record)
                        .font(Font.cobalt(13, .semibold))
                        .foregroundStyle(.white)
                }
            }
            .frame(minWidth: Metrics.hit, minHeight: Metrics.hit)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!host.canRecord || resolved == nil || isExtracting || showRangeDrawer)
        .accessibilityLabel(Copy.Twitch.record)
        .accessibilityIdentifier("twitch.vod.record")
    }

    private func stopButton(_ recording: TwitchVODRecording, compact: Bool) -> some View {
        let elapsed = recording.elapsed(at: host.currentTime)
        let timer = TwitchVODAddress.formatClock(elapsed)
        let limit = TwitchVODAddress.formatClock(recording.limit - recording.start)
        return Button(action: finishRecording) {
            HStack(spacing: 6) {
                Image(systemName: Symbol.Twitch.recordStop)
                    .font(.system(size: 18, weight: .bold))
                    .foregroundStyle(Self.coral)
                if !compact { Text(Copy.TwitchVOD.stopClip) }
                Text(compact ? timer : "\(timer) / \(limit)")
                    .monospacedDigit()
            }
            .font(.system(size: 14, weight: .semibold))
            .lineLimit(1)
            .foregroundStyle(.white)
            .padding(.horizontal, compact ? 9 : 14)
            .frame(minHeight: Metrics.hit)
            .background(Color(hex: 0x4F2024), in: Capsule())
        }
        .buttonStyle(.plain)
        .disabled(elapsed < 1)
        .accessibilityLabel(Copy.TwitchVOD.finishRecording)
        .accessibilityValue(timer)
        .accessibilityIdentifier("twitch.vod.record.stop")
    }

    private func speedMenuButton(compact: Bool) -> some View {
        Menu {
            ForEach(TwitchVODPlayerHost.supportedRates, id: \.self) { rate in
                Button {
                    host.setRate(rate)
                } label: {
                    if abs(host.playbackRate - rate) < 0.01 {
                        Label(Copy.TwitchVOD.speedLabel(rate), systemImage: "checkmark")
                    } else {
                        Text(Copy.TwitchVOD.speedLabel(rate))
                    }
                }
            }
        } label: {
            HStack(spacing: 3) {
                Text(Copy.TwitchVOD.speedLabel(host.playbackRate))
                    .font(.system(size: compact ? 12.5 : 13.5, weight: .semibold, design: .monospaced).monospacedDigit())
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                if !compact {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 9.5, weight: .bold))
                }
            }
            .foregroundStyle(.white)
            .padding(.horizontal, compact ? 8 : 11)
            .frame(minWidth: Metrics.hit, minHeight: Metrics.hit)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Copy.TwitchVOD.speed)
    }

    @ViewBuilder
    private var quickExtractionBanner: some View {
        switch vodStore.clipExtraction {
        case .extracting(let frac, let stage):
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                    .tint(.white)
                Text(stage)
                    .font(CobaltType.captionSmall)
                    .foregroundStyle(.white)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text("\(Int((frac * 100).rounded()))%")
                    .font(.system(size: 11.5, weight: .semibold, design: .monospaced).monospacedDigit())
                    .foregroundStyle(Self.accent)
                Button(Copy.Editor.cancel) {
                    vodStore.cancelClipExtraction()
                }
                .font(Font.cobalt(12, .semibold))
                .foregroundStyle(Self.mutedInk)
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .frame(maxWidth: 400)
            .mediaGlassCapsule(interactive: false)
        case .failed(let message):
            HStack(spacing: 8) {
                Image(systemName: Symbol.Twitch.warn)
                    .foregroundStyle(Self.coral)
                Text(message)
                    .font(CobaltType.captionSmall)
                    .foregroundStyle(Self.coral)
                    .lineLimit(2)
                Spacer(minLength: 4)
                Button(Copy.TwitchVOD.tryAgain) {
                    triggerExtractClip(start: rangeStart, end: rangeEnd)
                }
                .font(Font.cobalt(12, .semibold))
                .foregroundStyle(Self.accent)
                .buttonStyle(.plain)
                .frame(minHeight: Metrics.hit)
                Button {
                    vodStore.clearClipExtractionError()
                } label: {
                    Image(systemName: Symbol.Twitch.close)
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(Self.mutedInk)
                        .frame(width: 28, height: 28)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Copy.Twitch.close)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .frame(maxWidth: 400)
            .mediaGlassCapsule(interactive: false)
        case .idle:
            EmptyView()
        }
    }

    // MARK: - Playback Settings Sheet

    private var playbackSettingsSheet: some View {
        let variants = resolved?.variants ?? []
        return NavigationStack {
            List {
                Section(Copy.TwitchVOD.speed) {
                    ForEach(TwitchVODPlayerHost.supportedRates, id: \.self) { rate in
                        Button {
                            host.setRate(rate)
                        } label: {
                            HStack {
                                Text(Copy.TwitchVOD.speedLabel(rate))
                                    .font(.system(size: 14, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(CobaltColor.text)
                                Spacer()
                                if abs(host.playbackRate - rate) < 0.01 {
                                    Image(systemName: "checkmark")
                                        .font(.system(size: 13, weight: .bold))
                                        .foregroundStyle(TwitchChatPalette.twitch)
                                }
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }

                if !variants.isEmpty {
                    Section(Copy.Twitch.quality) {
                        ForEach(variants) { variant in
                            Button {
                                host.selectVariant(variant)
                            } label: {
                                HStack(spacing: 8) {
                                    if variant.isAudioOnly {
                                        Image(systemName: Symbol.Twitch.audioOnly)
                                            .foregroundStyle(TwitchChatPalette.twitch)
                                    }
                                    Text(variant.shortLabel)
                                        .font(Font.cobalt(14, .semibold))
                                        .foregroundStyle(CobaltColor.text)
                                    Spacer()
                                    if variant.id == host.selectedVariant?.id {
                                        Image(systemName: "checkmark")
                                            .font(.system(size: 13, weight: .bold))
                                            .foregroundStyle(TwitchChatPalette.twitch)
                                    }
                                }
                            }
                            .buttonStyle(.plain)
                            .disabled((host.recording != nil || showRangeDrawer) && variant.isAudioOnly)
                        }
                    }
                }

                Section {
                    Button {
                        host.toggleMute()
                    } label: {
                        Label(
                            host.isMuted ? Copy.Twitch.unmute : Copy.Twitch.mute,
                            systemImage: host.isMuted ? Symbol.Twitch.muted : Symbol.Twitch.unmuted
                        )
                    }

                    if host.isPiPPossible {
                        Button {
                            showingPlaybackSettings = false
                            host.togglePiP()
                        } label: {
                            Label(
                                host.isPiPActive ? Copy.Twitch.pipExit : Copy.Twitch.pipEnter,
                                systemImage: host.isPiPActive ? Symbol.Twitch.pipExit : Symbol.Twitch.pipEnter
                            )
                        }
                    }

                    #if os(iOS)
                    HStack {
                        Label(Copy.Twitch.airPlay, systemImage: Symbol.Twitch.airPlay)
                            .foregroundStyle(CobaltColor.text)
                        Spacer()
                        TwitchVODAirPlayButton()
                            .frame(width: 34, height: 34)
                    }
                    #endif
                }

                Section {
                    Button {
                        showingPlaybackSettings = false
                        openRangeDrawer()
                    } label: {
                        Label(Copy.TwitchVOD.setClipRange, systemImage: Symbol.Twitch.range)
                    }
                    .disabled(host.recording != nil || isExtracting || showRangeDrawer)

                    Button {
                        showingPlaybackSettings = false
                        showingPeaksSheet = true
                    } label: {
                        Label(Copy.TwitchVOD.chatPeaksAndMuted, systemImage: Symbol.Twitch.hypePeaks)
                    }
                    .disabled(host.recording != nil || showRangeDrawer)
                }
            }
            .navigationTitle(Copy.TwitchVOD.playbackSettings)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    DuoToolbarButton(title: Copy.Twitch.close, systemImage: Symbol.Twitch.close) {
                        showingPlaybackSettings = false
                    }
                }
                .duoVisibilityPriority(.high)
            }
        }
    }

    // MARK: - Enhanced Chat Peaks & Muted Audio Sheet (with B-borrowed Prev/Next Stepping)

    private var hypeAndMutedSheet: some View {
        let peaks = vodStore.chat.hype.peaks.sorted { $0.offsetSeconds < $1.offsetSeconds }
        let nearestID = TwitchVODLayout.nearestPeakID(in: peaks, to: displayPlayhead)
        let alwaysShowHours = totalDuration >= 3600

        return NavigationStack {
            List {
                if !peaks.isEmpty {
                    // Direction B-inspired quick Prev / Next peak navigator
                    Section {
                        HStack(spacing: 8) {
                            Button {
                                stepToPeak(.previous, in: peaks)
                            } label: {
                                Label(Copy.TwitchVOD.previousPeak, systemImage: Symbol.Twitch.previousPeak)
                                    .labelStyle(.iconOnly)
                                    .font(.system(size: 14, weight: .semibold))
                                    .foregroundStyle(CobaltColor.text)
                                    .frame(width: Metrics.hit, height: Metrics.hit)
                                    .background(CobaltColor.surface, in: Circle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(Copy.TwitchVOD.previousPeak)

                            VStack(spacing: 2) {
                                Text(Copy.TwitchVOD.peaksCount(peaks.count))
                                    .font(Font.cobalt(13.5, .semibold))
                                    .foregroundStyle(CobaltColor.text)
                                Text(TwitchVODAddress.formatClock(displayPlayhead, alwaysShowHours: alwaysShowHours))
                                    .font(.system(size: 11.5, weight: .medium, design: .monospaced).monospacedDigit())
                                    .foregroundStyle(CobaltColor.caption)
                            }
                            .frame(maxWidth: .infinity)

                            Button {
                                stepToPeak(.next, in: peaks)
                            } label: {
                                Label(Copy.TwitchVOD.nextPeak, systemImage: Symbol.Twitch.nextPeak)
                                    .labelStyle(.iconOnly)
                                    .font(.system(size: 14, weight: .semibold))
                                    .foregroundStyle(CobaltColor.text)
                                    .frame(width: Metrics.hit, height: Metrics.hit)
                                    .background(CobaltColor.surface, in: Circle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(Copy.TwitchVOD.nextPeak)
                        }
                        .padding(.vertical, 2)
                    }

                    Section(Copy.TwitchVOD.chatPeaks) {
                        ForEach(peaks) { peak in
                            let isCurrent = peak.id == nearestID
                            Button {
                                showingPeaksSheet = false
                                seekAndSync(to: peak.offsetSeconds)
                            } label: {
                                HStack(spacing: 10) {
                                    EmotePicture(url: peak.emote.url, animated: peak.emote.animated, side: 26)
                                        .frame(width: 28, height: 28)
                                    VStack(alignment: .leading, spacing: 2) {
                                        HStack(spacing: 6) {
                                            Text(peak.emote.name)
                                                .font(Font.cobalt(13.5, .semibold))
                                                .foregroundStyle(CobaltColor.text)
                                            Text("×\(peak.count)")
                                                .font(.system(size: 11, weight: .bold, design: .monospaced).monospacedDigit())
                                                .foregroundStyle(TwitchChatPalette.twitch)
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 2)
                                                .background(TwitchChatPalette.twitch.opacity(0.14), in: Capsule())
                                        }
                                        Text("\(Int(peak.messagesPerMinute.rounded())) msgs/min")
                                            .font(Font.cobalt(11.5))
                                            .foregroundStyle(CobaltColor.caption)
                                    }
                                    Spacer()
                                    Text(TwitchVODAddress.formatClock(peak.offsetSeconds, alwaysShowHours: alwaysShowHours))
                                        .font(.system(size: 12, weight: .semibold, design: .monospaced).monospacedDigit())
                                        .foregroundStyle(isCurrent ? Self.gold : TwitchChatPalette.twitch)
                                }
                                .padding(.vertical, 2)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                if let muted = vodInfo?.mutedSegments, !muted.isEmpty {
                    Section(Copy.TwitchVOD.mutedAudioMenu) {
                        ForEach(Array(muted.enumerated()), id: \.offset) { _, seg in
                            Button {
                                showingPeaksSheet = false
                                seekAndSync(to: seg.offset)
                            } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: Symbol.Twitch.muted)
                                        .foregroundStyle(Self.coral)
                                    Text("\(TwitchVODAddress.formatClock(seg.offset, alwaysShowHours: alwaysShowHours)) – \(TwitchVODAddress.formatClock(seg.end, alwaysShowHours: alwaysShowHours))")
                                        .font(.system(size: 12.5, weight: .medium, design: .monospaced).monospacedDigit())
                                        .foregroundStyle(CobaltColor.text)
                                    Spacer()
                                    Text("\(Int(seg.duration.rounded()))s")
                                        .font(Font.cobalt(11.5))
                                        .foregroundStyle(CobaltColor.caption)
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 14) {
                            legendItem(swatch: Self.hypeReviewed, dashed: false, label: Copy.TwitchVOD.reviewedLegend)
                            legendItem(swatch: Self.hypeSampled, dashed: true, label: Copy.TwitchVOD.sampledLegend)
                            HStack(spacing: 5) {
                                Capsule()
                                    .fill(Self.coral)
                                    .frame(width: 14, height: 4)
                                Text(Copy.TwitchVOD.mutedLegend)
                                    .font(Font.cobalt(11.5))
                                    .foregroundStyle(CobaltColor.caption)
                            }
                        }
                        Text(Copy.TwitchVOD.hypeLegend)
                            .font(Font.cobalt(11.5))
                            .foregroundStyle(CobaltColor.caption)
                    }
                }
            }
            .navigationTitle(Copy.TwitchVOD.chatPeaks)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    DuoToolbarButton(title: Copy.Twitch.close, systemImage: Symbol.Twitch.close) {
                        showingPeaksSheet = false
                    }
                }
                .duoVisibilityPriority(.high)
            }
        }
    }

    private func legendItem(swatch: Color, dashed: Bool, label: String) -> some View {
        HStack(spacing: 5) {
            HStack(spacing: 2) {
                ForEach(0..<3, id: \.self) { idx in
                    let h: CGFloat = idx == 1 ? 11 : 7
                    if dashed {
                        VStack(spacing: 1.5) {
                            Circle().fill(swatch).frame(width: 2.2, height: 2.2)
                            Circle().fill(swatch).frame(width: 2.2, height: 2.2)
                            if idx == 1 {
                                Circle().fill(swatch).frame(width: 2.2, height: 2.2)
                            }
                        }
                    } else {
                        Capsule().fill(swatch).frame(width: 2.2, height: h)
                    }
                }
            }
            .frame(height: 12, alignment: .bottom)
            Text(label)
                .font(Font.cobalt(11.5))
                .foregroundStyle(CobaltColor.caption)
        }
    }

    // MARK: - Minimized Bar Mini-Player (`.bar`, System-Adaptive)

    #if os(macOS)
    private var macPiPButton: some View {
        MacTwitchPiPButton(active: host.isPiPActive, available: host.isPiPPossible && !hasVideoError && !host.isAudioOnly) {
            host.togglePiP()
        }
        .accessibilityIdentifier("twitch.vod.toolbar.pip")
    }
    #endif

    private var miniBar: some View {
        HStack(spacing: 10) {
            Group {
                if Platform.isMac && !host.isAudioOnly && !hasVideoError {
                    TwitchVODVideoView(host: host)
                } else if let url = vodInfo?.thumbnailURL {
                    StillImage(url: url)
                        .scaledToFill()
                } else {
                    ZStack {
                        Color.black
                        Image(systemName: Symbol.Twitch.vodPlay)
                            .foregroundStyle(.white.opacity(0.8))
                    }
                }
            }
            .frame(width: 52, height: 34)
            .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))

            VStack(alignment: .leading, spacing: 1) {
                Text(vodInfo?.title ?? titleText)
                    .font(Font.cobalt(12.5, .semibold))
                    .foregroundStyle(CobaltColor.text)
                    .lineLimit(1)
                Text("\(titleText) · \(TwitchVODAddress.formatClock(displayPlayhead))")
                    .font(.system(size: 11, weight: .medium, design: .monospaced).monospacedDigit())
                    .foregroundStyle(CobaltColor.caption)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)

            if let recording = host.recording {
                stopButton(recording, compact: true)
            }

            #if os(macOS)
            macPiPButton
            #endif
            Button {
                togglePlayback()
            } label: {
                Image(systemName: host.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(CobaltColor.text)
                    .frame(width: 34, height: 34)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(host.isPlaying ? Copy.Twitch.pause : Copy.Twitch.play)

            Button {
                stopAndClose()
            } label: {
                Image(systemName: Symbol.Twitch.close)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(CobaltColor.caption)
                    .frame(width: 32, height: 32)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Copy.Twitch.stop)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }

    // MARK: - Keyboard Shortcuts (J/K/L/[/]/C/Esc)

    private var keyboardShortcuts: some View {
        HStack(spacing: 0) {
            Button("") { seekAndSync(to: displayPlayhead - 10) }.keyboardShortcut("j", modifiers: [])
            Button("") { togglePlayback() }.keyboardShortcut("k", modifiers: [])
            Button("") { seekAndSync(to: displayPlayhead + 10) }.keyboardShortcut("l", modifiers: [])
            Button("") { markInAtPlayhead() }.keyboardShortcut("[", modifiers: [])
            Button("") { markOutAtPlayhead() }.keyboardShortcut("]", modifiers: [])
            Button("") { triggerQuickClip30s() }.keyboardShortcut("c", modifiers: [])
            if isFullscreen && !Platform.isMac {
                Button("") { toggleFullscreen() }.keyboardShortcut(.escape, modifiers: [])
            } else if !isFullscreen && showRangeDrawer {
                Button("") { closeRangeDrawer() }.keyboardShortcut(.escape, modifiers: [])
            }
        }
        .opacity(0.001)
        .frame(width: 1, height: 1)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    // MARK: - Actions & State Helpers

    private var isExtracting: Bool {
        if case .extracting = vodStore.clipExtraction { return true }
        return false
    }

    private func loadVODSession(forceReload: Bool = false) async {
        pane.setRunning(true, for: item)
        #if os(macOS)
        host.restorationPane = pane
        if !forceReload, host.vodID == vodID, host.resolved != nil, vodStore.pendingStartSeconds == nil {
            // Moving the same video to the mini-player or back must not seek to stale history.
            resetRangeToPlayhead(seconds: 30, playheadOverride: host.currentTime)
            return
        }
        #endif
        if model.sevenTv.status == nil { await model.sevenTv.load() }
        await clipStore.boot()
        await vodStore.bootProgress()
        let authToken = await TwitchPlayerHost.shared.currentTwitchAuthToken()
        await vodStore.open(vodID: vodID, authToken: authToken, forceReload: forceReload)
        #if os(macOS)
        guard !Task.isCancelled, pane.holds(item) else { return }
        #endif
        if let resolved = vodStore.resolvedVOD, resolved.info.id == vodID {
            if host.vodID != vodID {
                showRangeDrawer = false
                watchReturn = nil
                isScrubbing = false
            }
            let start = vodStore.consumeInitialStartSeconds(for: vodID)
            host.load(resolved: resolved, startAt: start, store: vodStore)
            resetRangeToPlayhead(seconds: 30, playheadOverride: start)
        }
    }

    private func togglePlayback() {
        if showRangeDrawer {
            togglePreviewLoop()
        } else {
            host.togglePlayPause()
        }
    }

    private func seekAndSync(to seconds: Double) {
        guard host.recording == nil, host.vodID == vodID else { return }
        if showRangeDrawer {
            host.setPreviewLoop(nil)
            if host.isPlaying { host.pause() }
        }
        let clamped = max(0, min(totalDuration, seconds))
        host.seek(to: clamped, immediate: true)
    }

    private func stepToPeak(_ direction: TwitchVODLayout.PeakStepDirection, in peaks: [TwitchVODHypePeak]) {
        guard let target = TwitchVODLayout.adjacentPeak(in: peaks, from: displayPlayhead, direction: direction) else {
            return
        }
        seekAndSync(to: target.offsetSeconds)
    }

    private func toggleFullscreen() {
        withAnimation(reduceMotion ? nil : .snappy(duration: 0.22)) {
            isFullscreen.toggle()
            if isFullscreen {
                isChatExpanded = false
            }
        }
    }

    private func openRangeDrawer() {
        guard !hasVideoError, !isExtracting, host.recording == nil, host.vodID == vodID,
              let resolved else { return }
        if !showRangeDrawer {
            watchReturn = (host.currentTime, host.isPlaying)
            previewMuted = false
        }
        host.setPreviewLoop(nil)
        host.pause()
        if host.isAudioOnly, let video = resolved.variants.first(where: { !$0.isAudioOnly }) {
            host.selectVariant(video)
        }
        if !rangePinned {
            resetRangeToPlayhead(seconds: 30)
        }
        originalSelection = rangeStart...rangeEnd
        isFullscreen = false
        seekAndSync(to: rangeStart)
        withAnimation(reduceMotion ? nil : .snappy(duration: 0.22)) {
            isChatExpanded = false
            showRangeDrawer = true
        }
    }

    private func closeRangeDrawer() {
        host.setPreviewLoop(nil)
        rangePinned = false
        if let watchReturn, host.vodID == vodID {
            host.seek(to: watchReturn.time)
            if watchReturn.playing && !isExtracting { host.play() }
        }
        watchReturn = nil
        withAnimation(reduceMotion ? nil : .snappy(duration: 0.2)) {
            showRangeDrawer = false
        }
    }

    private func toggleRangeDrawer() {
        if showRangeDrawer {
            closeRangeDrawer()
        } else {
            openRangeDrawer()
        }
    }

    private func resetRangeToPlayhead(seconds: Double, playheadOverride: Double? = nil) {
        let head = playheadOverride ?? displayPlayhead
        let end = min(totalDuration, max(seconds, head))
        rangeStart = max(0, end - seconds)
        rangeEnd = end
        rangePinned = false
        host.setPreviewLoop(nil)
    }

    private func applyRangePreset(seconds: Double) {
        rangeEnd = min(totalDuration, max(seconds, originalSelection.upperBound))
        rangeStart = max(0, rangeEnd - seconds)
        inspectTrimFrame(rangeStart)
    }

    private func inspectTrimFrame(_ target: Double) {
        rangePinned = true
        seekAndSync(to: target)
    }

    private func markInAtPlayhead() {
        guard !hasVideoError, !isExtracting, host.recording == nil, resolved != nil else { return }
        host.setPreviewLoop(nil)
        host.pause()
        let clamped = max(0, min(totalDuration - 1, displayPlayhead))
        rangeStart = clamped
        if rangeEnd <= rangeStart + 1 {
            rangeEnd = min(totalDuration, rangeStart + 30)
        } else if rangeEnd - rangeStart > EditValidation.maxSeconds {
            rangeEnd = min(totalDuration, rangeStart + EditValidation.maxSeconds)
        }
        rangePinned = true
        if !showRangeDrawer { openRangeDrawer() }
    }

    private func markOutAtPlayhead() {
        guard !hasVideoError, !isExtracting, host.recording == nil, resolved != nil else { return }
        host.setPreviewLoop(nil)
        host.pause()
        let clamped = max(1, min(totalDuration, displayPlayhead))
        rangeEnd = clamped
        if rangeEnd <= rangeStart + 1 {
            rangeStart = max(0, rangeEnd - 30)
        } else if rangeEnd - rangeStart > EditValidation.maxSeconds {
            rangeStart = max(0, rangeEnd - EditValidation.maxSeconds)
        }
        rangePinned = true
        if !showRangeDrawer { openRangeDrawer() }
    }

    private func togglePreviewLoop() {
        guard !isExtracting, host.recording == nil else { return }
        if host.previewLoopRange != nil {
            host.setPreviewLoop(nil)
            host.pause()
        } else {
            host.setPreviewLoop(rangeStart...rangeEnd, muted: previewMuted)
        }
    }

    private var recordingReachedEnd: Bool {
        guard host.vodID == vodID, let recording = host.recording else { return false }
        return host.currentTime >= recording.limit
    }

    private func finishRecording() {
        guard !isExtracting, resolved != nil, host.vodID == vodID,
              let interval = host.finishRecording() else { return }
        isFullscreen = false
        isChatExpanded = false
        rangeStart = interval.lowerBound
        rangeEnd = interval.upperBound
        rangePinned = true
        triggerExtractClip(start: rangeStart, end: rangeEnd)
    }

    private func triggerQuickClip30s() {
        guard !isExtracting, resolved != nil, host.recording == nil, !showRangeDrawer else { return }
        let end = max(1, min(totalDuration, displayPlayhead))
        let start = max(0, end - 30)
        rangeStart = start
        rangeEnd = end
        triggerExtractClip(start: start, end: end)
    }

    private func triggerExtractClip(start: Double, end: Double) {
        guard !isExtracting, host.recording == nil, host.vodID == vodID, resolved != nil else { return }
        host.setPreviewLoop(nil)
        host.pause()
        let variant = host.selectedVariant ?? resolved?.defaultVariant
        Task {
            guard vodStore.activeVODID == vodID, host.vodID == vodID, !isExtracting else { return }
            if let draft = await vodStore.extractClip(
                variant: variant,
                startSeconds: start,
                endSeconds: end,
                into: clipStore
            ), vodStore.activeVODID == vodID, host.vodID == vodID {
                rangePinned = false
                editingDraftID = draft.id
            }
        }
    }

    private func handleAdjustRangeFromEditor(_ start: Double, _ end: Double) {
        editingDraftID = nil
        guard host.recording == nil else { return }
        rangeStart = max(0, min(totalDuration - 1, start))
        rangeEnd = max(rangeStart + 1, min(totalDuration, end))
        rangePinned = true
        openRangeDrawer()
    }

    private func loadScrubThumbnail(at seconds: Double) {
        guard let storyboard = resolved?.storyboard else { return }
        scrubThumbTask?.cancel()
        scrubThumbTask = Task {
            let img = await TwitchVODStoryboardLoader.shared.frame(for: storyboard, at: seconds)
            if !Task.isCancelled {
                scrubThumbnail = img
            }
        }
    }

    private func presentAddEmote(_ emote: ChatEmote) {
        guard let hit = emote.asHit else { return }
        SevenTvEmoteHits.remember(hit)
        addingEmoteToSet = model.sevenTv.addToSetPicker(emote: hit)
    }

    private func stopAndClose() {
        host.stop()
        vodStore.close()
        pane.setRunning(false, for: item)
        pane.close()
    }
}

// MARK: - Local Geometry & Glass Surface Helpers

private struct VODContainerMetrics: Equatable, Sendable {
    let size: CGSize
    let trailingSafeArea: CGFloat
}

private struct TheaterGlassOrSurfaceCapsule: ViewModifier {
    let overVideo: Bool

    func body(content: Content) -> some View {
        if overVideo {
            content.mediaGlassCapsule(interactive: true)
        } else {
            content
                .background(Color.white.opacity(0.08), in: Capsule())
                .overlay {
                    Capsule()
                        .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.75)
                        .allowsHitTesting(false)
                }
        }
    }
}

private struct VODStageAspectModifier: ViewModifier {
    let hasVideoError: Bool
    let collapseMedia: Bool
    let sideBySide: Bool
    let stackedMaxHeight: CGFloat?
    let wideMaxHeight: CGFloat?

    @ViewBuilder
    func body(content: Content) -> some View {
        if collapseMedia {
            content
                .frame(maxWidth: .infinity)
                .frame(height: 0)
        } else if hasVideoError {
            content
                .frame(maxWidth: .infinity)
                .frame(minHeight: sideBySide ? 220 : 260, maxHeight: sideBySide ? max(220, wideMaxHeight ?? 320) : 310)
        } else {
            content
                .aspectRatio(16 / 9, contentMode: .fit)
                .frame(maxWidth: (sideBySide ? wideMaxHeight : stackedMaxHeight).map { $0 * 16 / 9 })
                .frame(maxWidth: .infinity)
        }
    }
}

private struct OptionalAccessibilityID: ViewModifier {
    let id: String?

    @ViewBuilder
    func body(content: Content) -> some View {
        if let id {
            content.accessibilityIdentifier(id)
        } else {
            content
        }
    }
}

#if os(iOS)
private struct TwitchVODAirPlayButton: UIViewRepresentable {
    var tint: UIColor = .label

    func makeUIView(context: Context) -> AVRoutePickerView {
        let v = AVRoutePickerView()
        v.tintColor = tint
        v.activeTintColor = .systemPurple
        v.prioritizesVideoDevices = true
        return v
    }

    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {
        uiView.tintColor = tint
    }
}
#endif
