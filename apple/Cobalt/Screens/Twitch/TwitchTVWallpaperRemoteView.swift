import CobaltKit
import SwiftUI

// Remote control surface for the Apple TV Gallery Ambient Wallpaper (iOS, iPadOS, iPhone Duo, macOS).
// Lets the user switch among all 12 wallpaper layouts, send live library search queries or switch
// Capystore Collections/Sets, toggle Play/Pause, Shuffle, Next, Pure Fullscreen, Sound, Media Filter,
// Pace, and (for Scatter Collage) Density while staying live-synced with Apple TV's `TVWallpaperRemoteState`.

/// Embeddable remote control view for Apple TV Wallpaper. Reads `appModel.shareSets` at the root remote
/// surface (ARCHITECTURE rule 3 exception) while delegating cards, transport controls, and chips to pure
/// narrow-input subviews.
struct TwitchTVWallpaperRemoteView: View {
    let appModel: AppModel
    let deviceName: String
    let state: TVWallpaperRemoteState
    let onAction: (TVWallpaperRemoteAction) -> Void

    @State private var searchDraft = ""
    @State private var initializedSearch = false

    private static let layoutColumns: [GridItem] = [
        GridItem(.flexible(), spacing: 8),
        GridItem(.flexible(), spacing: 8),
    ]

    private static let kindFilters: [(id: String, label: String, symbol: String)] = [
        ("all", "All", "square.grid.2x2"),
        ("video", "Videos", "film"),
        ("image", "Photos", "photo"),
        ("animated", "Animated", "sparkles"),
    ]

    private static let pacePresets: [(label: String, seconds: Int)] = [
        ("5s", 5),
        ("10s", 10),
        ("20s", 20),
        ("30s", 30),
    ]

