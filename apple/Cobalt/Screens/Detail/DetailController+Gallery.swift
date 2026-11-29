import CobaltKit
import Foundation

/// What the gallery detail does and asks about (CONTRACT-GALLERY 1.18-1.20): which page of the pager is shown, `select
/// photos`, the switch of the whole post, saving some or all to Photos on request, copying links and text, deleting one
/// photo or one made file, trying a missing photo again, and `make a webp` of a video item. The actions go to `AppModel`
/// (CONTRACT-GALLERY.A0-API.md section 7); the model's answer is what the screen shows next. Nothing is faked.
extension DetailController {
    // MARK: - pages and tabs

    /// The page of the pager on screen; nil on a made file's tab (and for a media with no pager).
    func currentPage(in item: MediaItem) -> GalleryPage? {
        guard item.detailShape != .classic else { return nil }
        let pages = item.galleryPages
        guard !pages.isEmpty else { return nil }
        // a tab of a made file or a webp (a rendition that is not one of the pages) is not the pager
        if let selectedID, let r = item.rendition(id: selectedID), !r.isItem, !pages.contains(where: { $0.rendition?.id == r.id }) {
            return nil
        }
        let wanted = pageIndex ?? selectedID.flatMap { item.rendition(id: $0)?.itemIndex } ?? pages[0].index
        return pages.first { $0.index >= wanted } ?? pages.last
    }

    /// The rendition the rows under the hero are about: the page's file, a made file, or (on a page that was never saved)
    /// the first item, which only stands in for the rows that need some file.
    func galleryRendition(in item: MediaItem) -> Rendition {
        if let page = currentPage(in: item) { return page.rendition ?? item.items.first ?? item.renditions[0] }
        if let selectedID, let r = item.rendition(id: selectedID) { return r }
        return item.items.first ?? item.renditions[0]
    }

    /// The tab that is selected: `items` for the pager, else the rendition's id.
    func tabID(in item: MediaItem) -> String {
        if item.detailShape != .classic, currentPage(in: item) != nil { return DetailTab.items }
        return selected(in: item).id
    }

    func selectTab(_ id: String, in item: MediaItem) {
        guard item.detailShape != .classic else { select(id); return }
        guard id == DetailTab.items else { select(id); return }
        guard currentPage(in: item) == nil else { return }
        selectedID = nil
        notice = nil
        flash = nil
        endSelecting()
        if phase == .failed, retry != .deleteEverything { phase = .idle; retry = nil }
    }

    func selectPage(_ index: Int, in item: MediaItem) {
        pageIndex = index
        selectedID = item.items.first { $0.itemIndex == index }?.id
        notice = nil
        flash = nil
        if phase == .failed, retry != .deleteEverything { phase = .idle; retry = nil }
    }

    /// The next (`+1`) or the previous (`-1`) page, if there is one.
    func movePage(_ delta: Int, in item: MediaItem) {
        let pages = item.galleryPages
        guard let page = currentPage(in: item), let at = pages.firstIndex(where: { $0.index == page.index }) else { return }
        let to = at + delta
        guard pages.indices.contains(to) else { return }
        selectPage(pages[to].index, in: item)
    }

    // MARK: - select photos

    func beginSelecting(with index: Int? = nil) {
        selecting = true
        picked = index.map { [$0] } ?? []
        flash = nil
        notice = nil
    }

    func endSelecting() {
        selecting = false
        picked = []
    }

    func toggle(_ index: Int) {
        if picked.contains(index) { picked.remove(index) } else { picked.insert(index) }
    }

    /// Ticks every photo of the post, or clears them all when every one is already ticked.
    func toggleAll(in item: MediaItem) {
        let all = Set(item.items.compactMap(\.itemIndex))
        picked = all.isSubset(of: picked) ? [] : all
    }

    /// The ticked photos that exist, in the post's order.
    func pickedRenditions(in item: MediaItem) -> [Rendition] {
        item.items.filter { r in r.itemIndex.map { picked.contains($0) } ?? false }
    }

    // MARK: - share the files

