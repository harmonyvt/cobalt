import Foundation
import UniformTypeIdentifiers

// One media, many renditions (CONTRACT-MEDIA.md): the join of the device's `StoredMedia` with the
// library's `LibraryPost`, and what the detail can do with it.

extension AppModel {
    // MARK: - Joining

    /// The device's media, joined with the library's post for it when the library has one.
    public func mediaItem(for local: StoredMedia) -> MediaItem {
        let post = library.posts.first { MediaItem.joins(local, $0) }
        return withLocalTitle(MediaItem.merge(local: local, post: post)!)          // `local` is non-nil: never nil
    }

    /// The library's post, joined with the device's media for it when the store has one.
    public func mediaItem(for post: LibraryPost) -> MediaItem {
        let local = store.media(joining: post)                                      // = `store.media.first { MediaItem.joins($0, post) }`
        return withLocalTitle(MediaItem.merge(local: local, post: post)!)          // `post` is non-nil: never nil
    }

    /// The device's own rename of a media wins over a copy the store carries (it is the newer one).
    /// A `StoredMedia` a view still holds may predate a rename: the store's record is the current one.
    private func withLocalTitle(_ item: MediaItem) -> MediaItem {
        var item = item
        if let local = item.local, let current = store.media(id: local.id) { item.localTitle = current.customTitle }
        if let title = library.localTitles[item.id] { item.localTitle = title }
        return item
    }

    // MARK: - Renaming (CONTRACT-LIBRARY2 decisions 5-8)

    /// Decision 5: optimistic (the title shows at once, on the library's post and on this device), then
    /// `PATCH /library/items/<id>/post` when the media has a server file and the server has `titles`;
    /// a failure reverts both and throws the mapped failure (`couldn't rename that. try again.`).
    /// `nil`, an empty or blank text, or the default text clears the custom title. Without the capability
    /// (an older deploy, plain cobalt) the rename stays on this device and no request is made.
    public func rename(_ item: MediaItem, to raw: String?) async throws {
        let cleaned = raw.flatMap(MediaTitle.clean)
        let new: String? = cleaned == item.defaultTitleText ? nil : cleaned
        guard new != item.customTitle else { return }

        let post = item.post
        let previousPost = post?.customTitle
        let previousLocal = item.localTitle
        persistLocalTitle(new, for: item)
        guard capabilities.titles, let post, let anchor = post.files.first?.id else { return }

        if let sync = library.sync, sync.isActive {
            let before = library.storedPost(post.id) ?? post
            library.setCustomTitle(new, post: post.id)
            var after = before
            after.customTitle = new
            do {
                try await sync.enqueueTitle(before: before, after: after, anchor: anchor, title: new) { [weak self] in
                    self?.library.setCustomTitle(previousPost, post: post.id)
                    self?.persistLocalTitle(previousLocal, for: item)
                }
            } catch {
                library.setCustomTitle(previousPost, post: post.id)
                persistLocalTitle(previousLocal, for: item)
                throw failure(from: error)
            }
            return
        }
        library.setCustomTitle(new, post: post.id)
        do {
            let result = try await ctx.client.setTitle(anchor: anchor, new)
            // the server may have trimmed or cut it further than we did: its answer is the truth
            if result.title != new {
                library.setCustomTitle(result.title, post: post.id)
                persistLocalTitle(result.title, for: item)
            }
        } catch {
            library.setCustomTitle(previousPost, post: post.id)
            persistLocalTitle(previousLocal, for: item)
            throw failure(from: error)
        }
    }

    /// This device keeps the title too (decision 8): on every record of the media (`StoredVideo.title`).
    /// A post this device holds no media for (and a store write that failed) keeps it in memory only,
    /// in `library.localTitles`, which `mediaItem(for:)` overlays.
    func persistLocalTitle(_ title: String?, for item: MediaItem) {
        if let local = item.local, store.writeTitle(title, media: local.id) {
            library.setLocalTitle(nil, media: item.id)               // the store is the copy now
        } else {
            library.setLocalTitle(title, media: item.id)
        }
    }

