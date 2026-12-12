import CobaltKit
import Observation
import SwiftUI

// 10-foot Apple TV 7TV Emote Manager & Browser.
// Full parity with iOS (`SevenTvScreen`, `SevenTvGlobalSetView`, `SevenTvAddToSetSheet`, `SevenTvUploadPage`,
// `SevenTvSetScreen`), supporting both linked 7TV accounts (channel sets, live set switching, create/rename set,
// search-and-add, owned emotes, upload from Capystore library) and unlinked/browse-only mode (7TV search, global
// emotes, and save to Capystore library).

@MainActor
private final class TVSevenTvSetModelCache {
    private var models: [String: SevenTvSetModel] = [:]

    func model(store: SevenTvStore, setID: String, channelID: String) -> SevenTvSetModel {
        let key = "\(channelID)/\(setID)"
        if let existing = models[key] {
            return existing
        }
        let created = store.openSet(setID, channelID: channelID)
        models[key] = created
        return created
    }

    func reset() {
        models.removeAll()
    }
}

struct TVSevenTvScreen: View {
    let appModel: AppModel
    let isSignedIn: Bool
    let onOpenAccount: () -> Void

    enum Segment: String, CaseIterable, Identifiable {
        case sets = "Sets"
        case search = "Search"
        case global = "Global"
        case uploads = "Uploads & Owned"

        var id: String { rawValue }

        var symbol: String {
            switch self {
            case .sets: "square.grid.2x2.fill"
            case .search: "magnifyingglass"
            case .global: "globe"
            case .uploads: "arrow.up.circle.fill"
            }
        }
    }

    private struct OpenedSet: Identifiable {
        let id: String
        let channelID: String
        let model: SevenTvSetModel
    }

    private struct RenameSetTarget: Identifiable {
        let id: String
        let channelID: String
        let initialName: String
    }

    private struct InspectTarget: Identifiable {
        let id = UUID()
        let hit: EmoteHit
        var zeroWidth: Bool = false
        var isPrivate: Bool = false
        var pending: Bool = false
        var subtitle: String? = nil
        var owned: SevenTvOwnedEmote? = nil
        var useTargetSet: Bool = false
    }

    private struct UploadTarget: Identifiable {
        let id: String
        let upload: SevenTvUploadModel
        let previewURL: URL?
    }

    private struct LibraryUploadCandidate: Identifiable, Equatable {
        let file: LibraryFile
        let title: String?
        let isAnimated: Bool

        var id: String { file.id }