    /// Local file URLs for the system share sheet, in `renditions` order. One `localCopy` at a time.
    /// A public link is not a file: `publicURL` is never returned. The URL `localCopy` returns is kept —
    /// deleting it can destroy the only copy (the original, or a temp in the inbox).
    func localFileURLs(for renditions: [Rendition]) async -> [URL] {
        notice = nil
        var urls: [URL] = []
        var firstError: Error?
        for rendition in renditions {
            if let url = rendition.local?.fileURL, url.isFileURL, FileManager.default.fileExists(atPath: url.path) {
                urls.append(url)
                continue
            }
            guard let file = rendition.file else { continue }
            do {
                let copied = try await model.library.localCopy(file)
                // Never `rendition.publicURL`: an https link is not a file the share sheet can send.
                guard copied.isFileURL else { continue }
                urls.append(copied)
            } catch {
                if firstError == nil { firstError = error }
            }
        }
        if urls.isEmpty {
            notice = firstError.map(Self.words) ?? DetailWords.notOnThisDevice
        } else if let firstError {
            notice = Self.words(firstError)
        }
        return urls
    }

    // MARK: - words

    /// A neutral line under the actions for a moment.
    func say(_ text: String) {
        notice = nil
        flash = text
        Task {
            try? await Task.sleep(for: .seconds(3.5))
            if flash == text { flash = nil }
        }
    }

    // MARK: - Photos, on request

    /// `save all to photos` (every item of the post) or the ticked ones.
    func saveToPhotos(_ renditions: [Rendition], of item: MediaItem) async {
        guard batchPhotos != .working, !renditions.isEmpty else { return }
        notice = nil
        flash = nil
        batchPhotos = .working
        do {
            try await RenditionPhotos.save(renditions, of: item, model: model)
            batchPhotos = .done
            #if os(macOS)
            say(DetailWords.savedToFolder(renditions.count))
            #else
            say(DetailWords.savedToPhotos(renditions.count))
            #endif
            endSelecting()
        } catch {
            batchPhotos = .idle
            notice = Self.words(error)
            return
        }
        try? await Task.sleep(for: .seconds(1.8))
        batchPhotos = .idle
    }

    // MARK: - the switch of the whole post (one switch, CONTRACT-GALLERY 1.19)

    /// The post's files that have a link right now.
    func publicLinks(of item: MediaItem) -> Int {
        (item.items + item.made).filter { $0.isPublic && $0.publicURL != nil }.count
    }

    func isPostPublic(_ item: MediaItem) -> Bool { (item.items + item.made).contains { $0.isPublic } }

    /// The post has a switch: the server takes it (`features.gallery` and `visibility`) and there is a file to ask it by.
    func canSwitchPost(_ item: MediaItem) -> Bool {
        model.capabilities.gallery && model.capabilities.visibility && ((item.items.first?.file ?? item.post?.files.first) != nil)
    }

    /// Turns every link of the post on or off. The model puts the library's files where the server says; a partial answer
    /// (some files switched, some not) is said in words and the same switch again finishes it.
    func setPostPublic(_ on: Bool, for item: MediaItem) async {
        guard postVisibility != .working else { return }
        visibilityFailed[Self.postKey] = nil
        visibilityCacheNote.remove(Self.postKey)
        postVisibility = .working
        defer { postVisibility = .idle }
        do {
            let change = try await model.setPublic(on, for: item)
            if !on, change.cacheCleared == false { visibilityCacheNote.insert(Self.postKey) }
        } catch {
            if let failure = error as? PipelineFailure, [.keyInvalid, .keyMissing, .unreachable].contains(failure) {
                visibilityFailed[Self.postKey] = Copy.failure(failure)
            } else if (error as? PipelineFailure) == .server(code: "error.library.partial") {
                visibilityFailed[Self.postKey] = DetailWords.partialSwitch(on: on)
            } else {
                visibilityFailed[Self.postKey] = on ? Copy.Media.makeLinkFailed : Copy.Media.turnOffFailed
            }
        }
    }

    /// The key the post's switch uses in `visibilityFailed` and `visibilityCacheNote`.
    static let postKey = "post"

    // MARK: - links

    func copyAllLinks(_ item: MediaItem, form: LinkForm = .share) {
        let text = model.copyAllLinks(item, direct: form == .direct)
        guard !text.isEmpty else {
            say(DetailWords.noLinks)
            return
        }
        Pasteboard.copy(text)
        copiedID = nil
        say(DetailWords.copiedLinks(text.split(separator: "\n").count))
    }

    // MARK: - a photo that was never saved

    /// `try photo 7 again`: the server fetches the post's missing items once more; each lands here as it is stored. The
    /// page says it is fetching until the library lists the photo (the view prunes `retrying` against `item.missing`).
    func retryMissing(_ item: MediaItem) async {
        let missing = Set(item.missing)
        guard !missing.isEmpty, retrying.isDisjoint(with: missing) else { return }
        notice = nil
        retrying.formUnion(missing)
        do {
            try await model.retryMissing(item)
        } catch {
            retrying.subtract(missing)
            notice = Self.words(error)
            return
        }
        // a safety net: a fetch that never lands (the job failed) gives the button back
        try? await Task.sleep(for: .seconds(90))
        retrying.subtract(missing)
    }