    // MARK: - Public or private (CONTRACT-VISIBILITY.md)

    /// Library file ids with a switch on its way to the server.
    public var visibilityInFlight: Set<String> { library.visibilityInFlight }

    /// The switch of this rendition is on its way to the server.
    public func isChangingVisibility(_ rendition: Rendition) -> Bool {
        rendition.file.map { library.visibilityInFlight.contains($0.id) } ?? false
    }

    /// Turns a rendition's public link on or off. Optimistic like `rename`: the library's file flips at once (off
    /// drops its link; on has none to show until the server's answer, which carries the same link every time),
    /// then `PATCH /library/items/<id>/visibility`; a failure puts the file back and throws the mapped failure.
    /// On success the server's file replaces ours and this device's record of the original follows (the link is
    /// kept or cleared). One request per file at a time: a second call while one runs changes nothing.
    /// Throws `.unsupported` without the capability, or for a rendition the server does not take.
    @discardableResult
    public func setVisibility(_ rendition: Rendition, public makePublic: Bool) async throws -> VisibilityChange {
        guard capabilities.visibility, let listed = rendition.file, listed.canToggleVisibility else {
            throw PipelineFailure.unsupported
        }
        guard !library.visibilityInFlight.contains(listed.id) else { return VisibilityChange(file: listed, cacheCleared: nil) }
        let previous = library.file(id: listed.id) ?? listed
        if let sync = library.sync, sync.isActive, let before = library.postOwning(file: listed.id) {
            var optimistic = previous
            optimistic.wireVisibility = makePublic ? .public : .private
            if !makePublic { optimistic.url = nil }
            library.replace(file: optimistic)
            var after = before
            if let index = after.files.firstIndex(where: { $0.id == listed.id }) {
                after.files[index] = optimistic
                after.visibility = after.files.first { $0.role == .privateCopy }?.visibility
                    ?? (after.files.contains(where: \.isPublic) ? .public : .private)
            }
            do {
                try await sync.enqueueVisibility(before: before, after: after, fileID: listed.id, makePublic: makePublic)
            } catch {
                library.replace(file: previous)
                throw failure(from: error)
            }
            return VisibilityChange(file: optimistic, cacheCleared: nil)
        }
        library.visibilityInFlight.insert(listed.id)
        defer { library.visibilityInFlight.remove(listed.id) }

        var optimistic = previous
        optimistic.wireVisibility = makePublic ? .public : .private
        if !makePublic { optimistic.url = nil }
        library.replace(file: optimistic)
        do {
            let change = try await ctx.client.setVisibility(item: listed.id, public: makePublic)
            library.replace(file: change.file)
            if !rendition.isWebp, let local = rendition.local {
                ctx.store.setPublicURL(change.file.isPublic ? change.file.url : nil, forSession: local.sessionID, orEntry: local.id)
            }
            return change
        } catch {
            library.replace(file: previous)
            throw failure(from: error)
        }
    }

    // MARK: - Another webp

    /// "another webp" / "make a webp": the home tab, the focus on this media with the trim open; the
    /// run's webp joins this media (`Pipeline.targetMediaID`). The source is the local original when
    /// it is on disk, else the open session, else the library item reopened (5 days). Generalises
    /// `trimNewWebp(from:)`, which stays.
    public func makeWebp(for item: MediaItem) async {
        guard !isHiddenPost(item) else { return }          // nothing is made from a hidden post: it could end up public
        var item = item
        // A media the device has but the library has not been loaded for yet: its post is where the
        // private copy (the reopen) lives.
        if item.post == nil, let local = item.local, capabilities.library, library.posts.isEmpty {
            await library.refresh()
            item = mediaItem(for: local)
        }
        selectedTab = .save
        if let post = item.post {
            pipeline.resumeFromLibrary(post)
        } else if let local = item.local,
                  let sid = local.original?.sessionID ?? local.renditions.compactMap(\.sessionID).first {
            let source = local.original ?? local.face
            pipeline.resume(session: sid, media: MediaInfo(
                name: local.title, duration: source.duration, width: source.width, height: source.height,
                bytes: source.bytes, isImage: false))
        } else {
            return                                                  // nothing to make a webp from
        }
        pipeline.targetMediaID = item.local?.id                      // after `begin`, which cleared it
    }

