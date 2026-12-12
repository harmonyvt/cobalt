import CobaltKit
import SwiftUI

// Standalone Apple TV Capystore Gallery / Library Browser.
// Supports browsing your whole library, collections, and sets, semantic + local title search via Siri Remote or
// iPhone Continuity Keyboard, media kind filtering (All / Videos / Images), full-screen item playback, and
// one-click "Play as Wallpaper" to stream the currently browsed/searched/filtered items into the Ambient Wallpaper.

struct TVGalleryScreen: View {
    let appModel: AppModel
    let wallpaper: TVWallpaperModel
    let isSignedIn: Bool
    let onOpenAccount: () -> Void
    let onPlayWallpaper: () -> Void

    @State private var selectedSource: TVGallerySource = .all
    @State private var selectedKind: TVGalleryMediaKind = .all
    @State private var showSearchSheet = false
    @State private var showSourcePicker = false
    @State private var searchDraft = ""
    @State private var detailSelection: DetailSelection?
    @FocusState private var focusedItemID: String?
    @FocusState private var focusedBarButton: TopBarControl?

    private enum TopBarControl: Hashable {
        case search, clearSearch, source, kind(TVGalleryMediaKind), playWallpaper, refresh
    }

    private struct DetailSelection: Identifiable, Equatable {
        let id = UUID()
        let index: Int
    }

    private static let columns: [GridItem] = Array(
        repeating: GridItem(.flexible(), spacing: 36, alignment: .top),
        count: 4
    )