        var label: String {
            if let title, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return title
            }
            return MediaTitle.stripExtension(file.name)
        }
    }

    private struct SearchKey: Equatable {
        let query: String
        let sort: EmoteSort
    }

    @State private var segment: Segment = .sets
    @State private var userPickedSegment = false
    @State private var setCache = TVSevenTvSetModelCache()
    @State private var targetSetID: String?

    // Presentations
    @State private var openedSet: OpenedSet?
    @State private var renameSetTarget: RenameSetTarget?
    @State private var renameSetDraft = ""
    @State private var showCreateSetSheet = false
    @State private var newSetName = ""
    @State private var showTargetSetPicker = false
    @State private var inspectedEmote: InspectTarget?
    @State private var uploadTarget: UploadTarget?

    // Feedback
    @State private var statusMessage: String?
    @State private var statusIsError = false
    @State private var busySetIDs: Set<String> = []
    @State private var isCreatingSet = false

    // Search state
    @State private var searchQuery = ""
    @State private var searchSort: EmoteSort = .top
    @State private var searchAnimatedOnly = false
    @State private var searchHits: [EmoteHit] = []
    @State private var searchPage = 1
    @State private var searchHasMore = false
    @State private var searchLoading = false
    @State private var searchLoadingMore = false
    @State private var searchFailed = false
    @State private var searchToken = 0

    // Global state
    @State private var globalSet: OfflineEmoteSet?
    @State private var globalFilter = ""
    @State private var globalAnimatedOnly = false

    // Uploads library filter
    @State private var libraryAnimatedOnly = true

    private static let fiveColumns: [GridItem] = Array(
        repeating: GridItem(.flexible(), spacing: 26, alignment: .top),
        count: 5
    )

    private static let setCardColumns: [GridItem] = Array(
        repeating: GridItem(.flexible(), spacing: 28, alignment: .top),
        count: 3
    )

    private static let searchSorts: [EmoteSort] = [
        .top, .trendingDaily, .trendingWeekly, .trendingMonthly,
        .topDaily, .topWeekly, .topMonthly, .new, .global,
    ]

    private var store: SevenTvStore { appModel.sevenTv }
    private var isLinkedAndHealthy: Bool {
        isSignedIn && store.isLinked && store.status?.needsRelink != true
    }
    private var selectedChannel: SevenTvChannelInfo? { store.selectedChannel }
    private var channelSets: [SevenTvSetRow] {
        selectedChannel.map { store.sets(of: $0.id) } ?? []
    }
    private var liveSet: SevenTvSetRow? {
        channelSets.first { $0.live }
    }
    private var targetSet: SevenTvSetRow? {
        if let id = targetSetID, let found = channelSets.first(where: { $0.id == id }) {
            return found
        }
        return liveSet ?? channelSets.first
    }
    private var targetSetModel: SevenTvSetModel? {
        guard let channel = selectedChannel, let target = targetSet else { return nil }
        return setCache.model(store: store, setID: target.id, channelID: channel.id)
    }

    private var sharedSetModels: @MainActor (String, String) -> SevenTvSetModel {
        { [store, setCache] setID, channelID in
            setCache.model(store: store, setID: setID, channelID: channelID)
        }
    }

    // MARK: - Body

    var body: some View {
        ZStack {
            TVColor.bg.ignoresSafeArea()

            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 30) {
                    topBar

                    if !isSignedIn {
                        signedOutBanner
                    } else if !isLinkedAndHealthy && store.state != .loading && store.state != .idle {
                        unlinkedBanner
                    }

                    if let statusMessage {
                        TVSevenTvStatusBanner(text: statusMessage, isError: statusIsError)
                    }

                    segmentContent
                }
                .padding(.horizontal, 80)
                .padding(.top, 36)
                .padding(.bottom, 96)
            }
        }
        .task(id: isSignedIn) {
            if isSignedIn {
                await store.load()
                if !isLinkedAndHealthy && !userPickedSegment {
                    segment = .search
                }
            } else if !userPickedSegment {
                segment = .global
            }
        }
        .task(id: appModel.twitch.offlineEmotes.globalSyncedAt) {
            globalSet = await appModel.twitch.cachedGlobalEmoteSet()
            if globalSet == nil && !appModel.twitch.offlineEmotes.isSyncingGlobal {
                appModel.twitch.syncGlobalEmotes(force: false)
            }
        }
        .task(id: SearchKey(query: searchQuery, sort: searchSort)) {
            guard isSignedIn else { return }
            if segment == .search || !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                await runSearch()
            }
        }
        .onChange(of: segment) { _, next in
            if next == .search && isSignedIn && searchHits.isEmpty && !searchLoading {
                Task { await runSearch() }
            }
            if next == .global && globalSet == nil && !appModel.twitch.offlineEmotes.isSyncingGlobal {
                appModel.twitch.syncGlobalEmotes(force: true)
            }
        }
        .fullScreenCover(item: $openedSet) { item in
            TVSevenTvSetDetailView(
                appModel: appModel,
                emoteSet: item.model,
                isSignedIn: isSignedIn,
                setModels: sharedSetModels,
                onAddEmotes: {
                    targetSetID = item.id
                    openedSet = nil
                    userPickedSegment = true
                    segment = .search
                },
                onClose: {
                    openedSet = nil
                }
            )
        }
        .sheet(item: $inspectedEmote) { target in
            let activeTarget: (row: SevenTvSetRow, model: SevenTvSetModel)? = {
                guard target.useTargetSet, isLinkedAndHealthy, let row = targetSet, let model = targetSetModel else {
                    return nil
                }
                return (row, model)
            }()
            TVSevenTvEmoteInspectSheet(
                appModel: appModel,
                hit: target.hit,
                isSignedIn: isSignedIn,
                zeroWidth: target.zeroWidth,
                isPrivate: target.isPrivate,
                pending: target.pending,
                subtitle: target.subtitle,
                targetSet: activeTarget,
                setModels: sharedSetModels,
                customPicker: target.owned.map { owned in
                    { store.addToSetPicker(for: owned, setModel: sharedSetModels) }
                }
            )
        }
        .sheet(item: $uploadTarget) { target in
            TVSevenTvUploadSheet(
                upload: target.upload,
                previewURL: target.previewURL,
                setModels: sharedSetModels
            )
        }
        .sheet(item: $renameSetTarget) { target in
            renameSetSheet(for: target)
        }
        .sheet(isPresented: $showCreateSetSheet) {
            createSetSheet
        }
        .sheet(isPresented: $showTargetSetPicker) {
            targetSetPickerSheet
        }
    }

    // MARK: - Top Bar

    private var topBar: some View {
        VStack(alignment: .leading, spacing: 22) {
            HStack(alignment: .center, spacing: 20) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("7TV Emotes")
                        .font(TVFont.mono(42, weight: .semibold))
                        .foregroundStyle(TVColor.text)
                    Text("Manage your 7TV channel sets, search & save emotes, browse Global emotes, and upload from Capystore.")
                        .font(TVFont.mono(19))
                        .foregroundStyle(TVColor.caption)
                }

                Spacer()

                if isSignedIn, let account = store.account, store.isLinked {
                    linkedAccountPill(account: account)
                }

                TVSevenTvPill(title: "Refresh", symbol: "arrow.clockwise") {
                    refreshAll()
                }
            }

            // Channel switcher chips (when linked with 1+ channels)
            if isLinkedAndHealthy && !store.channels.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 12) {
                        Text("CHANNELS")
                            .font(TVFont.mono(15, weight: .semibold))
                            .foregroundStyle(TVColor.caption)
                            .padding(.trailing, 4)

                        ForEach(store.channels) { channel in
                            TVChannelChip(
                                channel: channel,
                                isSelected: channel.id == selectedChannel?.id
                            ) {
                                targetSetID = nil
                                Task { await store.select(channelID: channel.id) }
                            }
                        }
                    }
                    .padding(.vertical, 6)
                    .padding(.horizontal, 4)
                }
            }

            // Segment pills
            HStack(spacing: 14) {
                ForEach(Segment.allCases) { seg in
                    TVSevenTvPill(
                        title: seg.rawValue,
                        symbol: seg.symbol,
                        active: segment == seg
                    ) {
                        userPickedSegment = true
                        segment = seg
                    }
                }
                Spacer()
            }
        }
    }

    private func linkedAccountPill(account: SevenTvUser) -> some View {
        let expiresSoon = account.expiresSoon(now: store.now()) || account.status == .relink
        return HStack(spacing: 14) {
            ZStack {
                Circle().fill(TVColor.elevated)
                if let avatarURL = account.avatarURL {
                    TVRemoteImage(url: avatarURL, maxPixel: 120, contentMode: .fill, showPlaceholder: false)
                } else {
                    Image(systemName: "person.fill")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(TVColor.caption)
                }
            }
            .frame(width: 44, height: 44)
            .clipShape(Circle())

            VStack(alignment: .leading, spacing: 2) {
                Text(account.name.isEmpty ? "7TV Account" : account.name)
                    .font(TVFont.mono(19, weight: .semibold))
                    .foregroundStyle(TVColor.text)
                    .lineLimit(1)
                Text(TVSevenTvCopy.expirySummary(for: account, now: store.now()))
                    .font(TVFont.mono(14, weight: .medium))
                    .foregroundStyle(expiresSoon ? TVColor.warning : TVColor.success)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
        .background(TVColor.surface, in: Capsule())
        .overlay(
            Capsule()
                .strokeBorder(expiresSoon ? TVColor.warning.opacity(0.55) : Color.white.opacity(0.14), lineWidth: 1.5)
        )
    }

    private var signedOutBanner: some View {
        HStack(spacing: 24) {
            Image(systemName: "person.crop.circle.badge.exclamationmark")
                .font(.system(size: 40, weight: .light))
                .foregroundStyle(TVColor.focus)
            VStack(alignment: .leading, spacing: 6) {
                Text("Sign in to Capystore for full 7TV management")
                    .font(TVFont.mono(22, weight: .semibold))
                    .foregroundStyle(TVColor.text)
                Text("Sign in with QR code to manage your 7TV channel sets, search 7TV, and save emotes to your library. Global 7TV emotes are available below right now.")
                    .font(TVFont.mono(17))
                    .foregroundStyle(TVColor.caption)
            }
            Spacer()
            TVSevenTvPill(title: "Sign In", symbol: "qrcode", emphasized: true) {
                onOpenAccount()
            }
        }
        .padding(24)
        .background(TVColor.surface, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .strokeBorder(TVColor.focus.opacity(0.45), lineWidth: 1.5)
        )
    }

    private var unlinkedBanner: some View {
        let needsRelink = store.status?.needsRelink == true
        let message: String = if needsRelink {
            "Your 7TV session expired. Re-link your 7TV account on iPhone, Mac, or web to manage channel sets — you can still search 7TV emotes and save them to your library here."
        } else if case .failed(let error) = store.state, store.status == nil {
            TVSevenTvCopy.message(for: error)
        } else {
            "Link your 7TV account on iPhone, Mac, or web to manage channel sets — you can still search 7TV emotes and save them to your library here."
        }
        return HStack(spacing: 20) {
            Image(systemName: needsRelink ? "exclamationmark.triangle.fill" : "link.badge.plus")
                .font(.system(size: 34, weight: .medium))
                .foregroundStyle(needsRelink ? TVColor.warning : TVColor.focus)
            VStack(alignment: .leading, spacing: 4) {
                Text(needsRelink ? "7TV Re-Link Required" : "7TV Account Not Linked")
                    .font(TVFont.mono(21, weight: .semibold))
                    .foregroundStyle(TVColor.text)
                Text(message)
                    .font(TVFont.mono(17))
                    .foregroundStyle(TVColor.caption)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            TVSevenTvPill(title: "Check Link", symbol: "arrow.clockwise") {
                Task { await store.load() }
            }
        }
        .padding(22)
        .background(TVColor.surface, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .strokeBorder((needsRelink ? TVColor.warning : TVColor.focus).opacity(0.45), lineWidth: 1.5)
        )
    }

    // MARK: - Segment Switcher Content

    @ViewBuilder
    private var segmentContent: some View {
        switch segment {
        case .sets:
            setsSegmentView
        case .search:
            searchSegmentView
        case .global:
            globalSegmentView
        case .uploads:
            uploadsAndOwnedSegmentView
        }
    }

    // MARK: - 1. Sets Segment

    @ViewBuilder
    private var setsSegmentView: some View {
        if !isSignedIn {
            browseOnlyPrompt(
                title: "Channel Sets Require Sign-In",
                bodyText: "Sign in to your Capystore account to manage your linked 7TV channel sets, or switch to the Global tab to browse 7TV Global emotes."
            )
        } else if !isLinkedAndHealthy {
            if store.state == .loading || store.state == .idle {
                loadingBlock("Loading 7TV account…")
            } else {
                browseOnlyPrompt(
                    title: "Manage Sets Once Linked",
                    bodyText: "Link your 7TV account on iPhone, Mac, or web to view, rename, switch live sets, and edit channel emotes. In the meantime, try Search or Global!"
                )
            }
        } else if let channel = selectedChannel {
            let sets = store.sets(of: channel.id)
            let state = store.setsState(of: channel.id)

            switch state {
            case .loading where sets.isEmpty, .idle where sets.isEmpty:
                loadingBlock("Loading sets for \(channel.name)…")
            case .failed(let error) where sets.isEmpty:
                VStack(spacing: 18) {
                    TVSevenTvStatusBanner(text: TVSevenTvCopy.message(for: error), isError: true)
                    TVSevenTvPill(title: "Retry", symbol: "arrow.clockwise", emphasized: true) {
                        Task { await store.loadSets(channelID: channel.id) }
                    }
                }
            default:
                VStack(alignment: .leading, spacing: 34) {
                    // Prominent Live Set hero
                    if let live = liveSet {
                        let liveModel = setCache.model(store: store, setID: live.id, channelID: channel.id)
                        TVLiveSetHeroCard(
                            row: live,
                            channel: channel,
                            emoteSet: liveModel,
                            onOpen: {
                                openedSet = OpenedSet(id: live.id, channelID: channel.id, model: liveModel)
                            },
                            onRename: {
                                renameSetDraft = live.name
                                renameSetTarget = RenameSetTarget(id: live.id, channelID: channel.id, initialName: live.name)
                            },
                            onAddEmotes: {
                                targetSetID = live.id
                                userPickedSegment = true
                                segment = .search
                            }
                        )
                    } else {
                        HStack(spacing: 16) {
                            Image(systemName: "bolt.slash")
                                .font(.system(size: 28))
                                .foregroundStyle(TVColor.caption)
                            Text(sets.isEmpty ? "No emote sets found on \(channel.name)." : "No set is currently live on \(channel.name). Pick any set below and select Make Live.")
                                .font(TVFont.mono(20))
                                .foregroundStyle(TVColor.caption)
                        }
                        .padding(24)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(TVColor.surface, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                    }

                    // Other Sets header + "+ New Set" button
                    let others = sets.filter { !$0.live }
                    HStack(alignment: .center, spacing: 18) {
                        Text(others.isEmpty ? "CHANNEL SETS" : "OTHER SETS (\(others.count))")
                            .font(TVFont.mono(18, weight: .semibold))
                            .foregroundStyle(TVColor.caption)
                        Spacer()
                        if channel.can.createSets {
                            TVSevenTvPill(
                                title: isCreatingSet ? "Creating…" : "+ New Set",
                                symbol: "folder.badge.plus",
                                emphasized: true,
                                disabled: isCreatingSet
                            ) {
                                newSetName = ""
                                showCreateSetSheet = true
                            }
                        }
                    }

                    if !others.isEmpty {
                        LazyVGrid(columns: Self.setCardColumns, spacing: 28) {
                            ForEach(others) { row in
                                TVOtherSetCard(
                                    row: row,
                                    canManage: channel.can.manageSets,
                                    canMakeLive: channel.can.makeLive,
                                    isBusy: busySetIDs.contains(row.id),
                                    onOpen: {
                                        let m = setCache.model(store: store, setID: row.id, channelID: channel.id)
                                        openedSet = OpenedSet(id: row.id, channelID: channel.id, model: m)
                                    },
                                    onMakeLive: {
                                        makeSetLive(row, channelID: channel.id)
                                    },
                                    onRename: {
                                        renameSetDraft = row.name
                                        renameSetTarget = RenameSetTarget(id: row.id, channelID: channel.id, initialName: row.name)
                                    }
                                )
                            }
                        }
                    }
                }
            }
        } else {
            Text("No 7TV channels are available on this linked account.")
                .font(TVFont.mono(22))
                .foregroundStyle(TVColor.caption)
                .padding(.vertical, 60)
        }
    }

    // MARK: - 2. Search Segment

    @ViewBuilder
    private var searchSegmentView: some View {
        if !isSignedIn {
            browseOnlyPrompt(
                title: "Sign In to Search 7TV",
                bodyText: "7TV search runs through your Capystore server. Sign in with QR code, or switch to the Global tab to browse 7TV Global emotes right away."
            )
        } else {
            let visibleHits = searchAnimatedOnly ? searchHits.filter(\.animated) : searchHits
            let targetMembers: Set<String> = targetSetModel?.memberIDs ?? []

            VStack(alignment: .leading, spacing: 24) {
                // Target set banner when linked
                if isLinkedAndHealthy, let target = targetSet {
                    HStack(spacing: 16) {
                        Image(systemName: "target")
                            .font(.system(size: 22, weight: .semibold))
                            .foregroundStyle(TVColor.focus)
                        Text("Adding to:")
                            .font(TVFont.mono(19))
                            .foregroundStyle(TVColor.caption)
                        Text(target.name)
                            .font(TVFont.mono(22, weight: .semibold))
                            .foregroundStyle(TVColor.text)
                        if target.live {
                            TVSevenTvTag(text: "LIVE", tint: TVColor.success, filled: true)
                        }
                        Text("· \(TVSevenTvCopy.count(target.count, capacity: target.capacity))")
                            .font(TVFont.mono(17))
                            .foregroundStyle(TVColor.caption)
                            .monospacedDigit()
                        Spacer()
                        if channelSets.count > 1 {
                            TVSevenTvPill(title: "Change Set", symbol: "arrow.left.arrow.right") {
                                showTargetSetPicker = true
                            }
                        }
                    }
                    .padding(.horizontal, 24)
                    .padding(.vertical, 16)
                    .background(TVColor.surface, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 20, style: .continuous)
                            .strokeBorder(TVColor.focus.opacity(0.35), lineWidth: 1.5)
                    )
                    .task(id: target.id) {
                        if let model = targetSetModel {
                            if model.state != .loaded { await model.load() }
                            await model.loadEverything()
                        }
                    }
                }

                // Search input + Animated Only toggle
                HStack(spacing: 16) {
                    HStack(spacing: 12) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 20, weight: .semibold))
                            .foregroundStyle(TVColor.caption)
                        TextField("Search 7TV emotes (e.g. catJAM, KEKW, Pepe)…", text: $searchQuery)
                            .font(TVFont.mono(22))
                            .autocorrectionDisabled()
                            .onSubmit {
                                Task { await runSearch(immediate: true) }
                            }
                    }
                    .frame(maxWidth: 740)

                    if !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        TVSevenTvPill(title: "Clear", symbol: "xmark.circle.fill") {
                            searchQuery = ""
                        }
                    }

                    TVSevenTvPill(
                        title: "Animated Only",
                        symbol: "sparkles",
                        active: searchAnimatedOnly
                    ) {
                        searchAnimatedOnly.toggle()
                    }

                    if searchLoading {
                        ProgressView()
                    }
                    Spacer()
                }

                // Sort chips
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 12) {
                        ForEach(Self.searchSorts) { option in
                            TVSevenTvPill(
                                title: TVSevenTvCopy.sortLabel(option),
                                active: searchSort == option
                            ) {
                                searchSort = option
                            }
                        }
                    }
                    .padding(.vertical, 6)
                    .padding(.horizontal, 4)
                }

                // Results grid
                if searchLoading && searchHits.isEmpty {
                    loadingBlock("Searching 7TV…")
                } else if searchFailed && searchHits.isEmpty {
                    VStack(spacing: 18) {
                        TVSevenTvStatusBanner(text: "Could not reach 7TV search through your Capystore server.", isError: true)
                        TVSevenTvPill(title: "Retry Search", symbol: "arrow.clockwise", emphasized: true) {
                            Task { await runSearch(immediate: true) }
                        }
                    }
                } else if visibleHits.isEmpty {
                    VStack(spacing: 16) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 56, weight: .light))
                            .foregroundStyle(TVColor.caption)
                        Text(searchAnimatedOnly && !searchHits.isEmpty
                            ? "No animated emotes in these results"
                            : "No 7TV emotes found")
                            .font(TVFont.mono(28, weight: .semibold))
                            .foregroundStyle(TVColor.text)
                        if searchAnimatedOnly && !searchHits.isEmpty {
                            TVSevenTvPill(title: "Show All Emotes", symbol: "sparkles", emphasized: true) {
                                searchAnimatedOnly = false
                            }
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 100)
                } else {
                    LazyVGrid(columns: Self.fiveColumns, spacing: 30) {
                        ForEach(Array(visibleHits.enumerated()), id: \.element.id) { index, hit in
                            let inTarget = targetMembers.contains(hit.id)
                            TVSevenTvEmoteTile(
                                title: hit.name,
                                url: hit.previewURL,
                                animated: hit.animated,
                                emoteHeight: 84,
                                badgeSymbol: inTarget ? "checkmark" : nil,
                                badgeColor: TVColor.success
                            ) {
                                inspectedEmote = InspectTarget(
                                    hit: hit,
                                    subtitle: "7TV Catalog · \(TVSevenTvCopy.sortLabel(searchSort))",
                                    useTargetSet: true
                                )
                            }
                            .onAppear {
                                if index >= visibleHits.count - 10, searchHasMore, !searchLoadingMore {
                                    Task { await loadMoreSearch() }
                                }
                            }
                        }
                    }

                    if searchHasMore {
                        HStack {
                            Spacer()
                            if searchLoadingMore {
                                ProgressView()
                                    .scaleEffect(1.2)
                                    .padding(.vertical, 16)
                            } else {
                                TVSevenTvPill(title: "Load More Results", symbol: "arrow.down.circle") {
                                    Task { await loadMoreSearch() }
                                }
                            }
                            Spacer()
                        }
                        .padding(.top, 14)
                    }
                }
            }
        }
    }

    // MARK: - 3. Global Segment

    private var filteredGlobalEmotes: [CachedEmoteRecord] {
        let base = globalSet?.emotes ?? []
        let animatedFiltered = globalAnimatedOnly ? base.filter(\.animated) : base
        let q = globalFilter.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return animatedFiltered }
        var starts: [CachedEmoteRecord] = []
        var contains: [CachedEmoteRecord] = []
        for record in animatedFiltered {
            let lower = record.name.lowercased()
            if lower.hasPrefix(q) {
                starts.append(record)
            } else if lower.contains(q) {
                contains.append(record)
            }
        }
        return starts + contains
    }

    private var globalSeasonalName: String? {
        let offline = appModel.twitch.offlineEmotes
        guard let name = (offline.globalSetName ?? globalSet?.emoteSetName)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !name.isEmpty,
              !["global", "global emotes", "7tv global"].contains(name.lowercased())
        else { return nil }
        return name
    }

    private var globalSegmentView: some View {
        let offline = appModel.twitch.offlineEmotes
        let allGlobal = globalSet?.emotes ?? []
        let filtered = filteredGlobalEmotes

        return VStack(alignment: .leading, spacing: 24) {
            // Header strip
            HStack(spacing: 16) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 12) {
                        Text("7TV Global Emotes")
                            .font(TVFont.mono(30, weight: .semibold))
                            .foregroundStyle(TVColor.text)
                        if let seasonal = globalSeasonalName {
                            TVSevenTvTag(text: seasonal.uppercased(), tint: TVColor.twitch)
                        }
                        if offline.isGlobalFullyCached && offline.globalEmoteCount > 0 {
                            TVSevenTvTag(text: "CACHED OFFLINE", symbol: "checkmark", tint: TVColor.success)
                        }
                    }
                    if !allGlobal.isEmpty {
                        Text("\(allGlobal.count) emotes · \(offline.globalAnimatedEmoteCount) animated")
                            .font(TVFont.mono(17))
                            .foregroundStyle(TVColor.caption)
                            .monospacedDigit()
                    }
                }
                Spacer()
                TVSevenTvPill(
                    title: offline.isSyncingGlobal ? "Syncing…" : "Sync Global Set",
                    symbol: "arrow.triangle.2.circlepath",
                    disabled: offline.isSyncingGlobal
                ) {
                    appModel.twitch.syncGlobalEmotes(force: true)
                }
            }

            if !allGlobal.isEmpty {
                HStack(spacing: 16) {
                    HStack(spacing: 12) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 20, weight: .semibold))
                            .foregroundStyle(TVColor.caption)
                        TextField("Filter \(allGlobal.count) global emotes…", text: $globalFilter)
                            .font(TVFont.mono(22))
                            .autocorrectionDisabled()
                    }
                    .frame(maxWidth: 640)

                    if !globalFilter.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        TVSevenTvPill(title: "Clear", symbol: "xmark.circle.fill") {
                            globalFilter = ""
                        }
                    }

                    TVSevenTvPill(
                        title: "Animated Only",
                        symbol: "sparkles",
                        active: globalAnimatedOnly
                    ) {
                        globalAnimatedOnly.toggle()
                    }
                    Spacer()
                }
            }

            if allGlobal.isEmpty {
                if offline.isSyncingGlobal {
                    loadingBlock("Syncing 7TV Global emotes…")
                } else {
                    VStack(spacing: 20) {
                        Image(systemName: "globe")
                            .font(.system(size: 60, weight: .light))
                            .foregroundStyle(TVColor.caption)
                        Text("7TV Global emotes not synced yet")
                            .font(TVFont.mono(28, weight: .semibold))
                            .foregroundStyle(TVColor.text)
                        TVSevenTvPill(title: "Sync Global Emotes", symbol: "arrow.triangle.2.circlepath", emphasized: true) {
                            appModel.twitch.syncGlobalEmotes(force: true)
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 110)
                }
            } else if filtered.isEmpty {
                VStack(spacing: 16) {
                    Text("No global emotes match your filter.")
                        .font(TVFont.mono(26, weight: .semibold))
                        .foregroundStyle(TVColor.text)
                    TVSevenTvPill(title: "Reset Filter", symbol: "xmark", emphasized: true) {
                        globalFilter = ""
                        globalAnimatedOnly = false
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 90)
            } else {
                LazyVGrid(columns: Self.fiveColumns, spacing: 30) {
                    ForEach(filtered, id: \.id) { record in
                        TVSevenTvEmoteTile(
                            title: record.name,
                            url: record.url,
                            animated: record.animated,
                            emoteHeight: 84,
                            isZeroWidth: record.zeroWidth
                        ) {
                            if let hit = record.chatEmote.asHit {
                                inspectedEmote = InspectTarget(
                                    hit: hit,
                                    zeroWidth: record.zeroWidth,
                                    subtitle: globalSeasonalName.map { "7TV Global · \($0)" } ?? "7TV Global Emote"
                                )
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: - 4. Uploads & Owned Segment

    private var libraryUploadCandidates: [LibraryUploadCandidate] {
        var seen = Set<String>()
        var out: [LibraryUploadCandidate] = []
        for post in appModel.library.posts where !post.isEmote {
            let title = post.customTitle ?? post.title
            for file in post.files where file.source != .emote && SevenTvEmoteRule.isUploadable(file) {
                guard seen.insert(file.id).inserted else { continue }
                let animated = Self.isAnimatedLibraryPicture(file)
                if libraryAnimatedOnly && !animated { continue }
                out.append(LibraryUploadCandidate(file: file, title: title, isAnimated: animated))
            }
        }
        return out.sorted { $0.file.createdAt > $1.file.createdAt }
    }

    private static func isAnimatedLibraryPicture(_ file: LibraryFile) -> Bool {
        if let duration = file.duration, duration <= 0 { return false }
        if let type = file.contentType?.split(separator: ";").first?.trimmingCharacters(in: .whitespaces).lowercased(), !type.isEmpty {
            return type == "image/webp" || type == "image/gif"
        }
        let ext = file.name.split(separator: ".").last?.lowercased()
        return file.name.contains(".") && (ext == "webp" || ext == "gif")
    }

    @ViewBuilder
    private var uploadsAndOwnedSegmentView: some View {
        if !isSignedIn {
            browseOnlyPrompt(
                title: "Sign In for Uploads & Owned Emotes",
                bodyText: "Sign in to Capystore with a linked 7TV account to browse your owned 7TV emotes and upload items from your Capystore library."
            )
        } else if !isLinkedAndHealthy {
            browseOnlyPrompt(
                title: "Link 7TV for Uploads & Owned Emotes",
                bodyText: "Link your 7TV account on iPhone, Mac, or web to see emotes you own on 7TV and upload WebP, GIF, and image files directly from your Capystore library."
            )
        } else {
            let uploadedIDs = store.uploadedFileIDs
            let candidates = libraryUploadCandidates

            VStack(alignment: .leading, spacing: 40) {
                // Section A: Your Owned 7TV Emotes
                VStack(alignment: .leading, spacing: 20) {
                    HStack(alignment: .center, spacing: 14) {
                        Text("YOUR OWNED 7TV EMOTES")
                            .font(TVFont.mono(20, weight: .semibold))
                            .foregroundStyle(TVColor.text)
                        if store.ownedTotal > 0 {
                            TVSevenTvTag(text: "\(store.ownedTotal)", tint: TVColor.focus)
                        }
                        if store.hasPendingOwned {
                            TVSevenTvTag(text: "PROCESSING", tint: TVColor.warning)
                        }
                        Spacer()
                        TVSevenTvPill(title: "Reload Owned", symbol: "arrow.clockwise") {
                            Task { await store.loadOwned() }
                        }
                    }

                    if !store.owned.isEmpty {
                        LazyVGrid(columns: Self.fiveColumns, spacing: 28) {
                            ForEach(store.owned) { owned in
                                TVSevenTvEmoteTile(
                                    title: owned.name,
                                    subtitle: ownedSubtitle(owned),
                                    url: owned.pending ? libraryFileURL(owned.fileID) : owned.previewURL,
                                    animated: owned.animated && !owned.pending,
                                    emoteHeight: 84,
                                    badgeColor: owned.pending ? TVColor.warning : TVColor.focus,
                                    trailingTag: owned.pending ? "PROC" : (owned.isPrivate ? "PRIV" : nil),
                                    isZeroWidth: owned.zeroWidth,
                                    isPending: owned.pending
                                ) {
                                    inspectedEmote = InspectTarget(
                                        hit: owned.asHit,
                                        zeroWidth: owned.zeroWidth,
                                        isPrivate: owned.isPrivate,
                                        pending: owned.pending,
                                        subtitle: owned.fromLibrary ? "Owned on 7TV · Uploaded from Capystore" : "Owned on 7TV",
                                        owned: owned
                                    )
                                }
                            }
                        }
                    } else {
                        switch store.ownedState {
                        case .idle, .loading:
                            loadingBlock("Loading your owned 7TV emotes…")
                        case .failed(let error):
                            VStack(alignment: .leading, spacing: 14) {
                                TVSevenTvStatusBanner(text: TVSevenTvCopy.message(for: error), isError: true)
                                TVSevenTvPill(title: "Retry", symbol: "arrow.clockwise") {
                                    Task { await store.loadOwned() }
                                }
                            }
                        case .loaded:
                            Text("You don't own any emotes on 7TV yet. Upload one from your Capystore library below!")
                                .font(TVFont.mono(20))
                                .foregroundStyle(TVColor.caption)
                                .padding(.vertical, 24)
                        }
                    }
                }

                Divider().overlay(Color.white.opacity(0.10))

                // Section B: Upload from Capystore Library
                VStack(alignment: .leading, spacing: 20) {
                    HStack(alignment: .center, spacing: 14) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("UPLOAD FROM CAPYSTORE LIBRARY")
                                .font(TVFont.mono(20, weight: .semibold))
                                .foregroundStyle(TVColor.text)
                            Text("Select any animated WebP, GIF, or image from your library to upload directly to 7TV.")
                                .font(TVFont.mono(17))
                                .foregroundStyle(TVColor.caption)
                        }
                        Spacer()
                        TVSevenTvPill(
                            title: "Animated Only",
                            symbol: "sparkles",
                            active: libraryAnimatedOnly
                        ) {
                            libraryAnimatedOnly = true
                        }
                        TVSevenTvPill(
                            title: "All Images",
                            symbol: "photo.on.rectangle",
                            active: !libraryAnimatedOnly
                        ) {
                            libraryAnimatedOnly = false
                        }
                    }

                    if candidates.isEmpty {
                        if appModel.library.isLoading {
                            loadingBlock("Loading your Capystore library…")
                        } else {
                            VStack(spacing: 16) {
                                Text(libraryAnimatedOnly
                                    ? "No animated WebP or GIF items loaded from your library yet."
                                    : "No uploadable images found in your library.")
                                    .font(TVFont.mono(20))
                                    .foregroundStyle(TVColor.caption)
                                HStack(spacing: 14) {
                                    if libraryAnimatedOnly {
                                        TVSevenTvPill(title: "Show All Images", symbol: "photo.on.rectangle", emphasized: true) {
                                            libraryAnimatedOnly = false
                                        }
                                    }
                                    TVSevenTvPill(title: "Refresh Library", symbol: "arrow.clockwise") {
                                        Task { await appModel.library.refresh() }
                                    }
                                }
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 60)
                        }
                    } else {
                        LazyVGrid(columns: Self.fiveColumns, spacing: 28) {
                            ForEach(candidates) { candidate in
                                TVLibraryUploadTile(
                                    title: candidate.label,
                                    url: candidate.file.url,
                                    isAnimated: candidate.isAnimated,
                                    isOnSevenTv: uploadedIDs.contains(candidate.file.id),
                                    disabled: !store.canUpload
                                ) {
                                    let model = store.uploader(file: candidate.file, title: candidate.title)
                                    uploadTarget = UploadTarget(id: candidate.file.id, upload: model, previewURL: candidate.file.url)
                                }
                            }
                        }

                        if appModel.library.hasMore {
                            HStack {
                                Spacer()
                                TVSevenTvPill(title: "Load More Library Items", symbol: "arrow.down.circle") {
                                    Task { await appModel.library.loadMore() }
                                }
                                Spacer()
                            }
                            .padding(.top, 12)
                        }
                    }
                }
            }
            .task {
                if appModel.library.posts.isEmpty {
                    await appModel.library.refresh()
                }
            }
            .task {
                await store.loadUploads()
                await store.watchUploads()
            }
            .task {
                await store.loadOwned()
                await store.watchOwned()
            }
        }
    }

    private func ownedSubtitle(_ owned: SevenTvOwnedEmote) -> String? {
        if owned.pending { return "Processing…" }
        if owned.fromLibrary { return "From Library" }
        return nil
    }

    private func libraryFileURL(_ fileID: String?) -> URL? {
        guard let fileID, !fileID.isEmpty else { return nil }
        for post in appModel.library.posts {
            if let file = post.files.first(where: { $0.id == fileID }) {
                return file.url
            }
        }
        return nil
    }

    // MARK: - Sheets (Create Set, Rename Set, Target Set Picker)

    private var createSetSheet: some View {
        let valid = SevenTvRule.cleanSetName(newSetName) != nil
        return VStack(alignment: .leading, spacing: 28) {
            Text("Create New 7TV Set")
                .font(TVFont.mono(36, weight: .semibold))
                .foregroundStyle(TVColor.text)
            Text("Creates a new empty emote set on \(selectedChannel?.name ?? "your channel").")
                .font(TVFont.mono(20))
                .foregroundStyle(TVColor.caption)

            TextField("Set name (1–100 characters)", text: $newSetName)
                .font(TVFont.mono(26))
                .onSubmit {
                    if valid { commitCreateSet() }
                }

            HStack(spacing: 18) {
                TVSevenTvPill(
                    title: isCreatingSet ? "Creating…" : "Create Set",
                    symbol: "plus",
                    emphasized: true,
                    disabled: !valid || isCreatingSet
                ) {
                    commitCreateSet()
                }
                TVSevenTvPill(title: "Cancel", symbol: "xmark") {
                    showCreateSetSheet = false
                }
            }
            Spacer()
        }
        .padding(80)
        .background(TVColor.bg.ignoresSafeArea())
        .onExitCommand {
            showCreateSetSheet = false
        }
    }

    private func renameSetSheet(for target: RenameSetTarget) -> some View {
        let valid = SevenTvRule.cleanSetName(renameSetDraft) != nil
        return VStack(alignment: .leading, spacing: 28) {
            Text("Rename 7TV Set")
                .font(TVFont.mono(36, weight: .semibold))
                .foregroundStyle(TVColor.text)
            Text("Enter a new name for \"\(target.initialName)\".")
                .font(TVFont.mono(20))
                .foregroundStyle(TVColor.caption)

            TextField("Set name", text: $renameSetDraft)
                .font(TVFont.mono(26))
                .onSubmit {
                    if valid { commitRenameSet(target) }
                }

            HStack(spacing: 18) {
                TVSevenTvPill(
                    title: "Save Name",
                    symbol: "checkmark",
                    emphasized: true,
                    disabled: !valid
                ) {
                    commitRenameSet(target)
                }
                TVSevenTvPill(title: "Cancel", symbol: "xmark") {
                    renameSetTarget = nil
                }
            }
            Spacer()
        }
        .padding(80)
        .background(TVColor.bg.ignoresSafeArea())
        .onExitCommand {
            renameSetTarget = nil
        }
    }

    private var targetSetPickerSheet: some View {
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 26) {
                HStack {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Pick Target Set for Search")
                            .font(TVFont.mono(36, weight: .semibold))
                            .foregroundStyle(TVColor.text)
                        Text("Choose which set emotes are added to from the Search tab.")
                            .font(TVFont.mono(19))
                            .foregroundStyle(TVColor.caption)
                    }
                    Spacer()
                    TVSevenTvPill(title: "Close", symbol: "xmark") {
                        showTargetSetPicker = false
                    }
                }

                LazyVGrid(
                    columns: [GridItem(.flexible(), spacing: 24), GridItem(.flexible(), spacing: 24)],
                    spacing: 24
                ) {
                    ForEach(channelSets) { row in
                        let selected = row.id == targetSet?.id
                        TVTargetSetChoiceCard(row: row, isSelected: selected) {
                            targetSetID = row.id
                            showTargetSetPicker = false
                        }
                    }
                }
            }
            .padding(.horizontal, 80)
            .padding(.vertical, 56)
        }
        .background(TVColor.bg.ignoresSafeArea())
        .onExitCommand {
            showTargetSetPicker = false
        }
    }

    // MARK: - Helpers & Actions

    private func browseOnlyPrompt(title: String, bodyText: String) -> some View {
        VStack(spacing: 22) {
            Image(systemName: "face.smiling")
                .font(.system(size: 64, weight: .light))
                .foregroundStyle(TVColor.focus)
            Text(title)
                .font(TVFont.mono(32, weight: .semibold))
                .foregroundStyle(TVColor.text)
            Text(bodyText)
                .font(TVFont.mono(20))
                .foregroundStyle(TVColor.caption)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 820)
            HStack(spacing: 16) {
                if isSignedIn {
                    TVSevenTvPill(title: "Search 7TV", symbol: "magnifyingglass", emphasized: true) {
                        userPickedSegment = true
                        segment = .search
                    }
                } else {
                    TVSevenTvPill(title: "Sign In with QR Code", symbol: "qrcode", emphasized: true) {
                        onOpenAccount()
                    }
                }
                TVSevenTvPill(title: "Browse Global Emotes", symbol: "globe") {
                    userPickedSegment = true
                    segment = .global
                }
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 90)
    }

    private func loadingBlock(_ message: String) -> some View {
        VStack(spacing: 18) {
            ProgressView().scaleEffect(1.4)
            Text(message)
                .font(TVFont.mono(22, weight: .medium))
                .foregroundStyle(TVColor.caption)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 100)
    }

    private func refreshAll() {
        statusMessage = nil
        Task {
            if isSignedIn {
                await store.load()
                if segment == .uploads && isLinkedAndHealthy {
                    await store.loadOwned()
                    await store.loadUploads()
                    await appModel.library.refresh()
                } else if segment == .search {
                    await runSearch(immediate: true)
                }
            }
            if segment == .global {
                appModel.twitch.syncGlobalEmotes(force: true)
            }
        }
    }

    private func makeSetLive(_ row: SevenTvSetRow, channelID: String) {
        guard !busySetIDs.contains(row.id) else { return }
        busySetIDs.insert(row.id)
        statusMessage = nil
        Task {
            defer { busySetIDs.remove(row.id) }
            do {
                try await store.makeLive(channelID: channelID, setID: row.id)
                statusMessage = "\"\(row.name)\" is now live."
                statusIsError = false
            } catch {
                statusMessage = TVSevenTvCopy.message(for: error)
                statusIsError = true
            }
        }
    }

    private func commitCreateSet() {
        guard let channel = selectedChannel, !isCreatingSet else { return }
        let name = newSetName
        isCreatingSet = true
        showCreateSetSheet = false
        statusMessage = nil
        Task {
            defer { isCreatingSet = false }
            do {
                let created = try await store.createSet(channelID: channel.id, name: name)
                statusMessage = "Created set \"\(created.name)\"."
                statusIsError = false
            } catch {
                statusMessage = TVSevenTvCopy.message(for: error)
                statusIsError = true
            }
        }
    }

    private func commitRenameSet(_ target: RenameSetTarget) {
        let next = renameSetDraft
        renameSetTarget = nil
        busySetIDs.insert(target.id)
        statusMessage = nil
        Task {
            defer { busySetIDs.remove(target.id) }
            do {
                let model = setCache.model(store: store, setID: target.id, channelID: target.channelID)
                try await model.renameSet(next)
                statusMessage = "Renamed set to \"\(model.info?.name ?? next)\"."
                statusIsError = false
            } catch {
                statusMessage = TVSevenTvCopy.message(for: error)
                statusIsError = true
            }
        }
    }

    private func runSearch(immediate: Bool = false) async {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        searchToken += 1
        let mine = searchToken
        searchFailed = false
        searchLoadingMore = false
        searchPage = 1
        searchHasMore = false
        if !q.isEmpty && !immediate {
            try? await Task.sleep(for: .milliseconds(300))
        }
        guard mine == searchToken, !Task.isCancelled else { return }
        searchLoading = true
        defer { if mine == searchToken { searchLoading = false } }
        do {
            let first = try await appModel.library.browseEmotes(query: q, sort: searchSort, page: 1)
            guard mine == searchToken else { return }
            searchHits = first.items
            searchHasMore = first.hasMore
        } catch {
            guard mine == searchToken else { return }
            searchHits = []
            searchFailed = true
        }
    }

    private func loadMoreSearch() async {
        guard searchHasMore, !searchLoadingMore, !searchLoading else { return }
        let mine = searchToken
        let next = searchPage + 1
        searchLoadingMore = true
        defer { if mine == searchToken { searchLoadingMore = false } }
        do {
            let found = try await appModel.library.browseEmotes(
                query: searchQuery.trimmingCharacters(in: .whitespacesAndNewlines),
                sort: searchSort,
                page: next
            )
            guard mine == searchToken else { return }
            let seen = Set(searchHits.map(\.id))
            searchHits += found.items.filter { !seen.contains($0.id) }
            searchPage = next
            searchHasMore = found.hasMore
        } catch {
            guard mine == searchToken else { return }
            searchHasMore = false
        }
    }
}

// MARK: - Subviews

private struct TVChannelChip: View {
    let channel: SevenTvChannelInfo
    let isSelected: Bool
    let action: () -> Void

    @FocusState private var isFocused: Bool

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                if let url = channel.avatarURL {
                    TVRemoteImage(url: url, maxPixel: 80, contentMode: .fill, showPlaceholder: false)
                        .frame(width: 28, height: 28)
                        .clipShape(Circle())
                } else {
                    Image(systemName: "tv")
                        .font(.system(size: 16, weight: .semibold))
                }
                Text(channel.you ? "\(channel.name) (You)" : channel.name)
                    .font(TVFont.mono(18, weight: (isSelected || isFocused) ? .semibold : .medium))
                    .lineLimit(1)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 10)
            .foregroundStyle(isFocused ? .black : TVColor.text)
            .background(
                isFocused ? Color.white : (isSelected ? TVColor.focus.opacity(0.28) : TVColor.surface),
                in: Capsule()
            )
            .overlay(
                Capsule()
                    .strokeBorder(
                        isFocused ? TVColor.focus : (isSelected ? TVColor.focus.opacity(0.8) : Color.white.opacity(0.14)),
                        lineWidth: isFocused ? 3 : 1
                    )
            )
            .scaleEffect(isFocused ? 1.05 : 1.0)
            .animation(.easeOut(duration: 0.16), value: isFocused)
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .focused($isFocused)
    }
}