    // MARK: - convert to webp, per video or gif item

    /// The server can make a webp of this item: the item's file is on the server (reopenable even if the session
    /// expired) or the post's session is still open.
    func canMakeWebp(ofItem r: Rendition, in item: MediaItem) -> Bool {
        guard !model.isHiddenPost(item), model.capabilities.gallery, model.capabilities.studio, r.isMotionItem else { return false }
        if r.file != nil || r.hosted != nil { return true }
        guard r.local?.fileURL != nil else { return false }
        if let session = item.post?.session { return session.status == .ready && session.expiresAt > Date() }
        return item.post != nil || item.local?.sessionIDs.first != nil
    }

    /// Opens the focus on this item with the trim ready (manual trim flow). False (and a line) when the model refuses.
    func makeWebp(ofItem r: Rendition, in item: MediaItem) -> Bool {
        guard let index = r.itemIndex else { return false }
        if model.makeWebp(for: item, itemIndex: index) { return true }
        notice = DetailWords.cantMakeWebp
        return false
    }

    /// Queues a background WebP conversion for a classic video without leaving the detail screen.
    @discardableResult
    func queueWebp(for item: MediaItem) async -> Bool {
        notice = nil
        if await model.queueWebp(for: item) != nil { return true }
        notice = DetailWords.cantMakeWebp
        return false
    }

    /// Queues a background WebP conversion for a gallery video/gif item without leaving the detail screen.
    @discardableResult
    func queueWebp(ofItem r: Rendition, in item: MediaItem) -> Bool {
        notice = nil
        guard let index = r.itemIndex, model.queueWebp(for: item, itemIndex: index) != nil else {
            notice = DetailWords.cantMakeWebp
            return false
        }
        return true
    }

    // MARK: - the animated webp of one photo (APP-API-CONTRACT 18.14)

    func canMakeAnimatedWebp(of r: Rendition, in item: MediaItem) -> Bool {
        model.canMakeAnimatedWebp(of: r, in: item)
    }

    /// Queues a background animated WebP conversion for a still photo without showing a loading indicator on screen.
    @discardableResult
    func queueAnimatedWebp(of r: Rendition, in item: MediaItem) async -> Bool {
        notice = nil
        do {
            _ = try await model.makeAnimatedWebp(of: r, in: item)
            return true
        } catch {
            notice = Self.words(error)
            return false
        }
    }

    /// The live or tracked job making an animated webp for `r` in `item`.
    func animatedWebpJob(for r: Rendition, in item: MediaItem) -> Job? {
        if let id = animatingJobs[r.id], let job = model.queue.job(id) { return job }
        return model.animatedWebpJob(for: r, in: item)
    }

    /// The true state of the `animated webp` button for `r`: working while reopening or while the server make job is
    /// active, done briefly after the file actually lands, idle otherwise.
    func animatedWebpStep(for r: Rendition, in item: MediaItem) -> Step {
        if animating[r.id] == .working { return .working }
        if let make = animatedWebpJob(for: r, in: item)?.pipeline.galleryRun?.make, make.isActive { return .working }
        return animating[r.id] ?? .idle
    }

    /// Live status line while an animated webp is being created for any photo in `item`.
    func animatedWebpStatus(for item: MediaItem) -> String? {
        for r in item.renditions {
            if let make = animatedWebpJob(for: r, in: item)?.pipeline.galleryRun?.make, make.isActive {
                switch make {
                case .queued(_, let ahead) where ahead > 0:
                    return "making animated webp · \(ahead) ahead"
                default:
                    return "making animated webp…"
                }
            }
            if animating[r.id] == .working {
                return "making animated webp…"
            }
        }
        return nil
    }

    /// Asks for the photo's animated webp and follows the job until it lands or fails, refreshing the post and
    /// switching to the new `animated webp` tab as soon as it is ready.
    func makeAnimatedWebp(of r: Rendition, in item: MediaItem) async {
        guard animatedWebpStep(for: r, in: item) != .working else { return }
        notice = nil
        animating[r.id] = .working
        do {
            let job = try await model.makeAnimatedWebp(of: r, in: item)
            animatingJobs[r.id] = job.id
            await watchAnimatedWebp(job: job, renditionID: r.id)
        } catch {
            animatingJobs[r.id] = nil
            animating[r.id] = nil
            notice = Self.words(error)
        }
    }

