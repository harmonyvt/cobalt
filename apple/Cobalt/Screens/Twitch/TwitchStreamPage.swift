import CobaltKit
import SwiftUI

// A twitch stream (or dual-stream) in the screen pane (apple/CONTRACT-PANE.md section 5; APP-API-CONTRACT 70).
//
// Single-stream and dual-stream share one consistent watch surface across every posture:
//   1. the video / TV stage (`TwitchPlayer` or `TwitchTVCard` for single; `TwitchDualStage` for dual),
//   2. the unified stream bar (single-stream wide/stacked when not condensed) or Clear Liquid Glass HUD,
//   3. full-height edge-to-edge live chat (`TwitchChatCard` -> single chat or `TwitchCombinedChatModel` in dual mode,
//      zero nested scroll views, composer pinned at the bottom and guaranteed below the crease in Tabletop).
//
// Promotion `.stream(a)` -> `.dualStream(a, b)` and demotion `.dualStream(a, b)` -> `.stream(a)` preserve
// `TwitchPlayerHost.shared`'s live `AVSampleBufferDisplayLayer` and `TwitchStore`'s chat engine with zero black flash.

struct TwitchStreamPage: View {
    let channels: [String]
    let model: AppModel

    init(channels: [String], model: AppModel) {
        var seen = Set<String>()
        var normalized: [String] = []
        for ch in channels {
            let trimmed = ch.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let key = StreamAddress.canonicalKey(for: trimmed)
            if seen.insert(key).inserted {
                normalized.append(key)
                if normalized.count == PaneItem.maxSimultaneousStreams { break }
            }
        }
        self.channels = normalized.isEmpty ? [""] : normalized
        self.model = model
    }

    init(login: String, secondaryLogin: String? = nil, model: AppModel) {
        if let secondaryLogin {
            self.init(channels: [login, secondaryLogin], model: model)
        } else {
            self.init(channels: [login], model: model)
        }
    }

    private enum StreamPickerMode: Identifiable {
        case add
        case replaceSecond
        var id: Int { self == .add ? 0 : 1 }
    }

