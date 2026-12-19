import CobaltKit
import SwiftUI

// The twitch tab (APP-API-CONTRACT 70; CONTRACT-PANE section 5): always the channel browser (search, your channel, who
// you follow that is live, recent). Tapping a channel opens or switches the stream in the screen pane (`TwitchStreamPage`),
// which keeps playing in the bar when closed and stays consistent across every device posture (folded, Duo wide/tall,
// iPad, Mac) and tab switch.

struct TwitchScreen: View {
    let model: AppModel
    let tier: Tier

    @Environment(\.lifecycle) private var lifecycle
    @Environment(Pane.self) private var pane
    @State private var showingTVRemote = false

    private var store: TwitchStore { model.twitch }

    /// All channels currently held by the pane (single or dual, on screen, spanned, or minimized in the bar).
    private var activeLogins: Set<String> {
        var logins: Set<String> = []
        if let item = pane.item, pane.state != .hidden {
            logins.formUnion(item.streamChannels.map(StreamAddress.canonicalKey(for:)))
        }
        if let bar = pane.barItem {
            logins.formUnion(bar.streamChannels.map(StreamAddress.canonicalKey(for:)))
        }
        return logins
    }

    /// The stream item currently active in the pane or bar, used for 1-tap "watch alongside" promotion (1->2->3->4).
    private var currentStreamItem: PaneItem? {
        if let item = pane.item, pane.state != .hidden, item.isStream {
            return item
        }
        if let bar = pane.barItem, bar.isStream {
            return bar
        }
        return nil
    }

    private var remoteButton: some View {
        Button {
            showingTVRemote = true
        } label: {
            Label("Apple TV Remote", systemImage: "appletv.fill")
                .labelStyle(.iconOnly)
        }
        .accessibilityLabel("Apple TV Remote")
        .help("Apple TV Remote")
    }

    var body: some View {
        TwitchChannelList(
            model: model,
            activeLogins: activeLogins,
            currentStreamItem: currentStreamItem
        )
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .background(CobaltColor.bg)
            .navigationTitle(Copy.Twitch.title)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                if !pane.fillsMacWindow {
                    ToolbarItem(placement: .automatic) {
                        remoteButton
                    }
                }
            }
            .sheet(isPresented: $showingTVRemote) {
                TwitchTVRemoteSheet(appModel: model) { channels in
                    let normalized = channels.compactMap { TwitchStore.login(from: $0) }
                    guard let item = PaneItem.streams(normalized) else { return }
                    store.setChatOnly(true)
                    pane.open(item)
                }
            }
            .task {
                await model.twitchVOD.bootProgress()
                if !store.sessionLoaded || !store.followingLoaded {
                    await store.load()
                }
                if model.sevenTv.status == nil { await model.sevenTv.load() }
            }
            // back from studio (a reconnect) or from the background/another app: keep live status and chat session fresh
            .onChange(of: lifecycle.phase) { old, phase in
                #if os(macOS)
                if phase == .active, old != .active, model.selectedTab == .twitch {
                    Task { await store.load() }
                }
                #else
                if old == .background && phase == .active {
                    Task { await store.load() }
                }
                #endif
            }
            #if os(macOS)
            .onChange(of: model.selectedTab) { _, tab in
                if tab == .twitch { Task { await store.load() } }
            }
            #endif
    }
}

// MARK: - the list

private struct TwitchChannelList: View {
    let model: AppModel
    var activeLogins: Set<String>
    var currentStreamItem: PaneItem?

    @Environment(Pane.self) private var pane
    @State private var query = ""
    @State private var pickingAlongsideFor: String?
    @State private var browsingVODsFor: String?
    #if os(macOS)
    @SceneStorage("twitch.mac.favourites") private var favouritesOnly = false
    @FocusState private var searchFocused: Bool
    #endif

    private var store: TwitchStore { model.twitch }
    private var vodStore: TwitchVODStore { model.twitchVOD }

    private var favoriteKeys: Set<String> {
        store.offlineEmotes.favoriteChannels
    }

    private var alongsideActionLabel: String {
        if let existing = currentStreamItem, existing.streamChannels.count >= 2,
           existing.streamChannels.count < PaneItem.maxSimultaneousStreams {
            return Copy.Twitch.addStreamTitle(current: existing.streamChannels.count, max: PaneItem.maxSimultaneousStreams)
        }
        return Copy.Twitch.watchAlongside
    }

    private func canonicalKey(for login: String) -> String {
        StreamAddress.canonicalKey(for: login)
    }