    /// The live background WebP conversion job for `item` (or its gallery motion `itemIndex`), if any.
    public func webpJob(for item: MediaItem, itemIndex: Int? = nil) -> Job? {
        let localID = item.local?.id
        let postID = item.post?.id
        var sessions = item.local?.sessionIDs ?? []
        if let post = item.post {
            sessions.insert(post.id)
            if let id = post.session?.id { sessions.insert(id) }
        }
        return queue.jobs.last { job in
            guard job.isLive, job.via == .make else { return false }
            let p = job.pipeline
            guard case .rendering = p.state else { return false }
            if let itemIndex, p.renderItem != nil, p.renderItem != itemIndex { return false }
            if let localID, p.targetMediaID == localID { return true }
            if let postID, p.targetPostKey == postID { return true }
            if let sid = p.sessionID, sessions.contains(sid) { return true }
            return false
        }
    }

    /// Queues a background WebP conversion for a video without leaving the library or focusing the save tab.
    /// Uses `settings.webpQuality` (default medium) and `settings.webpWidth`.
    @discardableResult
    public func queueWebp(for item: MediaItem) async -> Job? {
        guard !isHiddenPost(item), capabilities.studio else { return nil }
        var item = item
        if item.post == nil, let local = item.local, capabilities.library, library.posts.isEmpty {
            await library.refresh()
            item = mediaItem(for: local)
        }
        if let active = webpJob(for: item) { return active }
        let post = item.post
        let openSession = post?.session.flatMap { $0.status == .ready && $0.expiresAt > ctx.clock.now() ? $0.id : nil }
        let sourceFile = post?.files.first { $0.role == .privateCopy } ?? post?.files.first { $0.role != .webp }
        let localSession = item.local.flatMap { $0.original?.sessionID ?? $0.renditions.compactMap(\.sessionID).first }
        let resolvedOpen = openSession ?? (sourceFile == nil ? localSession : nil)
        guard resolvedOpen != nil || sourceFile != nil else { return nil }

        let sourceLocal = item.local?.original ?? item.local?.face
        let info = MediaInfo(
            name: item.titleText,
            duration: post?.duration ?? sourceFile?.duration ?? sourceLocal?.duration,
            width: post?.width ?? sourceFile?.width ?? sourceLocal?.width,
            height: post?.height ?? sourceFile?.height ?? sourceLocal?.height,
            bytes: sourceFile?.bytes ?? sourceLocal?.bytes,
            isImage: false
        )
        return queue.addWebp(
            session: resolvedOpen,
            libraryItem: sourceFile?.id,
            media: info,
            link: item.link ?? post?.link,
            item: nil,
            mediaID: item.local?.id,
            postKey: post?.id,
            titleItemID: post?.files.first?.id
        )
    }

    // MARK: - Photos

    /// The Photos ledger key of a rendition (CONTRACT-MEDIA 1.15): the key of its local record (`s:<sid>` for
    /// a video, `w:<url>` for a webp), else for a webp this device never held the key its record would get
    /// (`w:<public url>`). A video with no local record has none.
    func photosKey(of rendition: Rendition) -> String? {
        if let local = rendition.local { return PhotosKey.of(local) }
        guard rendition.isWebp, let url = rendition.file?.url ?? rendition.publicURL else { return nil }
        return PhotosKey.of(kind: .webp, sessionID: nil, remoteURL: url, storeID: "")
    }

    /// Where the rendition is in the owner's Photos right now: the album, the library, or nowhere. Reads the
    /// same ledger the album sync and the focus's "save to photos" write.
    public func photosPlacement(of rendition: Rendition) -> PhotosPlacement {
        guard let key = photosKey(of: rendition) else { return .none }
        return ctx.photosPlacement(forKey: key)
    }

