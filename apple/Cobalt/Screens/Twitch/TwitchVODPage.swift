@preconcurrency import AVKit
import CobaltKit
import CoreGraphics
import SwiftUI

// Watch-First Twitch VOD page in the screen pane (`PaneItem.twitchVOD(id)`).
//
// Implements Harmony's approved **A · Watch first** flow (`apple/mockup/twitch-vod-7tv-clips/DESIGN_OPTIONS.md`):
//   1. 16:9 `AVPlayer` stage (`TwitchVODPlayerHost`) with Clear Liquid Glass transport controls,
//      unobtrusive `"audio muted"` copyright pill, Audio Only mode, PiP, AirPlay, and fullscreen.
//   2. Integrated hype sparkline + scrubber rail: solid purple (`#BF98FF`) reviewed bars vs. dotted
//      muted (`#88799E`) sampled bars, clickable 7TV emote peak pins, independent coral copyright-mute
//      stripe, and storyboard thumbnail scrub preview bubble.
//   3. Watch-First deck: speed (`0.5×–2×`), quality picker, `range` precision drawer toggle, and
//      instant `clip 30s` capture into `TwitchClipEditorView`.
//   4. Expandable `TwitchVODRangeDrawer` (zoomed filmstrip, draggable In/Out handles, `±1s` steppers,
//      muted-audio warning, preview loop, `edit clip` handoff, and `adjust range` round-trip).
//   5. Synchronized 7TV `TwitchVODChatView` (tappable timestamps, zero-width combos, 7TV paints,
//      pause-on-scroll, read-only `TwitchEmoteInspectorSheet`).
//   6. Adaptive postures: iPhone portrait, iPhone Duo (unfolded + Tabletop horizontal crease via
//      `DuoSplit` / `reservedRegions`), iPad, macOS (side-by-side + keyboard shortcuts `J/K/L/[/]/C`),
//      and minimized `.bar` mini-player.

struct TwitchVODPage: View {
    let vodID: String
    let model: AppModel

    @Environment(Pane.self) private var pane
    @Environment(\.paneItem) private var paneItem
    @Environment(\.paneShape) private var shape
    @Environment(\.paneHinge) private var hinge
    @Environment(\.paneReservedRegions) private var reservedRegions
    @Environment(\.openURL) private var openURL
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var containerSize: CGSize = .zero
    @State private var isFullscreen = false
    @State private var isChatExpanded = false
    @State private var showRangeDrawer = false
    @State private var rangeStart: Double = 0
    @State private var rangeEnd: Double = 30
    @State private var rangePinned = false
    @State private var isScrubbing = false
    @State private var scrubSeconds: Double = 0
    @State private var scrubThumbnail: CGImage?
    @State private var scrubThumbTask: Task<Void, Never>?
    @State private var showingDrafts = false
    @State private var showingPeaksSheet = false
    @State private var showingChannelVODs = false
    @State private var editingDraftID: String?
    @State private var inspectedEmote: TwitchInspectedEmote?
    @State private var addingEmoteToSet: SevenTvAddToSetModel?

    private static let coral = Color(red: 1.0, green: 0.36, blue: 0.34)
    private static let hypeReviewed = Color(red: 0.75, green: 0.60, blue: 1.0)
    private static let hypeSampled = Color(red: 0.53, green: 0.47, blue: 0.62)

    private var vodStore: TwitchVODStore { model.twitchVOD }
    private var clipStore: TwitchClipDraftStore { model.twitchClips }
    private var host: TwitchVODPlayerHost { .shared }
    private var item: PaneItem { .twitchVOD(vodID) }

    private var resolved: TwitchResolvedVOD? {
        guard vodStore.activeVODID == vodID else { return nil }
        return vodStore.resolvedVOD
    }

    private var vodInfo: TwitchVODInfo? { resolved?.info }
    private var totalDuration: Double {
        let h = host.vodID == vodID ? host.duration : 0
        let m = vodInfo?.durationSeconds ?? 0
        return max(1, max(h, m))
    }

    private var displayPlayhead: Double {
        if isScrubbing { return scrubSeconds }
        return host.vodID == vodID ? host.currentTime : 0
    }

    private var ownsGlassHUD: Bool { !pane.sitsBesideTab && shape != .bar }

    private var activeFoldAxis: Axis? {
        if let div = reservedRegions.activeDivision {
            return div.width > div.height ? .vertical : .horizontal
        }
        if case .split = shape, let hinge {
            return hinge.axis == .horizontal ? .vertical : .horizontal
        }
        return nil
    }

    /// Horizontal crease (Tabletop): video above crease, transport + timeline + deck + chat below.
    private var isTabletop: Bool {
        #if os(iOS)
        return !isFullscreen && activeFoldAxis == .vertical
        #else
        return false
        #endif
    }