    var body: some View {
        let watchedKeys = activeLogins
        let favKeys = favoriteKeys
        let alongsideLabel = alongsideActionLabel
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                #if os(macOS)
                macDirectory
                #else
                search
                banner
                #endif
                if !vodStore.continueWatching.isEmpty {
                    continueWatchingSection
                }
                if let me = store.session?.credentials?.login {
                    let meKey = canonicalKey(for: me)
                    let meWatching = watchedKeys.contains(meKey)
                    let meFav = favKeys.contains(meKey)
                    section(Copy.Twitch.yourChannel) {
                        TwitchRecentChip(
                            login: me,
                            icon: Symbol.Twitch.pin,
                            active: meWatching,
                            favourite: meFav
                        ) { watch(me) }
                            .contextMenu {
                                alongsideMenuItems(
                                    for: me,
                                    isWatching: meWatching,
                                    isFavorite: meFav,
                                    alongsideLabel: alongsideLabel
                                )
                            }
                    }
                }
                #if os(iOS)
                if !store.favorites.isEmpty {
                    favourites(watchedKeys: watchedKeys, alongsideLabel: alongsideLabel)
                } else if store.offlineEmotes.globalEmoteCount > 0 || store.offlineEmotes.isSyncingGlobal {
                    globalEmotesStrip
                }
                live(watchedKeys: watchedKeys, favKeys: favKeys, alongsideLabel: alongsideLabel)
                #endif
                if !store.recents.isEmpty {
                    section(Copy.Twitch.recent) {
                        TwitchFlow(spacing: 8, lineSpacing: 8) {
                            ForEach(store.recents, id: \.self) { login in
                                let key = canonicalKey(for: login)
                                let watching = watchedKeys.contains(key)
                                let fav = favKeys.contains(key)
                                TwitchRecentChip(
                                    login: login,
                                    icon: Symbol.Twitch.recent,
                                    active: watching,
                                    favourite: fav
                                ) { watch(login) }
                                    .contextMenu {
                                        alongsideMenuItems(
                                            for: login,
                                            isWatching: watching,
                                            isFavorite: fav,
                                            alongsideLabel: alongsideLabel
                                        )
                                    }
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, Platform.isMac ? 22 : 16)
            .padding(.vertical, Platform.isMac ? 20 : 14)
            .frame(maxWidth: Platform.isMac ? .infinity : 1100, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        #if os(macOS)
        .toolbar {
            if !pane.fillsMacWindow {
                ToolbarItem(placement: .primaryAction) { macSearch }
                    .duoVisibilityPriority(.high)
                ToolbarItem(placement: .primaryAction) {
                    Button(Copy.Twitch.refreshChannels, systemImage: Symbol.Twitch.retry) {
                        Task { await store.load(force: true) }
                    }
                    .keyboardShortcut("r", modifiers: .command)
                    .help(Copy.Twitch.refreshChannels)
                }
            }
        }
        .onChange(of: pane.fillsMacWindow) { _, watching in
            if watching { searchFocused = false }
        }
        #endif
        .refreshable { await store.load(force: true) }
        .sheet(item: Binding(
            get: { pickingAlongsideFor.map(AlongsidePickTarget.init(login:)) },
            set: { pickingAlongsideFor = $0?.login }
        )) { target in
            TwitchAddSecondStreamSheet(
                model: model,
                excluding: [StreamAddress.canonicalKey(for: target.login)]
            ) { partner in
                store.setChatOnly(false)
                pane.open(.dualStream(primary: target.login, secondary: partner))
            }
            #if os(iOS)
            .presentationDetents([.medium, .large])
            #endif
        }
        .sheet(item: Binding(
            get: { browsingVODsFor.map(AlongsidePickTarget.init(login:)) },
            set: { browsingVODsFor = $0?.login }
        )) { target in
            TwitchChannelVODsSheet(
                model: model,
                channelLogin: target.login,
                channelDisplayName: store.displayName(for: target.login)
            ) { info in
                browsingVODsFor = nil
                let resume = vodStore.savedPosition(for: info.id)
                openVOD(TwitchVODAddress(videoID: info.id, startSeconds: resume))
            }
            #if os(iOS)
            .presentationDetents([.medium, .large])
            #endif
        }
    }

    #if os(macOS)
    private var macSearch: some View {
        HStack(spacing: 6) {
            Image(systemName: Symbol.Twitch.search)
                .foregroundStyle(.secondary)
            TextField(Copy.Mac.searchChannels, text: $query)
                .textFieldStyle(.plain)
                .focused($searchFocused)
                .onSubmit(openQuery)
                .accessibilityIdentifier("twitch.search")
            if !query.isEmpty {
                Button(Copy.Mac.clearSearch, systemImage: "xmark.circle.fill") {
                    query = ""
                    searchFocused = true
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 6)
        .frame(minWidth: 180, idealWidth: 280, maxWidth: 330)
        .background {
            Button(Copy.Mac.searchChannels) { searchFocused = true }
                .keyboardShortcut("f", modifiers: .command)
                .frame(width: 0, height: 0)
                .opacity(0)
                .accessibilityHidden(true)
                .allowsHitTesting(false)
        }
    }

    @ViewBuilder private var macDirectory: some View {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let live = favouritesOnly ? store.favorites.compactMap { store.streamInfo(for: $0.channel) } : store.following
        let filtered = live.filter { stream in
            term.isEmpty || stream.login.localizedCaseInsensitiveContains(term)
                || stream.displayName.localizedCaseInsensitiveContains(term)
                || stream.game.localizedCaseInsensitiveContains(term)
                || stream.title.localizedCaseInsensitiveContains(term)
        }
        HStack(spacing: 12) {
            Text(Copy.Mac.liveNow)
                .font(.title.bold())
            if !filtered.isEmpty {
                Text(filtered.count, format: .number)
                    .font(.headline.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            Picker(Copy.Mac.liveNow, selection: $favouritesOnly) {
                Text(Copy.Mac.following).tag(false)
                Text(Copy.Mac.favourites).tag(true)
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .fixedSize()
            .accessibilityIdentifier("twitch.mac.directory")
        }
        banner
        if !term.isEmpty { macDirectOpen }
        if !filtered.isEmpty {
            liveGrid(filtered, watchedKeys: activeLogins, favKeys: favoriteKeys, alongsideLabel: alongsideActionLabel)
        } else if store.session?.credentials != nil && !store.followingLoaded {
            ProgressView(Copy.Twitch.loading)
                .controlSize(.small)
                .frame(maxWidth: .infinity)
        } else if !term.isEmpty {
            Text(Copy.Mac.noResults).foregroundStyle(.secondary)
        } else if favouritesOnly && store.favorites.isEmpty {
            Label(Copy.Mac.noFavourites, systemImage: Symbol.Twitch.favourite)
                .foregroundStyle(.secondary)
        } else if store.session?.credentials != nil {
            Text(Copy.Twitch.noneLive).foregroundStyle(.secondary)
        }
        if favouritesOnly && term.isEmpty {
            if !store.favorites.isEmpty {
                favourites(watchedKeys: activeLogins, alongsideLabel: alongsideActionLabel)
            } else if store.offlineEmotes.globalEmoteCount > 0 || store.offlineEmotes.isSyncingGlobal {
                globalEmotesStrip
            }
        }
    }

    @ViewBuilder private var macDirectOpen: some View {
        if TwitchVODAddress.parse(query) != nil {
            Button(Copy.TwitchVOD.watchVOD, systemImage: Symbol.Twitch.vodPlay, action: openQuery)
        } else if let parsed = StreamAddress.parse(query) {
            HStack {
                Text(parsed.identifier)
                    .lineLimit(1)
                    .truncationMode(.middle)
                StreamPlatformBadge(platform: parsed.platform)
                Spacer(minLength: 8)
                if currentStreamItem != nil && !activeLogins.contains(canonicalKey(for: query)) {
                    Button(Copy.Mac.addStream, systemImage: Symbol.Twitch.watchAlongside) {
                        watchAlongside(query)
                        query = ""
                    }
                    .labelStyle(.iconOnly)
                    .help(alongsideActionLabel)
                }
                Button(Copy.Twitch.chatOnly, systemImage: Symbol.Twitch.chatOnly, action: openQueryChatOnly)
                    .help(Copy.Twitch.chatOnly)
                Button(Copy.Twitch.watch, systemImage: Symbol.Twitch.watchVideo, action: openQuery)
                    .buttonStyle(.borderedProminent)
                    .tint(TwitchChatPalette.twitch)
            }
        }
    }
    #endif

    private var search: some View {
        let parsedVOD = TwitchVODAddress.parse(query)
        let parsed = parsedVOD == nil ? StreamAddress.parse(query) : nil
        return HStack(spacing: 8) {
            Image(systemName: Symbol.Twitch.search).foregroundStyle(CobaltColor.caption)
            TextField(Copy.Twitch.searchPrompt, text: $query)
                .textFieldStyle(.plain)
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                .submitLabel(.go)
                #endif
                .onSubmit(openQuery)
                .accessibilityIdentifier("twitch.search")
            if parsedVOD != nil {
                Text(Copy.TwitchVOD.vodBadge)
                    .font(Font.cobalt(9.5, .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(TwitchChatPalette.twitch, in: Capsule())
                Button(Copy.TwitchVOD.watchVOD, action: openQuery)
                    .buttonStyle(.cobaltPrimary(fullWidth: false, compact: true))
                    .accessibilityIdentifier("twitch.search.watchVOD")
            } else if let parsed {
                if parsed.platform != .twitch {
                    StreamPlatformBadge(platform: parsed.platform)
                }
                Button(action: openQueryChatOnly) {
                    Label(Copy.Twitch.chatOnlyShort, systemImage: Symbol.Twitch.chatOnly)
                }
                .buttonStyle(.cobaltSecondary(fullWidth: false, compact: true))
                .help(Copy.Twitch.chatOnly)
                .accessibilityLabel(Copy.Twitch.chatOnly)
                .accessibilityIdentifier("twitch.search.chatOnly")
                Button(Copy.Twitch.open, action: openQuery)
                    .buttonStyle(.cobaltPrimary(fullWidth: false, compact: true))
            }
        }
        .padding(.leading, 13)
        .padding(.trailing, 6)
        .frame(minHeight: Metrics.hit)
        .background(CobaltColor.surface, in: Capsule())
        .overlay {
            Capsule().strokeBorder(CobaltColor.hairline, lineWidth: 0.75)
        }
    }

    private func openQuery() {
        if let vod = TwitchVODAddress.parse(query) {
            openVOD(vod)
            query = ""
            return
        }
        guard TwitchStore.login(from: query) != nil else { return }
        watch(query)
        query = ""
    }

    private func openVOD(_ vod: TwitchVODAddress) {
        vodStore.prepareOpen(vod)
        pane.open(.twitchVOD(vod.videoID))
    }

    private func openQueryChatOnly() {
        guard TwitchStore.login(from: query) != nil else { return }
        openChatOnly(query)
        query = ""
    }

    /// A channel opens in the pane with live video and chat.
    private func watch(_ name: String) {
        guard let login = TwitchStore.login(from: name) else { return }
        store.setChatOnly(false)
        pane.open(.stream(login))
    }

    /// Opens a channel directly in Chat Only mode (zero video playback, full-height live chat).
    private func openChatOnly(_ name: String) {
        guard let login = TwitchStore.login(from: name) else { return }
        store.setChatOnly(true)
        pane.open(.stream(login))
    }

    /// Promotes an active stream session by adding `name` (1->2->3->4), or asks for a 2nd stream if none is active yet.
    private func watchAlongside(_ name: String) {
        guard let login = TwitchStore.login(from: name) else { return }
        if let existing = currentStreamItem {
            let channels = existing.streamChannels
            if channels.contains(where: { StreamAddress.canonicalKey(for: $0) == login }) {
                pane.open(existing)
            } else if channels.count < PaneItem.maxSimultaneousStreams {
                if let next = existing.addingStream(login) { pane.open(next) }
            } else if let next = existing.replacingStream(at: PaneItem.maxSimultaneousStreams - 1, with: login) {
                pane.open(next)
            }
        } else {
            pickingAlongsideFor = login
        }
    }

    @ViewBuilder
    private func alongsideMenuItems(
        for login: String,
        isWatching: Bool,
        isFavorite: Bool,
        alongsideLabel: String
    ) -> some View {
        Button {
            watch(login)
        } label: {
            Label(Copy.Twitch.open, systemImage: Symbol.Twitch.tab)
        }
        Button {
            openChatOnly(login)
        } label: {
            Label(Copy.Twitch.chatOnly, systemImage: Symbol.Twitch.chatOnly)
        }
        if !isWatching {
            Button {
                watchAlongside(login)
            } label: {
                Label(alongsideLabel, systemImage: Symbol.Twitch.watchAlongside)
            }
        }
        if StreamAddress.platform(for: login) == .twitch {
            Button {
                browsingVODsFor = StreamAddress.parse(login)?.identifier ?? login
            } label: {
                Label(Copy.TwitchVOD.pastBroadcasts, systemImage: Symbol.Twitch.vod)
            }
        }
        Divider()
        Button {
            store.toggleFavorite(login)
        } label: {
            Label(
                isFavorite ? Copy.Twitch.unfavourite : Copy.Twitch.favourite,
                systemImage: isFavorite ? Symbol.Twitch.unfavourite : Symbol.Twitch.favourite
            )
        }
        if isFavorite {
            Button {
                store.syncFavoriteEmotes(channel: login, force: true)
            } label: {
                Label(Copy.Twitch.syncEmotes, systemImage: Symbol.Twitch.syncEmotes)
            }
        }
    }

    @ViewBuilder private var globalEmotesStrip: some View {
        let offline = store.offlineEmotes
        HStack(spacing: 8) {
            Image(systemName: Symbol.SevenTv.global)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(CobaltColor.caption)
            Text(Copy.Twitch.emotesGlobal)
                .font(Font.cobalt(12.5, .medium, relativeTo: .caption))
                .foregroundStyle(CobaltColor.caption)
            if offline.globalEmoteCount > 0 {
                Text("·")
                    .font(Font.cobalt(12, .medium))
                    .foregroundStyle(CobaltColor.caption.opacity(0.6))
                Text(Copy.Twitch.cachedEmotesCompact(offline.globalEmoteCount))
                    .font(Font.cobalt(11.5, .medium).monospacedDigit())
                    .foregroundStyle(CobaltColor.caption.opacity(0.85))
            }
            if offline.globalDiskBytes > 0 {
                Text("·")
                    .font(Font.cobalt(12, .medium))
                    .foregroundStyle(CobaltColor.caption.opacity(0.6))
                Text(Copy.Twitch.offlineCacheSummary(bytes: offline.globalDiskBytes))
                    .font(Font.cobalt(11.5, .medium).monospacedDigit())
                    .foregroundStyle(CobaltColor.caption.opacity(0.85))
            }
            Spacer(minLength: 0)
            Button {
                store.syncGlobalEmotes(force: true)
            } label: {
                HStack(spacing: 4) {
                    if offline.isSyncingGlobal {
                        ProgressView()
                            .controlSize(.mini)
                    } else {
                        Image(systemName: Symbol.Twitch.syncEmotes)
                            .font(.system(size: 11, weight: .semibold))
                    }
                    Text(offline.isSyncingGlobal ? Copy.Twitch.syncingEmotes : Copy.Twitch.syncAllEmotes)
                        .font(Font.cobalt(11.5, .semibold))
                }
                .foregroundStyle(CobaltColor.caption)
                .padding(.horizontal, 9)
                .frame(minHeight: 28)
                .background(CobaltColor.surface, in: Capsule())
                .overlay {
                    Capsule().strokeBorder(CobaltColor.hairline, lineWidth: 0.75)
                }
            }
            .buttonStyle(.plain)
            .disabled(offline.isSyncingGlobal)
            .accessibilityIdentifier("twitch.globalEmotes.sync")
        }
    }

    @ViewBuilder private func favourites(watchedKeys: Set<String>, alongsideLabel: String) -> some View {
        let offline = store.offlineEmotes
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text(Copy.Twitch.favourites)
                    .font(Font.cobalt(12.5, .medium, relativeTo: .caption))
                    .foregroundStyle(CobaltColor.caption)
                if offline.globalEmoteCount > 0 {
                    Text("·")
                        .font(Font.cobalt(12, .medium))
                        .foregroundStyle(CobaltColor.caption.opacity(0.6))
                    Text("\(Copy.Twitch.emotesGlobal) \(offline.globalEmoteCount)")
                        .font(Font.cobalt(11.5, .medium).monospacedDigit())
                        .foregroundStyle(CobaltColor.caption.opacity(0.85))
                }
                if offline.totalDiskBytes > 0 {
                    Text("·")
                        .font(Font.cobalt(12, .medium))
                        .foregroundStyle(CobaltColor.caption.opacity(0.6))
                    Text(Copy.Twitch.offlineCacheSummary(bytes: offline.totalDiskBytes))
                        .font(Font.cobalt(11.5, .medium).monospacedDigit())
                        .foregroundStyle(CobaltColor.caption.opacity(0.85))
                }
                Spacer(minLength: 0)
                Button {
                    store.syncFavoriteEmotes(force: true)
                } label: {
                    HStack(spacing: 4) {
                        if offline.isAnySyncing {
                            ProgressView()
                                .controlSize(.mini)
                        } else {
                            Image(systemName: Symbol.Twitch.syncEmotes)
                                .font(.system(size: 11, weight: .semibold))
                        }
                        Text(offline.isAnySyncing ? Copy.Twitch.syncingEmotes : Copy.Twitch.syncAllEmotes)
                            .font(Font.cobalt(11.5, .semibold))
                    }
                    .foregroundStyle(CobaltColor.caption)
                    .padding(.horizontal, 9)
                    .frame(minHeight: 28)
                    .background(CobaltColor.surface, in: Capsule())
                    .overlay {
                        Capsule().strokeBorder(CobaltColor.hairline, lineWidth: 0.75)
                    }
                }
                .buttonStyle(.plain)
                .disabled(offline.isAnySyncing)
                .accessibilityIdentifier("twitch.favourites.syncAll")
            }

            DuoAdaptiveGrid(minItemWidth: 220, spacing: 10, rowSpacing: 10, alignment: .leading) {
                ForEach(store.favorites) { fav in
                    let liveInfo = store.streamInfo(for: fav.channel)
                    let watching = watchedKeys.contains(fav.channel)
                    TwitchFavoriteCard(
                        favorite: fav,
                        live: liveInfo,
                        watching: watching,
                        syncing: offline.syncingChannels.contains(fav.channel),
                        progress: offline.progressByChannel[fav.channel],
                        onWatch: { watch(fav.channel) },
                        onChatOnly: { openChatOnly(fav.channel) },
                        onSync: { store.syncFavoriteEmotes(channel: fav.channel, force: true) }
                    )
                    .contextMenu {
                        alongsideMenuItems(
                            for: fav.channel,
                            isWatching: watching,
                            isFavorite: true,
                            alongsideLabel: alongsideLabel
                        )
                    }
                }
            }
        }
    }

    @ViewBuilder private var banner: some View {
        if store.needsReconnect {
            TwitchBanner(title: Copy.Twitch.reconnectTitle, message: Copy.Twitch.reconnectBody) { model.selectedTab = .stage }
        } else if store.needsChatScopes {
            TwitchBanner(title: Copy.Twitch.scopesTitle, message: Copy.Twitch.scopesBody) { model.selectedTab = .stage }
        } else if store.sessionLoaded, store.session?.credentials == nil {
            TwitchBanner(title: Copy.Twitch.readOnlyTitle, message: Copy.Twitch.readOnlyBody) { model.selectedTab = .stage }
        }
    }

    @ViewBuilder private func live(
        watchedKeys: Set<String>,
        favKeys: Set<String>,
        alongsideLabel: String
    ) -> some View {
        if store.session?.credentials != nil {
            section(Copy.Twitch.liveNow) {
                if !store.followingLoaded {
                    Text(Copy.Twitch.loading).foregroundStyle(CobaltColor.caption)
                } else if store.following.isEmpty {
                    Text(Copy.Twitch.noneLive).foregroundStyle(CobaltColor.caption)
                } else {
                    liveGrid(store.following, watchedKeys: watchedKeys, favKeys: favKeys, alongsideLabel: alongsideLabel)
                }
            }
        }
    }

    @ViewBuilder private func liveGrid(
        _ streams: [TwitchStreamInfo],
        watchedKeys: Set<String>,
        favKeys: Set<String>,
        alongsideLabel: String
    ) -> some View {
        let hasCurrentStream = currentStreamItem != nil
        DuoAdaptiveGrid(minItemWidth: Platform.isMac ? 246 : 250, spacing: 14, rowSpacing: 18, alignment: .leading) {
            ForEach(streams) { s in
                let key = canonicalKey(for: s.login)
                let watching = watchedKeys.contains(key)
                let fav = favKeys.contains(key)
                let canAddDual = hasCurrentStream && !watching
                TwitchStreamCard(
                    stream: s,
                    watching: watching,
                    chatOnly: watching && store.isChatOnly,
                    isFavorite: fav,
                    onWatch: { watch(s.login) },
                    onChatOnly: { openChatOnly(s.login) },
                    onToggleFavorite: {
                        store.toggleFavorite(s.login, displayName: s.displayName, platformUserID: s.userID)
                    },
                    onAddDual: canAddDual ? { watchAlongside(s.login) } : nil
                )
                .contextMenu {
                    alongsideMenuItems(
                        for: s.login,
                        isWatching: watching,
                        isFavorite: fav,
                        alongsideLabel: alongsideLabel
                    )
                }
            }
        }
    }

    private var continueWatchingSection: some View {
        section(Copy.TwitchVOD.continueWatching) {
            DuoAdaptiveGrid(minItemWidth: 220, spacing: 12, rowSpacing: 14, alignment: .leading) {
                ForEach(vodStore.continueWatching.prefix(8)) { record in
                    TwitchVODContinueCard(record: record) {
                        openVOD(TwitchVODAddress(videoID: record.id, startSeconds: record.positionSeconds))
                    }
                    .contextMenu {
                        Button {
                            openVOD(TwitchVODAddress(videoID: record.id, startSeconds: record.positionSeconds))
                        } label: {
                            Label(Copy.TwitchVOD.watchVOD, systemImage: Symbol.Twitch.vodPlay)
                        }
                        if !record.channelLogin.isEmpty {
                            Button {
                                browsingVODsFor = record.channelLogin
                            } label: {
                                Label(Copy.TwitchVOD.pastBroadcasts, systemImage: Symbol.Twitch.vod)
                            }
                        }
                        Divider()
                        Button(role: .destructive) {
                            vodStore.removeProgress(vodID: record.id)
                        } label: {
                            Label(Copy.TwitchVOD.removeContinue, systemImage: Symbol.delete)
                        }
                    }
                }
            }
        }
    }

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(Platform.isMac ? title.capitalized : title)
                .font(Platform.isMac ? .headline : Font.cobalt(12.5, .medium, relativeTo: .caption))
                .foregroundStyle(CobaltColor.caption)
            content()
        }
    }
}

private struct AlongsidePickTarget: Identifiable {
    let login: String
    var id: String { login }
}

private struct TwitchBanner: View {
    let title: String
    let message: String
    let openStudio: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(title, systemImage: Symbol.Twitch.warn)
                .font(Font.cobalt(14.5, .semibold))
                .foregroundStyle(CobaltColor.text)
            Text(message)
                .font(Font.cobalt(13.5))
                .foregroundStyle(CobaltColor.caption)
                .fixedSize(horizontal: false, vertical: true)
            Button(Copy.Twitch.openStudio, action: openStudio)
                .buttonStyle(.cobaltSecondary(fullWidth: false, compact: true))
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(TwitchChatPalette.twitch.opacity(0.1), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(TwitchChatPalette.twitch.opacity(0.35)))
    }
}

/// Compact brand pill shown on Kick and YouTube channel chips, search inputs, and pickers.
struct StreamPlatformBadge: View {
    let platform: StreamPlatform

    private var fill: Color {
        let rgb = platform.brandRGB
        return Color(
            red: Double((rgb >> 16) & 0xFF) / 255.0,
            green: Double((rgb >> 8) & 0xFF) / 255.0,
            blue: Double(rgb & 0xFF) / 255.0
        )
    }

    private var foreground: Color {
        platform == .kick ? .black : .white
    }

    var body: some View {
        Text(platform.badgeMark)
            .font(Font.cobalt(9.5, .semibold))
            .foregroundStyle(foreground)
            .padding(.horizontal, 5)
            .padding(.vertical, 1.5)
            .background(fill, in: Capsule())
            .accessibilityLabel(platform.displayName)
    }
}

private struct TwitchRecentChip: View {
    let login: String
    let icon: String
    var active = false
    var favourite = false
    let action: () -> Void

    var body: some View {
        let parsed = StreamAddress.parse(login)
        let platform = parsed?.platform ?? .twitch
        let label = parsed?.displayLabel ?? login.trimmingCharacters(in: .whitespacesAndNewlines)
        Button(action: action) {
            HStack(spacing: 6) {
                if platform != .twitch {
                    StreamPlatformBadge(platform: platform)
                }
                Label(label, systemImage: favourite ? Symbol.Twitch.favouriteFilled : icon)
                if active {
                    Circle()
                        .fill(TwitchChatPalette.twitch)
                        .frame(width: 6, height: 6)
                        .shadow(color: TwitchChatPalette.twitch.opacity(0.65), radius: 3)
                        .accessibilityHidden(true)
                }
            }
            .font(Font.cobalt(13.5, .medium))
            .padding(.horizontal, 12)
            .frame(minHeight: 34)
            .background(active ? TwitchChatPalette.twitch.opacity(0.14) : CobaltColor.surface, in: Capsule())
            .overlay {
                Capsule().strokeBorder(
                    active ? TwitchChatPalette.twitch.opacity(0.55) : CobaltColor.hairline,
                    lineWidth: active ? 1 : 0.75
                )
            }
        }
        .buttonStyle(.plain)
        .foregroundStyle(CobaltColor.text)
        .accessibilityValue(active ? Copy.Twitch.watchingNow : "")
    }
}

private struct TwitchFavoriteCard: View {
    let favorite: FavoriteStream
    let live: TwitchStreamInfo?
    var watching = false
    var syncing = false
    var progress: EmoteSyncProgress?
    let onWatch: () -> Void
    let onChatOnly: () -> Void
    let onSync: () -> Void

    private var statusLine: String {
        if syncing {
            if let progress, progress.total > 0 {
                return Copy.Twitch.syncingProgress(progress.cached, progress.total)
            }
            return Copy.Twitch.syncingEmotes
        }
        if !favorite.supportsSevenTv {
            return favorite.platform.lowercaseName
        }
        if favorite.lastSyncedAt == nil {
            return Copy.Twitch.waitingToSync
        }
        return Copy.Twitch.cachedEmotes(favorite.emoteCount, animated: favorite.animatedEmoteCount)
    }

    var body: some View {
        HStack(spacing: 10) {
            Button(action: onWatch) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        if let live {
                            Circle()
                                .fill(Color.red)
                                .frame(width: 6.5, height: 6.5)
                                .shadow(color: .red.opacity(0.75), radius: 2.5)
                                .accessibilityHidden(true)
                            Text(live.displayName)
                                .font(Font.cobalt(14, .semibold))
                                .foregroundStyle(CobaltColor.text)
                                .lineLimit(1)
                            Text(Copy.Twitch.viewers(live.viewers))
                                .font(Font.cobalt(11, .semibold).monospacedDigit())
                                .foregroundStyle(CobaltColor.caption)
                                .lineLimit(1)
                        } else {
                            if favorite.platform != .twitch {
                                StreamPlatformBadge(platform: favorite.platform)
                            }
                            Text(favorite.displayName)
                                .font(Font.cobalt(14, .semibold))
                                .foregroundStyle(CobaltColor.text)
                                .lineLimit(1)
                        }
                        if watching {
                            Circle()
                                .fill(TwitchChatPalette.twitch)
                                .frame(width: 6, height: 6)
                                .accessibilityHidden(true)
                        }
                        Spacer(minLength: 0)
                    }

                    HStack(spacing: 5) {
                        if syncing {
                            ProgressView()
                                .controlSize(.mini)
                        } else if favorite.isFullyCached && favorite.emoteCount > 0 {
                            Image(systemName: Symbol.Twitch.offlineEmotes)
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(CobaltColor.success)
                        } else {
                            Image(systemName: Symbol.Twitch.favouriteFilled)
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(.yellow)
                        }
                        Text(statusLine)
                            .font(Font.cobalt(11.5).monospacedDigit())
                            .foregroundStyle(CobaltColor.caption)
                            .lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button(action: onChatOnly) {
                Image(systemName: Symbol.Twitch.chatOnly)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(CobaltColor.caption)
                    .frame(width: 32, height: 32)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(Copy.Twitch.chatOnly)
            .accessibilityLabel("\(Copy.Twitch.chatOnly) \(favorite.displayName)")
            .accessibilityIdentifier("twitch.favourite.chatOnly.\(favorite.channel)")

            if favorite.supportsSevenTv {
                Button(action: onSync) {
                    Image(systemName: Symbol.Twitch.syncEmotes)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(CobaltColor.caption)
                        .frame(width: 32, height: 32)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(syncing)
                .opacity(syncing ? 0.4 : 1)
                .accessibilityLabel(Copy.Twitch.syncEmotes)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(watching ? TwitchChatPalette.twitch.opacity(0.12) : CobaltColor.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(
                    watching ? TwitchChatPalette.twitch.opacity(0.55) : CobaltColor.hairline,
                    lineWidth: watching ? 1.25 : 0.75
                )
        }
        .accessibilityIdentifier("twitch.favourite.\(favorite.channel)")
    }
}

private struct TwitchStreamCard: View {
    let stream: TwitchStreamInfo
    var watching = false
    var chatOnly = false
    var isFavorite = false
    let onWatch: () -> Void
    let onChatOnly: () -> Void
    let onToggleFavorite: () -> Void
    var onAddDual: (() -> Void)? = nil

    private var uptimeText: String? {
        guard let started = stream.startedAt else { return nil }
        let elapsed = max(0, Int(Date.now.timeIntervalSince(started)))
        guard elapsed >= 60 else { return nil }
        let hours = elapsed / 3600
        let minutes = (elapsed % 3600) / 60
        if hours > 0 { return "\(hours)h \(minutes)m" }
        return "\(minutes)m"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            ZStack {
                Button(action: onWatch) {
                    ZStack {
                        Rectangle().fill(CobaltColor.frameBase)
                        if let url = stream.thumbnail { StillImage(url: url) }

                        VStack(spacing: 0) {
                            Spacer(minLength: 0)
                            MediaEdgeVignette(edge: .bottom, height: 48, intensity: 0.48)
                        }
                        .allowsHitTesting(false)

                        VStack(spacing: 0) {
                            HStack(spacing: 6) {
                                HStack(spacing: 5) {
                                    Circle()
                                        .fill(Color.red)
                                        .frame(width: 6, height: 6)
                                        .shadow(color: .red.opacity(0.75), radius: 2.5)
                                    Text(Copy.Twitch.live.uppercased())
                                        .font(.system(size: 10, weight: .bold))
                                    Text("·")
                                        .font(.system(size: 10, weight: .semibold))
                                        .opacity(0.65)
                                    Text(Copy.Twitch.viewers(stream.viewers))
                                        .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                                }
                                .foregroundStyle(.white)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .mediaGlassCapsule(interactive: false)

                                if watching {
                                    Text(chatOnly ? Copy.Twitch.chatOnly : Copy.Twitch.watchingNow)
                                        .font(.system(size: 10, weight: .semibold))
                                        .foregroundStyle(.white)
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 4)
                                        .mediaGlassCapsule(interactive: false, tint: TwitchChatPalette.twitch)
                                }
                                Spacer(minLength: 0)
                            }

                            Spacer(minLength: 0)

                            if let uptimeText {
                                HStack {
                                    Text(uptimeText)
                                        .font(.system(size: 10, weight: .semibold).monospacedDigit())
                                        .foregroundStyle(.white.opacity(0.92))
                                        .padding(.horizontal, 7)
                                        .padding(.vertical, 3)
                                        .mediaGlassCapsule(interactive: false)
                                    Spacer(minLength: 0)
                                }
                            }
                        }
                        .padding(8)
                    }
                    .aspectRatio(16 / 9, contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(
                                watching ? TwitchChatPalette.twitch : Color.white.opacity(0.10),
                                lineWidth: watching ? 2 : 0.75
                            )
                    }
                }
                .buttonStyle(.plain)

                // Sibling button (never nested inside the watch button) for 1-tap favourite & offline 7TV emote caching.
                VStack {
                    HStack {
                        Spacer(minLength: 0)
                        Button(action: onToggleFavorite) {
                            Image(systemName: isFavorite ? Symbol.Twitch.favouriteFilled : Symbol.Twitch.favourite)
                                .font(.system(size: 12.5, weight: .semibold))
                                .foregroundStyle(isFavorite ? .yellow : .white)
                                .frame(width: 30, height: 30)
                                .mediaGlassCircle(tint: isFavorite ? Color.yellow.opacity(0.28) : nil)
                                .frame(minWidth: Metrics.hit, minHeight: Metrics.hit, alignment: .topTrailing)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(isFavorite ? "\(Copy.Twitch.unfavourite) \(stream.displayName)" : "\(Copy.Twitch.favourite) \(stream.displayName)")
                        .accessibilityIdentifier("twitch.card.favourite.\(stream.login)")
                        .padding(6)
                    }
                    Spacer(minLength: 0)
                }

                // Sibling buttons (never nested inside the watch button) for 1-tap Chat Only and dual-stream promotion.
                VStack {
                    Spacer(minLength: 0)
                    HStack(spacing: 4) {
                        Spacer(minLength: 0)
                        Button(action: onChatOnly) {
                            Image(systemName: Symbol.Twitch.chatOnly)
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(.white)
                                .frame(width: 30, height: 30)
                                .mediaGlassCircle()
                                .frame(minWidth: Metrics.hit, minHeight: Metrics.hit, alignment: .bottomTrailing)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help(Copy.Twitch.chatOnly)
                        .accessibilityLabel("\(Copy.Twitch.chatOnly) \(stream.displayName)")
                        .accessibilityIdentifier("twitch.card.chatOnly.\(stream.login)")

                        if let onAddDual {
                            Button(action: onAddDual) {
                                HStack(spacing: 4) {
                                    Image(systemName: Symbol.Twitch.addStream)
                                        .font(.system(size: 10.5, weight: .bold))
                                    Text("Dual")
                                        .font(Font.cobalt(11, .semibold))
                                }
                                .foregroundStyle(.white)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .mediaGlassCapsule()
                                .frame(minWidth: Metrics.hit, minHeight: Metrics.hit, alignment: .bottomTrailing)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("\(Copy.Twitch.watchAlongside) \(stream.displayName)")
                            .accessibilityIdentifier("twitch.card.addDual.\(stream.login)")
                        }
                    }
                    .padding(6)
                }
            }

            Button(action: onWatch) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(stream.displayName)
                        .font(Platform.isMac ? .headline : Font.cobalt(14.5, .semibold))
                        .foregroundStyle(CobaltColor.text)
                    Text(stream.title)
                        .font(Platform.isMac ? .body : Font.cobalt(13))
                        .foregroundStyle(CobaltColor.caption)
                        .lineLimit(2)
                    if !stream.game.isEmpty {
                        Text(stream.game)
                            .font(Platform.isMac ? .callout : Font.cobalt(12, .medium))
                            .foregroundStyle(TwitchChatPalette.twitch)
                            .lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }
}

private struct TwitchVODContinueCard: View {
    let record: TwitchVODProgressRecord
    let onResume: () -> Void

    var body: some View {
        Button(action: onResume) {
            VStack(alignment: .leading, spacing: 7) {
                ZStack {
                    Rectangle().fill(CobaltColor.frameBase)
                    if let url = record.thumbnailURL { StillImage(url: url) }

                    VStack(spacing: 0) {
                        Spacer(minLength: 0)
                        MediaEdgeVignette(edge: .bottom, height: 42, intensity: 0.52)
                    }
                    .allowsHitTesting(false)

                    VStack(spacing: 0) {
                        HStack {
                            Text(Copy.TwitchVOD.resumeAt(TwitchVODAddress.formatClock(record.positionSeconds)))
                                .font(.system(size: 10, weight: .semibold).monospacedDigit())
                                .foregroundStyle(.white)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3.5)
                                .mediaGlassCapsule(interactive: false)
                            Spacer(minLength: 0)
                            if record.durationSeconds > 0 {
                                Text(TwitchVODAddress.formatClock(record.durationSeconds))
                                    .font(.system(size: 10, weight: .semibold).monospacedDigit())
                                    .foregroundStyle(.white.opacity(0.92))
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 3)
                                    .mediaGlassCapsule(interactive: false)
                            }
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(7)

                    VStack(spacing: 0) {
                        Spacer(minLength: 0)
                        GeometryReader { geo in
                            ZStack(alignment: .leading) {
                                Rectangle().fill(.white.opacity(0.22))
                                Rectangle()
                                    .fill(TwitchChatPalette.twitch)
                                    .frame(width: geo.size.width * CGFloat(record.fraction))
                            }
                        }
                        .frame(height: 3)
                    }
                }
                .aspectRatio(16 / 9, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.10), lineWidth: 0.75)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(record.channelDisplayName)
                        .font(Font.cobalt(13.5, .semibold))
                        .foregroundStyle(CobaltColor.text)
                        .lineLimit(1)
                    if !record.title.isEmpty {
                        Text(record.title)
                            .font(Font.cobalt(12.5))
                            .foregroundStyle(CobaltColor.caption)
                            .lineLimit(2)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("twitch.vod.continue.\(record.id)")
    }
}