    /// "save to photos" from the detail: the file goes to Photos (into the `cobalt` album when the app's sync
    /// has it on) and its ledger key is recorded, so the sync never adds it again and the button reads
    /// "in your cobalt album" / "in your photos" (`photosPlacement(of:)`). A rendition with no file here
    /// first fetches its stored copy: the library's file (as `LibraryModel.copy` does), else a webp's public
    /// link. The Mac saves with a panel in the UI and does not call this.
    public func saveToPhotos(_ rendition: Rendition) async throws {
        try await saveToPhotos(rendition, key: photosKey(of: rendition))
    }

    func saveToPhotos(_ rendition: Rendition, key: String?) async throws {
        let fm = FileManager.default
        var source: URL?
        var temporary = false
        if let url = rendition.local?.fileURL, fm.fileExists(atPath: url.path) { source = url }
        do {
            if source == nil {
                if let file = rendition.file {
                    (source, temporary) = try await library.copy(file)
                } else if rendition.isWebp, let url = rendition.publicURL {
                    let name = url.lastPathComponent.isEmpty ? "rendition.webp" : url.lastPathComponent
                    source = try await ctx.client.download(.open(url), to: ctx.store.inboxURL(for: name), progress: { _ in })
                    temporary = true
                }
            }
            guard let file = source else { throw PipelineFailure.unsupported }
            defer { if temporary { try? fm.removeItem(at: file) } }
            // the bytes decide, not the name: a picture stored without an extension sits on disk as `<id>.mp4`, and
            // Photos refuses a picture handed over as a video
            let isImage = FileSniff.kind(of: file)?.isImage ?? (rendition.isWebp || MediaExtension.isImage(file.pathExtension))
            do {
                try await ctx.savePhoto(fileURL: file, isImage: isImage, key: key)
            } catch {
                Telemetry.log(.error, .photos, "save to photos failed", data: Telemetry.errorData(error).merging([
                    "ext": .string(file.pathExtension.lowercased()), "image": .bool(isImage),
                ]) { a, _ in a })
                throw error
            }
        } catch {
            if let mapped = pipelineFailure(from: error, during: .saving, limits: ctx.capabilities.limits) { throw mapped }
            throw error
        }
    }

    // MARK: - Removing

    /// Whether `pipeline` is actively running work that must keep its pinned files intact.
    private static func isPipelineActivelyRunning(_ p: Pipeline) -> Bool {
        switch p.state {
        case .fetching, .uploading, .saving, .reading, .rendering:
            return true
        case .gallery:
            return !p.galleryIsSettled
        default:
            return p.keepRequest != nil || p.hostRequest != nil
        }
    }

    /// Releases store pins held by finished/settled pipelines (e.g., a saved job waiting to retire in `JobQueue`
    /// or a settled gallery preview) for `recordIDs` so explicit or remote deletes are not blocked by stale pins.
    func releaseSettledPipelinePins(for recordIDs: Set<String>) {
        guard !recordIDs.isEmpty else { return }
        for job in queue.jobs where !Self.isPipelineActivelyRunning(job.pipeline) {
            job.pipeline.releaseStorePins(matching: recordIDs)
        }
        if !Self.isPipelineActivelyRunning(queue.idlePipeline) {
            queue.idlePipeline.releaseStorePins(matching: recordIDs)
        }
        for run in ctx.background.runs where !Self.isPipelineActivelyRunning(run) {
            run.releaseStorePins(matching: recordIDs)
        }
    }

