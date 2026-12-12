import CobaltKit
import Foundation
import SwiftUI

// Shared Apple TV Gallery & Ambient Wallpaper source model and mapper.
// Maps Capystore's `LibraryPost` / `LibraryFile` (public and private via `KeyedStream`) as well as
// `ShareCollection` and `CollectionGroup` ("Sets") into playable `TVGalleryItem` / `StageItem` entries
// with zero dependency on OBS or Stage.

enum TVGallerySource: Hashable, Codable, Sendable {
    case all
    case search(String)
    case collection(id: String, name: String)
    case group(id: String, name: String)

    var displayName: String {
        switch self {
        case .all:
            return "Whole Library"
        case .search(let query):
            let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? "Whole Library" : "Search: \"\(trimmed)\""
        case .collection(_, let name):
            return name.isEmpty ? "Collection" : name
        case .group(_, let name):
            return name.isEmpty ? "Set" : name
        }
    }

    var shortLabel: String {
        switch self {
        case .all: "Whole Library"
        case .search(let q): "Search: \(q)"
        case .collection(_, let name): name
        case .group(_, let name): name
        }
    }

    var symbol: String {
        switch self {
        case .all: "photo.stack"
        case .search: "magnifyingglass"
        case .collection: "folder.fill"
        case .group: "rectangle.stack.fill"
        }
    }
}

enum TVGalleryMediaKind: String, CaseIterable, Codable, Sendable, Identifiable {
    case all
    case videos
    case images

    var id: String { rawValue }

    var label: String {
        switch self {
        case .all: "All"
        case .videos: "Videos"
        case .images: "Images"
        }
    }

    var symbol: String {
        switch self {
        case .all: "square.grid.2x2"
        case .videos: "film"
        case .images: "photo"
        }
    }

    func matches(_ kind: StageItem.Kind) -> Bool {
        switch self {
        case .all: true
        case .videos: kind == .video
        case .images: kind == .image
        }
    }
}

struct TVGalleryItem: Identifiable, Equatable, Sendable {
    let id: String
    let postID: String
    let title: String
    let kind: StageItem.Kind
    let mediaURL: URL
    let posterURL: URL?
    let width: Int?
    let height: Int?
    let duration: Double?
    let isAnimatedHint: Bool
    let isPrivate: Bool
    let galleryCount: Int
    let service: String?
    let createdAt: Date

    var isVideo: Bool { kind == .video }

    var stageItem: StageItem {
        StageItem(
            id: id,
            title: title,
            kind: kind,
            url: mediaURL,
            posterURL: posterURL,
            thumbURL: posterURL,
            width: width,
            height: height,
            duration: duration
        )
    }

    var badgeText: String? {
        if let duration, duration > 0, isVideo {
            return Self.formatDuration(duration)
        }
        if isAnimatedHint {
            let ext = mediaURL.pathExtension.lowercased()
            return ext == "gif" ? "GIF" : "WEBP"
        }
        if galleryCount > 1 {
            return "\(galleryCount) ITEMS"
        }
        return nil
    }

    static func formatDuration(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded()))
        let mins = total / 60
        let secs = total % 60
        if mins >= 60 {
            let hrs = mins / 60
            return String(format: "%d:%02d:%02d", hrs, mins % 60, secs)
        }
        return String(format: "%d:%02d", mins, secs)
    }
}

enum TVGalleryMapper {
    private static let imageExtensions: Set<String> = ["jpg", "jpeg", "png", "webp", "gif", "heic", "heif", "avif"]
    private static let videoExtensions: Set<String> = ["mp4", "mov", "m4v", "webm", "mkv", "ts"]