private struct TVLiveSetHeroCard: View {
    let row: SevenTvSetRow
    let channel: SevenTvChannelInfo
    let emoteSet: SevenTvSetModel
    let onOpen: () -> Void
    let onRename: () -> Void
    let onAddEmotes: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            HStack(alignment: .center, spacing: 18) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 12) {
                        TVSevenTvTag(text: "LIVE SET", symbol: "bolt.fill", tint: TVColor.success, filled: true)
                        Text(channel.name.uppercased())
                            .font(TVFont.mono(15, weight: .semibold))
                            .foregroundStyle(TVColor.caption)
                    }
                    Text(row.name)
                        .font(TVFont.mono(34, weight: .semibold))
                        .foregroundStyle(TVColor.text)
                        .lineLimit(1)

                    HStack(spacing: 16) {
                        Text(TVSevenTvCopy.count(row.count, capacity: row.capacity))
                            .font(TVFont.mono(18, weight: .medium))
                            .foregroundStyle(TVColor.caption)
                            .monospacedDigit()
                        if row.capacity != nil {
                            TVSevenTvFillBar(fill: row.fill, live: true, height: 10)
                                .frame(width: 240)
                        }
                    }
                }

                Spacer()

                HStack(spacing: 14) {
                    TVSevenTvPill(title: "Open Set", symbol: "square.grid.2x2", emphasized: true, action: onOpen)
                    if channel.can.manageSets {
                        TVSevenTvPill(title: "Rename", symbol: "pencil", action: onRename)
                        TVSevenTvPill(title: "+ Add Emotes", symbol: "plus", action: onAddEmotes)
                    }
                }
            }

            // Animated preview strip of first 10 emotes
            if !emoteSet.all.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 16) {
                        ForEach(emoteSet.all.prefix(10)) { emote in
                            VStack(spacing: 8) {
                                ZStack {
                                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                                        .fill(TVColor.elevated)
                                    TVEmotePicture(url: emote.previewURL, animated: emote.animated, height: 64, fixedFrame: false)
                                        .frame(maxWidth: 108, maxHeight: 64)
                                        .padding(10)
                                }
                                .frame(width: 128, height: 92)

                                Text(emote.alias)
                                    .font(TVFont.mono(14))
                                    .foregroundStyle(TVColor.caption)
                                    .lineLimit(1)
                                    .frame(maxWidth: 112)
                            }
                        }
                    }
                    .padding(.vertical, 4)
                }
            } else if emoteSet.state == .loading {
                HStack(spacing: 10) {
                    ProgressView()
                    Text("Loading emote preview…")
                        .font(TVFont.mono(17))
                        .foregroundStyle(TVColor.caption)
                }
            }
        }
        .padding(28)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(TVColor.surface, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 26, style: .continuous)
                .strokeBorder(TVColor.success.opacity(0.45), lineWidth: 2)
        )
        .task(id: row.id) {
            if emoteSet.state != .loaded {
                await emoteSet.load()
            }
        }
    }
}