    /// Cancels every queued, downloading, or mid-landing transfer (and share-sheet `PendingOriginals`) associated with
    /// `item` or the specified `renditions`.
    func cancelDownloads(for item: MediaItem, renditions: [Rendition]? = nil) {
        let targets = renditions ?? item.renditions
        var keys = targets.flatMap { OfflineKey.aliases(of: $0) }
        var recordIDs: Set<String> = []
        var mediaIDs: Set<String> = []
        var sessionIDs: Set<String> = []
        var libraryIDs: Set<String> = []
        var remoteURLs: Set<URL> = []

        if renditions == nil {
            if let local = item.local {
                mediaIDs.insert(local.id)
                sessionIDs.formUnion(local.sessionIDs)
                for r in local.renditions {
                    recordIDs.insert(r.id)
                    if let lid = r.libraryID { libraryIDs.insert(lid) }
                    if let url = r.remoteURL { remoteURLs.insert(url) }
                    if let url = r.publicURL { remoteURLs.insert(url) }
                }
            }
            if let post = item.post {
                sessionIDs.insert(post.id)
                if let sid = post.session?.id { sessionIDs.insert(sid) }
                for f in post.files {
                    libraryIDs.insert(f.id)
                    if let url = f.url { remoteURLs.insert(url) }
                }
            }
        }
        for r in targets {
            if let local = r.local {
                recordIDs.insert(local.id)
                if renditions == nil { mediaIDs.insert(local.mediaID) }
                if let sid = local.sessionID, renditions == nil { sessionIDs.insert(sid) }
                if let lid = local.libraryID { libraryIDs.insert(lid) }
                if let url = local.remoteURL { remoteURLs.insert(url) }
                if let url = local.publicURL { remoteURLs.insert(url) }
            }
            for id in r.serverFileIDs { libraryIDs.insert(id) }
            if let url = r.file?.url { remoteURLs.insert(url) }
            if let url = r.hosted?.url { remoteURLs.insert(url) }
            if let url = r.publicURL { remoteURLs.insert(url) }
        }
        keys += libraryIDs.map { "f:\($0)" }
        keys += recordIDs.map { "l:\($0)" }
        keys += sessionIDs.map { "s:\($0)" }
        offlineDownloads.cancelMatching(
            keys: keys, recordIDs: recordIDs, mediaIDs: mediaIDs,
            sessionIDs: sessionIDs, libraryIDs: libraryIDs, remoteURLs: remoteURLs)
    }

    /// "remove from this iphone": every local record of the media goes, the server keeps its copies.
    /// False (nothing removed) when a rendition is in use.
    @discardableResult
    public func removeFromDevice(_ item: MediaItem) async -> Bool {
        await store.boot()
        var mediaIDs: [String] = []
        if let local = item.local, store.media(id: local.id) != nil { mediaIDs.append(local.id) }
        if let post = item.post {
            for m in store.allMedia(joining: post) where !mediaIDs.contains(m.id) {
                mediaIDs.append(m.id)
            }
        }
        guard !mediaIDs.isEmpty else { return false }
        let recordIDs = Set(mediaIDs.flatMap { store.media(id: $0)?.renditions.map(\.id) ?? [] })
        releaseSettledPipelinePins(for: recordIDs)
        if recordIDs.contains(where: { store.isInUse($0) }) { return false }
        cancelDownloads(for: item)
        var removed = false
        for id in mediaIDs {
            if await store.removeMedia(id) { removed = true }
        }
        return removed
    }

    /// True while this device runs something for the media: the focus (any run on a session of the
    /// media, or aimed at it), a detached render or a keep-original on one of its sessions.
    /// `delete everything` is disabled meanwhile (the server's 409 covers runs started elsewhere).
    public func isBusy(_ item: MediaItem) -> Bool {
        let localID = item.local?.id
        let postID = item.post?.id
        var sessions = item.local?.sessionIDs ?? []
        if let post = item.post {
            sessions.insert(post.id)
            if let id = post.session?.id { sessions.insert(id) }
        }
        let storedIDs = Set(item.local?.renditions.map(\.id) ?? [])
        func relates(_ p: Pipeline) -> Bool {
            if let localID, p.targetMediaID == localID { return true }
            if let postID, p.targetPostKey == postID { return true }
            if let sid = p.sessionID, sessions.contains(sid) { return true }
            if let stored = p.stored, storedIDs.contains(stored.id) { return true }
            return false
        }
        func isRunning(_ p: Pipeline) -> Bool {
            if case .idle = p.state {
                return p.keepRequest != nil || p.hostRequest != nil
            }
            if case .gallery = p.state, p.galleryIsSettled {
                // a saved gallery on screen is not work in flight
                return false
            }
            return true
        }
        if relates(pipeline), isRunning(pipeline) { return true }
        if queue.jobs.contains(where: { $0.isLive && relates($0.pipeline) }) { return true }
        return ctx.background.runs.contains { relates($0) && isRunning($0) }
    }