    /// Resolves playable gallery items for `source` and `kindFilter` using `appModel.library` and `appModel.shareSets`.
    /// When `expandGalleries` is true (used for the ambient wallpaper pool), multi-item gallery posts contribute every
    /// individual photo/video item rather than only their cover face.
    @MainActor
    static func resolveItems(
        source: TVGallerySource,
        kindFilter: TVGalleryMediaKind,
        appModel: AppModel,
        expandGalleries: Bool
    ) -> [TVGalleryItem] {
        let raw: [TVGalleryItem]
        switch source {
        case .all:
            raw = items(from: appModel.library.posts, expandGalleries: expandGalleries)
        case .search(let query):
            let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                raw = items(from: appModel.library.posts, expandGalleries: expandGalleries)
            } else {
                let posts = matchingPosts(for: trimmed, library: appModel.library)
                raw = items(from: posts, expandGalleries: expandGalleries)
            }
        case .collection(let id, _):
            raw = items(forCollectionID: id, shareSets: appModel.shareSets, libraryPosts: appModel.library.posts)
        case .group(let id, _):
            raw = items(forGroupID: id, shareSets: appModel.shareSets, libraryPosts: appModel.library.posts)
        }
        return raw.filter { kindFilter.matches($0.kind) }
    }

    @MainActor
    static func itemCount(forCollection collection: ShareCollection, shareSets: ShareSetStore) -> Int {
        let setMap = Dictionary(uniqueKeysWithValues: shareSets.sets.map { ($0.id, $0) })
        var seen = Set<String>()
        for setID in collection.setIDs {
            guard let set = setMap[setID] else { continue }
            for item in set.items where !item.hidden {
                seen.insert(item.id)
            }
        }
        return seen.count
    }

    @MainActor
    static func itemCount(forGroup group: CollectionGroup, shareSets: ShareSetStore) -> Int {
        let colMap = Dictionary(uniqueKeysWithValues: shareSets.collections.map { ($0.id, $0) })
        let setMap = Dictionary(uniqueKeysWithValues: shareSets.sets.map { ($0.id, $0) })
        var seen = Set<String>()
        for colID in group.collectionIDs {
            guard let col = colMap[colID] else { continue }
            for setID in col.setIDs {
                guard let set = setMap[setID] else { continue }
                for item in set.items where !item.hidden {
                    seen.insert(item.id)
                }
            }
        }
        return seen.count
    }

    // MARK: - Post Mapping

    @MainActor
    private static func matchingPosts(for query: String, library: LibraryModel) -> [LibraryPost] {
        var combined: [LibraryPost] = []
        var seen = Set<String>()

        let activeQuery = library.query.trimmingCharacters(in: .whitespacesAndNewlines)
        if activeQuery.caseInsensitiveCompare(query) == .orderedSame,
           let serverHits = library.activeSearchResults
        {
            for post in serverHits where !post.hidden {
                if seen.insert(post.id).inserted {
                    combined.append(post)
                }
            }
        }

        let folded = query.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
        for post in library.posts where !post.hidden && !seen.contains(post.id) {
            if matchesLocal(post: post, foldedQuery: folded) {
                seen.insert(post.id)
                combined.append(post)
            }
        }
        return combined
    }

    private static func matchesLocal(post: LibraryPost, foldedQuery: String) -> Bool {
        var haystacks: [String] = [
            post.customTitle ?? "",
            post.title ?? "",
            post.service ?? "",
            post.ref ?? "",
        ]
        haystacks.append(contentsOf: post.files.map(\.name))
        return haystacks.contains {
            !$0.isEmpty && $0.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil).contains(foldedQuery)
        }
    }

    static func items(from posts: [LibraryPost], expandGalleries: Bool) -> [TVGalleryItem] {
        var out: [TVGalleryItem] = []
        out.reserveCapacity(posts.count)
        var seen = Set<String>()

        for post in posts where !post.hidden {
            let mapped = mapPost(post, expandGalleries: expandGalleries)
            for item in mapped where seen.insert(item.id).inserted {
                out.append(item)
            }
        }
        return out
    }

    private static func mapPost(_ post: LibraryPost, expandGalleries: Bool) -> [TVGalleryItem] {
        let title = displayTitle(for: post)
        let galleryItems = post.files
            .filter { $0.galleryRole == .item }
            .sorted { ($0.itemIndex ?? 0) < ($1.itemIndex ?? 0) }

        if expandGalleries && galleryItems.count >= 2 {
            var expanded: [TVGalleryItem] = []
            for file in galleryItems {
                if let built = mapFile(file, post: post, title: title, galleryCount: 1) {
                    expanded.append(built)
                }
            }
            if !expanded.isEmpty { return expanded }
        }

        guard let primary = primaryFile(for: post) else { return [] }
        let count = max(post.itemCount ?? 0, galleryItems.count)
        guard let item = mapFile(primary, post: post, title: title, galleryCount: count > 1 ? count : 1) else {
            return []
        }
        return [item]
    }

    private static func primaryFile(for post: LibraryPost) -> LibraryFile? {
        guard !post.files.isEmpty else { return nil }
        // 1. Prefer an original video/photo file (`galleryRole == nil` and private/original copy or hosted mp4).
        let plain = post.files.filter { $0.galleryRole == nil }
        if let original = plain.first(where: { $0.role == .privateCopy }) {
            return original
        }
        if let hosted = plain.first(where: { $0.role == .hostedLink }) {
            return hosted
        }
        // 2. Gallery lead item (photo/video at lowest `itemIndex`).
        let items = post.files
            .filter { $0.galleryRole == .item }
            .sorted { ($0.itemIndex ?? 0) < ($1.itemIndex ?? 0) }
        if let firstItem = items.first {
            return firstItem
        }
        // 3. Newest animated WebP or made file.
        if let webp = post.files
            .filter({ $0.role == .webp })
            .max(by: { $0.createdAt < $1.createdAt })
        {
            return webp
        }
        return post.files.first
    }

    private static func mapFile(
        _ file: LibraryFile,
        post: LibraryPost,
        title: String,
        galleryCount: Int
    ) -> TVGalleryItem? {
        let kind = resolveKind(file: file, post: post)
        guard let mediaURL = resolvePlayableURL(for: file, kind: kind) else { return nil }
        let posterURL = file.posterURL ?? post.posterURL ?? post.files.compactMap(\.posterURL).first
        let isAnimated = isAnimatedImage(file: file, kind: kind)
        return TVGalleryItem(
            id: file.id,
            postID: post.id,
            title: title,
            kind: kind,
            mediaURL: mediaURL,
            posterURL: posterURL,
            width: file.width ?? post.width,
            height: file.height ?? post.height,
            duration: kind == .video ? (file.duration ?? post.duration) : nil,
            isAnimatedHint: isAnimated,
            isPrivate: !file.isPublic,
            galleryCount: galleryCount,
            service: post.service,
            createdAt: file.createdAt
        )
    }

    private static func resolveKind(file: LibraryFile, post: LibraryPost) -> StageItem.Kind {
        if let mime = file.contentType?.lowercased() {
            if mime.hasPrefix("video/") { return .video }
            if mime.hasPrefix("image/") { return .image }
        }
        let ext = ((file.url?.pathExtension.isEmpty == false ? file.url?.pathExtension : nil)
            ?? (file.name as NSString).pathExtension).lowercased()
        if videoExtensions.contains(ext) { return .video }
        if imageExtensions.contains(ext) { return .image }
        if file.role == .webp { return .image }
        if post.kind == .photo || post.kind == .webp { return .image }
        return .video
    }

    private static func isAnimatedImage(file: LibraryFile, kind: StageItem.Kind) -> Bool {
        guard kind == .image else { return false }
        let mime = file.contentType?.lowercased() ?? ""
        if mime == "image/webp" || mime == "image/gif" { return true }
        let ext = ((file.url?.pathExtension.isEmpty == false ? file.url?.pathExtension : nil)
            ?? (file.name as NSString).pathExtension).lowercased()
        return ext == "webp" || ext == "gif"
    }

    private static func resolvePlayableURL(for file: LibraryFile, kind: StageItem.Kind) -> URL? {
        if file.isPublic, let url = file.url {
            return url
        }
        if let privateFileURL = file.privateFileURL {
            return privateFileURL
        }
        if let url = file.url {
            return url
        }
        let rawExt = (file.name as NSString).pathExtension.lowercased()
        let fallbackExt = kind == .video ? "mp4" : (file.contentType?.lowercased() == "image/webp" ? "webp" : "jpg")
        return KeyedStream.url(itemID: file.id, ext: rawExt.isEmpty ? fallbackExt : rawExt)
    }

    private static func displayTitle(for post: LibraryPost) -> String {
        if let custom = post.customTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !custom.isEmpty {
            return custom
        }
        if let title = post.title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
            return title
        }
        if let name = post.files.first?.name, !name.isEmpty {
            let stripped = (name as NSString).deletingPathExtension
            if !stripped.isEmpty { return stripped }
        }
        if let service = post.service, !service.isEmpty {
            return service
        }
        return "Untitled"
    }

    // MARK: - Collections & Sets Mapping

    @MainActor
    private static func items(
        forCollectionID id: String,
        shareSets: ShareSetStore,
        libraryPosts: [LibraryPost]
    ) -> [TVGalleryItem] {
        guard let collection = shareSets.collections.first(where: { $0.id == id }) else { return [] }
        let setMap = Dictionary(uniqueKeysWithValues: shareSets.sets.map { ($0.id, $0) })
        let sets = collection.setIDs.compactMap { setMap[$0] }
        return items(from: sets, libraryPosts: libraryPosts)
    }

    @MainActor
    private static func items(
        forGroupID id: String,
        shareSets: ShareSetStore,
        libraryPosts: [LibraryPost]
    ) -> [TVGalleryItem] {
        guard let group = shareSets.groups.first(where: { $0.id == id }) else { return [] }
        let colMap = Dictionary(uniqueKeysWithValues: shareSets.collections.map { ($0.id, $0) })
        let setMap = Dictionary(uniqueKeysWithValues: shareSets.sets.map { ($0.id, $0) })
        var sets: [ShareSet] = []
        for colID in group.collectionIDs {
            guard let col = colMap[colID] else { continue }
            for setID in col.setIDs {
                if let set = setMap[setID] {
                    sets.append(set)
                }
            }
        }
        return items(from: sets, libraryPosts: libraryPosts)
    }

    private static func items(from sets: [ShareSet], libraryPosts: [LibraryPost]) -> [TVGalleryItem] {
        var fileIndex: [String: (LibraryFile, LibraryPost)] = [:]
        for post in libraryPosts where !post.hidden {
            for file in post.files {
                fileIndex[file.id] = (file, post)
            }
        }

        var out: [TVGalleryItem] = []
        var seen = Set<String>()
        for set in sets {
            for shareItem in set.items where !shareItem.hidden {
                guard seen.insert(shareItem.id).inserted else { continue }
                if let (file, post) = fileIndex[shareItem.id],
                   let mapped = mapFile(file, post: post, title: displayTitle(for: post), galleryCount: 1)
                {
                    out.append(mapped)
                    continue
                }
                let kind: StageItem.Kind = shareItem.isVideo ? .video : .image
                let mediaURL: URL?
                if let publicURL = shareItem.url {
                    mediaURL = publicURL
                } else {
                    let ext = kind == .video ? "mp4" : (shareItem.contentType?.lowercased() == "image/webp" ? "webp" : "jpg")
                    mediaURL = KeyedStream.url(itemID: shareItem.id, ext: ext)
                }
                guard let url = mediaURL else { continue }
                let mime = shareItem.contentType?.lowercased() ?? ""
                let isAnim = kind == .image && (mime == "image/webp" || mime == "image/gif"
                    || url.pathExtension.lowercased() == "webp" || url.pathExtension.lowercased() == "gif")
                out.append(
                    TVGalleryItem(
                        id: shareItem.id,
                        postID: shareItem.id,
                        title: set.displayTitle,
                        kind: kind,
                        mediaURL: url,
                        posterURL: shareItem.posterURL,
                        width: shareItem.width,
                        height: shareItem.height,
                        duration: shareItem.duration,
                        isAnimatedHint: isAnim,
                        isPrivate: shareItem.url == nil,
                        galleryCount: 1,
                        service: nil,
                        createdAt: set.createdAt
                    )
                )
            }
        }
        return out
    }
}