private struct TVOtherSetCard: View {
    let row: SevenTvSetRow
    let canManage: Bool
    let canMakeLive: Bool
    let isBusy: Bool
    let onOpen: () -> Void
    let onMakeLive: () -> Void
    let onRename: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 8) {
                Text(row.name)
                    .font(TVFont.mono(25, weight: .semibold))
                    .foregroundStyle(TVColor.text)
                    .lineLimit(1)
                HStack(spacing: 12) {
                    Text(TVSevenTvCopy.count(row.count, capacity: row.capacity))
                        .font(TVFont.mono(17))
                        .foregroundStyle(TVColor.caption)
                        .monospacedDigit()
                    if isBusy {
                        ProgressView().scaleEffect(0.75)
                    }
                }
                if row.capacity != nil {
                    TVSevenTvFillBar(fill: row.fill, live: false, height: 8)
                }
            }

            HStack(spacing: 10) {
                TVSevenTvPill(title: "Open", symbol: "square.grid.2x2", emphasized: true, disabled: isBusy, action: onOpen)
                if canMakeLive {
                    TVSevenTvPill(title: "Make Live", symbol: "bolt.fill", disabled: isBusy, action: onMakeLive)
                }
                if canManage {
                    TVSevenTvPill(title: "Rename", symbol: "pencil", disabled: isBusy, action: onRename)
                }
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(TVColor.surface, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .strokeBorder(Color.white.opacity(0.10), lineWidth: 1)
        )
    }
}