    private func watchAnimatedWebp(job: Job, renditionID: Rendition.ID) async {
        while !Task.isCancelled {
            guard model.queue.job(job.id) != nil else {
                animatingJobs[renditionID] = nil
                animating[renditionID] = nil
                return
            }
            let make = job.pipeline.galleryRun?.make ?? .none
            switch make {
            case .waiting, .sending, .queued, .making:
                await waitForMakeChange(job: job)
            case .done(_, let result):
                await model.library.refresh()
                animatingJobs[renditionID] = nil
                animating[renditionID] = .done
                if let itemID = result.itemID {
                    selectedID = "m:\(itemID)"
                }
                Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(2))
                    if self?.animating[renditionID] == .done { self?.animating[renditionID] = nil }
                }
                return
            case .failed(_, let failure):
                animatingJobs[renditionID] = nil
                animating[renditionID] = nil
                notice = Self.words(failure)
                return
            case .none:
                animatingJobs[renditionID] = nil
                animating[renditionID] = nil
                return
            }
        }
    }

    private func waitForMakeChange(job: Job) async {
        final class Gate: @unchecked Sendable {
            private let lock = NSLock()
            private var continuation: CheckedContinuation<Void, Never>?
            private var fired = false

            func install(_ continuation: CheckedContinuation<Void, Never>) {
                lock.lock()
                if fired {
                    lock.unlock()
                    continuation.resume()
                } else {
                    self.continuation = continuation
                    lock.unlock()
                }
            }

            func fire() {
                lock.lock()
                fired = true
                let cont = continuation
                continuation = nil
                lock.unlock()
                cont?.resume()
            }
        }

        let gate = Gate()
        let queue = model.queue
        let pipeline = job.pipeline
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                withObservationTracking {
                    _ = pipeline.galleryRun
                    _ = queue.jobs.count
                } onChange: {
                    Task { @MainActor in gate.fire() }
                }
                gate.install(continuation)
                // If the state already settled before tracking installed, wake immediately.
                if Task.isCancelled || queue.job(job.id) == nil || pipeline.galleryRun?.make.isActive != true {
                    gate.fire()
                }
            }
        } onCancel: {
            gate.fire()
        }
    }

    // MARK: - make from this post (lane A2's combine sheet)

    enum MakeAvailability: Equatable { case ready, serverCant, expired, needsTwo }

    func makeAvailability(_ item: MediaItem) -> MakeAvailability {
        guard model.capabilities.gallery, model.capabilities.galleryMake, !model.isHiddenPost(item) else { return .serverCant }
        guard item.items.count >= 2 else { return .needsTwo }
        if let session = item.post?.session {
            return session.status == .ready && session.expiresAt > Date() ? .ready : .expired
        }
        return item.post == nil ? .ready : .expired
    }

    // MARK: - deleting one photo, some photos, one made file

    /// `delete this photo` / `delete 3` for everyone (`DELETE /library/items/<id>`, one by one). The made files and the other
    /// photos stay; the last photo is refused (delete everything instead).
    func deletePhotos(_ indices: [Int], of item: MediaItem) async {
        guard phase != .deleting, !indices.isEmpty else { return }
        retry = indices.count == 1 ? .deletePhoto(indices[0]) : .deletePhotos(indices)
        notice = nil
        flash = nil
        exitStatus = nil
        phase = .deleting
        if failsDeletes {
            try? await Task.sleep(for: .milliseconds(700))
            phase = .failed
            return
        }
        do {
            try await model.deleteItems(indices, of: item)
            phase = .idle
            retry = nil
            endSelecting()
        } catch {
            if (error as? PipelineFailure) == .server(code: "error.library.last_item") {
                phase = .idle
                retry = nil
                notice = DetailWords.lastPhoto
            } else {
                phase = Self.isBusy(error) ? .busy : .failed
            }
        }
    }

    /// `delete this file`: a slideshow, a gallery image or a crop, for everyone. The photos stay.
    func deleteMade(_ r: Rendition, of item: MediaItem) async {
        guard phase != .deleting else { return }
        retry = .deleteMade(r.id)
        notice = nil
        flash = nil
        exitStatus = nil
        phase = .deleting
        if failsDeletes {
            try? await Task.sleep(for: .milliseconds(700))
            phase = .failed
            return
        }
        do {
            try await model.deleteMade(r, of: item)
            phase = .idle
            retry = nil
            if selectedID == r.id { selectedID = nil }
        } catch {
            phase = Self.isBusy(error) ? .busy : .failed
        }
    }
}