    private static let densityPresets: [(label: String, value: Int)] = [
        ("Calm", 12),
        ("Normal", 30),
        ("Dense", 60),
        ("Chaos", 100),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            headerCard
            transportSection
            layoutsSection
            sourceSection
            tuningSection
        }
        .onAppear {
            if !initializedSearch {
                initializedSearch = true
                if state.sourceKind == "search", let query = state.sourceID {
                    searchDraft = query
                }
            }
        }
        .onChange(of: state.sourceID) { oldID, newID in
            guard oldID != newID else { return }
            if state.sourceKind == "search", let q = newID {
                searchDraft = q
            } else if state.sourceKind != "search" {
                searchDraft = ""
            }
        }
        .task {
            if appModel.shareSets.state == .idle {
                await appModel.shareSets.refresh()
            }
        }
    }

    // MARK: - Header & Live State

    private var headerCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Circle()
                    .fill(TwitchTVPalette.online)
                    .frame(width: 8, height: 8)
                Text(deviceName)
                    .font(Font.cobalt(15, .semibold))
                    .foregroundStyle(CobaltColor.text)
                    .lineLimit(1)
                Spacer(minLength: 0)
                if state.isPaused {
                    Text("PAUSED")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.black)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(CobaltColor.collectionOnTile, in: Capsule())
                }
                Text("\(state.poolCount) items")
                    .font(Font.cobalt(11.5, .medium))
                    .foregroundStyle(CobaltColor.caption)
            }

            HStack(spacing: 8) {
                Label(state.layout.title, systemImage: state.layout.symbolName)
                    .font(Font.cobalt(12.5, .semibold))
                    .foregroundStyle(TwitchTVPalette.tv)
                    .lineLimit(1)
                Text("·")
                    .foregroundStyle(CobaltColor.caption)
                Text(state.sourceLabel)
                    .font(Font.cobalt(12.5))
                    .foregroundStyle(CobaltColor.caption)
                    .lineLimit(1)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(CobaltColor.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(TwitchTVPalette.tv.opacity(0.35), lineWidth: 1)
        )
    }

    // MARK: - Quick Transport Bar

    private var transportSection: some View {
        HStack(spacing: 6) {
            WallpaperTransportButton(
                title: state.isPaused ? "Resume" : "Pause",
                symbol: state.isPaused ? "play.fill" : "pause.fill",
                active: state.isPaused
            ) {
                onAction(.setPaused(!state.isPaused))
            }

            WallpaperTransportButton(
                title: "Shuffle",
                symbol: "shuffle",
                active: false
            ) {
                onAction(.shuffle)
            }

            WallpaperTransportButton(
                title: "Next",
                symbol: "forward.end.fill",
                active: false
            ) {
                onAction(.nextItem)
            }

            WallpaperTransportButton(
                title: state.isPureFullscreen ? "Tabs" : "Pure",
                symbol: state.isPureFullscreen ? "rectangle.topthird.inset.filled" : "arrow.up.left.and.arrow.down.right",
                active: state.isPureFullscreen
            ) {
                onAction(.setPureFullscreen(!state.isPureFullscreen))
            }

            WallpaperTransportButton(
                title: state.spotlightSound ? "Sound" : "Muted",
                symbol: state.spotlightSound ? "speaker.wave.2.fill" : "speaker.slash.fill",
                active: state.spotlightSound
            ) {
                onAction(.setSpotlightSound(!state.spotlightSound))
            }
        }
    }

    // MARK: - 12 Wallpaper Layouts Grid (Even 2-Column Grid)

    private var layoutsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionHeader("LAYOUTS", detail: "\(TVWallpaperLayoutStyle.allCases.count) styles")

            LazyVGrid(columns: Self.layoutColumns, spacing: 8) {
                ForEach(TVWallpaperLayoutStyle.allCases) { style in
                    WallpaperLayoutOptionCard(
                        style: style,
                        selected: state.layout == style
                    ) {
                        onAction(.setLayout(style))
                    }
                    .equatable()
                }
            }
        }
    }

    // MARK: - Source, Search & Media Filter

    private var sourceSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionHeader("SOURCE & SEARCH", detail: state.sourceLabel)

            // Search on Apple TV
            HStack(spacing: 8) {
                HStack(spacing: 7) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(CobaltColor.caption)
                    TextField("Search library on Apple TV…", text: $searchDraft)
                        .font(Font.cobalt(13))
                        .foregroundStyle(CobaltColor.text)
                        .submitLabel(.search)
                        .onSubmit {
                            submitSearch()
                        }
                    if !searchDraft.isEmpty {
                        Button {
                            searchDraft = ""
                            if state.sourceKind == "search" {
                                onAction(.setSourceAll)
                            }
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 14))
                                .foregroundStyle(CobaltColor.caption)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Clear search")
                    }
                }
                .padding(.horizontal, 11)
                .frame(minHeight: Metrics.hit)
                .background(CobaltColor.elevated, in: RoundedRectangle(cornerRadius: 12, style: .continuous))

                Button {
                    submitSearch()
                } label: {
                    Label("Send", systemImage: "paperplane.fill")
                        .labelStyle(.iconOnly)
                        .font(.system(size: 15, weight: .semibold))
                        .frame(width: Metrics.hit, height: Metrics.hit)
                        .foregroundStyle(searchDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? CobaltColor.caption : TwitchTVPalette.onTV)
                        .background(
                            searchDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                ? CobaltColor.elevated
                                : TwitchTVPalette.tv,
                            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                        )
                }
                .buttonStyle(.plain)
                .disabled(searchDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .accessibilityLabel("Send search to Apple TV")
            }

            // Library, Collections & Sets chips
            ScrollView(.horizontal) {
                HStack(spacing: 7) {
                    WallpaperSourceChip(
                        title: "Whole Library",
                        symbol: "photo.stack",
                        selected: state.sourceKind == "all",
                        accent: TwitchTVPalette.tv
                    ) {
                        onAction(.setSourceAll)
                    }

                    ForEach(appModel.shareSets.collections) { col in
                        WallpaperSourceChip(
                            title: col.name,
                            symbol: "folder.fill",
                            selected: state.sourceKind == "collection" && state.sourceID == col.id,
                            accent: CobaltColor.collection
                        ) {
                            onAction(.setSourceCollection(id: col.id, name: col.name))
                        }
                    }

                    ForEach(appModel.shareSets.groups) { group in
                        WallpaperSourceChip(
                            title: group.name,
                            symbol: "rectangle.stack.fill",
                            selected: state.sourceKind == "group" && state.sourceID == group.id,
                            accent: CobaltColor.collectionSet
                        ) {
                            onAction(.setSourceGroup(id: group.id, name: group.name))
                        }
                    }
                }
                .padding(.vertical, 2)
            }
            .scrollIndicators(.hidden)

            // Media filter pills
            HStack(spacing: 6) {
                ForEach(Self.kindFilters, id: \.id) { filter in
                    let isSelected = normalizedKindFilter == filter.id
                    WallpaperPresetPill(
                        title: filter.label,
                        symbol: filter.symbol,
                        selected: isSelected
                    ) {
                        onAction(.setKindFilter(filter.id))
                    }
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(CobaltColor.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    // MARK: - Pace & Density Tuning

    private var tuningSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 7) {
                sectionHeader("PACE", detail: "\(state.tileSeconds)s")
                HStack(spacing: 6) {
                    ForEach(Self.pacePresets, id: \.seconds) { preset in
                        WallpaperPresetPill(
                            title: preset.label,
                            symbol: nil,
                            selected: state.tileSeconds == preset.seconds
                        ) {
                            onAction(.setTileSeconds(preset.seconds))
                        }
                    }
                }
            }

            if state.layout.usesDensity {
                VStack(alignment: .leading, spacing: 7) {
                    sectionHeader("DENSITY", detail: "\(state.density) tiles")
                    HStack(spacing: 6) {
                        ForEach(Self.densityPresets, id: \.value) { preset in
                            WallpaperPresetPill(
                                title: preset.label,
                                symbol: nil,
                                selected: state.density == preset.value
                            ) {
                                onAction(.setDensity(preset.value))
                            }
                        }
                    }
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(CobaltColor.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private var normalizedKindFilter: String {
        switch state.kindFilter.lowercased() {
        case "video", "videos": "video"
        case "image", "images", "photo", "photos": "image"
        case "animated": "animated"
        default: "all"
        }
    }

    private func submitSearch() {
        let trimmed = searchDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            onAction(.setSourceAll)
        } else {
            onAction(.setSourceSearch(trimmed))
        }
    }

    private func sectionHeader(_ title: String, detail: String) -> some View {
        HStack {
            Text(title)
                .font(Font.cobalt(11, .semibold))
                .foregroundStyle(CobaltColor.caption)
            Spacer(minLength: 0)
            Text(detail)
                .font(Font.cobalt(11))
                .foregroundStyle(CobaltColor.caption)
                .lineLimit(1)
        }
    }
}

/// Optional sheet wrapper presenting `TwitchTVWallpaperRemoteView` inside a `NavigationStack` + `ScrollView`
/// with a Duo-compliant icon close button.
struct TwitchTVWallpaperRemoteSheet: View {
    let appModel: AppModel
    let deviceName: String
    let state: TVWallpaperRemoteState
    let onAction: (TVWallpaperRemoteAction) -> Void

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                TwitchTVWallpaperRemoteView(
                    appModel: appModel,
                    deviceName: deviceName,
                    state: state,
                    onAction: onAction
                )
                .padding(16)
            }
            .background(CobaltColor.bg)
            .navigationTitle("Wallpaper Remote")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                CobaltBackToolbarItem(title: Copy.Twitch.close, cancels: true) {
                    dismiss()
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 440, idealWidth: 480, minHeight: 540, idealHeight: 680)
        #endif
    }
}

// MARK: - Narrow-Input Pure Subviews

private struct WallpaperTransportButton: View {
    let title: String
    let symbol: String
    let active: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: symbol)
                    .font(.system(size: 15, weight: .semibold))
                Text(title)
                    .font(Font.cobalt(10.5, .medium))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .frame(maxWidth: .infinity, minHeight: Metrics.hit + 6)
            .foregroundStyle(active ? TwitchTVPalette.onTV : CobaltColor.text)
            .background(
                active ? TwitchTVPalette.tv : CobaltColor.surface,
                in: RoundedRectangle(cornerRadius: 12, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(active ? TwitchTVPalette.tv : CobaltColor.hairline, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityAddTraits(active ? .isSelected : [])
    }
}

private struct WallpaperLayoutOptionCard: View, Equatable {
    let style: TVWallpaperLayoutStyle
    let selected: Bool
    let action: () -> Void

    nonisolated static func == (lhs: WallpaperLayoutOptionCard, rhs: WallpaperLayoutOptionCard) -> Bool {
        lhs.style == rhs.style && lhs.selected == rhs.selected
    }

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Image(systemName: style.symbolName)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(selected ? TwitchTVPalette.tv : CobaltColor.text)
                        .frame(width: 28, height: 28)
                        .background(
                            selected ? TwitchTVPalette.tv.opacity(0.16) : CobaltColor.elevated,
                            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                        )
                    Spacer(minLength: 0)
                    if selected {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 15))
                            .foregroundStyle(TwitchTVPalette.tv)
                    }
                }

                Text(style.title)
                    .font(Font.cobalt(12.5, .semibold))
                    .foregroundStyle(CobaltColor.text)
                    .lineLimit(1)

                Text(style.subtitle)
                    .font(Font.cobalt(10.5))
                    .foregroundStyle(CobaltColor.caption)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(11)
            .frame(maxWidth: .infinity, minHeight: 96, alignment: .topLeading)
            .background(
                selected ? TwitchTVPalette.tv.opacity(0.12) : CobaltColor.surface,
                in: RoundedRectangle(cornerRadius: 14, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(selected ? TwitchTVPalette.tv : CobaltColor.hairline, lineWidth: selected ? 1.5 : 1)
            )
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(style.title), \(style.subtitle)")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct WallpaperSourceChip: View {
    let title: String
    let symbol: String
    let selected: Bool
    let accent: Color
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: symbol)
                    .font(.system(size: 12, weight: .semibold))
                Text(title)
                    .font(Font.cobalt(12, .medium))
                    .lineLimit(1)
            }
            .padding(.horizontal, 12)
            .frame(minHeight: 36)
            .foregroundStyle(selected ? TwitchTVPalette.onTV : CobaltColor.text)
            .background(
                selected ? accent : CobaltColor.elevated,
                in: Capsule()
            )
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct WallpaperPresetPill: View {
    let title: String
    let symbol: String?
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if let symbol {
                    Image(systemName: symbol)
                        .font(.system(size: 11.5, weight: .semibold))
                }
                Text(title)
                    .font(Font.cobalt(11.5, .medium))
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
            }
            .frame(maxWidth: .infinity, minHeight: 38)
            .foregroundStyle(selected ? TwitchTVPalette.onTV : CobaltColor.text)
            .background(
                selected ? TwitchTVPalette.tv : CobaltColor.elevated,
                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
            )
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