    // MARK: - Deleting

    /// One webp: on the server when it has a deletable name (`DELETE /media/<name>`, then `library`
    /// drops the file), and the local record. A webp with no name only leaves this device ("remove
    /// this webp from this iphone"). A webp the server already no longer has counts as deleted.
    public func deleteWebp(_ rendition: Rendition, of item: MediaItem) async throws {
        guard rendition.isWebp else { throw PipelineFailure.unsupported }
        if let name = rendition.deletableName {
            try await deleteOnServer(name)
            if let file = rendition.file { library.drop(files: [file.id]) }
        }
        cancelDownloads(for: item, renditions: [rendition])
        savePull.noteDeleted(fileIDs: rendition.serverFileIDs)
        await store.boot()
        let matched = store.recordIDs(matchingRendition: rendition, in: item)
        releaseSettledPipelinePins(for: matched.records)
        if !matched.records.isEmpty || !matched.media.isEmpty {
            await store.removeDeleted(ids: matched.records, pruneMediaIDs: matched.media)
        }
    }

    /// `delete everything` (CONTRACT-MEDIA 1.12): the whole media for everyone.
    /// (b) when `capabilities.deletePost` and the item has a post: one call,
    /// `client.deletePost(anchor: post.files.first.id)`. (a) otherwise: `deleteMedia(name:)` for every
    /// webp with a deletable name, one at a time. Local records are removed for every rendition the
    /// server confirmed gone; on (b) `.done` the whole local media goes (`store.removeDeleted`) and
    /// `library` drops the post. Throws `PipelineFailure.serverBusy` for the server's 409 and the
    /// mapped failure when no answer came; never throws for a partial result. The Photos album and its
    /// ledger are never touched: what is in Photos stays, and is never added again.
    public func deleteEverything(_ item: MediaItem) async throws -> DeleteOutcome {
        if capabilities.deletePost, let post = item.post, let anchor = post.files.first?.id {
            return try await deleteWholePost(item, post: post, anchor: anchor)
        }
        return try await deleteWebpsOnly(item)
    }

    /// Device files leave only after the server has accepted the delete. A refusal puts the library row back
    /// and the files are still here.
    private func removeLocalMedia(of item: MediaItem, remaining: Set<String> = []) async {
        await store.boot()
        guard remaining.isEmpty else {
            // Partial: what the server confirmed gone leaves this device too; the rest stays.
            var goneRecords: Set<String> = []
            var pruneMedia: Set<String> = []
            var goneRenditions: [Rendition] = []
            var goneFileIDs: [String] = []
            for rendition in item.renditions {
                let ids = Set(rendition.serverFileIDs)
                guard !ids.isEmpty, ids.isDisjoint(with: remaining) else { continue }
                goneRenditions.append(rendition)
                goneFileIDs.append(contentsOf: rendition.serverFileIDs)
                let matched = store.recordIDs(matchingRendition: rendition, in: item)
                goneRecords.formUnion(matched.records)
                pruneMedia.formUnion(matched.media)
            }
            if let post = item.post {
                for file in post.files where !remaining.contains(file.id) {
                    goneFileIDs.append(file.id)
                    let matched = store.recordIDs(matchingFile: file, post: post)
                    goneRecords.formUnion(matched.records)
                    pruneMedia.formUnion(matched.media)
                }
            }
            if !goneRenditions.isEmpty { cancelDownloads(for: item, renditions: goneRenditions) }
            if !goneFileIDs.isEmpty {
                offlineDownloads.cancelMatching(libraryIDs: Set(goneFileIDs))
                savePull.noteDeleted(fileIDs: goneFileIDs)
            }
            releaseSettledPipelinePins(for: goneRecords)
            if !goneRecords.isEmpty || !pruneMedia.isEmpty {
                await store.removeDeleted(ids: goneRecords, pruneMediaIDs: pruneMedia)
            }
            return
        }
        cancelDownloads(for: item)
        let fileIDs = item.post?.files.map(\.id) ?? item.renditions.flatMap(\.serverFileIDs)
        savePull.noteDeleted(postID: item.post?.id, fileIDs: fileIDs)

        let matched: (records: Set<String>, media: Set<String>)
        if let post = item.post {
            matched = store.recordIDs(matchingPost: post, localMediaID: item.local?.id)
        } else if let local = item.local {
            let current = store.media(id: local.id) ?? local
            matched = (Set(current.renditions.map(\.id)), [current.id])
        } else {
            return
        }
        releaseSettledPipelinePins(for: matched.records)
        if !matched.records.isEmpty || !matched.media.isEmpty {
            await store.removeDeleted(ids: matched.records, mediaIDs: matched.media)
        }
    }