private struct TVTargetSetChoiceCard: View {
    let row: SevenTvSetRow
    let isSelected: Bool
    let action: () -> Void

    @FocusState private var isFocused: Bool

    var body: some View {
        Button(action: action) {
            HStack(spacing: 16) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 10) {
                        Text(row.name)
                            .font(TVFont.mono(23, weight: .semibold))
                            .foregroundStyle(isFocused ? .white : TVColor.text)
                            .lineLimit(1)
                        if row.live {
                            TVSevenTvTag(text: "LIVE", tint: TVColor.success, filled: true)
                        }
                    }
                    Text(TVSevenTvCopy.count(row.count, capacity: row.capacity))
                        .font(TVFont.mono(17))
                        .foregroundStyle(TVColor.caption)
                        .monospacedDigit()
                }
                Spacer()
                if isSelected {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 30))
                        .foregroundStyle(TVColor.focus)
                }
            }
            .padding(24)
            .background(isFocused ? TVColor.elevated : TVColor.surface, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .strokeBorder(
                        isFocused ? TVColor.focus : (isSelected ? TVColor.focus.opacity(0.65) : Color.white.opacity(0.10)),
                        lineWidth: isFocused ? 4 : 1.5
                    )
            )
            .scaleEffect(isFocused ? 1.03 : 1.0)
            .animation(.easeOut(duration: 0.16), value: isFocused)
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .focused($isFocused)
    }
}