// MARK: - Shared Source & Filter Picker Sheet (used by both Gallery and Wallpaper HUD)

struct TVGallerySourcePickerSheet: View {
    let appModel: AppModel
    let currentSource: TVGallerySource
    let currentKind: TVGalleryMediaKind
    let activeSearchQuery: String?
    let onSelect: (TVGallerySource, TVGalleryMediaKind) -> Void
    let onClose: () -> Void

    @State private var chosenKind: TVGalleryMediaKind

    init(
        appModel: AppModel,
        currentSource: TVGallerySource,
        currentKind: TVGalleryMediaKind,
        activeSearchQuery: String?,
        onSelect: @escaping (TVGallerySource, TVGalleryMediaKind) -> Void,
        onClose: @escaping () -> Void
    ) {
        self.appModel = appModel
        self.currentSource = currentSource
        self.currentKind = currentKind
        self.activeSearchQuery = activeSearchQuery
        self.onSelect = onSelect
        self.onClose = onClose
        _chosenKind = State(initialValue: currentKind)
    }

    var body: some View {
        NavigationStack {
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 36) {
                    VStack(alignment: .leading, spacing: 14) {
                        Text("MEDIA FILTER")
                            .font(TVFont.mono(18, weight: .semibold))
                            .foregroundStyle(TVColor.caption)
                        HStack(spacing: 16) {
                            ForEach(TVGalleryMediaKind.allCases) { kind in
                                Button {
                                    chosenKind = kind
                                    onSelect(currentSource, kind)
                                } label: {
                                    Label(kind.label, systemImage: kind.symbol)
                                        .font(TVFont.mono(21, weight: .semibold))
                                        .padding(.horizontal, 26)
                                        .padding(.vertical, 14)
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(chosenKind == kind ? TVColor.focus : TVColor.elevated)
                            }
                        }
                    }

                    VStack(alignment: .leading, spacing: 14) {
                        Text("LIBRARY")
                            .font(TVFont.mono(18, weight: .semibold))
                            .foregroundStyle(TVColor.caption)

                        sourceRow(
                            source: .all,
                            title: "Whole Library",
                            subtitle: "\(max(appModel.library.postCount, appModel.library.posts.count)) posts",
                            symbol: "photo.stack"
                        )

                        if let q = activeSearchQuery?.trimmingCharacters(in: .whitespacesAndNewlines), !q.isEmpty {
                            sourceRow(
                                source: .search(q),
                                title: "Current Search: \"\(q)\"",
                                subtitle: "Use active Gallery search results",
                                symbol: "magnifyingglass"
                            )
                        }
                    }

                    if !appModel.shareSets.collections.isEmpty {
                        VStack(alignment: .leading, spacing: 14) {
                            Text("COLLECTIONS")
                                .font(TVFont.mono(18, weight: .semibold))
                                .foregroundStyle(TVColor.caption)

                            ForEach(appModel.shareSets.collections) { col in
                                let count = TVGalleryMapper.itemCount(forCollection: col, shareSets: appModel.shareSets)
                                sourceRow(
                                    source: .collection(id: col.id, name: col.name),
                                    title: col.name,
                                    subtitle: "\(count) items · \(col.setIDs.count) links",
                                    symbol: "folder.fill"
                                )
                            }
                        }
                    }

                    if !appModel.shareSets.groups.isEmpty {
                        VStack(alignment: .leading, spacing: 14) {
                            Text("SETS")
                                .font(TVFont.mono(18, weight: .semibold))
                                .foregroundStyle(TVColor.caption)

                            ForEach(appModel.shareSets.groups) { group in
                                let count = TVGalleryMapper.itemCount(forGroup: group, shareSets: appModel.shareSets)
                                sourceRow(
                                    source: .group(id: group.id, name: group.name),
                                    title: group.name,
                                    subtitle: "\(count) items · \(group.collectionIDs.count) collections",
                                    symbol: "rectangle.stack.fill"
                                )
                            }
                        }
                    }
                }
                .padding(.horizontal, 80)
                .padding(.vertical, 44)
            }
            .background(TVColor.bg.ignoresSafeArea())
            .navigationTitle("Choose Source")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done", action: onClose)
                }
            }
            .task {
                if appModel.shareSets.state == .idle {
                    await appModel.shareSets.refresh()
                }
            }
        }
    }

    private func sourceRow(
        source: TVGallerySource,
        title: String,
        subtitle: String,
        symbol: String
    ) -> some View {
        let isSelected = source == currentSource
        return Button {
            onSelect(source, chosenKind)
            onClose()
        } label: {
            HStack(spacing: 20) {
                Image(systemName: symbol)
                    .font(.system(size: 26, weight: .semibold))
                    .foregroundStyle(isSelected ? TVColor.focus : TVColor.text)
                    .frame(width: 40)
                VStack(alignment: .leading, spacing: 4) {
                    Text(title)
                        .font(TVFont.mono(24, weight: .semibold))
                        .foregroundStyle(TVColor.text)
                        .lineLimit(1)
                    Text(subtitle)
                        .font(TVFont.mono(18))
                        .foregroundStyle(TVColor.caption)
                }
                Spacer()
                if isSelected {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 28))
                        .foregroundStyle(TVColor.focus)
                }
            }
            .padding(.horizontal, 28)
            .padding(.vertical, 20)
            .background(
                isSelected ? TVColor.focus.opacity(0.16) : TVColor.surface,
                in: RoundedRectangle(cornerRadius: 18, style: .continuous)
            )
        }
        .buttonStyle(.plain)
    }
}