    private func deleteWholePost(_ item: MediaItem, post: LibraryPost, anchor: String) async throws -> DeleteOutcome {
        if let sync = library.sync, sync.isActive {
            let before = library.storedPost(post.id) ?? post
            library.drop(post: post.id)
            // The server may leave files behind (`502 error.library.partial`): the outbox then keeps
            // the post with those, only the confirmed renditions leave the device, and the answer is
            // `.partial`, as without the engine.
            let remaining: [String]
            do {
                remaining = try await sync.enqueueDelete(post: before, anchor: anchor) { [weak self] left in
                    await self?.removeLocalMedia(of: item, remaining: Set(left))
                }
            } catch {
                throw failure(from: error)
            }
            return remaining.isEmpty ? .done : .partial(remaining: remaining.count)
        }
        let result: PostDeleteResult
        do {
            result = try await ctx.client.deletePost(anchor: anchor)
        } catch PipelineFailure.expired {
            result = PostDeleteResult(deletedFiles: 0, deletedBytes: 0, remaining: [])    // already gone
        } catch {
            throw failure(from: error)
        }
        let remaining = Set(result.remaining)
        if remaining.isEmpty {
            library.drop(post: post.id)
            await removeLocalMedia(of: item)
            return .done
        }
        // Partial: what the server confirmed gone leaves this device too; the rest stays on the tabs.
        library.drop(files: Set(post.files.map(\.id)).subtracting(remaining))
        await removeLocalMedia(of: item, remaining: remaining)
        return .partial(remaining: result.remaining.count)
    }

    private func deleteWebpsOnly(_ item: MediaItem) async throws -> DeleteOutcome {
        var remaining = 0
        for webp in item.webps {
            guard let name = webp.deletableName else {
                if webp.file != nil || webp.publicURL != nil { remaining += 1 }       // on the server, no way to delete it
                continue
            }
            do {
                try await deleteOnServer(name)
            } catch {
                let mapped = failure(from: error)
                if let f = mapped as? PipelineFailure, f == .keyInvalid || f == .keyMissing { throw f }
                remaining += 1
                continue
            }
            if let file = webp.file { library.drop(files: [file.id]) }
            cancelDownloads(for: item, renditions: [webp])
            savePull.noteDeleted(fileIDs: webp.serverFileIDs)
            await store.boot()
            let matched = store.recordIDs(matchingRendition: webp, in: item)
            releaseSettledPipelinePins(for: matched.records)
            if !matched.records.isEmpty || !matched.media.isEmpty {
                await store.removeDeleted(ids: matched.records, pruneMediaIDs: matched.media)
            }
        }
        if remaining > 0 { return .partial(remaining: remaining) }
        let video = item.video
        let hostedLink = video?.publicURL != nil
        let privateCopy = video?.file != nil || (item.post == nil && video?.local?.sessionID != nil)
        return hostedLink || privateCopy ? .leftOnServer(hostedLink: hostedLink, privateCopy: privateCopy) : .done
    }