    private var isWideSideBySide: Bool {
        if case .sideBySide = TwitchWatchLayout.resolve(isWideShape: shape == .wide, size: containerSize) {
            return !isTabletop
        }
        return false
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
        .sheet(isPresented: $showingChannelVODs) {
            if let login = vodInfo?.channelLogin ?? vodStore.channelHint, !login.isEmpty {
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

    // MARK: - Native Toolbar (Rule 15 Compliant: SF Symbols + Visibility Priority)

    @ToolbarContentBuilder
    private var vodToolbar: some ToolbarContent {
        CobaltBackToolbarItem(title: Copy.Twitch.back) {
            pane.close()
        }

        ToolbarItem(placement: .principal) {
            Button {
                if (vodInfo?.channelLogin ?? vodStore.channelHint) != nil {
                    showingChannelVODs = true
                }
            } label: {
                HStack(spacing: 6) {
                    Text(titleText)
                        .font(Font.cobalt(14, .semibold))
                        .foregroundStyle(CobaltColor.text)
                        .lineLimit(1)
                    Text(Copy.TwitchVOD.vodBadge)
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundStyle(TwitchChatPalette.twitch)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(TwitchChatPalette.twitch.opacity(0.16), in: Capsule())
                }
            }
            .buttonStyle(.plain)
        }

        ToolbarItemGroup(placement: .primaryAction) {
            if host.isPiPPossible {
                DuoToolbarButton(
                    title: host.isPiPActive ? Copy.Twitch.pipExit : Copy.Twitch.pipEnter,
                    systemImage: host.isPiPActive ? Symbol.Twitch.pipExit : Symbol.Twitch.pipEnter
                ) {
                    host.togglePiP()
                }
            }

            DuoToolbarButton(
                title: Copy.Twitch.drafts,
                systemImage: Symbol.Twitch.drafts
            ) {
                showingDrafts = true
            }
        }
        .duoVisibilityPriority(.high)

        DuoOverflowToolbarMenu(Copy.Twitch.streamsMenu) {
            if (vodInfo?.channelLogin ?? vodStore.channelHint) != nil {
                Button(Copy.TwitchVOD.pastBroadcasts, systemImage: Symbol.Twitch.vod) {
                    showingChannelVODs = true
                }
            }
            Button(Copy.TwitchVOD.chatPeaks, systemImage: Symbol.Twitch.hypePeaks) {
                showingPeaksSheet = true
            }
            if let firstMuted = vodInfo?.mutedSegments.first {
                Button(
                    "\(Copy.TwitchVOD.mutedAudioMenu) · \(TwitchVODAddress.formatClock(firstMuted.offset))",
                    systemImage: Symbol.Twitch.muted
                ) {
                    seekAndSync(to: firstMuted.offset)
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
        if (vodInfo?.channelLogin ?? vodStore.channelHint) != nil {
            out.append(PaneAction(Copy.TwitchVOD.pastBroadcasts, systemImage: Symbol.Twitch.vod) {
                showingChannelVODs = true
            })
        }
        out.append(PaneAction(Copy.TwitchVOD.chatPeaks, systemImage: Symbol.Twitch.hypePeaks) {
            showingPeaksSheet = true
        })
        out.append(PaneAction(Copy.Twitch.drafts, systemImage: Symbol.Twitch.drafts) {
            showingDrafts = true
        })
        out.append(PaneAction(
            isFullscreen ? Copy.Twitch.fullscreenExit : Copy.Twitch.fullscreenEnter,
            systemImage: isFullscreen ? Symbol.Twitch.fullscreenExit : Symbol.Twitch.fullscreenEnter
        ) {
            toggleFullscreen()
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
        GeometryReader { geo in
            let size = geo.size
            Group {
                if isFullscreen {
                    fullscreenWatch
                } else if isTabletop {
                    // Tabletop (horizontal crease): unobstructed video on top half, controls + chat on bottom half.
                    DuoSplit(ratio: 0.48, axes: [.vertical]) {
                        videoStage(showTransportOverlay: false)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .background(Color.black)
                    } secondary: {
                        VStack(spacing: 0) {
                            transportBar(overVideo: false)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                            lowerControls(compactChatExpanded: isChatExpanded)
                            Divider().overlay(CobaltColor.border.opacity(0.6))
                            chatReplayPane(showExpandToggle: true)
                        }
                        .background(CobaltColor.bg)
                    }
                } else if isWideSideBySide {
                    let chatW = TwitchWatchLayout.singleFocusChatWidth(for: size.width)
                    HStack(spacing: 0) {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 0) {
                                videoStage(showTransportOverlay: true)
                                    .aspectRatio(16 / 9, contentMode: .fit)
                                    .frame(maxWidth: .infinity)
                                    .background(Color.black)
                                lowerControls(compactChatExpanded: false)
                                vodTitleAndShortcutFooter
                            }
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(CobaltColor.bg)

                        Divider().overlay(CobaltColor.border.opacity(0.6))

                        chatReplayPane(showExpandToggle: false)
                            .frame(width: chatW)
                    }
                } else {
                    // Stacked (iPhone portrait / folded Duo / narrow pane): video + timeline + Watch-First deck + chat.
                    let maxVideoH = TwitchWatchLayout.stackedVideoMaxHeight(for: size)
                    VStack(spacing: 0) {
                        videoStage(showTransportOverlay: true)
                            .aspectRatio(16 / 9, contentMode: .fit)
                            .frame(maxWidth: .infinity)
                            .frame(maxHeight: isChatExpanded ? min(148, maxVideoH ?? 148) : maxVideoH)
                            .background(Color.black)

                        lowerControls(compactChatExpanded: isChatExpanded)

                        Divider().overlay(CobaltColor.border.opacity(0.6))

                        chatReplayPane(showExpandToggle: true)
                            .frame(maxHeight: .infinity)
                    }
                    .background(CobaltColor.bg)
                }
            }
            .onChange(of: size, initial: true) { _, next in
                if containerSize != next { containerSize = next }
            }
        }
    }

    // MARK: - Fullscreen Mode (Clear Liquid Glass Over Media)

    private var fullscreenWatch: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            videoStage(showTransportOverlay: false)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
                .onTapGesture {
                    withAnimation(reduceMotion ? nil : .snappy(duration: 0.2)) {
                        model.settings.twitchFullscreenShowButtons.toggle()
                    }
                }

            if showsFullscreenButtons {
                VStack(spacing: 0) {
                    HStack(spacing: 10) {
                        MediaUnifiedHeaderPill(
                            title: titleText,
                            statusColor: TwitchChatPalette.twitch,
                            subtitle: vodInfo?.title
                        )
                        Spacer()
                        MediaGlassGroup(spacing: 8) {
                            HStack(spacing: 8) {
                                Button {
                                    toggleFullscreen()
                                } label: {
                                    Image(systemName: Symbol.Twitch.fullscreenExit)
                                        .font(.system(size: 14, weight: .semibold))
                                        .foregroundStyle(.white)
                                        .frame(width: Metrics.hit, height: Metrics.hit)
                                }
                                .buttonStyle(.plain)
                                .mediaGlassCircle()
                                .accessibilityLabel(Copy.Twitch.fullscreenExit)
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 12)
                    .background(alignment: .top) {
                        MediaEdgeVignette(edge: .top, height: 96)
                    }

                    Spacer()

                    VStack(spacing: 6) {
                        scrubberAndHypeRail(slim: true)
                        transportBar(overVideo: true, includeSpeedInTransport: true)
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 16)
                    .background(alignment: .bottom) {
                        MediaEdgeVignette(edge: .bottom, height: 120)
                    }
                }
                .transition(.opacity)
            }
        }
    }

    // MARK: - Video Stage & Transport

    private func videoStage(showTransportOverlay: Bool) -> some View {
        ZStack {
            Color.black
            if let error = vodStore.loadError ?? host.playbackError {
                VStack(spacing: 10) {
                    Image(systemName: Symbol.Twitch.warn)
                        .font(.system(size: 24, weight: .medium))
                        .foregroundStyle(CobaltColor.caption)
                    Text(error)
                        .font(Font.cobalt(12.5))
                        .foregroundStyle(.white.opacity(0.85))
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 20)
                    Button(Copy.Twitch.retry, systemImage: Symbol.Twitch.retry) {
                        Task { await loadVODSession(forceReload: true) }
                    }
                    .buttonStyle(.cobaltSecondary(fullWidth: false, compact: true))
                }
            } else if vodStore.isLoadingVOD && resolved == nil {
                VStack(spacing: 8) {
                    ProgressView().tint(.white)
                    Text(Copy.TwitchVOD.loadingVOD)
                        .font(Font.cobalt(12))
                        .foregroundStyle(.white.opacity(0.75))
                }
            } else if host.isAudioOnly {
                VStack(spacing: 8) {
                    Image(systemName: Symbol.Twitch.audioOnly)
                        .font(.system(size: 26, weight: .medium))
                        .foregroundStyle(.white.opacity(0.85))
                    Text(Copy.Twitch.audioOnly)
                        .font(Font.cobalt(13, .semibold))
                        .foregroundStyle(.white.opacity(0.85))
                }
            } else {
                TwitchVODVideoView(host: host)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        host.togglePlayPause()
                    }
            }

            if host.isBuffering && resolved != nil && host.playbackError == nil {
                ProgressView()
                    .tint(.white)
                    .padding(10)
                    .mediaGlassCircle(interactive: false)
                    .allowsHitTesting(false)
            }

            // Unobtrusive muted-audio copyright pill
            if host.isInMutedSegment {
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
                        .mediaGlassCapsule(interactive: false, tint: Self.coral.opacity(0.62))
                        Spacer()
                    }
                    .padding(10)
                    Spacer()
                }
                .allowsHitTesting(false)
                .accessibilityIdentifier("twitch.vod.mutedAudioPill")
            }

            if showTransportOverlay && resolved != nil {
                VStack {
                    Spacer()
                    transportBar(overVideo: true)
                        .padding(.horizontal, 10)
                        .padding(.bottom, 8)
                        .background(alignment: .bottom) {
                            MediaEdgeVignette(edge: .bottom, height: 76)
                        }
                }
            }
        }
    }

    private func transportBar(overVideo: Bool, includeSpeedInTransport: Bool = false) -> some View {
        let fg: Color = overVideo ? .white : CobaltColor.text
        return MediaGlassGroup(spacing: 6) {
            HStack(spacing: 6) {
                Button {
                    host.togglePlayPause()
                } label: {
                    Image(systemName: host.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(fg)
                        .frame(width: 34, height: 34)
                }
                .buttonStyle(.plain)
                .modifier(ConditionalGlassCircle(enabled: overVideo))
                .accessibilityLabel(host.isPlaying ? Copy.Twitch.pause : Copy.Twitch.play)
                .accessibilityIdentifier("twitch.vod.playPause")

                Button {
                    seekAndSync(to: displayPlayhead - 10)
                } label: {
                    Image(systemName: Symbol.Twitch.skipBack10)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(fg)
                        .frame(width: 34, height: 34)
                }
                .buttonStyle(.plain)
                .modifier(ConditionalGlassCircle(enabled: overVideo))
                .accessibilityLabel(Copy.TwitchVOD.skipBack10)

                Button {
                    seekAndSync(to: displayPlayhead + 10)
                } label: {
                    Image(systemName: Symbol.Twitch.skipForward10)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(fg)
                        .frame(width: 34, height: 34)
                }
                .buttonStyle(.plain)
                .modifier(ConditionalGlassCircle(enabled: overVideo))
                .accessibilityLabel(Copy.TwitchVOD.skipForward10)

                Text("\(TwitchVODAddress.formatClock(displayPlayhead, alwaysShowHours: totalDuration >= 3600)) / \(TwitchVODAddress.formatClock(totalDuration, alwaysShowHours: totalDuration >= 3600))")
                    .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(fg)
                    .lineLimit(1)
                    .padding(.horizontal, 8)
                    .frame(height: 30)
                    .modifier(ConditionalGlassCapsule(enabled: overVideo))

                Spacer(minLength: 4)

                Button {
                    host.toggleMute()
                } label: {
                    Image(systemName: host.isMuted ? Symbol.Twitch.muted : Symbol.Twitch.unmuted)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(fg)
                        .frame(width: 34, height: 34)
                }
                .buttonStyle(.plain)
                .modifier(ConditionalGlassCircle(enabled: overVideo))
                .accessibilityLabel(host.isMuted ? Copy.Twitch.unmute : Copy.Twitch.mute)

                #if os(iOS)
                TwitchVODAirPlayButton()
                    .frame(width: 34, height: 34)
                    .modifier(ConditionalGlassCircle(enabled: overVideo))
                #endif

                if includeSpeedInTransport {
                    speedMenu(overVideo: overVideo)
                }

                Button {
                    toggleFullscreen()
                } label: {
                    Image(systemName: isFullscreen ? Symbol.Twitch.fullscreenExit : Symbol.Twitch.fullscreenEnter)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(fg)
                        .frame(width: 34, height: 34)
                }
                .buttonStyle(.plain)
                .modifier(ConditionalGlassCircle(enabled: overVideo))
                .accessibilityLabel(isFullscreen ? Copy.Twitch.fullscreenExit : Copy.Twitch.fullscreenEnter)
            }
        }
    }

    // MARK: - Lower Controls: Integrated Hype Scrubber + Watch-First Deck + Range Drawer

    private func lowerControls(compactChatExpanded: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            scrubberAndHypeRail(slim: compactChatExpanded)

            if !compactChatExpanded {
                watchFirstDeck

                // Inline extraction progress when triggered from quick `clip 30s` with range drawer closed.
                if !showRangeDrawer {
                    switch vodStore.clipExtraction {
                    case .extracting(let frac, let stage):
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
                            Button(Copy.Editor.cancel) {
                                vodStore.cancelClipExtraction()
                            }
                            .font(CobaltType.captionSmall)
                            .foregroundStyle(CobaltColor.caption)
                            .buttonStyle(.plain)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(CobaltColor.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    case .failed(let message):
                        HStack(spacing: 8) {
                            Image(systemName: Symbol.Twitch.warn)
                                .foregroundStyle(CobaltColor.errorText)
                            Text(message)
                                .font(CobaltType.captionSmall)
                                .foregroundStyle(CobaltColor.errorText)
                                .lineLimit(2)
                            Spacer()
                            Button(Copy.Twitch.close) {
                                vodStore.clearClipExtractionError()
                            }
                            .font(CobaltType.captionSmall)
                            .foregroundStyle(CobaltColor.caption)
                            .buttonStyle(.plain)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(CobaltColor.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    case .idle:
                        EmptyView()
                    }
                }

                if showRangeDrawer {
                    TwitchVODRangeDrawer(
                        duration: totalDuration,
                        playhead: displayPlayhead,
                        storyboard: resolved?.storyboard,
                        hype: vodStore.chat.hype,
                        mutedSegments: vodInfo?.mutedSegments ?? [],
                        rangeStart: $rangeStart,
                        rangeEnd: $rangeEnd,
                        isPreviewLooping: host.previewLoopRange != nil,
                        extractionState: vodStore.clipExtraction,
                        onApplyPreset: { seconds in
                            applyRangePreset(seconds: seconds)
                        },
                        onResetToPlayhead: {
                            resetRangeToPlayhead(seconds: 30)
                        },
                        onSeekPlayhead: { target in
                            rangePinned = true
                            seekAndSync(to: target)
                        },
                        onTogglePreviewLoop: togglePreviewLoop,
                        onEditClip: {
                            triggerExtractClip(start: rangeStart, end: rangeEnd)
                        },
                        onCancelExtract: {
                            vodStore.cancelClipExtraction()
                        },
                        onClose: {
                            host.setPreviewLoop(nil)
                            withAnimation(reduceMotion ? nil : .snappy(duration: 0.2)) {
                                showRangeDrawer = false
                            }
                        }
                    )
                    .transition(.opacity.combined(with: .move(edge: .top)))
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    // MARK: - Integrated Hype Sparkline + Copyright Mute Stripe + Storyboard Scrubber

    private func scrubberAndHypeRail(slim: Bool) -> some View {
        let hype = vodStore.chat.hype
        let muted = vodInfo?.mutedSegments ?? []
        let frac = max(0, min(1, displayPlayhead / totalDuration))

        return GeometryReader { geo in
            let w = max(1, geo.size.width)
            let railHeight: CGFloat = slim ? 22 : 52

            ZStack(alignment: .bottomLeading) {
                if !slim {
                    // Two-tier sparkline (solid purple reviewed vs dotted muted sampled)
                    Canvas { ctx, size in
                        guard !hype.buckets.isEmpty else { return }
                        let count = hype.buckets.count
                        let step = size.width / CGFloat(max(1, count))
                        for (idx, bucket) in hype.buckets.enumerated() where bucket.coverage != .unknown {
                            let x = (CGFloat(idx) + 0.5) * step
                            let h = max(3, CGFloat(bucket.normalizedIntensity) * (size.height - 8))
                            var path = Path()
                            path.move(to: CGPoint(x: x, y: size.height - 6))
                            path.addLine(to: CGPoint(x: x, y: size.height - 6 - h))
                            if bucket.isReviewed {
                                ctx.stroke(
                                    path,
                                    with: .color(Self.hypeReviewed.opacity(0.92)),
                                    style: StrokeStyle(lineWidth: max(1.8, step * 0.62), lineCap: .round)
                                )
                            } else {
                                ctx.stroke(
                                    path,
                                    with: .color(Self.hypeSampled.opacity(0.82)),
                                    style: StrokeStyle(lineWidth: max(1.6, step * 0.58), lineCap: .round, dash: [2.2, 2.0])
                                )
                            }
                        }
                    }
                    .frame(height: 36)
                    .padding(.bottom, 8)
                    .allowsHitTesting(false)

                    // Clickable 7TV emote peak pins along the sparkline
                    ForEach(hype.peaks) { peak in
                        let px = max(14, min(w - 14, CGFloat(peak.offsetSeconds / totalDuration) * w))
                        Button {
                            seekAndSync(to: peak.offsetSeconds)
                        } label: {
                            EmotePicture(url: peak.emote.url, animated: false, side: 18)
                                .frame(width: 22, height: 22)
                                .background(CobaltColor.elevated.opacity(0.92), in: Circle())
                                .overlay {
                                    Circle().strokeBorder(Self.hypeReviewed.opacity(0.65), lineWidth: 1)
                                }
                        }
                        .buttonStyle(.plain)
                        .help("\(TwitchVODAddress.formatClock(peak.offsetSeconds)) · \(peak.emote.name) ×\(peak.count)")
                        .accessibilityLabel("\(peak.emote.name) times \(peak.count) at \(TwitchVODAddress.formatClock(peak.offsetSeconds))")
                        .offset(x: px - 11, y: -22)
                    }
                }

                // Scrub progress track + independent coral muted-audio segments + thumb
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.primary.opacity(0.16))
                        .frame(height: 5)

                    Capsule()
                        .fill(TwitchChatPalette.twitch)
                        .frame(width: max(4, CGFloat(frac) * w), height: 5)

                    // Independent coral copyright-mute stripes
                    ForEach(Array(muted.enumerated()), id: \.offset) { _, seg in
                        let x = CGFloat(seg.offset / totalDuration) * w
                        let segW = max(3, CGFloat(seg.duration / totalDuration) * w)
                        Capsule()
                            .fill(Self.coral)
                            .frame(width: min(w - x, segW), height: 5)
                            .offset(x: x)
                    }

                    Circle()
                        .fill(Color.white)
                        .frame(width: isScrubbing ? 14 : 11, height: isScrubbing ? 14 : 11)
                        .shadow(color: .black.opacity(0.45), radius: 2, y: 1)
                        .offset(x: max(0, min(w - 12, CGFloat(frac) * w - 6)))
                }
                .frame(height: 16)
                .contentShape(Rectangle())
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
                    VStack(spacing: 3) {
                        Group {
                            if let scrubThumbnail {
                                Image(decorative: scrubThumbnail, scale: 1)
                                    .resizable()
                                    .scaledToFill()
                            } else {
                                Color.black.opacity(0.85)
                            }
                        }
                        .frame(width: bubbleW, height: 66)
                        .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                        Text(TwitchVODAddress.formatClock(scrubSeconds, alwaysShowHours: totalDuration >= 3600))
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.white)
                    }
                    .padding(4)
                    .mediaGlassRounded(cornerRadius: 10, interactive: false)
                    .offset(x: bubbleX, y: -96)
                    .allowsHitTesting(false)
                }
            }
        }
        .frame(height: slim ? 22 : 52)
    }

    // MARK: - Watch-First Deck (`speed`, `quality`, `range`, `clip 30s`)

    private var watchFirstDeck: some View {
        HStack(spacing: 8) {
            speedMenu(overVideo: false)
            qualityMenu
            Spacer(minLength: 4)

            Button {
                toggleRangeDrawer()
            } label: {
                Label(Copy.TwitchVOD.range, systemImage: Symbol.Twitch.range)
                    .font(Font.cobalt(12, .semibold))
                    .foregroundStyle(showRangeDrawer ? Color.black : CobaltColor.text)
                    .padding(.horizontal, 11)
                    .frame(height: 34)
                    .background(
                        showRangeDrawer ? Color(red: 0.96, green: 0.65, blue: 0.14) : CobaltColor.surface,
                        in: Capsule()
                    )
                    .overlay {
                        if !showRangeDrawer {
                            Capsule().strokeBorder(CobaltColor.hairline, lineWidth: 0.75)
                        }
                    }
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("twitch.vod.rangeToggle")

            Button {
                triggerQuickClip30s()
            } label: {
                Label(Copy.TwitchVOD.clip30s, systemImage: Symbol.Twitch.clip)
                    .font(Font.cobalt(12, .semibold))
                    .foregroundStyle(CobaltColor.onText)
                    .padding(.horizontal, 12)
                    .frame(height: 34)
                    .background(CobaltColor.text, in: Capsule())
            }
            .buttonStyle(.plain)
            .disabled(resolved == nil || isExtracting)
            .accessibilityIdentifier("twitch.vod.clip30s")
        }
    }

    private func speedMenu(overVideo: Bool) -> some View {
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
            HStack(spacing: 4) {
                Text(Copy.TwitchVOD.speedLabel(host.playbackRate))
                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .bold))
            }
            .foregroundStyle(overVideo ? .white : CobaltColor.text)
            .padding(.horizontal, 10)
            .frame(height: 34)
            .modifier(ConditionalSurfaceOrGlassCapsule(overVideo: overVideo))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Copy.TwitchVOD.speed)
    }

    private var qualityMenu: some View {
        let variants = resolved?.variants ?? []
        let label = host.selectedVariant?.shortLabel ?? Copy.Twitch.quality
        return Menu {
            ForEach(variants) { variant in
                Button {
                    host.selectVariant(variant)
                } label: {
                    if variant.id == host.selectedVariant?.id {
                        Label(variant.shortLabel, systemImage: "checkmark")
                    } else {
                        Text(variant.shortLabel)
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Text(label)
                    .font(Font.cobalt(12, .semibold))
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .bold))
            }
            .foregroundStyle(CobaltColor.text)
            .padding(.horizontal, 10)
            .frame(height: 34)
            .background(CobaltColor.surface, in: Capsule())
            .overlay {
                Capsule().strokeBorder(CobaltColor.hairline, lineWidth: 0.75)
            }
        }
        .buttonStyle(.plain)
        .disabled(variants.isEmpty)
        .accessibilityLabel(Copy.Twitch.quality)
    }

    private var vodTitleAndShortcutFooter: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let info = vodInfo {
                VStack(alignment: .leading, spacing: 4) {
                    Text(info.title)
                        .font(Font.cobalt(15, .semibold))
                        .foregroundStyle(CobaltColor.text)
                        .lineLimit(2)
                    HStack(spacing: 8) {
                        Button {
                            showingChannelVODs = true
                        } label: {
                            Text(info.channelDisplayName)
                                .font(Font.cobalt(12.5, .semibold))
                                .foregroundStyle(TwitchChatPalette.twitch)
                        }
                        .buttonStyle(.plain)
                        if let game = info.gameName, !game.isEmpty {
                            Text("· \(game)")
                                .font(Font.cobalt(12))
                                .foregroundStyle(CobaltColor.caption)
                                .lineLimit(1)
                        }
                        if info.viewCount > 0 {
                            Text("· \(Copy.Twitch.viewers(info.viewCount)) views")
                                .font(Font.cobalt(12).monospacedDigit())
                                .foregroundStyle(CobaltColor.caption)
                        }
                    }
                }
            }

            HStack(spacing: 12) {
                keyHint("J", "−10s")
                keyHint("K", "play")
                keyHint("L", "+10s")
                keyHint("[", "in")
                keyHint("]", "out")
                keyHint("C", "clip")
            }
            .padding(.top, 2)
        }
        .padding(.horizontal, 14)
        .padding(.bottom, 14)
    }

    private func keyHint(_ key: String, _ label: String) -> some View {
        HStack(spacing: 4) {
            Text(key)
                .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                .foregroundStyle(CobaltColor.text)
                .padding(.horizontal, 5)
                .padding(.vertical, 2)
                .background(CobaltColor.surface, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .strokeBorder(CobaltColor.hairline, lineWidth: 0.75)
                }
            Text(label)
                .font(Font.cobalt(11))
                .foregroundStyle(CobaltColor.caption)
        }
    }

    // MARK: - Synchronized VOD Chat Replay Pane

    private func chatReplayPane(showExpandToggle: Bool) -> some View {
        TwitchVODChatView(
            snapshot: vodStore.chat,
            canAddEmotes: model.sevenTv.isLinked,
            showExpandToggle: showExpandToggle,
            isChatExpanded: isChatExpanded,
            onToggleExpandChat: {
                withAnimation(reduceMotion ? nil : .snappy(duration: 0.22)) {
                    isChatExpanded.toggle()
                }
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

    // MARK: - Hype Peaks & Muted Audio Sheet

    private var hypeAndMutedSheet: some View {
        NavigationStack {
            List {
                if !vodStore.chat.hype.peaks.isEmpty {
                    Section(Copy.TwitchVOD.chatPeaks) {
                        ForEach(vodStore.chat.hype.peaks) { peak in
                            Button {
                                showingPeaksSheet = false
                                seekAndSync(to: peak.offsetSeconds)
                            } label: {
                                HStack(spacing: 10) {
                                    EmotePicture(url: peak.emote.url, animated: peak.emote.animated, side: 26)
                                        .frame(width: 28, height: 28)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text("\(peak.emote.name) ×\(peak.count)")
                                            .font(Font.cobalt(13.5, .semibold))
                                            .foregroundStyle(CobaltColor.text)
                                        Text("\(Int(peak.messagesPerMinute.rounded())) msgs/min")
                                            .font(Font.cobalt(11.5))
                                            .foregroundStyle(CobaltColor.caption)
                                    }
                                    Spacer()
                                    Text(TwitchVODAddress.formatClock(peak.offsetSeconds))
                                        .font(.system(size: 12, weight: .semibold, design: .monospaced))
                                        .foregroundStyle(TwitchChatPalette.twitch)
                                }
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
                                    Text("\(TwitchVODAddress.formatClock(seg.offset)) – \(TwitchVODAddress.formatClock(seg.end))")
                                        .font(.system(size: 12.5, weight: .medium, design: .monospaced))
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
                    Text(Copy.TwitchVOD.hypeLegend)
                        .font(Font.cobalt(11.5))
                        .foregroundStyle(CobaltColor.caption)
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

    // MARK: - Minimized Bar Mini-Player (`.bar`)

    private var miniBar: some View {
        HStack(spacing: 10) {
            Group {
                if let url = vodInfo?.thumbnailURL {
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
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundStyle(CobaltColor.caption)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)

            Button {
                host.togglePlayPause()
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

    // MARK: - Keyboard Shortcuts (J/K/L/[/]/C)

    private var keyboardShortcuts: some View {
        HStack(spacing: 0) {
            Button("") { seekAndSync(to: displayPlayhead - 10) }.keyboardShortcut("j", modifiers: [])
            Button("") { host.togglePlayPause() }.keyboardShortcut("k", modifiers: [])
            Button("") { seekAndSync(to: displayPlayhead + 10) }.keyboardShortcut("l", modifiers: [])
            Button("") { markInAtPlayhead() }.keyboardShortcut("[", modifiers: [])
            Button("") { markOutAtPlayhead() }.keyboardShortcut("]", modifiers: [])
            Button("") { triggerQuickClip30s() }.keyboardShortcut("c", modifiers: [])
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
        if model.sevenTv.status == nil { await model.sevenTv.load() }
        await clipStore.boot()
        await vodStore.bootProgress()
        let authToken = await TwitchPlayerHost.shared.currentTwitchAuthToken()
        await vodStore.open(vodID: vodID, authToken: authToken, forceReload: forceReload)
        if let resolved = vodStore.resolvedVOD, resolved.info.id == vodID {
            let start = vodStore.consumeInitialStartSeconds(for: vodID)
            host.load(resolved: resolved, startAt: start, store: vodStore)
            resetRangeToPlayhead(seconds: 30, playheadOverride: start)
        }
    }

    private func seekAndSync(to seconds: Double) {
        let clamped = max(0, min(totalDuration, seconds))
        host.seek(to: clamped, immediate: true)
    }

    private func toggleFullscreen() {
        withAnimation(reduceMotion ? nil : .snappy(duration: 0.22)) {
            isFullscreen.toggle()
        }
    }

    private func toggleRangeDrawer() {
        if showRangeDrawer {
            host.setPreviewLoop(nil)
            withAnimation(reduceMotion ? nil : .snappy(duration: 0.2)) {
                showRangeDrawer = false
            }
        } else {
            // Always refresh range around current playhead unless the user explicitly pinned a trim,
            // preventing stale ranges after a seek (matches Astra's verified Watch-First interaction).
            if !rangePinned {
                resetRangeToPlayhead(seconds: 30)
            }
            withAnimation(reduceMotion ? nil : .snappy(duration: 0.22)) {
                showRangeDrawer = true
            }
        }
    }

    private func resetRangeToPlayhead(seconds: Double, playheadOverride: Double? = nil) {
        let head = playheadOverride ?? displayPlayhead
        let end = max(1, min(totalDuration, floor(head)))
        let start = max(0, end - seconds)
        rangeStart = start
        rangeEnd = max(start + 1, end)
        rangePinned = false
        host.setPreviewLoop(nil)
    }

    private func applyRangePreset(seconds: Double) {
        let end = max(min(totalDuration, seconds), min(totalDuration, floor(displayPlayhead)))
        rangeEnd = end
        rangeStart = max(0, end - seconds)
        rangePinned = true
        host.setPreviewLoop(nil)
    }

    private func markInAtPlayhead() {
        let clamped = max(0, min(totalDuration - 1, displayPlayhead))
        rangeStart = clamped
        if rangeEnd <= rangeStart + 1 {
            rangeEnd = min(totalDuration, rangeStart + 30)
        } else if rangeEnd - rangeStart > EditValidation.maxSeconds {
            rangeEnd = min(totalDuration, rangeStart + EditValidation.maxSeconds)
        }
        rangePinned = true
        if !showRangeDrawer {
            withAnimation(reduceMotion ? nil : .snappy(duration: 0.2)) {
                showRangeDrawer = true
            }
        }
    }

    private func markOutAtPlayhead() {
        let clamped = max(1, min(totalDuration, displayPlayhead))
        rangeEnd = clamped
        if rangeEnd <= rangeStart + 1 {
            rangeStart = max(0, rangeEnd - 30)
        } else if rangeEnd - rangeStart > EditValidation.maxSeconds {
            rangeStart = max(0, rangeEnd - EditValidation.maxSeconds)
        }
        rangePinned = true
        if !showRangeDrawer {
            withAnimation(reduceMotion ? nil : .snappy(duration: 0.2)) {
                showRangeDrawer = true
            }
        }
    }

    private func togglePreviewLoop() {
        if host.previewLoopRange != nil {
            host.setPreviewLoop(nil)
        } else {
            host.setPreviewLoop(rangeStart...max(rangeStart + 1, rangeEnd))
        }
    }

    private func triggerQuickClip30s() {
        guard !isExtracting, resolved != nil else { return }
        let end = max(1, min(totalDuration, displayPlayhead))
        let start = max(0, end - 30)
        rangeStart = start
        rangeEnd = end
        triggerExtractClip(start: start, end: end)
    }

    private func triggerExtractClip(start: Double, end: Double) {
        guard !isExtracting else { return }
        host.setPreviewLoop(nil)
        host.pause()
        let variant = host.selectedVariant ?? resolved?.defaultVariant
        Task {
            if let draft = await vodStore.extractClip(
                variant: variant,
                startSeconds: start,
                endSeconds: end,
                into: clipStore
            ) {
                editingDraftID = draft.id
            }
        }
    }

    private func handleAdjustRangeFromEditor(_ start: Double, _ end: Double) {
        editingDraftID = nil
        rangeStart = max(0, min(totalDuration - 1, start))
        rangeEnd = max(rangeStart + 1, min(totalDuration, end))
        rangePinned = true
        withAnimation(reduceMotion ? nil : .snappy(duration: 0.2)) {
            showRangeDrawer = true
        }
        seekAndSync(to: rangeStart)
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

// MARK: - Local Glass / Surface Modifiers & AirPlay Route Picker

private struct ConditionalGlassCircle: ViewModifier {
    let enabled: Bool
    func body(content: Content) -> some View {
        if enabled {
            content.mediaGlassCircle()
        } else {
            content.background(CobaltColor.surface, in: Circle())
        }
    }
}

private struct ConditionalGlassCapsule: ViewModifier {
    let enabled: Bool
    func body(content: Content) -> some View {
        if enabled {
            content.mediaGlassCapsule(interactive: false)
        } else {
            content.background(CobaltColor.surface, in: Capsule())
        }
    }
}

private struct ConditionalSurfaceOrGlassCapsule: ViewModifier {
    let overVideo: Bool
    func body(content: Content) -> some View {
        if overVideo {
            content.mediaGlassCapsule()
        } else {
            content
                .background(CobaltColor.surface, in: Capsule())
                .overlay { Capsule().strokeBorder(CobaltColor.hairline, lineWidth: 0.75) }
        }
    }
}

#if os(iOS)
private struct TwitchVODAirPlayButton: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let v = AVRoutePickerView()
        v.tintColor = .white
        v.activeTintColor = .systemPurple
        v.prioritizesVideoDevices = true
        return v
    }

    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}
#endif