private struct TVLibraryUploadTile: View {
    let title: String
    let url: URL?
    let isAnimated: Bool
    let isOnSevenTv: Bool
    let disabled: Bool
    let action: () -> Void

    @FocusState private var isFocused: Bool

    var body: some View {
        Button(action: action) {
            VStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .fill(isFocused ? TVColor.elevated : TVColor.surface)

                    if let url {
                        TVRemoteImage(
                            url: url,
                            maxPixel: 360,
                            contentMode: .fit,
                            animateIfSupported: isAnimated && isFocused,
                            paused: !isFocused,
                            showPlaceholder: false
                        )
                        .padding(14)
                    } else {
                        Image(systemName: "photo")
                            .font(.system(size: 36))
                            .foregroundStyle(TVColor.caption)
                    }

                    VStack {
                        HStack {
                            if isAnimated {
                                Text("ANIM")
                                    .font(TVFont.mono(12, weight: .bold))
                                    .foregroundStyle(TVColor.text)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background(Color.black.opacity(0.7), in: Capsule())
                            }
                            Spacer()
                            if isOnSevenTv {
                                TVSevenTvTag(text: "ON 7TV", symbol: "checkmark", tint: TVColor.success, filled: true)
                            }
                        }
                        Spacer()
                    }
                    .padding(12)
                }
                .frame(height: 152)
                .overlay(
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .strokeBorder(
                            isFocused ? TVColor.focus : (isOnSevenTv ? TVColor.success.opacity(0.45) : Color.white.opacity(0.10)),
                            lineWidth: isFocused ? 4 : 1.5
                        )
                )
                .shadow(
                    color: isFocused ? TVColor.focus.opacity(0.45) : .black.opacity(0.35),
                    radius: isFocused ? 20 : 8,
                    x: 0,
                    y: isFocused ? 10 : 4
                )

                Text(title)
                    .font(TVFont.mono(17, weight: isFocused ? .semibold : .medium))
                    .foregroundStyle(isFocused ? .white : TVColor.text)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .padding(.horizontal, 6)
            }
            .scaleEffect(isFocused ? 1.05 : 1.0)
            .opacity(disabled ? 0.5 : 1)
            .animation(.easeOut(duration: 0.16), value: isFocused)
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .focused($isFocused)
        .disabled(disabled)
    }
}