    private var activeQuery: String {
        appModel.library.query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var effectiveSource: TVGallerySource {
        if !activeQuery.isEmpty {
            return .search(activeQuery)
        }
        return selectedSource
    }

    private var displayedItems: [TVGalleryItem] {
        TVGalleryMapper.resolveItems(
            source: effectiveSource,
            kindFilter: selectedKind,
            appModel: appModel,
            expandGalleries: false
        )
    }

    var body: some View {
        ZStack {
            TVColor.bg.ignoresSafeArea()

            if !isSignedIn {
                signedOutView
            } else {
                contentView
            }
        }
        .task(id: isSignedIn) {
            guard isSignedIn else { return }
            if appModel.library.posts.isEmpty {
                await appModel.library.refresh()
            }
            if appModel.shareSets.state == .idle {
                await appModel.shareSets.refresh()
            }
        }
        .sheet(isPresented: $showSourcePicker) {
            TVGallerySourcePickerSheet(
                appModel: appModel,
                currentSource: effectiveSource,
                currentKind: selectedKind,
                activeSearchQuery: activeQuery.isEmpty ? nil : activeQuery,
                onSelect: { source, kind in
                    selectedKind = kind
                    if case .search(let q) = source {
                        appModel.library.query = q
                        selectedSource = .all
                    } else {
                        if !appModel.library.query.isEmpty {
                            appModel.library.query = ""
                        }
                        selectedSource = source
                    }
                },
                onClose: { showSourcePicker = false }
            )
        }
        .sheet(isPresented: $showSearchSheet) {
            searchSheet
        }
        .fullScreenCover(item: $detailSelection) { selection in
            let current = displayedItems
            TVGalleryDetailView(
                items: current,
                initialIndex: selection.index,
                onPlayAsWallpaper: {
                    launchWallpaperFromCurrentView()
                },
                onClose: {
                    detailSelection = nil
                }
            )
        }
    }

    // MARK: - Main Content

    private var contentView: some View {
        let items = displayedItems
        return ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 32) {
                topActionBar(itemCount: items.count)
                statusStrip(itemCount: items.count)

                if items.isEmpty {
                    emptyStateView
                } else {
                    LazyVGrid(columns: Self.columns, spacing: 40) {
                        ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                            TVGalleryCard(
                                item: item,
                                isFocused: focusedItemID == item.id,
                                onSelect: {
                                    detailSelection = DetailSelection(index: index)
                                }
                            )
                            .focused($focusedItemID, equals: item.id)
                            .onAppear {
                                if effectiveSource == .all,
                                   index >= items.count - 12,
                                   appModel.library.hasMore,
                                   !appModel.library.isLoading
                                {
                                    Task { await appModel.library.loadMore() }
                                }
                            }
                        }
                    }

                    if effectiveSource == .all && appModel.library.hasMore {
                        HStack {
                            Spacer()
                            if appModel.library.isLoading {
                                ProgressView()
                                    .scaleEffect(1.2)
                                    .padding(.vertical, 20)
                            } else {
                                Button {
                                    Task { await appModel.library.loadMore() }
                                } label: {
                                    Label("Load More", systemImage: "arrow.down.circle")
                                        .font(TVFont.mono(21, weight: .semibold))
                                        .padding(.horizontal, 32)
                                        .padding(.vertical, 14)
                                }
                                .buttonStyle(.bordered)
                            }
                            Spacer()
                        }
                        .padding(.top, 12)
                    }
                }
            }
            .padding(.horizontal, 80)
            .padding(.top, 36)
            .padding(.bottom, 90)
        }
    }

    // MARK: - Top Action Bar

    private func topActionBar(itemCount: Int) -> some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack(alignment: .center, spacing: 18) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Gallery")
                        .font(TVFont.mono(42, weight: .semibold))
                        .foregroundStyle(TVColor.text)
                    Text("Browse and search your Capystore library — or turn any view into your Apple TV ambient wallpaper.")
                        .font(TVFont.mono(19))
                        .foregroundStyle(TVColor.caption)
                }

                Spacer()

                // Prominent "Play as Wallpaper" CTA
                actionPill(
                    id: .playWallpaper,
                    title: "Play as Wallpaper",
                    symbol: "sparkles.tv",
                    emphasized: true,
                    disabled: itemCount == 0
                ) {
                    launchWallpaperFromCurrentView()
                }
            }

            HStack(spacing: 14) {
                // Search trigger
                actionPill(
                    id: .search,
                    title: activeQuery.isEmpty ? "Search Library" : "Search: \"\(activeQuery)\"",
                    symbol: "magnifyingglass",
                    active: !activeQuery.isEmpty
                ) {
                    searchDraft = appModel.library.query
                    showSearchSheet = true
                }

                if !activeQuery.isEmpty {
                    actionPill(
                        id: .clearSearch,
                        title: "Clear",
                        symbol: "xmark.circle.fill"
                    ) {
                        appModel.library.query = ""
                    }
                }

                // Source picker (Whole Library / Collections / Sets)
                actionPill(
                    id: .source,
                    title: effectiveSource.shortLabel,
                    symbol: effectiveSource.symbol,
                    active: selectedSource != .all && activeQuery.isEmpty
                ) {
                    showSourcePicker = true
                }

                Spacer()

                // Kind filter pills (All / Videos / Images)
                ForEach(TVGalleryMediaKind.allCases) { kind in
                    actionPill(
                        id: .kind(kind),
                        title: kind.label,
                        symbol: kind.symbol,
                        active: selectedKind == kind
                    ) {
                        selectedKind = kind
                    }
                }

                actionPill(
                    id: .refresh,
                    title: "Refresh",
                    symbol: "arrow.clockwise"
                ) {
                    Task {
                        await appModel.library.refresh()
                        await appModel.shareSets.refresh()
                    }
                }
            }
        }
    }

    private func actionPill(
        id: TopBarControl,
        title: String,
        symbol: String,
        active: Bool = false,
        emphasized: Bool = false,
        disabled: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        let isFocused = focusedBarButton == id
        let bg: Color = if isFocused {
            .white
        } else if emphasized {
            TVColor.focus
        } else if active {
            TVColor.focus.opacity(0.28)
        } else {
            TVColor.surface
        }
        let fg: Color = if isFocused || emphasized {
            .black
        } else if active {
            TVColor.text
        } else {
            TVColor.text
        }

        return Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: symbol)
                    .font(.system(size: 19, weight: .semibold))
                Text(title)
                    .font(TVFont.mono(19, weight: (isFocused || emphasized) ? .semibold : .medium))
                    .lineLimit(1)
            }
            .padding(.horizontal, 22)
            .padding(.vertical, 13)
            .foregroundStyle(fg)
            .background(bg, in: Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(
                        isFocused ? TVColor.focus : (active ? TVColor.focus.opacity(0.75) : Color.white.opacity(0.12)),
                        lineWidth: isFocused ? 3 : 1
                    )
            )
            .scaleEffect(isFocused ? 1.05 : 1.0)
            .shadow(color: isFocused ? TVColor.focus.opacity(0.45) : .clear, radius: 14, x: 0, y: 6)
            .animation(.easeOut(duration: 0.16), value: isFocused)
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .disabled(disabled)
        .opacity(disabled ? 0.45 : 1)
        .focused($focusedBarButton, equals: id)
    }

    private func statusStrip(itemCount: Int) -> some View {
        HStack(spacing: 14) {
            Text(effectiveSource.displayName.uppercased())
                .font(TVFont.mono(17, weight: .semibold))
                .foregroundStyle(TVColor.focus)
            Text("· \(itemCount) \(itemCount == 1 ? "item" : "items")")
                .font(TVFont.mono(17))
                .foregroundStyle(TVColor.caption)
            if selectedKind != .all {
                Text("· \(selectedKind.label)")
                    .font(TVFont.mono(17))
                    .foregroundStyle(TVColor.caption)
            }
            if !activeQuery.isEmpty {
                searchStatusBadge
            } else if appModel.library.isLoading {
                ProgressView()
                    .scaleEffect(0.75)
                Text("Loading library…")
                    .font(TVFont.mono(17))
                    .foregroundStyle(TVColor.caption)
            }
            Spacer()
        }
    }

    @ViewBuilder
    private var searchStatusBadge: some View {
        switch appModel.library.searchState {
        case .searching:
            HStack(spacing: 8) {
                ProgressView().scaleEffect(0.75)
                Text("Semantic search…")
                    .font(TVFont.mono(17))
                    .foregroundStyle(TVColor.caption)
            }
        case .waking:
            HStack(spacing: 8) {
                ProgressView().scaleEffect(0.75)
                Text("Waking semantic search (showing title matches)…")
                    .font(TVFont.mono(17))
                    .foregroundStyle(TVColor.warning)
            }
        case .results(let count, _):
            Text("· \(count) semantic hits")
                .font(TVFont.mono(17))
                .foregroundStyle(TVColor.success)
        case .failed:
            Text("· title matches only")
                .font(TVFont.mono(17))
                .foregroundStyle(TVColor.warning)
        case .off, .idle:
            EmptyView()
        }
    }

    // MARK: - Search Sheet

    private var searchSheet: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 28) {
                Text("Search Capystore")
                    .font(TVFont.mono(36, weight: .semibold))
                    .foregroundStyle(TVColor.text)
                Text("Use the Siri Remote dictation button or your iPhone keyboard to search by title, caption, or visual meaning.")
                    .font(TVFont.mono(20))
                    .foregroundStyle(TVColor.caption)

                TextField("e.g. cat sleeping, minecraft, cooking…", text: $searchDraft)
                    .font(TVFont.mono(26))
                    .onSubmit {
                        applySearch()
                    }

                HStack(spacing: 18) {
                    Button {
                        applySearch()
                    } label: {
                        Label("Search", systemImage: "magnifyingglass")
                            .font(TVFont.mono(22, weight: .semibold))
                            .padding(.horizontal, 30)
                            .padding(.vertical, 14)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(TVColor.focus)

                    if !searchDraft.isEmpty || !activeQuery.isEmpty {
                        Button {
                            searchDraft = ""
                            appModel.library.query = ""
                            showSearchSheet = false
                        } label: {
                            Label("Clear Search", systemImage: "xmark")
                                .font(TVFont.mono(22, weight: .semibold))
                                .padding(.horizontal, 26)
                                .padding(.vertical, 14)
                        }
                        .buttonStyle(.bordered)
                    }

                    Button("Cancel") {
                        showSearchSheet = false
                    }
                    .buttonStyle(.bordered)
                }

                Spacer()
            }
            .padding(80)
            .background(TVColor.bg.ignoresSafeArea())
        }
    }

    private func applySearch() {
        let trimmed = searchDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        appModel.library.query = trimmed
        if !trimmed.isEmpty && appModel.library.hasMore && appModel.library.posts.count < 300 {
            Task { await appModel.library.loadAll(cap: 300) }
        }
        showSearchSheet = false
    }

    // MARK: - Play as Wallpaper Action

    private func launchWallpaperFromCurrentView() {
        let wallItems = TVGalleryMapper.resolveItems(
            source: effectiveSource,
            kindFilter: selectedKind,
            appModel: appModel,
            expandGalleries: true
        )
        wallpaper.launchFromGallery(
            source: effectiveSource,
            kindFilter: selectedKind,
            items: wallItems,
            appModel: appModel
        )
        onPlayWallpaper()
    }

    // MARK: - Empty & Signed Out States

    private var emptyStateView: some View {
        VStack(spacing: 22) {
            if appModel.library.isLoading && appModel.library.posts.isEmpty {
                ProgressView()
                    .scaleEffect(1.4)
                Text("Loading your Capystore library…")
                    .font(TVFont.mono(26, weight: .medium))
                    .foregroundStyle(TVColor.text)
            } else {
                Image(systemName: activeQuery.isEmpty ? "photo.on.rectangle" : "magnifyingglass")
                    .font(.system(size: 62, weight: .light))
                    .foregroundStyle(TVColor.caption)
                Text(activeQuery.isEmpty ? "No items in this view" : "No matches for \"\(activeQuery)\"")
                    .font(TVFont.mono(30, weight: .semibold))
                    .foregroundStyle(TVColor.text)
                if let failure = appModel.library.failure {
                    Text(Self.failureMessage(for: failure))
                        .font(TVFont.mono(19))
                        .foregroundStyle(TVColor.warning)
                } else {
                    Text(activeQuery.isEmpty
                        ? "Try switching the media filter or choosing another collection."
                        : "Try another search phrase or switch back to Whole Library.")
                        .font(TVFont.mono(20))
                        .foregroundStyle(TVColor.caption)
                }
                HStack(spacing: 16) {
                    if !activeQuery.isEmpty {
                        Button("Clear Search") {
                            appModel.library.query = ""
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(TVColor.focus)
                    } else if selectedSource != .all || selectedKind != .all {
                        Button("Show Whole Library") {
                            selectedSource = .all
                            selectedKind = .all
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(TVColor.focus)
                    }
                    Button("Reload") {
                        Task {
                            await appModel.library.refresh()
                            await appModel.shareSets.refresh()
                        }
                    }
                    .buttonStyle(.bordered)
                }
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 120)
    }

    private static func failureMessage(for failure: PipelineFailure) -> String {
        switch failure {
        case .unreachable: "Could not reach your Capystore server."
        case .keyMissing, .keyInvalid: "Your session expired. Sign in again in the Account tab."
        case .serverBusy: "Your Capystore server is busy right now."
        default: "Could not load your library (\(failure.code))."
        }
    }

    private var signedOutView: some View {
        VStack(spacing: 28) {
            Image(systemName: "square.grid.2x2.fill")
                .font(.system(size: 76, weight: .light))
                .foregroundStyle(TVColor.focus)
            Text("Capystore Gallery")
                .font(TVFont.mono(40, weight: .semibold))
                .foregroundStyle(TVColor.text)
            Text("Sign in to browse, search, and play your Capystore library and collections on Apple TV.")
                .font(TVFont.mono(22))
                .foregroundStyle(TVColor.caption)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 860)
            Button {
                onOpenAccount()
            } label: {
                Label("Sign In with QR Code", systemImage: "qrcode")
                    .font(TVFont.mono(24, weight: .semibold))
                    .padding(.horizontal, 36)
                    .padding(.vertical, 18)
            }
            .buttonStyle(.borderedProminent)
            .tint(TVColor.focus)
        }
        .padding(60)
    }
}

// MARK: - 10-Foot Gallery Card

private struct TVGalleryCard: View {
    let item: TVGalleryItem
    let isFocused: Bool
    let onSelect: () -> Void

    var body: some View {
        Button(action: onSelect) {
            VStack(alignment: .leading, spacing: 12) {
                ZStack {
                    Color(tvHex: 0x121215)

                    if item.isVideo {
                        if let poster = item.posterURL {
                            TVRemoteImage(
                                url: poster,
                                maxPixel: 560,
                                contentMode: .fill,
                                animateIfSupported: false,
                                paused: true
                            )
                        } else {
                            TVRemoteVideoStill(
                                url: item.mediaURL,
                                maxPixel: 560,
                                contentMode: .fill
                            )
                        }
                    } else {
                        TVRemoteImage(
                            url: item.mediaURL,
                            maxPixel: 560,
                            contentMode: .fill,
                            animateIfSupported: item.isAnimatedHint && isFocused,
                            paused: !isFocused
                        )
                    }

                    // Bottom-trailing duration / type badge & top-leading private lock
                    VStack {
                        HStack {
                            if item.isPrivate {
                                Image(systemName: "lock.fill")
                                    .font(.system(size: 14, weight: .semibold))
                                    .foregroundStyle(.white)
                                    .padding(8)
                                    .background(.black.opacity(0.68), in: Circle())
                            }
                            Spacer()
                            if item.isVideo {
                                Image(systemName: "play.fill")
                                    .font(.system(size: 13, weight: .bold))
                                    .foregroundStyle(.white.opacity(0.9))
                                    .padding(8)
                                    .background(.black.opacity(0.55), in: Circle())
                            }
                        }
                        Spacer()
                        HStack {
                            Spacer()
                            if let badge = item.badgeText {
                                Text(badge)
                                    .font(TVFont.mono(15, weight: .semibold))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 4)
                                    .background(.black.opacity(0.75), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                            }
                        }
                    }
                    .padding(12)
                }
                .aspectRatio(16 / 9, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .strokeBorder(
                            isFocused ? TVColor.focus : Color.white.opacity(0.08),
                            lineWidth: isFocused ? 4 : 1
                        )
                )
                .shadow(
                    color: isFocused ? TVColor.focus.opacity(0.45) : .black.opacity(0.45),
                    radius: isFocused ? 22 : 10,
                    x: 0,
                    y: isFocused ? 12 : 6
                )

                Text(item.title)
                    .font(TVFont.mono(19, weight: isFocused ? .semibold : .medium))
                    .foregroundStyle(isFocused ? .white : TVColor.text)
                    .lineLimit(1)
                    .padding(.horizontal, 4)
            }
            .scaleEffect(isFocused ? 1.04 : 1.0)
            .animation(.easeOut(duration: 0.18), value: isFocused)
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
    }
}