    @Environment(Pane.self) private var pane
    @Environment(\.paneItem) private var paneItem
    @Environment(\.paneShape) private var shape
    @Environment(\.paneHinge) private var hinge
    @Environment(\.paneReservedRegions) private var reservedRegions
    @Environment(\.paneHostSize) private var hostSize
    @Environment(\.paneSafeAreaInsets) private var paneSafeAreaInsets
    @Environment(\.paneOffline) private var offline
    @Environment(\.openURL) private var openURL
    @Environment(\.lifecycle) private var lifecycle
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.accessibilitySwitchControlEnabled) private var switchControl
    @State private var choosingTV = false
    @State private var browsingChannelVODs = false
    @State private var streamPickerMode: StreamPickerMode?
    @State private var showingDrafts = false
    @State private var editingDraftID: String?
    @State private var addingEmoteToSet: SevenTvAddToSetModel?
    @State private var inspectedEmote: TwitchInspectedEmote?
    @State private var pendingComposerEmote: TwitchEmoteInsertToken?
    @State private var emotePickerOpen = false
    @State private var chatOnlyHeaderLastInteraction: ContinuousClock.Instant? = .now
    #if os(macOS)
    @SceneStorage("twitch.mac.hideChat") private var macChatHidden = false
    private var hidesMacChat: Bool { macChatHidden && shape == .wide && !isChatOnly }
    private var isFullscreen: Bool {
        get { shape != .bar && pane.videoOnly && pane.item == paneItem }
        nonmutating set { pane.setVideoOnly(newValue, for: paneItem) }
    }
    #else
    @State private var isFullscreen = false
    #endif
    @State private var watchingTabletopTV = false
    @State private var containerSize: CGSize = .zero

    private var store: TwitchStore { model.twitch }
    private var clipStore: TwitchClipDraftStore { model.twitchClips }
    private var host: TwitchPlayerHost { .shared }
    private var tvHandoff: TwitchTVHandoff { .shared }
    private var login: String { channels.first ?? "" }
    private var secondaryLogin: String? { channels.count >= 2 ? channels[1] : nil }
    private var primaryDisplayName: String { store.displayName(for: login) }
    private var streamDisplayNames: [String: String] {
        Dictionary(uniqueKeysWithValues: channels.map { ($0, store.displayName(for: $0)) })
    }
    private var secondaryDisplayName: String { secondaryLogin.map { store.displayName(for: $0) } ?? "" }
    private var isDualStream: Bool { channels.count >= 2 }
    private var isMultiStream: Bool { channels.count >= 3 }
    private var isChatOnly: Bool { store.isChatOnly }
    private var canAddMoreStreams: Bool { channels.count < PaneItem.maxSimultaneousStreams }

    private var item: PaneItem {
        PaneItem.streams(channels) ?? .stream(login)
    }

    private var sessionKey: String {
        channels.joined(separator: "|")
    }

    /// The store holds this primary channel (not the one before it, while a new one opens).
    private var holdsChannel: Bool { store.channel == login }
    private var isLive: Bool {
        if isDualStream {
            return holdsChannel && channels.contains { store.streamInfo(for: $0) != nil }
        }
        return holdsChannel && store.stream != nil
    }

    /// A docked Mac player has an inline header. Full-window playback owns the native toolbar.
    private var ownsGlassHUD: Bool { shape != .bar && (!Platform.isMac || pane.fillsMacWindow) }

    /// True on iOS when the native `UINavigationBar` runs horizontally across the top with enough width for
    /// inline dual-stream focus chips (iPhone Duo inner portrait `669 pt`, iPad) rather than on the trailing
    /// Vertical Controls side rail or a narrow compact phone bar.
    ///
    /// Note: On real iPhone Duo hardware (iOS 27.3), interactive buttons in the top status-bar band MUST be
    /// hosted by native `.toolbar` (`UINavigationBar` -> `_UIButtonBarButton` / `UIKitBarItemHost`) rather than
    /// custom SwiftUI views pushed into `y < safeArea.top` via `.ignoresSafeArea(.top)` (which iOS 27.3 drops).
    private var showsHorizontalDualToolbar: Bool {
        #if os(iOS)
        guard ownsGlassHUD, isDualStream, !usesTabletopBottomDeck else { return false }
        let resolvedSize = hostSize.width > 0 ? hostSize : containerSize
        let hasVerticalRail = paneSafeAreaInsets.trailing >= DuoStatusAdjacentBarLayout.verticalRailSafeAreaThreshold
        return !hasVerticalRail && resolvedSize.width >= 500
        #else
        return false
        #endif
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

    /// True on iOS in Half-Closed Tabletop posture (horizontal crease, video above / chat below) when watch
    /// action controls relocate off the top navigation bar into a centered bottom Liquid Glass pill below
    /// the chat composer, keeping the angled upper video half clean and controls within desk-resting reach.
    private var usesTabletopBottomDeck: Bool {
        #if os(iOS)
        guard !isFullscreen else { return false }
        return TwitchWatchLayout.usesTabletopBottomControlDeck(
            ownsGlassHUD: ownsGlassHUD,
            isVerticalFold: activeFoldAxis == .vertical,
            isChatOnly: isChatOnly
        )
        #else
        return false
        #endif
    }

    /// True while the tabletop bottom Liquid Glass control pill should be shown beneath the chat composer
    /// (collapses smoothly whenever the software keyboard or emote picker opens).
    private var showsTabletopBottomDeck: Bool {
        TwitchWatchLayout.showsTabletopBottomControlDeck(
            usesDeck: usesTabletopBottomDeck,
            keyboardOpen: keyboardOpen,
            emotePickerOpen: emotePickerOpen
        )
    }

    /// Pure-SwiftUI keyboard detection comparing keyboard-ignored `paneHostSize` against the live container height.
    private var keyboardOpen: Bool {
        #if os(iOS)
        return hostSize.height > 0 && containerSize.height > 0 && (hostSize.height - containerSize.height) >= 120
        #else
        return false
        #endif
    }

    /// True whenever the software keyboard or inline emote picker is open, reducing vertical room for chat.
    private var typingTrayOpen: Bool {
        keyboardOpen || (!Platform.isMac && emotePickerOpen)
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

    private var showsPauseGlyph: Bool {
        if isDualStream {
            return !host.userPaused && TwitchStreamSlot.slots(forCount: channels.count).contains { slot in
                let st = host.slotState(for: slot)
                return st.isPlaying || st.isLoading
            }
        }
        return host.isPlaying
    }

    var body: some View {
        Group {
            switch shape {
            case .bar:
                bar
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
                watchToolbar
            }
        }
        .duoToolbarCompression(.prefersToolbarItems)
        #if os(iOS)
        .statusBarHidden(hidesSystemOverlays)
        .persistentSystemOverlays(hidesSystemOverlays ? .hidden : .automatic)
        #endif
        .onChange(of: title, initial: true) { pane.reportTitle(title, for: paneItem) }
        .onAppear {
            syncWatchSession()
            syncVisibilityAndBarMode()
        }
        .onDisappear {
            if pane.state == .hidden || pane.state == .bar {
                store.setChatVisible(false)
                store.combinedChat.setChatVisible(false)
            }
            if shape == .bar && pane.state != .bar {
                host.setMinimizedBarMode(false)
            }
        }
        .onChange(of: shape) { _, next in
            if next == .bar && isFullscreen {
                isFullscreen = false
            }
            syncVisibilityAndBarMode()
        }
        .onChange(of: pane.state) { _, next in
            if (next == .hidden || next == .bar) && isFullscreen {
                isFullscreen = false
            }
            syncVisibilityAndBarMode()
        }
        #if os(macOS)
        .onChange(of: hidesMacChat) { _, _ in
            syncVisibilityAndBarMode()
        }
        #endif
        .onChange(of: isFullscreen) { _, _ in
            syncVisibilityAndBarMode()
        }
        .onChange(of: isChatOnly) { _, chatOnly in
            if chatOnly {
                if isFullscreen { isFullscreen = false }
                host.stop()
            }
            syncVisibilityAndBarMode()
        }
        .onChange(of: sessionKey) { _, _ in
            syncWatchSession()
        }
        .onChange(of: host.focusedChannel) { _, focused in
            if isDualStream, let focused {
                store.updateCombinedChatFocus(focused)
            }
        }
        .onChange(of: store.channel) { _, channel in
            // closed from somewhere else: nothing is playing any more
            if channel != login, pane.item == item {
                pane.setRunning(false, for: item)
            }
        }
        .task {
            if model.sevenTv.status == nil { await model.sevenTv.load() }
            await clipStore.boot()
        }
        // back from studio (a reconnect) or from the background: a session that could not chat is asked again
        .onChange(of: lifecycle.phase) { old, phase in
            if old == .background, phase == .active, shape != .bar,
               (!store.sessionLoaded || store.needsReconnect || store.needsChatScopes || store.session?.credentials == nil) {
                Task { await store.load() }
            }
        }
        .sheet(item: $streamPickerMode) { mode in
            let sheetTitle: String = switch mode {
            case .add:
                isDualStream
                    ? Copy.Twitch.addStreamTitle(current: channels.count, max: PaneItem.maxSimultaneousStreams)
                    : Copy.Twitch.pickSecondStreamTitle
            case .replaceSecond:
                Copy.Twitch.swapSecondStream
            }
            let excluded: Set<String> = switch mode {
            case .add:
                Set(channels.map(StreamAddress.canonicalKey(for:)))
            case .replaceSecond:
                Set([StreamAddress.canonicalKey(for: login)])
            }
            TwitchAddSecondStreamSheet(
                model: model,
                excluding: excluded,
                title: sheetTitle
            ) { picked in
                switch mode {
                case .add:
                    addStream(picked)
                case .replaceSecond:
                    replaceSecondStream(with: picked)
                }
            }
            #if os(iOS)
            .presentationDetents([.medium, .large])
            #endif
        }
        .sheet(isPresented: $showingDrafts) {
            TwitchClipDraftsSheet(model: model) { draft in
                editingDraftID = draft.id
            }
            #if os(iOS)
            .presentationDetents([.medium, .large])
            #endif
        }
        .sheet(item: $addingEmoteToSet) { picker in
            SevenTvAddToSetSheet(picker: picker)
        }
        .sheet(item: $inspectedEmote) { inspected in
            TwitchEmoteInspectorSheet(
                inspected: inspected,
                canSend: isDualStream ? store.combinedChat.canSendToTarget : store.canSend,
                canAddToSet: model.sevenTv.isLinked,
                onInsert: { emote in
                    pendingComposerEmote = TwitchEmoteInsertToken(emote: emote)
                },
                onAddToSet: presentAddEmote
            )
            #if os(iOS)
            .presentationDetents([.height(320), .medium])
            .presentationDragIndicator(.visible)
            #endif
        }
        #if os(iOS)
        .fullScreenCover(isPresented: Binding(
            get: { editingDraftID != nil },
            set: { if !$0 { editingDraftID = nil } }
        )) {
            if let draftID = editingDraftID {
                TwitchClipEditorView(model: model, draftID: draftID)
            }
        }
        #else
        .sheet(isPresented: Binding(
            get: { editingDraftID != nil },
            set: { if !$0 { editingDraftID = nil } }
        )) {
            if let draftID = editingDraftID {
                TwitchClipEditorView(model: model, draftID: draftID)
            }
        }
        #endif
        #if os(iOS)
        // The TV (70.5): while this page is up (single-stream with video), a mirrored screen shows capystore's own window.
        .background(TwitchTVAccessory(enabled: !isDualStream && !isChatOnly && TwitchTV.shared.wanted).frame(width: 0, height: 0))
        .onChange(of: login) { TwitchTV.shared.refresh() }
        #endif
        .sheet(isPresented: $choosingTV) {
            TwitchTVSheet(context: makeTVHandoffContext())
            #if os(iOS)
                .presentationDetents([.medium, .large])
            #endif
        }
        .sheet(isPresented: $browsingChannelVODs) {
            TwitchChannelVODsSheet(
                model: model,
                channelLogin: StreamAddress.parse(login)?.identifier ?? login,
                channelDisplayName: primaryDisplayName
            ) { info in
                browsingChannelVODs = false
                let resume = model.twitchVOD.savedPosition(for: info.id)
                model.twitchVOD.prepareOpen(TwitchVODAddress(videoID: info.id, startSeconds: resume))
                pane.open(.twitchVOD(info.id))
            }
            #if os(iOS)
            .presentationDetents([.medium, .large])
            #endif
        }
    }

    private var isChatVisible: Bool {
        #if os(macOS)
        if hidesMacChat { return false }
        #endif
        return TwitchWatchLayout.shouldShowChat(
            isBar: shape == .bar,
            isPaneHidden: pane.state == .hidden,
            isFullscreen: isFullscreen || watchingTabletopTV,
            isChatOnly: isChatOnly
        )
    }

    private func enterChatOnly() {
        withAnimation(reduceMotion ? nil : .snappy(duration: 0.22)) {
            if isFullscreen { isFullscreen = false }
            store.setChatOnly(true)
        }
        host.stop()
        syncVisibilityAndBarMode()
    }

    private func exitChatOnly() {
        withAnimation(reduceMotion ? nil : .snappy(duration: 0.22)) {
            store.setChatOnly(false)
        }
        syncVisibilityAndBarMode()
    }

    private func enterFullscreen() {
        guard !isChatOnly else { return }
        withAnimation(reduceMotion ? nil : .snappy(duration: 0.24)) {
            isFullscreen = true
        }
    }

    private func exitFullscreen() {
        withAnimation(reduceMotion ? nil : .snappy(duration: 0.22)) {
            isFullscreen = false
        }
    }

    private func toggleFullscreen() {
        if isFullscreen {
            exitFullscreen()
        } else {
            enterFullscreen()
        }
    }

    private func toggleFullscreenButtons() {
        withAnimation(reduceMotion ? nil : .snappy(duration: 0.2)) {
            model.settings.twitchFullscreenShowButtons.toggle()
        }
    }

    private func syncVisibilityAndBarMode() {
        let visible = isChatVisible
        store.setChatVisible(visible)
        store.combinedChat.setChatVisible(visible)
        host.setMinimizedBarMode(!isChatOnly && shape == .bar)
    }

    private func makeTVHandoffContext() -> TwitchTVHandoffContext {
        let layout: TVHandoffLayoutMode
        if channels.count >= 3 {
            switch host.multiStageMode {
            case .spotlight: layout = .spotlight
            case .grid: layout = .grid
            case .split7030: layout = .split7030
            case .stacked: layout = .stacked
            case .theaterStrip: layout = .theaterStrip
            }
        } else if channels.count == 2 {
            switch host.dualStageMode {
            case .focusInset: layout = .spotlight
            case .split5050: layout = .grid
            case .split7030: layout = .split7030
            case .stacked: layout = .stacked
            case .theaterStrip: layout = .theaterStrip
            }
        } else {
            layout = .spotlight
        }

        let chatFilter: TVHandoffChatFilter = isDualStream
            ? TVHandoffChatFilter(chatFilter: store.combinedChat.filter)
            : .all

        let audioMixAll: Bool
        var channelVolumes: [String: Float] = [:]
        if channels.count >= 2 {
            if case .multi = host.multiMixer.mode {
                let slots = TwitchStreamSlot.slots(forCount: channels.count)
                let weights = slots.map { host.multiMixer.slotWeight(for: $0) }
                audioMixAll = weights.allSatisfy { $0 >= 0.95 }
                for (idx, ch) in channels.enumerated() where idx < slots.count {
                    channelVolumes[ch] = host.multiMixer.slotWeight(for: slots[idx])
                }
            } else if channels.count == 2 {
                let g = host.dualMixer.gains
                audioMixAll = !g.primaryMuted && !g.secondaryMuted && g.louderSlot == nil
                channelVolumes[channels[0]] = g.primaryMuted ? 0 : g.primary
                channelVolumes[channels[1]] = g.secondaryMuted ? 0 : g.secondary
            } else {
                audioMixAll = false
            }
        } else {
            audioMixAll = false
        }

        let names = Dictionary(uniqueKeysWithValues: channels.map { ($0, store.displayName(for: $0)) })
        let signedIn = model.settings.apiKey() != nil && model.capabilities.key != .invalid
        let canPauseLocally = !isChatOnly && host.isPlaying

        return TwitchTVHandoffContext(
            channels: channels,
            focusedChannel: host.focusedChannel ?? login,
            layoutMode: layout,
            chatFilter: chatFilter,
            showChat: true,
            audioMixAll: audioMixAll,
            channelVolumes: channelVolumes,
            channelDisplayNames: names,
            canUseCloudFallback: signedIn,
            client: model.apiClient,
            appModel: model,
            onPauseLocal: canPauseLocally ? { host.setPaused(true) } : nil,
            onChatOnlyLocal: !isChatOnly ? { enterChatOnly() } : nil
        )
    }

    /// Synchronizes `TwitchStore` and `PaneKeepAlive` for 1...4 streams without dropping surviving live channels.
    private func syncWatchSession() {
        #if os(macOS)
        host.playbackPane = pane
        #endif
        if isChatOnly {
            host.stop()
        }
        if channels.count >= 2 {
            store.openMulti(
                channels: channels,
                focusedChannel: host.focusedChannel ?? login
            )
        } else {
            store.open(login)
        }
        pane.setRunning(true, for: item)
        if pane.holds(item) {
            pane.keepAlive("stream", for: item) {
                TwitchWatch(channels: channels, model: model, pane: pane)
            }.begin()
        }
    }

    #if os(macOS)
    // MARK: Mac Watch

    @ToolbarContentBuilder
    private var watchToolbar: some ToolbarContent {
        if isChatOnly {
            ToolbarItem(placement: .primaryAction) {
                Button(Copy.Twitch.watchVideo, systemImage: Symbol.Twitch.watchVideo, action: exitChatOnly)
                    .labelStyle(.titleAndIcon)
                    .accessibilityIdentifier("twitch.toolbar.watchVideo")
            }
            .duoVisibilityPriority(.high)
        }
        if canAddMoreStreams {
            ToolbarItem(placement: .primaryAction) {
                Button(Copy.Mac.addStream, systemImage: "plus") { streamPickerMode = .add }
                    .labelStyle(.titleAndIcon)
                    .help(Copy.Mac.addStream)
                    .accessibilityIdentifier("twitch.toolbar.addSecondStream")
            }
            .duoVisibilityPriority(.high)
        }
        if isDualStream && !isChatOnly {
            ToolbarItem(placement: .primaryAction) {
                MacTwitchLayoutMenu(count: channels.count)
            }
        }
        if !isChatOnly {
            ToolbarItem(placement: .primaryAction) {
                MacTwitchChatToggle(hidden: $macChatHidden)
            }
            .duoVisibilityPriority(.high)
            ToolbarItem(placement: .primaryAction) {
                DuoToolbarButton(title: Copy.Twitch.videoOnly, systemImage: Symbol.Twitch.fullscreenEnter) {
                    enterFullscreen()
                }
                .accessibilityIdentifier("twitch.toolbar.fullscreen")
            }
            .duoVisibilityPriority(.high)
        }
        DuoOverflowToolbarMenu(Copy.Media.more) {
            if isChatOnly {
                chatOnlyOverflowMenuContent
            } else {
                watchOverflowMenuContent(includeDrafts: true)
            }
        }
    }

    private var macPiPButton: some View {
        MacTwitchPiPButton(active: host.isPiPActive, available: host.canTogglePiP) { host.togglePiP() }
    }

    private var macTransport: some View {
        HStack(spacing: 12) {
            Button(showsPauseGlyph ? Copy.Twitch.pause : Copy.Twitch.play,
                   systemImage: showsPauseGlyph ? "pause.fill" : "play.fill") {
                host.setPaused(showsPauseGlyph)
            }
            .help(showsPauseGlyph ? Copy.Twitch.pause : Copy.Twitch.play)
            .accessibilityIdentifier("twitch.toolbar.playpause")
            Button(host.isMuted ? Copy.Twitch.unmute : Copy.Twitch.mute,
                   systemImage: host.isMuted ? Symbol.Twitch.muted : Symbol.Twitch.unmuted) {
                host.toggleMute()
            }
            .help(host.isMuted ? Copy.Twitch.unmute : Copy.Twitch.mute)
            .accessibilityIdentifier("twitch.mac.mute")
            if isDualStream {
                TwitchAudioMixerButton(displayNames: streamDisplayNames, compact: !ownsGlassHUD)
                    .fixedSize()
            } else {
                TwitchModeMenu(host: host)
                if ownsGlassHUD {
                    ViewThatFits(in: .horizontal) {
                        TwitchDelayBadge(host: host)
                            .fixedSize()
                        Color.clear.frame(width: 0, height: 0)
                    }
                }
            }
            Spacer(minLength: 2)
            if !isDualStream && host.canCaptureLocally && ownsGlassHUD {
                Button(Copy.Twitch.clipLast(clipStore.selectedClipDuration), systemImage: Symbol.Twitch.clip,
                       action: saveLocalClip)
                    .disabled(host.clipCapture.bufferedSeconds < 1 || host.clipCapture.isSaving)
                    .help(Copy.Twitch.clipLast(clipStore.selectedClipDuration))
                    .accessibilityIdentifier("twitch.toolbar.localClip")
                Button(host.clipCapture.isRecording ? Copy.Twitch.stopRecording : Copy.Twitch.recordPlusChat,
                       systemImage: host.clipCapture.isRecording ? Symbol.Twitch.recordStop : Symbol.Twitch.record,
                       action: toggleLocalRecording)
                    .foregroundStyle(host.clipCapture.isRecording ? Color.red : Color.primary)
                    .disabled(host.clipCapture.isSaving)
                    .help(host.clipCapture.isRecording ? Copy.Twitch.stopRecording : Copy.Twitch.recordPlusChat)
                    .accessibilityIdentifier("twitch.toolbar.record")
            }
            macPiPButton
            if ownsGlassHUD {
                Button(Copy.Twitch.dock, systemImage: Symbol.Twitch.dockPlayer) {
                    pane.showPlayback(docked: true)
                }
                .labelStyle(.titleAndIcon)
                .help(Copy.Twitch.dockPlayer + " (⇧⌘F)")
                .accessibilityIdentifier("pane.span")
            } else {
                if canAddMoreStreams {
                    Button(Copy.Mac.addStream, systemImage: "plus") { streamPickerMode = .add }
                        .help(Copy.Mac.addStream)
                }
                if isDualStream { MacTwitchLayoutMenu(count: channels.count) }
                Button(Copy.Twitch.videoOnly, systemImage: Symbol.Twitch.fullscreenEnter, action: enterFullscreen)
                    .help(Copy.Twitch.videoOnly)
                Menu(Copy.Media.more, systemImage: "ellipsis.circle") {
                    if !isDualStream && host.canCaptureLocally {
                        Button(Copy.Twitch.clipLast(clipStore.selectedClipDuration), systemImage: Symbol.Twitch.clip,
                               action: saveLocalClip)
                        Button(host.clipCapture.isRecording ? Copy.Twitch.stopRecording : Copy.Twitch.recordPlusChat,
                               systemImage: host.clipCapture.isRecording ? Symbol.Twitch.recordStop : Symbol.Twitch.record,
                               action: toggleLocalRecording)
                    }
                    watchOverflowMenuContent(includeDrafts: true)
                }
                .help(Copy.Media.more)
            }
        }
        .buttonStyle(.borderless)
        .labelStyle(.iconOnly)
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .font(.body.weight(.medium))
        .padding(.horizontal, 16)
        .frame(height: ownsGlassHUD ? 48 : 40)
        .background(.bar)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("twitch.mac.transport")
    }

    #else
    // MARK: - Rule 15 System Toolbar (iPhone Duo Vertical Rail + Tabletop Top Bar)

    @ToolbarContentBuilder
    private var watchToolbar: some ToolbarContent {
        CobaltBackToolbarItem(title: Copy.close, accessibilityIdentifier: "pane.close") {
            pane.close()
        }

        if isChatOnly {
            ToolbarItem(placement: .primaryAction) {
                DuoToolbarButton(
                    title: Copy.Twitch.watchVideo,
                    systemImage: Symbol.Twitch.watchVideo
                ) {
                    exitChatOnly()
                }
                .accessibilityIdentifier("twitch.toolbar.watchVideo")
            }
            .duoVisibilityPriority(.high)

            if canAddMoreStreams {
                ToolbarItem(placement: .automatic) {
                    DuoToolbarButton(
                        title: isDualStream
                            ? Copy.Twitch.addStreamTitle(current: channels.count, max: PaneItem.maxSimultaneousStreams)
                            : Copy.Twitch.addChannel,
                        systemImage: Symbol.Twitch.addStream
                    ) {
                        streamPickerMode = .add
                    }
                    .accessibilityIdentifier("twitch.toolbar.addSecondStream")
                }
                .duoVisibilityPriority(.high)
            }

            ToolbarItem(placement: .automatic) {
                Button {
                    choosingTV = true
                } label: {
                    Label(
                        Copy.Twitch.putOnTV,
                        systemImage: tvHandoff.hasOnlineTV ? Symbol.Twitch.putOnTV : Symbol.Twitch.tv
                    )
                }
                .tint(tvHandoff.hasOnlineTV ? TwitchTVPalette.online : nil)
                .accessibilityIdentifier("twitch.toolbar.tv")
            }
            .duoVisibilityPriority(tvHandoff.hasOnlineTV ? .high : .automatic)

            if !isDualStream {
                ToolbarItem(placement: .automatic) {
                    let fav = store.isFavorite(login)
                    DuoToolbarButton(
                        title: fav ? Copy.Twitch.unfavourite : Copy.Twitch.favourite,
                        systemImage: fav ? Symbol.Twitch.favouriteFilled : Symbol.Twitch.favourite
                    ) {
                        toggleFavorite(login)
                    }
                    .accessibilityIdentifier("twitch.toolbar.favourite")
                }
                .duoVisibilityPriority(.automatic)
            }

            DuoOverflowToolbarMenu(Copy.Media.more) {
                chatOnlyOverflowMenuContent
            }
        } else if !usesTabletopBottomDeck {
            #if os(iOS)
            if showsHorizontalDualToolbar, secondaryLogin != nil {
                ToolbarItem(placement: .principal) {
                    dualFocusToolbarCapsule
                }
            }
            #endif

            if isDualStream {
                ToolbarItem(placement: .primaryAction) {
                    DuoToolbarButton(
                        title: Copy.Twitch.swapFocus,
                        systemImage: isMultiStream ? Symbol.Twitch.cycleFocus : Symbol.Twitch.swapFocus
                    ) {
                        withAnimation(reduceMotion ? nil : .snappy(duration: 0.24)) {
                            if isMultiStream {
                                host.cycleSpotlight(forward: true)
                            } else {
                                host.swapDualFocus()
                            }
                        }
                    }
                    .accessibilityIdentifier("twitch.dual.statusSwap")
                }
                .duoVisibilityPriority(.high)

                ToolbarItem(placement: .primaryAction) {
                    let nextIsSplit = isMultiStream ? (host.multiStageMode == .spotlight) : (host.dualStageMode == .focusInset)
                    DuoToolbarButton(
                        title: isMultiStream
                            ? (host.multiStageMode == .spotlight ? Copy.Twitch.gridLayout : Copy.Twitch.spotlightLayout)
                            : (nextIsSplit ? Copy.Twitch.dualSplit5050 : Copy.Twitch.dualFocusInset),
                        systemImage: nextIsSplit ? Symbol.Twitch.splitLayoutHorizontal : Symbol.Twitch.focusLayout
                    ) {
                        withAnimation(reduceMotion ? nil : .snappy(duration: 0.24)) {
                            if isMultiStream {
                                host.toggleMultiStageMode()
                            } else {
                                host.toggleDualStageMode()
                            }
                        }
                    }
                    .accessibilityIdentifier("twitch.dual.statusLayout")
                }
                .duoVisibilityPriority(.high)

                ToolbarItem(placement: .automatic) {
                    DuoToolbarButton(
                        title: showsPauseGlyph ? Copy.Twitch.pause : Copy.Twitch.play,
                        systemImage: showsPauseGlyph ? "pause.fill" : "play.fill"
                    ) {
                        host.setPaused(showsPauseGlyph)
                    }
                    .accessibilityIdentifier("twitch.toolbar.playpause")
                }
                .duoVisibilityPriority(.automatic)
            } else {
                ToolbarItem(placement: .primaryAction) {
                    DuoToolbarButton(
                        title: showsPauseGlyph ? Copy.Twitch.pause : Copy.Twitch.play,
                        systemImage: showsPauseGlyph ? "pause.fill" : "play.fill"
                    ) {
                        host.setPaused(showsPauseGlyph)
                    }
                    .accessibilityIdentifier("twitch.toolbar.playpause")
                }
                .duoVisibilityPriority(.high)

                ToolbarItem(placement: .automatic) {
                    DuoToolbarButton(
                        title: Copy.Twitch.clipLast(clipStore.selectedClipDuration),
                        systemImage: Symbol.Twitch.clip
                    ) {
                        saveLocalClip()
                    }
                    .disabled(!host.canCaptureLocally || host.clipCapture.bufferedSeconds < 1 || host.clipCapture.isSaving)
                    .accessibilityIdentifier("twitch.toolbar.localClip")
                }
                .duoVisibilityPriority(.high)

                ToolbarItem(placement: .automatic) {
                    DuoToolbarButton(
                        title: host.clipCapture.isRecording ? Copy.Twitch.stopRecording : Copy.Twitch.recordPlusChat,
                        systemImage: host.clipCapture.isRecording ? Symbol.Twitch.recordStop : Symbol.Twitch.record
                    ) {
                        toggleLocalRecording()
                    }
                    .disabled(!host.canCaptureLocally || host.clipCapture.isSaving)
                    .accessibilityIdentifier("twitch.toolbar.record")
                }
                .duoVisibilityPriority(.automatic)
            }

            if host.canTogglePiP {
                ToolbarItem(placement: .automatic) {
                    DuoToolbarButton(
                        title: host.isPiPActive
                            ? Copy.Twitch.pipExit
                            : (isMultiStream ? Copy.Twitch.spotlightPiP : (isDualStream ? Copy.Twitch.dualPiP : Copy.Twitch.pipEnter)),
                        systemImage: host.isPiPActive ? Symbol.Twitch.pipExit : Symbol.Twitch.pipEnter
                    ) {
                        host.togglePiP()
                    }
                    .accessibilityIdentifier("twitch.toolbar.pip")
                }
                .duoVisibilityPriority(isDualStream ? .low : .automatic)
            }

            if canAddMoreStreams {
                ToolbarItem(placement: .automatic) {
                    DuoToolbarButton(
                        title: isDualStream
                            ? Copy.Twitch.addStreamTitle(current: channels.count, max: PaneItem.maxSimultaneousStreams)
                            : Copy.Twitch.addSecondStream,
                        systemImage: Symbol.Twitch.addStream
                    ) {
                        streamPickerMode = .add
                    }
                    .accessibilityIdentifier("twitch.toolbar.addSecondStream")
                }
                .duoVisibilityPriority(isDualStream ? .low : .automatic)
            }

            ToolbarItem(placement: .automatic) {
                Button {
                    choosingTV = true
                } label: {
                    Label(
                        Copy.Twitch.putOnTV,
                        systemImage: tvHandoff.hasOnlineTV ? Symbol.Twitch.putOnTV : Symbol.Twitch.tv
                    )
                }
                .tint(tvHandoff.hasOnlineTV ? TwitchTVPalette.online : (onTV ? TwitchTVPalette.tv : nil))
                .accessibilityIdentifier("twitch.toolbar.tv")
            }
            .duoVisibilityPriority(tvHandoff.hasOnlineTV ? .high : .automatic)

            ToolbarItem(placement: .automatic) {
                DuoToolbarButton(
                    title: Copy.Twitch.chatOnly,
                    systemImage: Symbol.Twitch.chatOnly
                ) {
                    enterChatOnly()
                }
                .accessibilityIdentifier("twitch.toolbar.chatOnly")
            }
            .duoVisibilityPriority(isDualStream ? .low : .automatic)

            watchSecondaryToolbarItems
        }
    }

    @ToolbarContentBuilder
    private var watchSecondaryToolbarItems: some ToolbarContent {
        ToolbarItem(placement: .automatic) {
            DuoToolbarButton(
                title: Copy.Twitch.fullscreenEnter,
                systemImage: Symbol.Twitch.fullscreenEnter
            ) {
                enterFullscreen()
            }
            .accessibilityIdentifier("twitch.toolbar.fullscreen")
        }
        .duoVisibilityPriority(.low)

        if !isDualStream {
            ToolbarItem(placement: .automatic) {
                let fav = store.isFavorite(login)
                DuoToolbarButton(
                    title: fav ? Copy.Twitch.unfavourite : Copy.Twitch.favourite,
                    systemImage: fav ? Symbol.Twitch.favouriteFilled : Symbol.Twitch.favourite
                ) {
                    toggleFavorite(login)
                }
                .accessibilityIdentifier("twitch.toolbar.favourite")
            }
            .duoVisibilityPriority(.low)
        }

        ToolbarItem(placement: .automatic) {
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
            .accessibilityIdentifier("twitch.toolbar.drafts")
        }
        .duoVisibilityPriority(.low)

        if (isDualStream || !host.canCaptureLocally) && store.canClip {
            ToolbarItem(placement: .automatic) {
                DuoToolbarButton(title: Copy.Twitch.clip, systemImage: Symbol.Twitch.clip) {
                    makeClip()
                }
                .disabled(offline || store.clipState == .making)
                .accessibilityIdentifier("twitch.toolbar.clip")
            }
            .duoVisibilityPriority(.low)
        }

        DuoOverflowToolbarMenu(Copy.Media.more) {
            watchOverflowMenuContent(includeDrafts: false)
        }
    }

    #endif

    @ViewBuilder
    private var chatOnlyOverflowMenuContent: some View {
        Button(Copy.Twitch.watchVideo, systemImage: Symbol.Twitch.watchVideo) {
            exitChatOnly()
        }
        if canAddMoreStreams {
            Button(
                isDualStream
                    ? Copy.Twitch.addStreamTitle(current: channels.count, max: PaneItem.maxSimultaneousStreams)
                    : Copy.Twitch.addChannel,
                systemImage: Symbol.Twitch.addStream
            ) {
                streamPickerMode = .add
            }
        }
        Divider()
        if isDualStream {
            if !isMultiStream {
                Button(Copy.Twitch.swapSecondStream, systemImage: Symbol.Twitch.swapFocus) {
                    streamPickerMode = .replaceSecond
                }
            }
            ForEach(channels, id: \.self) { ch in
                Button(Copy.Twitch.dropStream(store.displayName(for: ch)), systemImage: Symbol.Twitch.dropStream) {
                    removeStream(ch)
                }
            }
            Divider()
            ForEach(channels, id: \.self) { ch in
                Button(Copy.Twitch.keepOnly(store.displayName(for: ch)), systemImage: Symbol.Twitch.focusLayout) {
                    keepOnly(ch)
                }
            }
            Divider()
            ForEach(channels, id: \.self) { ch in
                let fav = store.isFavorite(ch)
                Button(
                    "\(fav ? Copy.Twitch.unfavourite : Copy.Twitch.favouriteShort) (\(store.displayName(for: ch)))",
                    systemImage: fav ? Symbol.Twitch.unfavourite : Symbol.Twitch.favourite
                ) {
                    toggleFavorite(ch)
                }
            }
            Divider()
            Button(Copy.Twitch.putOnTV, systemImage: Symbol.Twitch.appleTV) {
                choosingTV = true
            }
            Divider()
            ForEach(channels, id: \.self) { ch in
                let openLabel = Copy.Twitch.openOnPlatform(StreamAddress.platform(for: ch).lowercaseName)
                Button("\(openLabel) (\(store.displayName(for: ch)))", systemImage: Symbol.Twitch.open) {
                    openChannelOnTwitch(ch)
                }
            }
        } else {
            let fav = store.isFavorite(login)
            Button(
                fav ? Copy.Twitch.unfavourite : Copy.Twitch.favourite,
                systemImage: fav ? Symbol.Twitch.unfavourite : Symbol.Twitch.favourite
            ) {
                toggleFavorite(login)
            }
            if fav {
                Button(Copy.Twitch.syncEmotes, systemImage: Symbol.Twitch.syncEmotes) {
                    store.syncFavoriteEmotes(channel: login, force: true)
                }
                .disabled(store.offlineEmotes.isSyncing(login))
            }
            if StreamAddress.platform(for: login) == .twitch {
                Button(Copy.TwitchVOD.pastBroadcasts, systemImage: Symbol.Twitch.vod) {
                    browsingChannelVODs = true
                }
            }
            Divider()
            Button(Copy.Twitch.putOnTV, systemImage: tvHandoff.hasOnlineTV ? Symbol.Twitch.appleTV : Symbol.Twitch.tv) {
                choosingTV = true
            }
            Button(Copy.Twitch.openOnPlatform(StreamAddress.platform(for: login).lowercaseName), systemImage: Symbol.Twitch.open) {
                openChannelOnTwitch(login)
            }
        }
        Divider()
        Menu {
            ForEach(PowerPreference.allCases, id: \.self) { pref in
                Button {
                    model.settings.powerPreference = pref
                } label: {
                    if pref == model.settings.powerPreference {
                        Label(Copy.Power.option(pref), systemImage: "checkmark")
                    } else {
                        Text(Copy.Power.option(pref))
                    }
                }
            }
        } label: {
            Label(
                "\(Copy.Twitch.powerModeMenu) · \(lifecycle.power.tier.label.lowercased())",
                systemImage: model.settings.powerPreference == .fullPower
                    ? Symbol.Twitch.powerOverride
                    : Symbol.Twitch.powerGauge
            )
        }
        Divider()
        Button(Copy.Twitch.stop, systemImage: "stop.fill", role: .destructive) {
            stop()
        }
    }

    @ViewBuilder
    private func watchOverflowMenuContent(includeDrafts: Bool) -> some View {
        Button(Copy.Twitch.chatOnly, systemImage: Symbol.Twitch.chatOnly) {
            enterChatOnly()
        }
        Divider()
        Button(
            isFullscreen ? Copy.Twitch.fullscreenExit : Copy.Twitch.fullscreenEnter,
            systemImage: isFullscreen ? Symbol.Twitch.fullscreenExit : Symbol.Twitch.fullscreenEnter
        ) {
            toggleFullscreen()
        }
        Button(
            model.settings.twitchFullscreenShowButtons ? Copy.Twitch.hideButtons : Copy.Twitch.showButtons,
            systemImage: model.settings.twitchFullscreenShowButtons ? Symbol.Twitch.hideButtons : Symbol.Twitch.showButtons
        ) {
            toggleFullscreenButtons()
        }
        Divider()
        if includeDrafts {
            let draftsTitle = clipStore.drafts.isEmpty
                ? Copy.Twitch.drafts
                : "\(Copy.Twitch.drafts) (\(clipStore.drafts.count))"
            Button(draftsTitle, systemImage: Symbol.Twitch.drafts) {
                showingDrafts = true
            }
            if isDualStream && store.canClip {
                Button(Copy.Twitch.clip, systemImage: Symbol.Twitch.clip) {
                    makeClip()
                }
                .disabled(offline || store.clipState == .making)
            }
            Divider()
        }
        if !isDualStream {
            Button(
                clipStore.selectedClipDuration == 30 ? Copy.Twitch.clipLast(60) : Copy.Twitch.clipLast(30),
                systemImage: Symbol.Twitch.clip
            ) {
                clipStore.selectedClipDuration = clipStore.selectedClipDuration == 30 ? 60 : 30
            }
            if store.canClip {
                Button(Copy.Twitch.clipTwitchServer, systemImage: Symbol.Twitch.clip) {
                    makeClip()
                }
                .disabled(offline || store.clipState == .making)
            }
            Divider()
        }
        if isDualStream {
            Button(Copy.Twitch.swapFocus, systemImage: isMultiStream ? Symbol.Twitch.cycleFocus : Symbol.Twitch.swapFocus) {
                if isMultiStream {
                    host.cycleSpotlight(forward: true)
                } else {
                    host.swapDualFocus()
                }
            }
            if isMultiStream {
                Button(
                    host.multiStageMode == .spotlight ? Copy.Twitch.gridLayout : Copy.Twitch.spotlightLayout,
                    systemImage: host.multiStageMode == .spotlight
                        ? (channels.count == 4 ? Symbol.Twitch.quadGrid : Symbol.Twitch.mosaicGrid)
                        : Symbol.Twitch.spotlightStrip
                ) {
                    host.toggleMultiStageMode()
                }
            } else {
                Button(
                    host.dualStageMode == .focusInset ? Copy.Twitch.dualSplit5050 : Copy.Twitch.dualFocusInset,
                    systemImage: host.dualStageMode == .focusInset ? Symbol.Twitch.splitLayoutHorizontal : Symbol.Twitch.focusLayout
                ) {
                    host.toggleDualStageMode()
                }
                Button(Copy.Twitch.swapSecondStream, systemImage: Symbol.Twitch.addStream) {
                    streamPickerMode = .replaceSecond
                }
            }
            Divider()
            if isMultiStream {
                ForEach(channels, id: \.self) { ch in
                    Button(Copy.Twitch.dropStream(store.displayName(for: ch)), systemImage: Symbol.Twitch.dropStream) {
                        removeStream(ch)
                    }
                }
                Divider()
            }
            ForEach(channels, id: \.self) { ch in
                Button(Copy.Twitch.keepOnly(store.displayName(for: ch)), systemImage: Symbol.Twitch.focusLayout) {
                    keepOnly(ch)
                }
            }
            Divider()
            ForEach(channels, id: \.self) { ch in
                let fav = store.isFavorite(ch)
                Button(
                    "\(fav ? Copy.Twitch.unfavourite : Copy.Twitch.favouriteShort) (\(store.displayName(for: ch)))",
                    systemImage: fav ? Symbol.Twitch.unfavourite : Symbol.Twitch.favourite
                ) {
                    toggleFavorite(ch)
                }
            }
            Divider()
            Button(Copy.Twitch.putOnTV, systemImage: Symbol.Twitch.appleTV) {
                choosingTV = true
            }
            Divider()
            ForEach(channels, id: \.self) { ch in
                let openLabel = Copy.Twitch.openOnPlatform(StreamAddress.platform(for: ch).lowercaseName)
                Button("\(openLabel) (\(store.displayName(for: ch)))", systemImage: Symbol.Twitch.open) {
                    openChannelOnTwitch(ch)
                }
            }
        } else {
            let fav = store.isFavorite(login)
            Button(
                fav ? Copy.Twitch.unfavourite : Copy.Twitch.favourite,
                systemImage: fav ? Symbol.Twitch.unfavourite : Symbol.Twitch.favourite
            ) {
                toggleFavorite(login)
            }
            if fav {
                Button(Copy.Twitch.syncEmotes, systemImage: Symbol.Twitch.syncEmotes) {
                    store.syncFavoriteEmotes(channel: login, force: true)
                }
                .disabled(store.offlineEmotes.isSyncing(login))
            }
            if StreamAddress.platform(for: login) == .twitch {
                Button(Copy.TwitchVOD.pastBroadcasts, systemImage: Symbol.Twitch.vod) {
                    browsingChannelVODs = true
                }
            }
            Divider()
            Button(Copy.Twitch.putOnTV, systemImage: tvHandoff.hasOnlineTV ? Symbol.Twitch.appleTV : Symbol.Twitch.tv) {
                choosingTV = true
            }
            if StreamAddress.platform(for: login).supportsEmbedFallback {
                Button(
                    host.activeMode == .lowLatency ? Copy.Twitch.playerEmbed : Copy.Twitch.playerLowLatency,
                    systemImage: host.activeMode == .lowLatency ? Symbol.Twitch.embed : Symbol.Twitch.lowLatency
                ) {
                    host.setMode(host.activeMode == .lowLatency ? .embed : .lowLatency)
                }
            }
            TwitchJumpToLiveMenuButton(host: host)
            Button(Copy.Twitch.openOnPlatform(StreamAddress.platform(for: login).lowercaseName), systemImage: Symbol.Twitch.open) {
                openChannelOnTwitch(login)
            }
        }
        Divider()
        Menu {
            ForEach(PowerPreference.allCases, id: \.self) { pref in
                Button {
                    model.settings.powerPreference = pref
                } label: {
                    if pref == model.settings.powerPreference {
                        Label(Copy.Power.option(pref), systemImage: "checkmark")
                    } else {
                        Text(Copy.Power.option(pref))
                    }
                }
            }
        } label: {
            Label(
                "\(Copy.Twitch.powerModeMenu) · \(lifecycle.power.tier.label.lowercased())",
                systemImage: model.settings.powerPreference == .fullPower
                    ? Symbol.Twitch.powerOverride
                    : Symbol.Twitch.powerGauge
            )
        }
        Divider()
        Button(Copy.Twitch.stop, systemImage: "stop.fill", role: .destructive) {
            stop()
        }
    }

    #if os(iOS)
    /// Shared Liquid Glass dual-stream focus switcher pill hosted either in `UINavigationBar` (flat portrait)
    /// or beside the tabletop bottom control pill below the chat composer.
    private var dualFocusToolbarCapsule: some View {
        HStack(spacing: 4) {
            dualToolbarFocusButton(
                slot: .primary,
                name: primaryDisplayName,
                accent: Color(dualRGB: TwitchChannelAccent.primaryDarkRGB),
                accessibilityID: "twitch.dual.statusFocusPrimary"
            )
            dualToolbarFocusButton(
                slot: .secondary,
                name: secondaryDisplayName,
                accent: Color(dualRGB: TwitchChannelAccent.secondaryDarkRGB),
                accessibilityID: "twitch.dual.statusFocusSecondary"
            )
            if host.isThermalThrottled || host.powerPolicy.isConserving {
                Image(systemName: host.powerPolicy.isConserving ? "battery.25" : "thermometer.medium")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(host.powerPolicy.isExtreme ? .orange : .yellow)
                    .padding(.trailing, 4)
                    .accessibilityLabel(host.powerPolicy.isConserving ? host.powerPolicy.tier.label : Copy.Twitch.thermalSteppedDown)
            }
        }
        .padding(3)
        .fixedSize(horizontal: true, vertical: false)
        .glassEffect(.regular.interactive(), in: .capsule)
    }

    /// Dedicated bottom Liquid Glass control pill for iPhone Duo Half-Closed Tabletop posture (Option A):
    /// sits centered along the lower bezel below the chat composer so watch controls stay within desk-resting
    /// reach while keeping the angled upper video display clean and unobstructed.
    private var tabletopBottomControlDeck: some View {
        MediaGlassGroup(spacing: 8) {
            HStack(spacing: 8) {
                if isDualStream, secondaryLogin != nil {
                    dualFocusToolbarCapsule
                }

                HStack(spacing: 2) {
                    if isDualStream {
                        tabletopDeckIconButton(
                            title: Copy.Twitch.swapFocus,
                            systemImage: isMultiStream ? Symbol.Twitch.cycleFocus : Symbol.Twitch.swapFocus,
                            accessibilityID: "twitch.dual.statusSwap"
                        ) {
                            withAnimation(reduceMotion ? nil : .snappy(duration: 0.24)) {
                                if isMultiStream {
                                    host.cycleSpotlight(forward: true)
                                } else {
                                    host.swapDualFocus()
                                }
                            }
                        }

                        let nextIsSplit = isMultiStream ? (host.multiStageMode == .spotlight) : (host.dualStageMode == .focusInset)
                        tabletopDeckIconButton(
                            title: isMultiStream
                                ? (host.multiStageMode == .spotlight ? Copy.Twitch.gridLayout : Copy.Twitch.spotlightLayout)
                                : (nextIsSplit ? Copy.Twitch.dualSplit5050 : Copy.Twitch.dualFocusInset),
                            systemImage: nextIsSplit ? Symbol.Twitch.splitLayoutHorizontal : Symbol.Twitch.focusLayout,
                            accessibilityID: "twitch.dual.statusLayout"
                        ) {
                            withAnimation(reduceMotion ? nil : .snappy(duration: 0.24)) {
                                if isMultiStream {
                                    host.toggleMultiStageMode()
                                } else {
                                    host.toggleDualStageMode()
                                }
                            }
                        }

                        tabletopDeckIconButton(
                            title: showsPauseGlyph ? Copy.Twitch.pause : Copy.Twitch.play,
                            systemImage: showsPauseGlyph ? "pause.fill" : "play.fill",
                            accessibilityID: "twitch.toolbar.playpause"
                        ) {
                            host.setPaused(showsPauseGlyph)
                        }

                        if host.canTogglePiP {
                            tabletopDeckIconButton(
                                title: host.isPiPActive
                                    ? Copy.Twitch.pipExit
                                    : (isMultiStream ? Copy.Twitch.spotlightPiP : Copy.Twitch.dualPiP),
                                systemImage: host.isPiPActive ? Symbol.Twitch.pipExit : Symbol.Twitch.pipEnter,
                                accessibilityID: "twitch.toolbar.pip"
                            ) {
                                host.togglePiP()
                            }
                        }

                        if canAddMoreStreams {
                            tabletopDeckIconButton(
                                title: Copy.Twitch.addStreamTitle(current: channels.count, max: PaneItem.maxSimultaneousStreams),
                                systemImage: Symbol.Twitch.addStream,
                                accessibilityID: "twitch.toolbar.addSecondStream"
                            ) {
                                streamPickerMode = .add
                            }
                        }
                    } else {
                        if host.canCaptureLocally {
                            let clipDisabled = host.clipCapture.bufferedSeconds < 1 || host.clipCapture.isSaving
                            tabletopDeckIconButton(
                                title: Copy.Twitch.clipLast(clipStore.selectedClipDuration),
                                systemImage: Symbol.Twitch.clip,
                                disabled: clipDisabled,
                                accessibilityID: "twitch.toolbar.localClip"
                            ) {
                                saveLocalClip()
                            }

                            tabletopDeckRecordButton
                        } else if store.canClip {
                            tabletopDeckIconButton(
                                title: Copy.Twitch.clip,
                                systemImage: Symbol.Twitch.clip,
                                disabled: offline || store.clipState == .making,
                                accessibilityID: "twitch.toolbar.clip"
                            ) {
                                makeClip()
                            }
                        }

                        if host.canTogglePiP {
                            tabletopDeckIconButton(
                                title: host.isPiPActive ? Copy.Twitch.pipExit : Copy.Twitch.pipEnter,
                                systemImage: host.isPiPActive ? Symbol.Twitch.pipExit : Symbol.Twitch.pipEnter,
                                accessibilityID: "twitch.toolbar.pip"
                            ) {
                                host.togglePiP()
                            }
                        }

                        if canAddMoreStreams {
                            tabletopDeckIconButton(
                                title: Copy.Twitch.addSecondStream,
                                systemImage: Symbol.Twitch.addStream,
                                accessibilityID: "twitch.toolbar.addSecondStream"
                            ) {
                                streamPickerMode = .add
                            }
                        }

                        tabletopDeckIconButton(
                            title: showsPauseGlyph ? Copy.Twitch.pause : Copy.Twitch.play,
                            systemImage: showsPauseGlyph ? "pause.fill" : "play.fill",
                            accessibilityID: "twitch.toolbar.playpause"
                        ) {
                            host.setPaused(showsPauseGlyph)
                        }
                    }

                    tabletopDeckIconButton(
                        title: Copy.Twitch.chatOnly,
                        systemImage: Symbol.Twitch.chatOnly,
                        accessibilityID: "twitch.tabletop.chatOnly"
                    ) {
                        enterChatOnly()
                    }

                    tabletopDeckIconButton(
                        title: Copy.Twitch.fullscreenEnter,
                        systemImage: Symbol.Twitch.fullscreenEnter,
                        accessibilityID: "twitch.tabletop.fullscreen"
                    ) {
                        enterFullscreen()
                    }

                    Menu {
                        watchOverflowMenuContent(includeDrafts: true)
                    } label: {
                        ZStack(alignment: .topTrailing) {
                            Image(systemName: "ellipsis")
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundStyle(CobaltColor.text)
                            if clipStore.unreadCount > 0 {
                                Circle()
                                    .fill(TwitchClipPalette.chatPurple)
                                    .frame(width: 7, height: 7)
                                    .offset(x: 5, y: -4)
                            }
                        }
                        .frame(minWidth: Metrics.hit, minHeight: Metrics.hit)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Copy.Media.more)
                    .accessibilityIdentifier("twitch.toolbar.more")
                }
                .padding(.horizontal, 6)
                .glassEffect(.regular.interactive(), in: .capsule)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 12)
        .padding(.top, 2)
        .padding(.bottom, 6)
        .background(CobaltColor.bg)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("twitch.tabletop.deck")
    }

    private func tabletopDeckIconButton(
        title: String,
        systemImage: String,
        tint: Color? = nil,
        disabled: Bool = false,
        accessibilityID: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(disabled ? CobaltColor.text.opacity(0.35) : (tint ?? CobaltColor.text))
                .frame(minWidth: Metrics.hit, minHeight: Metrics.hit)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .accessibilityLabel(title)
        .accessibilityIdentifier(accessibilityID)
    }

    private var tabletopDeckRecordButton: some View {
        let isRecording = host.clipCapture.isRecording
        let disabled = !host.canCaptureLocally || host.clipCapture.isSaving
        return Button(action: toggleLocalRecording) {
            HStack(spacing: 5) {
                Image(systemName: isRecording ? Symbol.Twitch.recordStop : Symbol.Twitch.record)
                    .font(.system(size: 16, weight: .semibold))
                if isRecording {
                    Text(TwitchClipDraftsSheet.clock(host.clipCapture.recordingSeconds))
                        .font(.system(size: 12, weight: .bold, design: .monospaced))
                        .monospacedDigit()
                        .lineLimit(1)
                }
            }
            .foregroundStyle(
                disabled
                    ? CobaltColor.text.opacity(0.35)
                    : (isRecording ? TwitchClipPalette.recRed : CobaltColor.text)
            )
            .padding(.horizontal, isRecording ? 10 : 0)
            .frame(minWidth: Metrics.hit, minHeight: Metrics.hit)
            .background {
                if isRecording {
                    Capsule()
                        .fill(TwitchClipPalette.recRed.opacity(0.18))
                        .overlay {
                            Capsule()
                                .strokeBorder(TwitchClipPalette.recRed.opacity(0.55), lineWidth: 0.75)
                        }
                        .padding(.vertical, 6)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .accessibilityLabel(isRecording ? Copy.Twitch.stopRecording : Copy.Twitch.recordPlusChat)
        .accessibilityIdentifier("twitch.toolbar.record")
    }
    #endif

    #if os(iOS)
    /// Native `UINavigationBar` 1-tap dual-stream focus button rendered inside `ToolbarItem(placement: .principal)`
    /// so iOS 27's `UINavigationBar` hosts it cleanly between `<` and trailing actions and routes touches reliably
    /// on real iPhone Duo hardware.
    private func dualToolbarFocusButton(
        slot: TwitchDualSlot,
        name: String,
        accent: Color,
        accessibilityID: String
    ) -> some View {
        let isFocused = host.dualMixer.focusedSlot == slot
        let isLouder = host.dualMixer.louderSlot == slot && !host.isMuted
        return Button {
            withAnimation(reduceMotion ? nil : .snappy(duration: 0.24)) {
                host.setDualFocus(slot)
            }
        } label: {
            HStack(spacing: 5) {
                Circle()
                    .fill(accent)
                    .frame(width: 7, height: 7)
                Text(name)
                    .font(Font.cobalt(13, isFocused ? .semibold : .medium, relativeTo: .caption))
                    .foregroundStyle(isFocused ? Color.primary : Color.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: 96)
                if isLouder {
                    Image(systemName: "speaker.wave.2.fill")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(accent)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background {
                if isFocused {
                    Capsule()
                        .fill(accent.opacity(0.18))
                        .overlay {
                            Capsule()
                                .strokeBorder(accent.opacity(0.45), lineWidth: 0.75)
                        }
                }
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(isFocused ? "\(name), \(Copy.Twitch.watchingNow)" : "\(name), \(Copy.Twitch.tapToFocus)")
        .accessibilityAddTraits(isFocused ? .isSelected : [])
        .accessibilityIdentifier(accessibilityID)
    }
    #endif

    // MARK: layouts

    /// Posture-adaptive watch canvas:
    /// - Half-Closed Tabletop (horizontal crease): video stage above the crease, chat + composer + keyboard strictly below `.division`.
    /// - Book Crease (vertical crease): video stage left of crease, live chat right of crease.
    /// - Unfolded Wide / Landscape: ~62% video stage left, ~38% full-height chat right.
    /// - Folded / Tall: stacked video + chat, condensing stage cleanly when keyboard opens.
    private var adaptiveWatch: some View {
        Group {
            if isChatOnly {
                chatOnlyStage
            } else if isFullscreen {
                fullscreenWatchStage
            } else if activeFoldAxis == .vertical {
                // Half-Closed Tabletop: video stage above the crease, chat + full-width composer + dedicated bottom
                // Liquid Glass watch control pill (Option A) strictly below the crease.
                DuoSplit(ratio: keyboardOpen ? 0.42 : 0.5, axes: .vertical) {
                    videoStage(compactControls: true, maxHeight: nil)
                } secondary: {
                    VStack(spacing: 0) {
                        chatPanel
                        fullWidthComposerDock
                        #if os(iOS)
                        if showsTabletopBottomDeck {
                            tabletopBottomControlDeck
                                .transition(.move(edge: .bottom).combined(with: .opacity))
                        }
                        #endif
                    }
                    .background(CobaltColor.bg)
                    .animation(reduceMotion ? nil : .snappy(duration: 0.22), value: showsTabletopBottomDeck)
                }
            } else if activeFoldAxis == .horizontal {
                // Book Crease: video + controls on the leading half, live chat on the trailing half, full-width composer docked below both.
                VStack(spacing: 0) {
                    DuoSplit(ratio: 0.5, axes: .horizontal) {
                        mediaPanel(condensed: isDualStream || (keyboardOpen && containerSize.height < 360))
                    } secondary: {
                        chatPanel
                    }
                    fullWidthComposerDock
                }
            } else {
                #if os(macOS)
                flatWatchLayout
                #else
                VStack(spacing: 0) {
                    flatWatchLayout
                    fullWidthComposerDock
                }
                #endif
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        #if os(iOS)
        .tabletopTV(eligible: !isChatOnly && !isDualStream && !onTV && !host.isAudioOnly
                     && !host.isPiPOwningViews && !host.isAirPlayingVideo && !host.hasPlaybackError && !host.isOffline) {
            TwitchPlayer(channel: login, showsDelay: false)
                .aspectRatio(16 / 9, contentMode: .fit)
                .onAppear { watchingTabletopTV = true }
                .onDisappear { watchingTabletopTV = false }
        } remote: {
            fullscreenBottomControlDeck
        }
        .environment(\.roomLightSource, host.activeMode == .lowLatency && host.channel == login ? .live(login) : .steady)
        .onChange(of: watchingTabletopTV) { syncVisibilityAndBarMode() }
        #endif
        .onGeometryChange(for: CGSize.self) { $0.size } action: { containerSize = $0 }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: keyboardOpen)
        .animation(reduceMotion ? nil : .snappy(duration: 0.24), value: typingTrayOpen)
        .animation(reduceMotion ? nil : .snappy(duration: 0.24), value: isFullscreen)
        .animation(reduceMotion ? nil : .snappy(duration: 0.22), value: isChatOnly)
        .task(id: store.clipState) { await clearClipStateSoon() }
    }

    // MARK: - Chat Only Stage (Zero Video Decoders, Full-Height Live Chat)

    /// Only header taps extend the timeout. Keep chat and its composer mounted as the header fades.
    private var chatOnlyStage: some View {
        let showsHeader = chatOnlyHeaderLastInteraction != nil || voiceOver || switchControl
        return VStack(spacing: 0) {
            if showsHeader {
                VStack(spacing: 0) {
                    chatOnlyHeaderBar
                    hairline(horizontal: true)
                }
                .contentShape(Rectangle())
                .simultaneousGesture(TapGesture().onEnded { chatOnlyHeaderLastInteraction = .now })
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("twitch.chatOnly.header")
                .transition(.opacity)
                .zIndex(1)
            }
            chatPanel
                .contentShape(Rectangle())
                // A simultaneous tap lets chat scroll and keeps its filter buttons and emotes tappable.
                .simultaneousGesture(SpatialTapGesture().onEnded { tap in
                    if tap.location.y <= max(Metrics.hit, 56) { chatOnlyHeaderLastInteraction = .now }
                }, isEnabled: !showsHeader)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("twitch.chatOnly.chat")
            fullWidthComposerDock
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(CobaltColor.bg)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.25), value: showsHeader)
        .onChange(of: sessionKey, initial: true) { chatOnlyHeaderLastInteraction = .now }
        .task(id: chatOnlyHeaderLastInteraction) {
            guard let lastTap = chatOnlyHeaderLastInteraction else { return }
            try? await Task.sleep(until: lastTap + .seconds(4), clock: .continuous)
            guard !Task.isCancelled, chatOnlyHeaderLastInteraction == lastTap else { return }
            chatOnlyHeaderLastInteraction = nil
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("twitch.chatOnly.stage")
    }

    private var chatOnlyHeaderBar: some View {
        let wideControls = !ownsGlassHUD && (containerSize.width == 0 || containerSize.width >= 540)
        return Group {
            if ownsGlassHUD {
                chatOnlyIdentity
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
            } else if wideControls {
                HStack(spacing: 12) {
                    chatOnlyIdentity
                    chatOnlyControls
                        .fixedSize(horizontal: true, vertical: false)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    chatOnlyIdentity
                        .padding(.horizontal, 14)
                    ScrollView(.horizontal, showsIndicators: false) {
                        chatOnlyControls
                            .padding(.horizontal, 14)
                    }
                    .frame(minWidth: 0, maxWidth: .infinity)
                }
                .padding(.vertical, 8)
            }
        }
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        .background(CobaltColor.bg)
    }

    private var chatOnlyIdentity: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                if isDualStream {
                    ForEach(TwitchStreamSlot.slots(forCount: channels.count)) { slot in
                        Circle()
                            .fill(Color(dualRGB: slot.darkRGB))
                            .frame(width: 6.5, height: 6.5)
                            .accessibilityHidden(true)
                    }
                } else if isLive {
                    Circle()
                        .fill(Color.red)
                        .frame(width: 7, height: 7)
                        .accessibilityHidden(true)
                }
                Text(title)
                    .font(Font.cobalt(14.5, .semibold, relativeTo: .headline))
                    .foregroundStyle(CobaltColor.text)
                    .lineLimit(1)

                HStack(spacing: 4) {
                    Image(systemName: Symbol.Twitch.chatOnly)
                        .font(.system(size: 10, weight: .semibold))
                    Text(Copy.Twitch.chatOnly)
                        .font(Font.cobalt(10.5, .semibold))
                }
                .foregroundStyle(TwitchChatPalette.twitch)
                .padding(.horizontal, 7)
                .padding(.vertical, 2.5)
                .background(TwitchChatPalette.twitch.opacity(0.14), in: Capsule())
                .overlay {
                    Capsule().strokeBorder(TwitchChatPalette.twitch.opacity(0.35), lineWidth: 0.75)
                }
                .fixedSize(horizontal: true, vertical: false)
            }

            if let subtitle {
                Text(subtitle)
                    .font(CobaltType.captionSmall)
                    .foregroundStyle(CobaltColor.caption)
                    .lineLimit(1)
            }
        }
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
    }

    private var chatOnlyControls: some View {
        HStack(spacing: 6) {
            Button(action: exitChatOnly) {
                Label(Copy.Twitch.watchVideo, systemImage: Symbol.Twitch.watchVideo)
            }
            .buttonStyle(.cobaltPrimary(fullWidth: false, compact: true))
            .help(Copy.Twitch.watchVideo)
            .accessibilityIdentifier("twitch.chatOnly.watchVideo")

            if canAddMoreStreams {
                Button { streamPickerMode = .add } label: {
                    Label(
                        isDualStream
                            ? Copy.Twitch.addStreamTitle(current: channels.count, max: PaneItem.maxSimultaneousStreams)
                            : Copy.Twitch.addChannel,
                        systemImage: Symbol.Twitch.addStream
                    )
                }
                .buttonStyle(.cobaltIcon(.small))
                .help(isDualStream ? Copy.Twitch.addStream : Copy.Twitch.addChannel)
                .accessibilityIdentifier("twitch.chatOnly.addChannel")
            }

            Button { choosingTV = true } label: {
                Label(
                    Copy.Twitch.putOnTV,
                    systemImage: tvHandoff.hasOnlineTV ? Symbol.Twitch.putOnTV : Symbol.Twitch.tv
                )
            }
            .buttonStyle(.cobaltIcon(.small, tint: tvHandoff.hasOnlineTV ? TwitchTVPalette.online : nil))
            .help(Copy.Twitch.putOnTV)
            .accessibilityIdentifier("twitch.chatOnly.tv")

            if !isDualStream {
                let fav = store.isFavorite(login)
                Button { toggleFavorite(login) } label: {
                    Label(
                        fav ? Copy.Twitch.unfavourite : Copy.Twitch.favourite,
                        systemImage: fav ? Symbol.Twitch.favouriteFilled : Symbol.Twitch.favourite
                    )
                }
                .buttonStyle(.cobaltIcon(.small, tint: fav ? .yellow : nil))
                .help(fav ? Copy.Twitch.unfavourite : Copy.Twitch.favourite)
                .accessibilityIdentifier("twitch.chatOnly.favourite")
            }

            Button(role: .destructive, action: stop) {
                Label(Copy.Twitch.stop, systemImage: "stop.fill")
            }
            .buttonStyle(.cobaltIcon(.small, tint: CobaltColor.errorText))
            .help(Copy.Twitch.stop)
            .accessibilityIdentifier("twitch.chatOnly.stop")
        }
    }

    // MARK: - Fullscreen Watch Stage (Optional Floating Liquid Glass Buttons)

    /// Full-bleed stream fullscreen stage for 1...4 streams with optional Clear Liquid Glass controls.
    /// Tapping the live video surface (or toggling `Hide / Show Buttons`) smoothly shows or hides all controls
    /// and remembers the preference across streams.
    private var fullscreenWatchStage: some View {
        let isSingleEmbed = !isDualStream && host.activeMode == .embed
        return ZStack {
            Color.black
                .ignoresSafeArea()

            videoStage(compactControls: true, maxHeight: nil, inFullscreen: true)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .ignoresSafeArea()

            if showsFullscreenButtons {
                VStack(spacing: 0) {
                    MediaEdgeVignette(edge: .top, height: 92, intensity: 0.50)
                    Spacer(minLength: 0)
                    MediaEdgeVignette(edge: .bottom, height: 112, intensity: 0.56)
                }
                .ignoresSafeArea()
                .allowsHitTesting(false)
                .transition(.opacity)

                VStack(spacing: 0) {
                    fullscreenTopBar
                    Spacer(minLength: 0)
                    if let toast = clipStore.toast {
                        clipSaveToast(toast)
                            .padding(.bottom, 8)
                    }
                    fullscreenBottomControlDeck
                }
                .transition(.opacity)
            } else {
                VStack(spacing: 0) {
                    HStack(spacing: 8) {
                        Spacer(minLength: 0)
                        if host.clipCapture.isRecording {
                            recordingLiveBadge
                                .allowsHitTesting(false)
                        }
                        if isSingleEmbed {
                            Button(action: toggleFullscreenButtons) {
                                Image(systemName: Symbol.Twitch.showButtons)
                                    .font(.system(size: 14, weight: .semibold))
                                    .foregroundStyle(.white)
                                    .frame(width: 38, height: 38)
                                    .mediaGlassCircle()
                                    .frame(width: Metrics.hit, height: Metrics.hit)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .opacity(0.45)
                            .accessibilityLabel(Copy.Twitch.showButtons)
                            .accessibilityIdentifier("twitch.fullscreen.revealEmbedButtons")
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.top, 10)

                    Spacer(minLength: 0)

                    if let toast = clipStore.toast {
                        clipSaveToast(toast)
                            .padding(.bottom, 12)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        #if os(iOS)
        .background {
            Button("") { exitFullscreen() }
                .keyboardShortcut(.escape, modifiers: [])
                .opacity(0)
                .frame(width: 0, height: 0)
                .accessibilityHidden(true)
        }
        #endif
        .animation(reduceMotion ? nil : .snappy(duration: 0.22), value: showsFullscreenButtons)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("twitch.fullscreen.stage")
    }

    private var fullscreenTopBar: some View {
        MediaGlassGroup(spacing: 8) {
            HStack(spacing: 8) {
                Button(action: exitFullscreen) {
                    Image(systemName: Symbol.Twitch.fullscreenExit)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 38, height: 38)
                        .mediaGlassCircle()
                        .frame(width: Metrics.hit, height: Metrics.hit)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(Copy.Twitch.fullscreenExit)
                .accessibilityLabel(Copy.Twitch.fullscreenExit)
                .accessibilityIdentifier("twitch.fullscreen.exit")

                if isDualStream, secondaryLogin != nil {
                    ViewThatFits(in: .horizontal) {
                        if !isMultiStream { fullscreenDualFocusCapsule }
                        // Keep a focus action available beside Mixer even on the narrow front display.
                        Button(Copy.Twitch.swapFocus, systemImage: isMultiStream ? Symbol.Twitch.cycleFocus : Symbol.Twitch.swapFocus) {
                            host.cycleSpotlight(forward: true)
                        }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.glass)
                        .buttonBorderShape(.circle)
                        .frame(minWidth: Metrics.hit, minHeight: Metrics.hit)
                        .accessibilityIdentifier("twitch.fullscreen.cycle")
                    }
                    TwitchAudioMixerButton(displayNames: streamDisplayNames)
                        .fixedSize()
                        .background(.thinMaterial, in: Capsule())
                } else {
                    HStack(spacing: 6) {
                        if isLive {
                            Circle()
                                .fill(Color.red)
                                .frame(width: 7, height: 7)
                                .shadow(color: .red.opacity(0.75), radius: 3)
                        }
                        Text(title)
                            .font(Font.cobalt(13, .semibold, relativeTo: .subheadline))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                        if holdsChannel, let stream = store.stream {
                            Text("·")
                                .font(Font.cobalt(11, .medium))
                                .foregroundStyle(.white.opacity(0.55))
                            Text(Copy.Twitch.viewers(stream.viewers))
                                .font(Font.cobalt(11.5, .semibold, relativeTo: .caption).monospacedDigit())
                                .foregroundStyle(.white.opacity(0.88))
                                .lineLimit(1)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .mediaGlassCapsule(interactive: false)
                }

                Spacer(minLength: 4)

                if host.clipCapture.isRecording {
                    recordingLiveBadge
                        .allowsHitTesting(false)
                }

                if !isDualStream {
                    TwitchModeMenu(host: host) {}
                    TwitchDelayBadge(host: host) {}
                }

                Button(action: toggleFullscreenButtons) {
                    Image(systemName: Symbol.Twitch.hideButtons)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 38, height: 38)
                        .mediaGlassCircle()
                        .frame(width: Metrics.hit, height: Metrics.hit)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(Copy.Twitch.hideButtons)
                .accessibilityLabel(Copy.Twitch.hideButtons)
                .accessibilityIdentifier("twitch.fullscreen.toggleButtons")
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 8)
    }

    private var fullscreenDualFocusCapsule: some View {
        HStack(spacing: 4) {
            fullscreenDualFocusChip(
                slot: .primary,
                name: primaryDisplayName,
                accent: Color(dualRGB: TwitchChannelAccent.primaryDarkRGB),
                accessibilityID: "twitch.fullscreen.focusPrimary"
            )
            fullscreenDualFocusChip(
                slot: .secondary,
                name: secondaryDisplayName,
                accent: Color(dualRGB: TwitchChannelAccent.secondaryDarkRGB),
                accessibilityID: "twitch.fullscreen.focusSecondary"
            )
        }
        .padding(3)
        .fixedSize(horizontal: true, vertical: false)
        .mediaGlassCapsule(interactive: true)
    }

    private func fullscreenDualFocusChip(
        slot: TwitchDualSlot,
        name: String,
        accent: Color,
        accessibilityID: String
    ) -> some View {
        let isFocused = host.dualMixer.focusedSlot == slot
        let isLouder = host.dualMixer.louderSlot == slot && !host.isMuted
        return Button {
            withAnimation(reduceMotion ? nil : .snappy(duration: 0.24)) {
                host.setDualFocus(slot)
            }
        } label: {
            HStack(spacing: 5) {
                Circle()
                    .fill(accent)
                    .frame(width: 7, height: 7)
                Text(name)
                    .font(Font.cobalt(12.5, isFocused ? .semibold : .medium, relativeTo: .caption))
                    .foregroundStyle(isFocused ? .white : .white.opacity(0.72))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: 96)
                if isLouder {
                    Image(systemName: Symbol.Twitch.unmuted)
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(accent)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background {
                if isFocused {
                    Capsule()
                        .fill(accent.opacity(0.24))
                        .overlay {
                            Capsule()
                                .strokeBorder(accent.opacity(0.55), lineWidth: 0.75)
                        }
                }
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(isFocused ? "\(name), \(Copy.Twitch.watchingNow)" : "\(name), \(Copy.Twitch.tapToFocus)")
        .accessibilityIdentifier(accessibilityID)
    }

    private var fullscreenBottomControlDeck: some View {
        MediaGlassGroup(spacing: 8) {
            HStack(spacing: 2) {
                if isDualStream {
                    fullscreenDeckIconButton(
                        title: Copy.Twitch.swapFocus,
                        systemImage: isMultiStream ? Symbol.Twitch.cycleFocus : Symbol.Twitch.swapFocus,
                        accessibilityID: "twitch.fullscreen.swapFocus"
                    ) {
                        withAnimation(reduceMotion ? nil : .snappy(duration: 0.24)) {
                            if isMultiStream {
                                host.cycleSpotlight(forward: true)
                            } else {
                                host.swapDualFocus()
                            }
                        }
                    }

                    let nextIsSplit = isMultiStream ? (host.multiStageMode == .spotlight) : (host.dualStageMode == .focusInset)
                    fullscreenDeckIconButton(
                        title: isMultiStream
                            ? (host.multiStageMode == .spotlight ? Copy.Twitch.gridLayout : Copy.Twitch.spotlightLayout)
                            : (nextIsSplit ? Copy.Twitch.dualSplit5050 : Copy.Twitch.dualFocusInset),
                        systemImage: nextIsSplit ? Symbol.Twitch.splitLayoutHorizontal : Symbol.Twitch.focusLayout,
                        accessibilityID: "twitch.fullscreen.layout"
                    ) {
                        withAnimation(reduceMotion ? nil : .snappy(duration: 0.24)) {
                            if isMultiStream {
                                host.toggleMultiStageMode()
                            } else {
                                host.toggleDualStageMode()
                            }
                        }
                    }
                } else {
                    if host.canCaptureLocally {
                        let clipDisabled = host.clipCapture.bufferedSeconds < 1 || host.clipCapture.isSaving
                        fullscreenDeckIconButton(
                            title: Copy.Twitch.clipLast(clipStore.selectedClipDuration),
                            systemImage: Symbol.Twitch.clip,
                            disabled: clipDisabled,
                            accessibilityID: "twitch.fullscreen.localClip"
                        ) {
                            saveLocalClip()
                        }

                        fullscreenDeckRecordButton
                    } else if store.canClip {
                        fullscreenDeckIconButton(
                            title: Copy.Twitch.clip,
                            systemImage: Symbol.Twitch.clip,
                            disabled: offline || store.clipState == .making,
                            accessibilityID: "twitch.fullscreen.clip"
                        ) {
                            makeClip()
                        }
                    }
                }

                fullscreenDeckIconButton(
                    title: host.isMuted ? Copy.Twitch.unmute : Copy.Twitch.mute,
                    systemImage: host.isMuted ? Symbol.Twitch.muted : Symbol.Twitch.unmuted,
                    accessibilityID: "twitch.fullscreen.mute"
                ) {
                    host.toggleMute()
                }

                fullscreenDeckIconButton(
                    title: showsPauseGlyph ? Copy.Twitch.pause : Copy.Twitch.play,
                    systemImage: showsPauseGlyph ? "pause.fill" : "play.fill",
                    accessibilityID: "twitch.fullscreen.playpause"
                ) {
                    host.setPaused(showsPauseGlyph)
                }

                if host.canTogglePiP {
                    fullscreenDeckIconButton(
                        title: host.isPiPActive
                            ? Copy.Twitch.pipExit
                            : (isMultiStream ? Copy.Twitch.spotlightPiP : (isDualStream ? Copy.Twitch.dualPiP : Copy.Twitch.pipEnter)),
                        systemImage: host.isPiPActive ? Symbol.Twitch.pipExit : Symbol.Twitch.pipEnter,
                        accessibilityID: "twitch.fullscreen.pip"
                    ) {
                        host.togglePiP()
                    }
                }

                if canAddMoreStreams {
                    fullscreenDeckIconButton(
                        title: isDualStream
                            ? Copy.Twitch.addStreamTitle(current: channels.count, max: PaneItem.maxSimultaneousStreams)
                            : Copy.Twitch.addSecondStream,
                        systemImage: Symbol.Twitch.addStream,
                        accessibilityID: "twitch.fullscreen.addStream"
                    ) {
                        streamPickerMode = .add
                    }
                }

                Menu {
                    watchOverflowMenuContent(includeDrafts: true)
                } label: {
                    ZStack(alignment: .topTrailing) {
                        Image(systemName: "ellipsis")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(.white)
                        if clipStore.unreadCount > 0 {
                            Circle()
                                .fill(TwitchClipPalette.chatPurple)
                                .frame(width: 7, height: 7)
                                .offset(x: 5, y: -4)
                        }
                    }
                    .frame(minWidth: Metrics.hit, minHeight: Metrics.hit)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Copy.Media.more)
                .accessibilityIdentifier("twitch.fullscreen.more")
            }
            .padding(.horizontal, 6)
            .mediaGlassCapsule(interactive: true)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 12)
        .padding(.bottom, 10)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("twitch.fullscreen.deck")
    }

    private func fullscreenDeckIconButton(
        title: String,
        systemImage: String,
        tint: Color? = nil,
        disabled: Bool = false,
        accessibilityID: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(disabled ? Color.white.opacity(0.35) : (tint ?? Color.white))
                .frame(minWidth: Metrics.hit, minHeight: Metrics.hit)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .help(title)
        .accessibilityLabel(title)
        .accessibilityIdentifier(accessibilityID)
    }

    private var fullscreenDeckRecordButton: some View {
        let isRecording = host.clipCapture.isRecording
        let disabled = !host.canCaptureLocally || host.clipCapture.isSaving
        return Button(action: toggleLocalRecording) {
            HStack(spacing: 5) {
                Image(systemName: isRecording ? Symbol.Twitch.recordStop : Symbol.Twitch.record)
                    .font(.system(size: 16, weight: .semibold))
                if isRecording {
                    Text(TwitchClipDraftsSheet.clock(host.clipCapture.recordingSeconds))
                        .font(.system(size: 12, weight: .bold, design: .monospaced))
                        .monospacedDigit()
                        .lineLimit(1)
                }
            }
            .foregroundStyle(
                disabled
                    ? Color.white.opacity(0.35)
                    : (isRecording ? TwitchClipPalette.recRed : Color.white)
            )
            .padding(.horizontal, isRecording ? 10 : 0)
            .frame(minWidth: Metrics.hit, minHeight: Metrics.hit)
            .background {
                if isRecording {
                    Capsule()
                        .fill(TwitchClipPalette.recRed.opacity(0.22))
                        .overlay {
                            Capsule()
                                .strokeBorder(TwitchClipPalette.recRed.opacity(0.6), lineWidth: 0.75)
                        }
                        .padding(.vertical, 6)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .help(isRecording ? Copy.Twitch.stopRecording : Copy.Twitch.recordPlusChat)
        .accessibilityLabel(isRecording ? Copy.Twitch.stopRecording : Copy.Twitch.recordPlusChat)
        .accessibilityIdentifier("twitch.fullscreen.record")
    }

    @ViewBuilder
    private var flatWatchLayout: some View {
        let baseLayout = TwitchWatchLayout.resolve(
            isWideShape: shape == .wide,
            size: containerSize,
            keyboardOpen: typingTrayOpen
        )
        let isSideBySide: Bool = {
            if case .sideBySide = baseLayout { return true }
            return false
        }()
        #if os(iOS)
        let chatWidth = !pane.sitsBesideTab
            ? TwitchWatchLayout.singleFocusChatWidth(for: containerSize.width)
            : TwitchWatchLayout.chatWidth(for: containerSize.width)
        #endif
        let condensed = isSideBySide
            ? (isDualStream || ownsGlassHUD || (typingTrayOpen && containerSize.height < 360))
            : (isDualStream || ownsGlassHUD || TwitchWatchLayout.compactOverlayStreamBar(
                isStacked: true,
                isTabletop: false,
                keyboardOpen: typingTrayOpen
            ))
        let maxH = isSideBySide ? nil : stackedStageMaxHeight
        let layout = isSideBySide
            ? AnyLayout(HStackLayout(spacing: 0))
            : AnyLayout(VStackLayout(spacing: 0))

        // Keeping a single structural tree under `AnyLayout` preserves `TwitchDualStage`, `TwitchPlayer`,
        // and `chatPanel` identity across portrait/landscape rotations and wide-portrait keyboard open/close
        // transitions with zero black flash or chat teardown.
        layout {
            VStack(spacing: 0) {
                videoStage(compactControls: condensed, maxHeight: maxH)
                #if os(macOS)
                macTransport
                if isSideBySide {
                    MacTwitchStreamStrip(channels: channels, store: store) { streamPickerMode = .add }
                }
                #else
                if !condensed {
                    if isSideBySide {
                        hairline(horizontal: true)
                    }
                    streamBar
                }
                #endif
            }
            .frame(minWidth: 0, maxWidth: .infinity, maxHeight: isSideBySide ? .infinity : nil)
            .clipped()

            #if os(macOS)
            MacTwitchChatColumn(sideBySide: isSideBySide, availableWidth: containerSize.width, hidden: hidesMacChat) {
                if isSideBySide {
                    HStack {
                        Text(Copy.Twitch.liveChat).font(.headline)
                        Spacer()
                        Button(Copy.Twitch.hideChat, systemImage: "sidebar.right") { macChatHidden = true }
                            .labelStyle(.iconOnly)
                            .buttonStyle(.borderless)
                            .help(Copy.Twitch.hideChat)
                    }
                    .padding(.horizontal, 12)
                    .frame(height: 40)
                    Divider()
                }
                chatPanel
                fullWidthComposerDock
            }
            #else
            hairline(horizontal: !isSideBySide)

            chatPanel
                .frame(width: isSideBySide ? chatWidth : nil)
                .frame(minWidth: 0, maxWidth: isSideBySide ? chatWidth : .infinity, maxHeight: .infinity)
                .clipped()
            #endif
        }
        .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
        .animation(reduceMotion ? nil : .snappy(duration: 0.24), value: isSideBySide)
    }

    /// Stage height cap in stacked portrait: gives 50/50 dual-stream and 3–4 stream Spotlight/Grid enough room when
    /// keyboard is closed, while preserving the Keyboard-Open Guarantee (chat + composer always visible).
    private var stackedStageMaxHeight: CGFloat? {
        if isMultiStream && !typingTrayOpen && containerSize.height > 0 {
            return max(260, min(containerSize.height * 0.50, 460))
        }
        if isDualStream && !typingTrayOpen && host.dualStageMode == .split5050 && containerSize.height > 0 {
            return max(260, min(containerSize.height * 0.52, 460))
        }
        return TwitchWatchLayout.stackedVideoMaxHeight(for: containerSize, keyboardOpen: typingTrayOpen)
    }

    /// Media half for wide side-by-side and book-crease layouts: full-area video stage with optional docked stream bar.
    private func mediaPanel(condensed: Bool) -> some View {
        let hideBar = condensed || ownsGlassHUD
        return VStack(spacing: 0) {
            videoStage(compactControls: hideBar, maxHeight: nil)
            if !hideBar {
                hairline(horizontal: true)
                streamBar
            }
        }
        .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
    }

    private var streamBar: some View {
        TwitchStreamBar(
            host: host,
            title: title, subtitle: subtitle, isLive: isLive,
            clipNote: host.clipCaptureError ?? clipText,
            clipFailed: host.clipCaptureError != nil || store.clipState == .failed,
            isPlaying: host.isPlaying,
            canCaptureLocally: host.canCaptureLocally,
            capture: host.clipCapture,
            selectedClipDuration: clipStore.selectedClipDuration,
            unreadDrafts: clipStore.unreadCount,
            totalDrafts: clipStore.drafts.count,
            canClip: store.canClip, clipState: store.clipState, offline: offline,
            onTV: onTV,
            appleTVOnline: tvHandoff.hasOnlineTV,
            isFavorite: store.isFavorite(login),
            onToggleFavorite: { toggleFavorite(login) },
            onPlayPause: { host.setPaused(host.isPlaying) },
            onAddSecondStream: { streamPickerMode = .add },
            onSaveLocalClip: saveLocalClip,
            onToggleClipDuration: {
                clipStore.selectedClipDuration = clipStore.selectedClipDuration == 30 ? 60 : 30
            },
            onToggleRecord: toggleLocalRecording,
            onOpenDrafts: { showingDrafts = true },
            onClip: makeClip,
            onTVTap: { choosingTV = true },
            onChatOnly: enterChatOnly,
            onFullscreen: enterFullscreen,
            onStop: stop)
    }

    private func saveLocalClip() {
        Task {
            await host.saveInstantClip(seconds: clipStore.selectedClipDuration, model: model)
        }
    }

    private func toggleLocalRecording() {
        Task {
            await host.toggleClipRecording(model: model)
        }
    }

    /// Video / TV stage (single-stream `TwitchPlayer` or multi-stream `TwitchDualStage`).
    @ViewBuilder
    private func videoStage(compactControls: Bool, maxHeight: CGFloat?, inFullscreen: Bool = false) -> some View {
        if isDualStream {
            let stageHasVerticalCrease = activeFoldAxis == nil
                && (reservedRegions.activeDivision.map { $0.height > $0.width } ?? false)
            TwitchDualStage(
                channels: channels,
                displayNames: streamDisplayNames,
                showsTopChrome: false,
                compactChrome: compactControls,
                hasVerticalCrease: stageHasVerticalCrease,
                suppressOverlayHUD: inFullscreen,
                onSurfaceTap: inFullscreen ? { toggleFullscreenButtons() } : nil,
                onMinimize: { pane.close() },
                onStop: stop,
                onAddStream: { streamPickerMode = .add },
                onSwitchSecondStream: { streamPickerMode = .replaceSecond },
                onRemoveStream: removeStream,
                onKeepOnly: keepOnly,
                onOpenOnTwitch: openChannelOnTwitch,
                onChatOnly: enterChatOnly
            )
            .frame(maxWidth: .infinity)
            .frame(maxHeight: maxHeight ?? .infinity)
        } else {
            let showFloatingButtons = !Platform.isMac && !inFullscreen && compactControls && !ownsGlassHUD
            ZStack {
                if onTV {
                    CobaltColor.bg
                    playerOrTV(compact: maxHeight != nil || compactControls, inFullscreen: inFullscreen)
                } else {
                    Color.black
                    player(inFullscreen: inFullscreen)
                }

                if !inFullscreen {
                    if ownsGlassHUD && !Platform.isMac {
                        VStack(spacing: 0) {
                            MediaEdgeVignette(edge: .top, height: compactControls ? 54 : 70, intensity: 0.36)
                            Spacer(minLength: 0)
                            if showFloatingButtons {
                                MediaEdgeVignette(edge: .bottom, height: 64, intensity: 0.48)
                            }
                        }
                        .allowsHitTesting(false)

                        VStack(spacing: 0) {
                            singleStreamChannelPill(compact: compactControls)
                            Spacer(minLength: 0)
                            if let toast = clipStore.toast {
                                clipSaveToast(toast)
                                    .padding(.bottom, compactControls ? 4 : 10)
                            }
                            if showFloatingButtons {
                                floatingCompactControls
                            }
                        }
                    } else {
                        VStack(spacing: 0) {
                            if host.clipCapture.isRecording {
                                HStack {
                                    Spacer()
                                    recordingLiveBadge
                                }
                                .padding(.horizontal, 12)
                                .padding(.top, 8)
                            }
                            Spacer(minLength: 0)
                            if let toast = clipStore.toast {
                                clipSaveToast(toast)
                                    .padding(.bottom, compactControls ? 4 : 10)
                            }
                            if showFloatingButtons {
                                floatingCompactControls
                            }
                        }
                    }
                }

                // Subtle 60s rolling buffer indicator along the bottom edge of the stream video
                if (!inFullscreen || showsFullscreenButtons) && host.canCaptureLocally && (host.clipCapture.bufferedSeconds > 0 || host.clipCapture.isRecording) {
                    VStack {
                        Spacer(minLength: 0)
                        rollingBufferStrip
                    }
                    .allowsHitTesting(false)
                }
            }
            .frame(maxWidth: .infinity)
            .frame(maxHeight: maxHeight ?? .infinity)
            .clipped()
        }
    }

    private var recordingLiveBadge: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(TwitchClipPalette.recRed)
                .frame(width: 7, height: 7)
            Text("\(Copy.Twitch.recordingPill.uppercased()) \(TwitchClipDraftsSheet.clock(host.clipCapture.recordingSeconds))")
                .font(.system(size: 11, weight: .bold, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(.white)
                .lineLimit(1)
            if host.clipCapture.recordingChatCount > 0 {
                Text("· \(host.clipCapture.recordingChatCount) \(Copy.Twitch.chat)")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.white.opacity(0.85))
                    .lineLimit(1)
            }
        }
        .fixedSize(horizontal: true, vertical: false)
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .mediaGlassCapsule(interactive: false, tint: TwitchClipPalette.recRed.opacity(0.35))
    }

    private var rollingBufferStrip: some View {
        GeometryReader { geo in
            let maxS = max(1, host.clipCapture.maxBufferSeconds)
            let frac = host.clipCapture.isRecording
                ? 1.0
                : min(1.0, max(0, host.clipCapture.bufferedSeconds / maxS))
            ZStack(alignment: .leading) {
                Rectangle().fill(.white.opacity(0.10))
                Rectangle()
                    .fill(host.clipCapture.isRecording ? TwitchClipPalette.recRed : TwitchClipPalette.chatPurple.opacity(0.85))
                    .frame(width: geo.size.width * CGFloat(frac))
            }
        }
        .frame(height: 2.5)
    }

    private func clipSaveToast(_ toast: TwitchClipToast) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(CobaltColor.success)

            VStack(alignment: .leading, spacing: 1) {
                Text(Copy.Twitch.savedDraftToast(Int(toast.duration.rounded()), chatCount: toast.chatLineCount))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                if toast.wasPartialBuffer, let req = toast.requestedSeconds {
                    Text(Copy.Twitch.partialBufferNote(Int(toast.duration.rounded()), requested: Int(req.rounded())))
                        .font(.system(size: 10.5))
                        .foregroundStyle(.orange)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 4)

            Button {
                let id = toast.draftID
                clipStore.dismissToast()
                editingDraftID = id
            } label: {
                Text(Copy.Twitch.editNow)
                    .font(.system(size: 11.5, weight: .bold))
                    .foregroundStyle(.black)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(.white, in: Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("twitch.clip.toast.editNow")

            Button {
                clipStore.dismissToast()
            } label: {
                Image(systemName: Symbol.Twitch.close)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.75))
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .mediaGlassCapsule(interactive: true)
        .padding(.horizontal, 12)
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }

    /// Clear Liquid Glass channel identity pill anchored top-leading so it stays crisp over video without colliding
    /// with `TwitchPlayer`'s top-trailing latency/mode pills.
    private func singleStreamChannelPill(compact: Bool) -> some View {
        HStack(spacing: 0) {
            HStack(spacing: 6) {
                if isLive {
                    Circle()
                        .fill(Color.red)
                        .frame(width: 7, height: 7)
                        .shadow(color: .red.opacity(0.75), radius: 3)
                }
                Text(title)
                    .font(Font.cobalt(12.5, .semibold, relativeTo: .subheadline))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                if holdsChannel, let stream = store.stream {
                    Text("·")
                        .font(Font.cobalt(11, .medium))
                        .foregroundStyle(.white.opacity(0.55))
                    Text(Copy.Twitch.viewers(stream.viewers))
                        .font(Font.cobalt(11.5, .semibold, relativeTo: .caption).monospacedDigit())
                        .foregroundStyle(.white.opacity(0.88))
                        .lineLimit(1)
                    if !compact, !stream.game.isEmpty {
                        Text("·")
                            .font(Font.cobalt(11, .medium))
                            .foregroundStyle(.white.opacity(0.55))
                        Text(stream.game)
                            .font(Font.cobalt(11.5, .regular, relativeTo: .caption))
                            .foregroundStyle(.white.opacity(0.78))
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                } else if !compact, let subtitle {
                    Text(subtitle)
                        .font(Font.cobalt(11.5, .regular, relativeTo: .caption))
                        .foregroundStyle(.white.opacity(0.76))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            .padding(.horizontal, 11)
            .padding(.vertical, compact ? 5 : 6)
            .mediaGlassCapsule(interactive: false)
            if host.clipCapture.isRecording {
                recordingLiveBadge
                    .padding(.leading, 6)
            }
            Spacer(minLength: compact ? 64 : 84)
        }
        .padding(.horizontal, 10)
        .padding(.top, compact ? 6 : 8)
        .allowsHitTesting(false)
    }

    /// Compact Clear Liquid Glass playback controls overlaid on single-stream video in Tabletop or Keyboard-Open postures
    /// so no separate stream bar competes for vertical height with chat & keyboard.
    private var floatingCompactControls: some View {
        let floatingNote = host.clipCaptureError ?? clipText
        let floatingFailed = host.clipCaptureError != nil || store.clipState == .failed
        return MediaGlassGroup(spacing: 6) {
            HStack(spacing: 6) {
                if let floatingNote {
                    Text(floatingNote)
                        .font(CobaltType.captionSmall)
                        .lineLimit(1)
                        .foregroundStyle(floatingFailed ? CobaltColor.errorText : CobaltColor.success)
                        .padding(.horizontal, 10)
                        .frame(minHeight: 32)
                        .mediaGlassCapsule(interactive: false)
                }

                Spacer(minLength: 4)

                HStack(spacing: 2) {
                    Button { host.setPaused(host.isPlaying) } label: {
                        Image(systemName: host.isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: Metrics.hit, height: Metrics.hit)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(host.isPlaying ? Copy.Twitch.pause : Copy.Twitch.play)
                    .accessibilityIdentifier("twitch.playpause")

                    if host.canCaptureLocally {
                        Button(action: saveLocalClip) {
                            Image(systemName: Symbol.Twitch.clip)
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle((host.clipCapture.bufferedSeconds < 1 || host.clipCapture.isSaving) ? .white.opacity(0.42) : .white)
                                .frame(width: Metrics.hit, height: Metrics.hit)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(host.clipCapture.bufferedSeconds < 1 || host.clipCapture.isSaving)
                        .accessibilityLabel(Copy.Twitch.clipLast(clipStore.selectedClipDuration))
                        .accessibilityIdentifier("twitch.localClip")

                        Button(action: toggleLocalRecording) {
                            Image(systemName: host.clipCapture.isRecording ? Symbol.Twitch.recordStop : Symbol.Twitch.record)
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(host.clipCapture.isRecording ? TwitchClipPalette.recRed : .white)
                                .frame(width: Metrics.hit, height: Metrics.hit)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(host.clipCapture.isSaving)
                        .accessibilityLabel(host.clipCapture.isRecording ? Copy.Twitch.stopRecording : Copy.Twitch.recordPlusChat)
                        .accessibilityIdentifier("twitch.record")
                    }

                    Button { showingDrafts = true } label: {
                        ZStack(alignment: .topTrailing) {
                            Image(systemName: Symbol.Twitch.drafts)
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(.white)
                            if clipStore.unreadCount > 0 {
                                Circle()
                                    .fill(TwitchClipPalette.chatPurple)
                                    .frame(width: 7, height: 7)
                                    .offset(x: 4, y: -3)
                            }
                        }
                        .frame(width: Metrics.hit, height: Metrics.hit)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Copy.Twitch.drafts)
                    .accessibilityIdentifier("twitch.drafts")

                    Button { streamPickerMode = .add } label: {
                        Image(systemName: Symbol.Twitch.addStream)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: Metrics.hit, height: Metrics.hit)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Copy.Twitch.addSecondStream)
                    .accessibilityIdentifier("twitch.addSecondStream")

                    TwitchFloatingJumpToLiveButton(host: host)

                    Button { choosingTV = true } label: {
                        ZStack(alignment: .topTrailing) {
                            Image(systemName: tvHandoff.hasOnlineTV ? Symbol.Twitch.putOnTV : Symbol.Twitch.tv)
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(onTV ? TwitchTVPalette.tv : .white)
                                .frame(width: Metrics.hit, height: Metrics.hit)
                            if tvHandoff.hasOnlineTV {
                                Circle()
                                    .fill(TwitchTVPalette.online)
                                    .frame(width: 7, height: 7)
                                    .offset(x: -9, y: 9)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Copy.Twitch.putOnTV)
                    .accessibilityIdentifier("twitch.tv")

                    Button(action: enterChatOnly) {
                        Image(systemName: Symbol.Twitch.chatOnly)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: Metrics.hit, height: Metrics.hit)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Copy.Twitch.chatOnly)
                    .accessibilityIdentifier("twitch.compact.chatOnly")

                    Button(action: enterFullscreen) {
                        Image(systemName: Symbol.Twitch.fullscreenEnter)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: Metrics.hit, height: Metrics.hit)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Copy.Twitch.fullscreenEnter)
                    .accessibilityIdentifier("twitch.compact.fullscreen")
                }
                .padding(.horizontal, 4)
                .mediaGlassCapsule(interactive: false)
            }
        }
        .padding(.horizontal, 10)
        .padding(.bottom, 6)
    }

    private var chatPanel: some View {
        TwitchChatPane(
            model: model,
            delay: isDualStream ? 0 : chatDelay,
            showsLabel: false,
            combined: isDualStream ? store.combinedChat : nil,
            includesComposer: false,
            filterTrailingClearance: 0,
            onAddEmote: presentAddEmote,
            onTapEmote: { base, over in
                inspectedEmote = TwitchInspectedEmote(base: base, over: over)
            }
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var fullWidthComposerDock: some View {
        TwitchChatComposerDock(
            model: model,
            combined: isDualStream ? store.combinedChat : nil,
            pendingInsert: pendingComposerEmote,
            onAddEmote: presentAddEmote,
            onEmotePickerChange: { emotePickerOpen = $0 }
        )
        .frame(maxWidth: .infinity)
    }

    private func presentAddEmote(_ emote: ChatEmote) {
        guard let hit = emote.asHit else { return }
        SevenTvEmoteHits.remember(hit)
        addingEmoteToSet = model.sevenTv.addToSetPicker(emote: hit)
    }

    /// Minimized running bar over the tabs: live mini-player thumb, channel title/subtitle, focus swap/cycle, play/pause, and explicit stop/dismiss.
    private var bar: some View {
        HStack(spacing: 10) {
            ZStack { barThumb }
                .frame(width: Platform.isMac && !isChatOnly ? 72 : 40, height: 40)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(.white.opacity(0.14), lineWidth: 0.5)
                }
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 5) {
                    if isDualStream {
                        ForEach(TwitchStreamSlot.slots(forCount: channels.count)) { slot in
                            Circle()
                                .fill(Color(dualRGB: slot.darkRGB))
                                .frame(width: 6, height: 6)
                                .accessibilityHidden(true)
                        }
                    } else if isLive {
                        Circle()
                            .fill(Color.red)
                            .frame(width: 6, height: 6)
                            .accessibilityHidden(true)
                    }
                    Text(title)
                        .font(CobaltType.bodySemibold)
                        .foregroundStyle(CobaltColor.text)
                        .lineLimit(1)
                }
                if let barSubtitle {
                    Text(barSubtitle)
                        .font(CobaltType.captionSmall)
                        .foregroundStyle(CobaltColor.caption)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 0)
            HStack(spacing: 6) {
                if isChatOnly {
                    Button {
                        exitChatOnly()
                        pane.open(item)
                    } label: {
                        Image(systemName: Symbol.Twitch.watchVideo)
                            .font(.system(size: 13.5, weight: .semibold))
                            .frame(minWidth: 22, minHeight: 22)
                    }
                    .buttonStyle(.glass)
                    .buttonBorderShape(.circle)
                    #if os(iOS)
                    .controlSize(.regular)
                    #endif
                    .accessibilityLabel(Copy.Twitch.watchVideo)
                    .accessibilityIdentifier("twitch.bar.watchVideo")
                } else {
                    #if os(macOS)
                    if isDualStream {
                        TwitchAudioMixerButton(displayNames: streamDisplayNames, compact: true)
                    }
                    macPiPButton
                    #endif
                    if isDualStream {
                        Button {
                            if isMultiStream {
                                host.cycleSpotlight(forward: true)
                            } else {
                                host.swapDualFocus()
                            }
                        } label: {
                            Image(systemName: isMultiStream ? Symbol.Twitch.cycleFocus : Symbol.Twitch.swapFocus)
                                .font(.system(size: 13, weight: .semibold))
                                .frame(minWidth: 22, minHeight: 22)
                        }
                        .buttonStyle(.glass)
                        .buttonBorderShape(.circle)
                        #if os(iOS)
                        .controlSize(.regular)
                        #endif
                        .accessibilityLabel(Copy.Twitch.swapFocus)
                        .accessibilityIdentifier("twitch.bar.swapFocus")
                    }

                    Button { host.setPaused(showsPauseGlyph) } label: {
                        Image(systemName: showsPauseGlyph ? "pause.fill" : "play.fill")
                            .font(.system(size: 14, weight: .semibold))
                            .frame(minWidth: 22, minHeight: 22)
                    }
                    .buttonStyle(.glass)
                    .buttonBorderShape(.circle)
                    #if os(iOS)
                    .controlSize(.regular)
                    #endif
                    .accessibilityLabel(showsPauseGlyph ? Copy.Twitch.pause : Copy.Twitch.play)
                }

                Button(role: .destructive, action: stop) {
                    Image(systemName: Symbol.close)
                        .font(.system(size: 13, weight: .semibold))
                        .frame(minWidth: 22, minHeight: 22)
                }
                .buttonStyle(.glass)
                .buttonBorderShape(.circle)
                #if os(iOS)
                .controlSize(.regular)
                #endif
                .accessibilityLabel(Copy.Twitch.stop)
                .accessibilityIdentifier("twitch.bar.stop")
            }
        }
        .padding(.horizontal, 12)
        .frame(minHeight: 50)
    }

    private func hairline(horizontal: Bool) -> some View {
        Rectangle()
            .fill(CobaltColor.hairline)
            .frame(width: horizontal ? nil : 0.5, height: horizontal ? 0.5 : nil)
            .accessibilityHidden(true)
    }

    // MARK: words & actions

    private var title: String {
        if channels.count >= 3 {
            let first = store.displayName(for: channels[0])
            let second = store.displayName(for: channels[1])
            return "\(first) · \(second) \(Copy.Twitch.plusMore(channels.count - 2))"
        }
        if channels.count == 2 {
            return "\(store.displayName(for: channels[0])) · \(store.displayName(for: channels[1]))"
        }
        return (holdsChannel ? store.channelInfo?.displayName : nil) ?? login
    }

    private var subtitle: String? {
        guard holdsChannel else { return nil }
        if isDualStream {
            let focused = host.focusedChannel ?? login
            let focusedName = store.displayName(for: focused)
            if let s = store.streamInfo(for: focused) {
                return [focusedName, Copy.Twitch.watching(s.viewers), s.game].filter { !$0.isEmpty }.joined(separator: " · ")
            }
            return focusedName
        }
        if let s = store.stream {
            return [Copy.Twitch.watching(s.viewers), s.game].filter { !$0.isEmpty }.joined(separator: " · ")
        }
        return store.channelInfo != nil ? Copy.Twitch.offline : nil
    }

    private var barSubtitle: String? {
        if isChatOnly {
            if let subtitle {
                return "\(Copy.Twitch.chatOnly) · \(subtitle)"
            }
            return isDualStream ? Copy.Twitch.chatOnlyChannels(channels.count) : Copy.Twitch.chatOnlySubtitle
        }
        return subtitle
    }

    /// Secondary actions handed to `PaneChrome`'s header `⋯` menu (macOS / iPad split-column).
    private var moreActions: [PaneAction] {
        var out: [PaneAction] = [
            PaneAction(
                isChatOnly ? Copy.Twitch.watchVideo : Copy.Twitch.chatOnly,
                systemImage: isChatOnly ? Symbol.Twitch.watchVideo : Symbol.Twitch.chatOnly
            ) {
                if isChatOnly { exitChatOnly() } else { enterChatOnly() }
            }
        ]
        if !isChatOnly {
            out.append(PaneAction(
                isFullscreen ? Copy.Twitch.fullscreenExit : Copy.Twitch.fullscreenEnter,
                systemImage: isFullscreen ? Symbol.Twitch.fullscreenExit : Symbol.Twitch.fullscreenEnter
            ) {
                toggleFullscreen()
            })
        }
        if isDualStream {
            if canAddMoreStreams {
                out.append(PaneAction(
                    Copy.Twitch.addStreamTitle(current: channels.count, max: PaneItem.maxSimultaneousStreams),
                    systemImage: Symbol.Twitch.addStream
                ) {
                    streamPickerMode = .add
                })
            }
            if !isMultiStream {
                out.append(PaneAction(Copy.Twitch.swapSecondStream, systemImage: Symbol.Twitch.swapFocus) {
                    streamPickerMode = .replaceSecond
                })
            }
            if isMultiStream {
                for ch in channels {
                    let name = store.displayName(for: ch)
                    out.append(PaneAction(Copy.Twitch.dropStream(name), systemImage: Symbol.Twitch.dropStream) {
                        removeStream(ch)
                    })
                }
            }
            for ch in channels {
                let name = store.displayName(for: ch)
                out.append(PaneAction(Copy.Twitch.keepOnly(name), systemImage: Symbol.Twitch.focusLayout) {
                    keepOnly(ch)
                })
            }
            if !isChatOnly && host.canTogglePiP {
                out.append(PaneAction(
                    host.isPiPActive ? Copy.Twitch.closeFloatingWindow : Copy.Twitch.floatingWindow,
                    systemImage: host.isPiPActive ? Symbol.Twitch.pipExit : Symbol.Twitch.floatingPanel
                ) {
                    host.togglePiP()
                })
            }
            for ch in channels {
                let name = store.displayName(for: ch)
                let fav = store.isFavorite(ch)
                out.append(PaneAction(
                    "\(fav ? Copy.Twitch.unfavourite : Copy.Twitch.favouriteShort) (\(name))",
                    systemImage: fav ? Symbol.Twitch.unfavourite : Symbol.Twitch.favourite
                ) {
                    toggleFavorite(ch)
                })
            }
            out.append(PaneAction(Copy.Twitch.putOnTV, systemImage: Symbol.Twitch.appleTV) {
                choosingTV = true
            })
            for ch in channels {
                let name = store.displayName(for: ch)
                let openLabel = Copy.Twitch.openOnPlatform(StreamAddress.platform(for: ch).lowercaseName)
                if let url = StreamAddress.webURL(for: ch) {
                    out.append(PaneAction("\(openLabel) (\(name))", systemImage: Symbol.Twitch.open) { openURL(url) })
                }
            }
        } else {
            let fav = store.isFavorite(login)
            out.append(PaneAction(
                fav ? Copy.Twitch.unfavourite : Copy.Twitch.favourite,
                systemImage: fav ? Symbol.Twitch.unfavourite : Symbol.Twitch.favourite
            ) {
                toggleFavorite(login)
            })
            if fav {
                out.append(PaneAction(Copy.Twitch.syncEmotes, systemImage: Symbol.Twitch.syncEmotes) {
                    store.syncFavoriteEmotes(channel: login, force: true)
                })
            }
            if StreamAddress.platform(for: login) == .twitch {
                out.append(PaneAction(Copy.TwitchVOD.pastBroadcasts, systemImage: Symbol.Twitch.vod) {
                    browsingChannelVODs = true
                })
            }
            out.append(PaneAction(isChatOnly ? Copy.Twitch.addChannel : Copy.Twitch.addSecondStream, systemImage: Symbol.Twitch.addStream) {
                streamPickerMode = .add
            })
            if isChatOnly {
                out.append(PaneAction(Copy.Twitch.putOnTV, systemImage: tvHandoff.hasOnlineTV ? Symbol.Twitch.appleTV : Symbol.Twitch.tv) {
                    choosingTV = true
                })
            } else if StreamAddress.platform(for: login).supportsEmbedFallback {
                out.append(PaneAction(
                    host.activeMode == .lowLatency ? Copy.Twitch.playerEmbed : Copy.Twitch.playerLowLatency,
                    systemImage: host.activeMode == .lowLatency ? Symbol.Twitch.embed : Symbol.Twitch.lowLatency
                ) {
                    host.setMode(host.activeMode == .lowLatency ? .embed : .lowLatency)
                })
            }
            if let url = StreamAddress.webURL(for: login) {
                out.append(PaneAction(Copy.Twitch.openOnPlatform(StreamAddress.platform(for: login).lowercaseName), systemImage: Symbol.Twitch.open) { openURL(url) })
            }
        }
        return out
    }

    /// Zero-flash promotion appending a new channel (1->2, 2->3, 3->4).
    private func addStream(_ picked: String) {
        guard let clean = TwitchStore.login(from: picked),
              !channels.contains(where: { StreamAddress.canonicalKey(for: $0) == clean }),
              canAddMoreStreams,
              let next = item.addingStream(clean) else { return }
        pane.open(next)
    }

    /// Zero-flash replacement of Slot B while keeping Slot A live.
    private func replaceSecondStream(with picked: String) {
        guard let clean = TwitchStore.login(from: picked),
              clean != StreamAddress.canonicalKey(for: login),
              let next = item.replacingStream(at: 1, with: clean) else { return }
        pane.open(next)
    }

    /// Zero-flash removal of one stream (4->3, 3->2, 2->1), preserving all surviving slots.
    private func removeStream(_ channel: String) {
        if let next = item.removingStream(channel) {
            pane.open(next)
        } else {
            stop()
        }
    }

    /// Zero-flash demotion keeping `channel` alive on screen.
    private func keepOnly(_ channel: String) {
        pane.open(.stream(channel))
    }

    private func openChannelOnTwitch(_ channel: String) {
        if let url = StreamAddress.webURL(for: channel) {
            openURL(url)
        }
    }

    private func toggleFavorite(_ channel: String) {
        let key = StreamAddress.canonicalKey(for: channel)
        let uid = store.streamInfo(for: key)?.userID ?? store.channelInfo(for: key)?.id
        store.toggleFavorite(key, displayName: store.displayName(for: key), platformUserID: uid)
    }

    private func makeClip() {
        let targetChannel = isDualStream ? (host.focusedChannel ?? login) : login
        Task {
            await store.clip(channel: targetChannel) { url in
                _ = model.queue.add([.link(url)], via: .paste)
            }
        }
    }

    private func clearClipStateSoon() async {
        guard store.clipState == .saved || store.clipState == .failed else { return }
        try? await Task.sleep(for: .seconds(4))
        guard !Task.isCancelled else { return }
        store.acknowledgeClip()
    }

    /// Ends all active streams: chat closes, player stops, and the pane hides (no bar: nothing is running).
    private func stop() {
        store.close()
        host.stop()
        pane.setRunning(false, for: item)
        pane.close()
    }

    private var clipText: String? {
        switch store.clipState {
        case .idle: nil
        case .making: Copy.Twitch.clipping
        case .saved: Copy.Twitch.clipSaved
        case .failed: Copy.Twitch.clipFailed
        }
    }

    // MARK: the player

    private var onTV: Bool {
        #if os(iOS)
        !isDualStream && TwitchTV.shared.onTV
        #else
        false
        #endif
    }

    /// The player, or while it plays on the TV, the card standing in for it.
    @ViewBuilder private func playerOrTV(compact: Bool, inFullscreen: Bool = false) -> some View {
        #if os(iOS)
        if onTV {
            TwitchTVCard(model: model, compact: compact)
        } else {
            player(inFullscreen: inFullscreen)
        }
        #else
        player(inFullscreen: inFullscreen)
        #endif
    }

    private func player(inFullscreen: Bool = false) -> some View {
        TwitchPlayer(
            channel: login,
            showsDelay: !inFullscreen && !Platform.isMac,
            onSurfaceTap: inFullscreen ? { toggleFullscreenButtons() } : nil,
            onFullscreen: inFullscreen ? nil : { enterFullscreen() }
        )
        .aspectRatio(16 / 9, contentMode: .fit)
        .frame(maxWidth: .infinity, maxHeight: inFullscreen ? .infinity : nil)
    }

    /// The bar's thumb: live focused/spotlighted stream in a 40 pt window (never demotes multi-stream to single!),
    /// or a zero-video Chat Only badge/avatar when `isChatOnly` is active.
    @ViewBuilder private var barThumb: some View {
        if isChatOnly {
            ZStack {
                if !isDualStream, let url = store.channelInfo?.avatar {
                    StillImage(url: url)
                } else {
                    CobaltColor.surface
                    Image(systemName: Symbol.Twitch.chatOnly)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(TwitchChatPalette.twitch)
                }
            }
        } else if isDualStream {
            TwitchDualBarThumb(channels: channels)
        } else if onTV, let url = store.channelInfo?.avatar {
            StillImage(url: url)
        } else if onTV {
            ZStack { CobaltColor.surface; Image(systemName: Symbol.Twitch.tv).foregroundStyle(CobaltColor.caption) }
        } else {
            // Twitch's embed wants a real size: it is laid out at 400 x 225 and scaled down to the thumb
            TwitchPlayer(channel: login, showsDelay: false)
                .frame(width: 400, height: 225)
                .scaleEffect(40.0 / 225.0)
                .frame(width: 40, height: 40)
                .clipped()
                .allowsHitTesting(false)
        }
    }

    private var chatDelay: TimeInterval { TwitchChatCard.tvDelay }
}

// MARK: - Multi-Stream Mini-Bar Live Thumbnail

/// Holds a multi-stream claim while the pane is minimized to `.bar` so all engines stay live without demoting to single-stream.
private struct TwitchDualBarThumb: View {
    let channels: [String]

    @State private var holderID = UUID()
    private var host: TwitchPlayerHost { .shared }

    private var activeSlot: TwitchStreamSlot {
        if channels.count >= 3 {
            return host.multiMixer.spotlightSlot
        }
        return host.dualMixer.focusedSlot.streamSlot
    }

    var body: some View {
        ZStack {
            Color.black
            if host.isPiPOwningViews {
                Image(systemName: Symbol.Twitch.pipEnter)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.85))
            } else {
                TwitchNativeSlotSurface(
                    slot: activeSlot,
                    holds: host.holds(holderID),
                    pipActive: host.isPiPOwningViews
                )
                .mediaMask()
                .allowsHitTesting(false)
            }
        }
        .onAppear {
            host.claimMulti(holderID, channels: channels)
        }
        .onChange(of: channels) { _, next in
            host.claimMulti(holderID, channels: next)
        }
        .onDisappear {
            host.release(holderID)
        }
    }
}

// MARK: - Add Stream Picker Sheet

/// Reusable picker sheet to add or switch a Twitch stream alongside existing active channel(s).
struct TwitchAddSecondStreamSheet: View {
    let model: AppModel
    let excluding: Set<String>
    var title: String = Copy.Twitch.pickSecondStreamTitle
    let onPick: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var query = ""

    private var store: TwitchStore { model.twitch }

    private func filteredLists() -> (live: [TwitchStreamInfo], favorites: [FavoriteStream], recents: [String]) {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var liveSet = Set<String>()
        liveSet.reserveCapacity(store.following.count)
        var live: [TwitchStreamInfo] = []
        for s in store.following {
            let key = StreamAddress.canonicalKey(for: s.login)
            liveSet.insert(key)
            guard !excluding.contains(key) else { continue }
            if q.isEmpty || key.lowercased().contains(q) || s.displayName.lowercased().contains(q) || s.game.lowercased().contains(q) {
                live.append(s)
            }
        }
        let favSet = store.offlineEmotes.favoriteChannels
        let favorites = store.favorites.filter { fav in
            guard !excluding.contains(fav.channel), !liveSet.contains(fav.channel) else { return false }
            if q.isEmpty { return true }
            return fav.channel.lowercased().contains(q) || fav.displayName.lowercased().contains(q)
        }
        let recents = store.recents.filter { login in
            let key = StreamAddress.canonicalKey(for: login)
            guard !excluding.contains(key), !liveSet.contains(key), !favSet.contains(key) else { return false }
            if q.isEmpty { return true }
            return key.lowercased().contains(q) || StreamAddress.displayLabel(for: login).lowercased().contains(q)
        }
        return (live, favorites, recents)
    }

    private var parsedQueryAddress: StreamAddress? {
        guard let address = StreamAddress.parse(query), !excluding.contains(address.canonicalKey) else {
            return nil
        }
        return address
    }

    private var parsedQueryLogin: String? {
        parsedQueryAddress?.canonicalKey
    }

    var body: some View {
        let lists = filteredLists()
        let filteredLive = lists.live
        let filteredFavorites = lists.favorites
        let filteredRecents = lists.recents
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    // Search / direct login input
                    HStack(spacing: 8) {
                        Image(systemName: Symbol.Twitch.search)
                            .foregroundStyle(CobaltColor.caption)
                        TextField(Copy.Twitch.pickSecondStreamPrompt, text: $query)
                            .textFieldStyle(.plain)
                            .autocorrectionDisabled()
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            .submitLabel(.go)
                            #endif
                            .onSubmit(submitQuery)
                            .accessibilityIdentifier("twitch.dual.picker.search")
                        if let parsed = parsedQueryAddress {
                            if parsed.platform != .twitch {
                                StreamPlatformBadge(platform: parsed.platform)
                            }
                            Button(Copy.Twitch.open, action: submitQuery)
                                .buttonStyle(.cobaltPrimary(fullWidth: false, compact: true))
                        }
                    }
                    .padding(.leading, 12)
                    .padding(.trailing, 6)
                    .frame(minHeight: Metrics.hit)
                    .background(CobaltColor.surface, in: Capsule())

                    if !filteredLive.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(Copy.Twitch.liveNow)
                                .font(Font.cobalt(12.5, .medium, relativeTo: .caption))
                                .foregroundStyle(CobaltColor.caption)
                            ForEach(filteredLive) { stream in
                                Button {
                                    pick(stream.login)
                                } label: {
                                    HStack(spacing: 12) {
                                        ZStack {
                                            Rectangle().fill(CobaltColor.frameBase)
                                            if let thumb = stream.thumbnail {
                                                StillImage(url: thumb)
                                            }
                                        }
                                        .frame(width: 84, height: 48)
                                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

                                        VStack(alignment: .leading, spacing: 2) {
                                            HStack(spacing: 5) {
                                                Circle().fill(Color.red).frame(width: 6, height: 6)
                                                Text(stream.displayName)
                                                    .font(Font.cobalt(14.5, .semibold))
                                                    .foregroundStyle(CobaltColor.text)
                                                    .lineLimit(1)
                                            }
                                            Text(stream.game.isEmpty ? stream.title : "\(Copy.Twitch.viewers(stream.viewers)) · \(stream.game)")
                                                .font(Font.cobalt(12.5))
                                                .foregroundStyle(CobaltColor.caption)
                                                .lineLimit(1)
                                        }
                                        Spacer(minLength: 0)
                                        Image(systemName: Symbol.Twitch.addStream)
                                            .font(.system(size: 15, weight: .semibold))
                                            .foregroundStyle(TwitchChatPalette.twitch)
                                    }
                                    .padding(.vertical, 6)
                                    .padding(.horizontal, 10)
                                    .frame(minHeight: Metrics.hit)
                                    .background(CobaltColor.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                                }
                                .buttonStyle(.plain)
                                .accessibilityIdentifier("twitch.dual.picker.live.\(stream.login)")
                            }
                        }
                    }

                    if !filteredFavorites.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(Copy.Twitch.favourites)
                                .font(Font.cobalt(12.5, .medium, relativeTo: .caption))
                                .foregroundStyle(CobaltColor.caption)
                            TwitchFlow(spacing: 8, lineSpacing: 8) {
                                ForEach(filteredFavorites) { fav in
                                    Button {
                                        pick(fav.channel)
                                    } label: {
                                        HStack(spacing: 6) {
                                            if fav.platform != .twitch {
                                                StreamPlatformBadge(platform: fav.platform)
                                            }
                                            Label(fav.displayName, systemImage: Symbol.Twitch.favouriteFilled)
                                        }
                                        .font(Font.cobalt(13.5, .medium))
                                        .foregroundStyle(CobaltColor.text)
                                        .padding(.horizontal, 12)
                                        .frame(minHeight: Metrics.hit)
                                        .background(CobaltColor.surface, in: Capsule())
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                    }

                    if !filteredRecents.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(Copy.Twitch.recent)
                                .font(Font.cobalt(12.5, .medium, relativeTo: .caption))
                                .foregroundStyle(CobaltColor.caption)
                            TwitchFlow(spacing: 8, lineSpacing: 8) {
                                ForEach(filteredRecents, id: \.self) { recentLogin in
                                    let platform = StreamAddress.platform(for: recentLogin)
                                    let label = StreamAddress.displayLabel(for: recentLogin)
                                    Button {
                                        pick(recentLogin)
                                    } label: {
                                        HStack(spacing: 6) {
                                            if platform != .twitch {
                                                StreamPlatformBadge(platform: platform)
                                            }
                                            Label(label, systemImage: Symbol.Twitch.recent)
                                        }
                                        .font(Font.cobalt(13.5, .medium))
                                        .foregroundStyle(CobaltColor.text)
                                        .padding(.horizontal, 12)
                                        .frame(minHeight: Metrics.hit)
                                        .background(CobaltColor.surface, in: Capsule())
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                    }

                    if filteredLive.isEmpty && filteredFavorites.isEmpty && filteredRecents.isEmpty {
                        Text(Copy.Twitch.pickSecondStreamEmpty)
                            .font(CobaltType.caption)
                            .foregroundStyle(CobaltColor.caption)
                            .padding(.top, 8)
                    }
                }
                .padding(16)
            }
            .background(CobaltColor.bg)
            .navigationTitle(title)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                CobaltBackToolbarItem(title: Copy.Twitch.close, cancels: true) {
                    dismiss()
                }
            }
            .task {
                if !store.followingLoaded {
                    await store.load()
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 420)
        #endif
    }

    private func submitQuery() {
        guard let login = parsedQueryLogin else { return }
        pick(login)
    }

    private func pick(_ login: String) {
        onPick(login)
        dismiss()
    }
}

// MARK: - Isolated 1 Hz Delay Leaf Observers

/// Leaf menu button observing `host.delay` / `host.isCatchingUp` so `TwitchStreamPage.body` never re-evaluates at 1 Hz.
private struct TwitchJumpToLiveMenuButton: View {
    let host: TwitchPlayerHost

    var body: some View {
        Button(Copy.Twitch.jumpToLive, systemImage: Symbol.Twitch.jumpToLive) {
            host.jumpToLive()
        }
        .disabled(host.delay == nil || host.isCatchingUp)
    }
}

/// Leaf floating HUD button observing `host.delay` / `host.isCatchingUp` in compact/tabletop mode.
private struct TwitchFloatingJumpToLiveButton: View {
    let host: TwitchPlayerHost

    var body: some View {
        let disabled = host.delay == nil || host.isCatchingUp
        Button { host.jumpToLive() } label: {
            Image(systemName: Symbol.Twitch.jumpToLive)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(disabled ? .white.opacity(0.42) : .white)
                .frame(width: Metrics.hit, height: Metrics.hit)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .accessibilityLabel(Copy.Twitch.jumpToLive)
        .accessibilityIdentifier("twitch.jumpToLive")
    }
}

/// Leaf stream-bar button observing `host.delay` / `host.isCatchingUp` in docked wide/stacked layouts.
private struct TwitchStreamBarJumpButton: View {
    let host: TwitchPlayerHost

    var body: some View {
        Button { host.jumpToLive() } label: {
            Label(Copy.Twitch.jumpToLive, systemImage: Symbol.Twitch.jumpToLive)
        }
        .buttonStyle(.cobaltIcon(.small, state: host.isCatchingUp ? .working : .idle))
        .disabled(host.delay == nil || host.isCatchingUp)
        .accessibilityIdentifier("twitch.jumpToLive")
    }
}

// MARK: - unified stream bar

/// The one consistent control and identity bar for watching Twitch across every posture:
/// collapses to a single row when wide (`TwitchWatchLayout.isInlineStreamBar`), or two crisp rows when compact.
private struct TwitchStreamBar: View {
    let host: TwitchPlayerHost
    let title: String
    let subtitle: String?
    let isLive: Bool
    let clipNote: String?
    let clipFailed: Bool
    let isPlaying: Bool
    let canCaptureLocally: Bool
    let capture: TwitchClipCaptureState
    let selectedClipDuration: Int
    let unreadDrafts: Int
    let totalDrafts: Int
    let canClip: Bool
    let clipState: TwitchStore.ClipState
    let offline: Bool
    let onTV: Bool
    let appleTVOnline: Bool
    let isFavorite: Bool
    let onToggleFavorite: () -> Void
    let onPlayPause: () -> Void
    let onAddSecondStream: () -> Void
    let onSaveLocalClip: () -> Void
    let onToggleClipDuration: () -> Void
    let onToggleRecord: () -> Void
    let onOpenDrafts: () -> Void
    let onClip: () -> Void
    let onTVTap: () -> Void
    let onChatOnly: () -> Void
    let onFullscreen: () -> Void
    let onStop: () -> Void

    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var width: CGFloat = 0

    private var inline: Bool {
        guard TwitchWatchLayout.isInlineStreamBar(width: width, accessibilityText: typeSize.isAccessibilitySize) else {
            return false
        }
        // Local capture adds clip + record + drafts pills; require enough room so identity and pills never squeeze.
        if canCaptureLocally && width < 560 {
            return false
        }
        return true
    }

    var body: some View {
        Group {
            if inline {
                HStack(spacing: 12) {
                    identity
                        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                    controls(spreadStop: false)
                        .fixedSize(horizontal: true, vertical: false)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    identity
                        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 14)
                    ScrollView(.horizontal, showsIndicators: false) {
                        controls(spreadStop: false)
                            .padding(.horizontal, 14)
                    }
                    .frame(minWidth: 0, maxWidth: .infinity)
                }
                .padding(.vertical, 8)
            }
        }
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        .clipped()
        .background(CobaltColor.bg)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
    }

    private var identity: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                if isLive {
                    Circle()
                        .fill(Color.red)
                        .frame(width: 7, height: 7)
                        .accessibilityHidden(true)
                }
                Text(title)
                    .font(Font.cobalt(16, .semibold, relativeTo: .headline))
                    .foregroundStyle(CobaltColor.text)
                    .lineLimit(1)
                    .accessibilityAddTraits(.isHeader)
            }
            if let clipNote {
                Text(clipNote)
                    .font(CobaltType.captionSmall)
                    .foregroundStyle(clipFailed ? CobaltColor.errorText : CobaltColor.success)
                    .lineLimit(1)
            } else if capture.isRecording {
                Text("\(Copy.Twitch.recordingPill) \(TwitchClipDraftsSheet.clock(capture.recordingSeconds)) · \(Copy.Twitch.chatLines(capture.recordingChatCount))")
                    .font(CobaltType.captionSmall)
                    .foregroundStyle(TwitchClipPalette.recRed)
                    .lineLimit(1)
            } else if let subtitle {
                Text(subtitle)
                    .font(CobaltType.captionSmall)
                    .foregroundStyle(CobaltColor.caption)
                    .lineLimit(1)
            }
        }
    }

    private func controls(spreadStop: Bool) -> some View {
        let isSavingClip = capture.isSaving && capture.savingKind != .recording
        let isSavingRecording = capture.isSaving && capture.savingKind == .recording

        return GlassEffectContainer(spacing: 4) {
            HStack(spacing: 6) {
                Button(action: onPlayPause) {
                    Label(isPlaying ? Copy.Twitch.pause : Copy.Twitch.play,
                          systemImage: isPlaying ? "pause.fill" : "play.fill")
                }
                .buttonStyle(.cobaltIcon(.small, prominent: true))
                .accessibilityIdentifier("twitch.playpause")

                if canCaptureLocally {
                    // Instant clip split pill: [ scissors | 30s/60s ]
                    HStack(spacing: 0) {
                        Button(action: onSaveLocalClip) {
                            Group {
                                if isSavingClip {
                                    ProgressView().controlSize(.mini)
                                } else {
                                    Image(systemName: Symbol.Twitch.clip)
                                        .font(.system(size: 12, weight: .semibold))
                                }
                            }
                            .frame(minWidth: 28, minHeight: 30)
                            .padding(.leading, 4)
                            .padding(.trailing, 3)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(capture.bufferedSeconds < 1 || capture.isSaving)
                        .foregroundStyle((capture.bufferedSeconds < 1 || capture.isSaving) ? CobaltColor.caption.opacity(0.5) : CobaltColor.text)
                        .help(capture.bufferedSeconds < 1 ? Copy.Twitch.waitingForBuffer : Copy.Twitch.clipLast(selectedClipDuration))
                        .accessibilityLabel(Copy.Twitch.clipLast(selectedClipDuration))
                        .accessibilityIdentifier("twitch.localClip")

                        Rectangle()
                            .fill(CobaltColor.border.opacity(0.7))
                            .frame(width: 1, height: 15)

                        Button(action: onToggleClipDuration) {
                            Text(Copy.Twitch.durationChoice(selectedClipDuration))
                                .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                                .padding(.horizontal, 8)
                                .frame(height: 30)
                                .foregroundStyle(CobaltColor.caption)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help(Copy.Twitch.buffered(Int(capture.bufferedSeconds.rounded()), Int(capture.maxBufferSeconds)))
                        .accessibilityIdentifier("twitch.clipDuration")
                    }
                    .fixedSize(horizontal: true, vertical: false)
                    .background(CobaltColor.elevated, in: Capsule())
                    .overlay(Capsule().stroke(CobaltColor.border.opacity(0.6), lineWidth: 1))

                    // Continuous Record (+ chat) toggle
                    Button(action: onToggleRecord) {
                        HStack(spacing: 5) {
                            if isSavingRecording {
                                ProgressView().controlSize(.mini)
                            } else {
                                Image(systemName: capture.isRecording ? Symbol.Twitch.recordStop : Symbol.Twitch.record)
                                    .font(.system(size: 12, weight: .semibold))
                            }
                            Text(
                                isSavingRecording
                                    ? Copy.Twitch.savingDraft
                                    : (capture.isRecording
                                        ? TwitchClipDraftsSheet.clock(capture.recordingSeconds)
                                        : Copy.Twitch.recordingPill)
                            )
                            .font(.system(size: 12, weight: .semibold, design: capture.isRecording ? .monospaced : .default))
                            .monospacedDigit()
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                        }
                        .padding(.horizontal, 10)
                        .frame(height: 30)
                        .fixedSize(horizontal: true, vertical: false)
                        .background(
                            capture.isRecording ? TwitchClipPalette.recRed.opacity(0.22) : CobaltColor.elevated,
                            in: Capsule()
                        )
                        .overlay(
                            Capsule().stroke(
                                capture.isRecording ? TwitchClipPalette.recRed : CobaltColor.border.opacity(0.6),
                                lineWidth: 1
                            )
                        )
                        .foregroundStyle(capture.isRecording ? TwitchClipPalette.recRed : CobaltColor.text)
                    }
                    .buttonStyle(.plain)
                    .disabled(capture.isSaving)
                    .accessibilityLabel(capture.isRecording ? Copy.Twitch.stopRecording : Copy.Twitch.recordPlusChat)
                    .accessibilityIdentifier("twitch.record")
                } else if canClip {
                    Button(action: onClip) {
                        Label(Copy.Twitch.clip, systemImage: Symbol.Twitch.clip)
                    }
                    .buttonStyle(.cobaltIcon(.small, state: clipState == .making ? .working : .idle))
                    .disabled(offline || clipState == .making)
                    .accessibilityIdentifier("twitch.clip")
                }

                // Drafts pill with count/unread badge
                Button(action: onOpenDrafts) {
                    HStack(spacing: 4) {
                        Image(systemName: Symbol.Twitch.drafts)
                            .font(.system(size: 12, weight: .semibold))
                        if totalDrafts > 0 {
                            Text("\(totalDrafts)")
                                .font(.system(size: 11, weight: .bold, design: .monospaced))
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                                .foregroundStyle(unreadDrafts > 0 ? .white : CobaltColor.text)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(
                                    unreadDrafts > 0 ? TwitchClipPalette.chatPurple : CobaltColor.surface,
                                    in: Capsule()
                                )
                        }
                    }
                    .padding(.horizontal, 9)
                    .frame(height: 30)
                    .fixedSize(horizontal: true, vertical: false)
                    .background(CobaltColor.elevated, in: Capsule())
                    .overlay(Capsule().stroke(CobaltColor.border.opacity(0.6), lineWidth: 1))
                    .foregroundStyle(CobaltColor.text)
                }
                .buttonStyle(.plain)
                .help(Copy.Twitch.draftsTitle)
                .accessibilityLabel(Copy.Twitch.drafts)
                .accessibilityIdentifier("twitch.drafts")

                Button(action: onToggleFavorite) {
                    Label(
                        isFavorite ? Copy.Twitch.unfavourite : Copy.Twitch.favourite,
                        systemImage: isFavorite ? Symbol.Twitch.favouriteFilled : Symbol.Twitch.favourite
                    )
                }
                .buttonStyle(.cobaltIcon(.small, tint: isFavorite ? .yellow : nil))
                .accessibilityIdentifier("twitch.favourite")

                Button(action: onAddSecondStream) {
                    Label(Copy.Twitch.addSecondStream, systemImage: Symbol.Twitch.addStream)
                }
                .buttonStyle(.cobaltIcon(.small))
                .accessibilityIdentifier("twitch.addSecondStream")

                TwitchStreamBarJumpButton(host: host)

                Button(action: onTVTap) {
                    Label(
                        Copy.Twitch.putOnTV,
                        systemImage: appleTVOnline ? Symbol.Twitch.putOnTV : Symbol.Twitch.tv
                    )
                }
                .buttonStyle(.cobaltIcon(.small, tint: appleTVOnline ? TwitchTVPalette.online : (onTV ? TwitchTVPalette.tv : nil)))
                .help(Copy.Twitch.putOnTV)
                .accessibilityIdentifier("twitch.tv")

                Button(action: onChatOnly) {
                    Label(Copy.Twitch.chatOnly, systemImage: Symbol.Twitch.chatOnly)
                }
                .buttonStyle(.cobaltIcon(.small))
                .help(Copy.Twitch.chatOnly)
                .accessibilityIdentifier("twitch.chatOnly")

                Button(action: onFullscreen) {
                    Label(Copy.Twitch.fullscreenEnter, systemImage: Symbol.Twitch.fullscreenEnter)
                }
                .buttonStyle(.cobaltIcon(.small))
                .help(Copy.Twitch.fullscreenEnter)
                .accessibilityIdentifier("twitch.fullscreen")

                if spreadStop {
                    Spacer(minLength: 4)
                }

                Button(role: .destructive, action: onStop) {
                    Label(Copy.Twitch.stop, systemImage: "stop.fill")
                }
                .buttonStyle(.cobaltIcon(.small, tint: CobaltColor.errorText))
                .accessibilityIdentifier("twitch.stop")
            }
        }
    }
}

/// What a stream keeps for as long as the pane holds it, whatever shape its page is drawn in (`Pane.keepAlive`): the chat
/// connection and the TV's watch. Preserves chat/TV across 1<->2<->3<->4 stream transitions.
@MainActor
private final class TwitchWatch: PaneKeptObject {
    private let channels: [String]
    private let model: AppModel
    private weak var pane: Pane?
    private var started = false

    private var primaryLogin: String { channels.first ?? "" }

    init(channels: [String], model: AppModel, pane: Pane) {
        self.channels = channels
        self.model = model
        self.pane = pane
    }

    /// Idempotent: the first page to appear starts it.
    func begin() {
        guard !started else { return }
        started = true
        TwitchTVHandoff.shared.beginObserving()
        #if os(iOS)
        if channels.count == 1 {
            TwitchTV.shared.watchStarted(model)
        }
        #endif
    }

    func paneReleased() {
        // If the pane transitioned directly to another stream/multi-stream (e.g., 1->2->3->4 promotion or demotion),
        // keep the store and TV watch alive without interrupting live streams or chat.
        let stillHoldingStream = (pane?.item?.isStream == true) || (pane?.barItem?.isStream == true)
        if !stillHoldingStream, model.twitch.channel == primaryLogin {
            model.twitch.close()
        }
        guard started else { return }
        started = false
        TwitchTVHandoff.shared.endObserving()
        #if os(iOS)
        if !stillHoldingStream {
            TwitchTV.shared.watchEnded()
        }
        #endif
    }
}

/// Edge-to-edge live chat inside the stream pane (single-stream or combined multi-stream), with 7TV "add to a set"
/// presented as a sheet over the pane so the stream(s) stay mounted and playing underneath.
struct TwitchChatCard: View {
    let model: AppModel
    let delay: TimeInterval
    var combined: TwitchCombinedChatModel? = nil

    /// Video-only AirPlay runs the TV behind the phone: chat waits to match (70.5).
    static var tvDelay: TimeInterval {
        #if os(iOS)
        TwitchTV.shared.activeChatDelay
        #else
        0
        #endif
    }

    @State private var addingToSet: SevenTvAddToSetModel?
    @State private var inspectedEmote: TwitchInspectedEmote?
    @State private var pendingInsert: TwitchEmoteInsertToken?

    var body: some View {
        TwitchChatPane(
            model: model,
            delay: delay,
            showsLabel: false,
            combined: combined,
            pendingInsert: pendingInsert,
            onAddEmote: { emote in
                guard let hit = emote.asHit else { return }
                SevenTvEmoteHits.remember(hit)
                addingToSet = model.sevenTv.addToSetPicker(emote: hit)
            },
            onTapEmote: { base, over in
                inspectedEmote = TwitchInspectedEmote(base: base, over: over)
            }
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .sheet(item: $addingToSet) { picker in
            SevenTvAddToSetSheet(picker: picker)
        }
        .sheet(item: $inspectedEmote) { inspected in
            TwitchEmoteInspectorSheet(
                inspected: inspected,
                canSend: combined?.canSendToTarget ?? model.twitch.canSend,
                canAddToSet: model.sevenTv.isLinked,
                onInsert: { emote in
                    pendingInsert = TwitchEmoteInsertToken(emote: emote)
                },
                onAddToSet: { emote in
                    guard let hit = emote.asHit else { return }
                    SevenTvEmoteHits.remember(hit)
                    addingToSet = model.sevenTv.addToSetPicker(emote: hit)
                }
            )
            #if os(iOS)
            .presentationDetents([.height(320), .medium])
            .presentationDragIndicator(.visible)
            #endif
        }
    }
}

#if DEBUG
private struct TwitchPageHost: View {
    let shape: PaneShape
    var hinge: PaneHinge?
    var channels: [String] = ["ninja"]
    var previewStatusBar: Bool = false

    var body: some View {
        let item = PaneItem.streams(channels) ?? .stream(channels.first ?? "ninja")
        PreviewHost(.happy, tab: .twitch) { model in
            AreaPageHost(item: item, shape: shape, hinge: hinge) {
                TwitchStreamPage(channels: channels, model: model)
                    .environment(\.duoStatusAdjacentBarForcePreview, previewStatusBar)
            }
        }
    }
}

#Preview("twitch · folded portrait", traits: .fixedLayout(width: 402, height: 800)) {
    TwitchPageHost(shape: .tall)
}
#Preview("twitch · duo outer top bar", traits: .fixedLayout(width: 402, height: 800)) {
    TwitchPageHost(shape: .tall, previewStatusBar: true)
}
#Preview("twitch · duo outer dual top bar", traits: .fixedLayout(width: 402, height: 800)) {
    TwitchPageHost(shape: .tall, channels: ["ninja", "shroud"], previewStatusBar: true)
}
#Preview("twitch · dual stream", traits: .fixedLayout(width: 900, height: 700)) {
    TwitchPageHost(shape: .wide, channels: ["ninja", "shroud"])
}
#Preview("twitch · 3 streams", traits: .fixedLayout(width: 1180, height: 760)) {
    TwitchPageHost(shape: .wide, channels: ["ninja", "shroud", "summit1g"])
}
#Preview("twitch · 4 streams", traits: .fixedLayout(width: 1180, height: 760)) {
    TwitchPageHost(shape: .wide, channels: ["ninja", "shroud", "summit1g", "pokimane"])
}
#Preview("twitch · landscape phone", traits: .fixedLayout(width: 874, height: 380)) {
    TwitchPageHost(shape: .wide)
}
#Preview("twitch · mac wide", traits: .fixedLayout(width: 1180, height: 760)) {
    TwitchPageHost(shape: .wide)
}
#Preview("twitch · duo split", traits: .fixedLayout(width: 900, height: 760)) {
    TwitchPageHost(shape: .split(.media), hinge: PaneHinge(axis: .vertical, position: 450))
}
#Preview("twitch · duo tabletop", traits: .fixedLayout(width: 669, height: 951)) {
    TwitchPageHost(shape: .split(.media), hinge: PaneHinge(axis: .horizontal, position: 475))
}
#Preview("twitch · duo tabletop dual", traits: .fixedLayout(width: 669, height: 951)) {
    TwitchPageHost(shape: .split(.media), hinge: PaneHinge(axis: .horizontal, position: 475), channels: ["ninja", "shroud"])
}
#Preview("twitch · mini bar", traits: .fixedLayout(width: 402, height: 72)) {
    TwitchPageHost(shape: .bar)
}
#Preview("twitch · quad mini bar", traits: .fixedLayout(width: 402, height: 72)) {
    TwitchPageHost(shape: .bar, channels: ["ninja", "shroud", "summit1g", "pokimane"])
}
#endif