    /// Cleans up local records, in-flight downloads, and Finder copies for posts or individual files removed
    /// on the server (e.g., deleted on iOS, Web, or MCP and synced to macOS). Purely local/unsynced saves,
    /// hidden posts, and in-flight local sessions are never touched.
    func handleRemoteDeletes(_ delta: SyncApplyDelta) async {
        guard !delta.isEmpty else { return }
        await store.boot()

        var wholeRecords: Set<String> = []
        var wholeMedia: Set<String> = []
        var singleRecords: Set<String> = []
        var pruneMedia: Set<String> = []

        for post in delta.removedPosts {
            if holdsSession(post.id) || (post.session.map { holdsSession($0.id) } == true) { continue }
            if library.hiddenPosts.contains(where: { $0.id == post.id }) { continue }

            var sessions: Set<String> = [post.id]
            if let sid = post.session?.id { sessions.insert(sid) }
            let fileIDs = Set(post.files.map(\.id))
            let urls = Set(post.files.compactMap(\.url))
            let matched = store.recordIDs(matchingPost: post)
            offlineDownloads.cancelMatching(
                recordIDs: matched.records, mediaIDs: matched.media,
                sessionIDs: sessions, libraryIDs: fileIDs, remoteURLs: urls)
            savePull.noteDeleted(postID: post.id, fileIDs: post.files.map(\.id))
            wholeRecords.formUnion(matched.records)
            wholeMedia.formUnion(matched.media)
        }

        for postID in delta.gonePostIDs where !postID.isEmpty {
            if holdsSession(postID) || library.hiddenPosts.contains(where: { $0.id == postID }) { continue }
            let matched = store.recordIDs(matchingPostID: postID)
            offlineDownloads.cancelMatching(
                recordIDs: matched.records, mediaIDs: matched.media,
                sessionIDs: [postID], libraryIDs: [postID])
            savePull.noteDeleted(postID: postID)
            wholeRecords.formUnion(matched.records)
            wholeMedia.formUnion(matched.media)
        }

        for removed in delta.removedFiles {
            if holdsSession(removed.post.id) || (removed.post.session.map { holdsSession($0.id) } == true) { continue }
            let matched = store.recordIDs(matchingFile: removed.file, post: removed.post)
            offlineDownloads.cancelMatching(
                recordIDs: matched.records,
                libraryIDs: [removed.file.id],
                remoteURLs: removed.file.url.map { [$0] } ?? [])
            savePull.noteDeleted(fileIDs: [removed.file.id])
            singleRecords.formUnion(matched.records)
            pruneMedia.formUnion(matched.media)
        }

        let allRecords = wholeRecords.union(singleRecords)
        releaseSettledPipelinePins(for: allRecords)
        if !allRecords.isEmpty || !wholeMedia.isEmpty || !pruneMedia.isEmpty {
            await store.removeDeleted(ids: allRecords, mediaIDs: wholeMedia, pruneMediaIDs: pruneMedia)
        }
    }

    /// `DELETE /media/<name>`; a webp the server no longer has (404) is as good as deleted.
    private func deleteOnServer(_ name: String) async throws {
        do {
            try await ctx.client.deleteMedia(name: name)
        } catch CobaltError.api(_, 404) {
            return
        } catch CobaltError.invalidResponse(404) {
            return
        } catch {
            throw failure(from: error)
        }
    }

    /// The failure a screen can word; a revoked key is told to the app, as every other call does.
    private func failure(from error: Error) -> Error {
        let mapped = pipelineFailure(from: error, during: .saving, limits: ctx.capabilities.limits) ?? error
        if let f = mapped as? PipelineFailure, f == .keyInvalid { markKeyInvalid() }
        return mapped
    }
}
