import Foundation
import Synchronization
import Testing
@testable import CobaltKit

// Regression tests covering all seven edge cases where deleting media content could leave files
// or empty gallery folders persisting in the Cobalt Finder folder on macOS:
// 1. Active/settled pipeline pins & JobQueue retirement pin leaks + deferred transient pin removal
// 2. Remote / cross-device deletions (LibrarySync gone, per-file removal, 410 repull, legacy GET /library)
// 3. Stale or nil item.local / rendition.local and split local media records
// 4. In-flight OfflineDownloads (queued/downloading & mid-land race) and SavePull mid-walk race
// 5. Single-rendition / gallery item / made-output deletion and empty gallery folder pruning
// 6. Unreachable Mac folder (disconnected external disk) pending-purge queue drained on reconnect
// 7. Moved/renamed files, .part sidecar cleanup, and noTrash volume refusal

private let fdAPIBase = URL(string: "https://api.capybaraharmony.com")!
private let fdLink = URL(string: "https://www.instagram.com/reel/DeHC9jcpfQW/")!
private let fdGalleryLink = URL(string: "https://www.instagram.com/p/DeKlsGCGZmx/")!

private func fdWebpURL(_ name: String) -> URL {
    URL(string: "https://media.capybaraharmony.com/\(name).webp")!
}

/// Scriptable CobaltClient for Finder delete integration tests.
private final class FinderDeleteClient: CobaltClient, RemoteFileRequests, @unchecked Sendable {
    let baseURL = fdAPIBase
    private let state = Mutex<State>(State())

    struct State: Sendable {
        var visiblePosts: [LibraryPost] = []
        var hiddenPosts: [LibraryPost] = []
        var deletedPosts: [String] = []
        var deletedMedia: [String] = []
        var deletedItems: [String] = []
    }

    var visiblePosts: [LibraryPost] {
        get { state.withLock { $0.visiblePosts } }
        set { state.withLock { $0.visiblePosts = newValue } }
    }

    var hiddenPosts: [LibraryPost] {
        get { state.withLock { $0.hiddenPosts } }
        set { state.withLock { $0.hiddenPosts = newValue } }
    }

    var deletedPosts: [String] { state.withLock { $0.deletedPosts } }
    var deletedMedia: [String] { state.withLock { $0.deletedMedia } }
    var deletedItems: [String] { state.withLock { $0.deletedItems } }

    func capabilities() async -> Capabilities {
        var c = Capabilities.unknown
        c.kind = .fork
        c.key = .valid
        c.library = true
        c.deletePost = true
        c.gallery = true
        c.galleryMake = true
        c.hidden = true
        c.visibility = true
        c.mediaBaseURL = URL(string: "https://media.capybaraharmony.com/")
        return c
    }

    func resolve(_ link: URL) async throws -> CobaltResult { throw PipelineFailure.unsupported }
    func createStudio(link: URL) async throws -> StudioCreated { throw PipelineFailure.unsupported }
    func upload(file: URL, name: String, contentType: String, progress: @escaping @Sendable (TransferProgress) -> Void) async throws -> UploadResult {
        throw PipelineFailure.unsupported
    }
    func session(_ id: String, wait: Int) async throws -> StudioSession { throw PipelineFailure.unsupported }
    func sourceURL(session id: String) -> URL { baseURL.appendingPathComponent("studio/\(id)/source") }
    func render(session id: String, _ request: RenderRequest) async throws -> String { throw PipelineFailure.unsupported }
    func renderStatus(session id: String, job: String, wait: Int) async throws -> RenderStatus { throw PipelineFailure.unsupported }
    func publish(session id: String) async throws -> HostedFile { throw PipelineFailure.unsupported }
    func publish(item id: String) async throws -> HostedFile { throw PipelineFailure.unsupported }
    func openStudio(item id: String) async throws -> StudioCreated { throw PipelineFailure.unsupported }

    func library(cursor: String?, limit: Int) async throws -> LibraryPage {
        let s = state.withLock { $0 }
        let fileCount = s.visiblePosts.reduce(0) { $0 + $1.files.count }
        return LibraryPage(
            posts: s.visiblePosts, postCount: s.visiblePosts.count, fileCount: fileCount,
            publicBytes: 0, privateBytes: 0, next: nil, hiddenCount: s.hiddenPosts.count)
    }

    func hiddenLibrary(cursor: String?, limit: Int) async throws -> LibraryPage {
        let s = state.withLock { $0 }
        let fileCount = s.hiddenPosts.reduce(0) { $0 + $1.files.count }
        return LibraryPage(
            posts: s.hiddenPosts, postCount: s.hiddenPosts.count, fileCount: fileCount,
            publicBytes: 0, privateBytes: 0, next: nil, hiddenCount: s.hiddenPosts.count)
    }

    func deletePost(anchor: String) async throws -> PostDeleteResult {
        state.withLock { $0.deletedPosts.append(anchor) }
        return PostDeleteResult(deletedFiles: 1, deletedBytes: 1_000, remaining: [])
    }

    func deleteMedia(name: String) async throws {
        state.withLock { $0.deletedMedia.append(name) }
    }

    func deleteItem(_ id: String) async throws {
        state.withLock { $0.deletedItems.append(id) }
    }

    func registerLiveStartToken(_ token: String, environment: LiveEnvironment) async throws {}
    func registerLiveRun(_ r: LiveRunRegistration) async throws -> LiveRunReply { LiveRunReply(pushing: false, started: false) }
    func relayLiveState(run: UUID, _ state: LiveContentState) async throws {}
    func endLiveRun(_ run: UUID) async throws {}
    func liveSelftest() async throws -> LiveSelftest { LiveSelftest(configured: false) }

    func download(_ file: RemoteFile, to destination: URL, progress: @escaping @Sendable (TransferProgress) -> Void) async throws -> URL {
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 0x42, count: 512).write(to: destination)
        return destination
    }

    func urlRequest(for file: RemoteFile) throws -> URLRequest {
        switch file {
        case .open(let url): return URLRequest(url: url)
        case .studioSource(let sid): return URLRequest(url: baseURL.appendingPathComponent("studio/\(sid)/source"))
        case .libraryItem(let id): return URLRequest(url: baseURL.appendingPathComponent("library/items/\(id)/file"))
        }
    }
}

private final class ScriptedSyncTransport: SyncTransport, @unchecked Sendable {
    private let queue = Mutex<[Result<SyncPage, Error>]>([])

    func push(_ page: SyncPage) {
        queue.withLock { $0.append(.success(page)) }
    }

    func pushError(_ error: Error) {
        queue.withLock { $0.append(.failure(error)) }
    }

    func pull(since: Int64, limit: Int) async throws -> SyncPage {
        let next = queue.withLock { list -> Result<SyncPage, Error>? in
            list.isEmpty ? nil : list.removeFirst()
        }
        guard let next else {
            return SyncPage(seq: since, more: false, posts: [], links: [], collections: [], sets: [], names: [], rules: [], gone: [])
        }
        return try next.get()
    }
}

private struct NoopSyncSender: SyncSender {
    func send(_ op: SyncOp) async throws -> SyncReceipt { .done }
}

/// Full AppModel + real MacRig (`.macFolder`) harness for Finder deletion tests.
@MainActor
private final class MacAppRig {
    let mac: MacRig
    let store: OfflineStore
    let client = FinderDeleteClient()
    let transport = FakeOfflineTransport()
    let clock = VirtualClock()
    let app: AppModel
    let ctx: PipelineContext

    init(folderName: String = "Movies/cobalt", createFolder: Bool = true, ops: TestFileOps? = nil) throws {
        mac = try MacRig(folderName: folderName, createFolder: createFolder)
        try mac.commit()
        if folderName != "Movies/cobalt" {
            mac.ledger.choose(path: mac.folder.path, bookmark: nil, isDefault: false)
        }
        store = mac.store(ops: ops)
        let previewBase = PipelineContext.preview(.happy, timeScale: 1, clock: clock)
        let settings = Settings(defaults: mac.defaults, keychain: previewBase.settings.keychain)
        settings.keepVideosOnDevice = true
        var caps = Capabilities.unknown
        caps.kind = .fork
        caps.key = .valid
        caps.library = true
        caps.deletePost = true
        caps.gallery = true
        caps.galleryMake = true
        caps.hidden = true
        caps.visibility = true
        caps.mediaBaseURL = URL(string: "https://media.capybaraharmony.com/")
        let jobs = SharedJobStore(directory: mac.sync)
        ctx = PipelineContext(
            client: client, capabilities: caps, settings: settings, store: store, jobs: jobs,
            tools: OfflineTools(), clock: clock, photos: previewBase.photos, clipboard: previewBase.clipboard,
            intake: previewBase.intake, isPreview: false)
        let library = LibraryModel(context: ctx, defaults: mac.defaults)
        let queue = OfflineQueue(directory: mac.sync)
        let downloads = OfflineDownloads(
            store: store, queue: queue, transport: transport, clock: clock, client: { [client] in client })
        let pull = SavePull(
            store: store, ledger: PullLedger(directory: mac.sync), downloads: downloads, clock: clock)
        app = AppModel(
            context: ctx, library: library, savePull: pull, offlineDownloads: downloads,
            makeClient: { [client] _ in client })
    }

    @discardableResult
    func save(
        _ name: String, kind: StoredVideo.Kind = .original, session: String? = nil, remoteURL: URL? = nil,
        mediaID: String? = nil, role: GalleryRole? = nil, itemIndex: Int? = nil, libraryID: String? = nil,
        postItems: Int? = nil, link: URL? = fdLink, ext: String = "mp4"
    ) async throws -> StoredVideo {
        let file = try makeTempFile("\(name).\(ext)", bytes: 1_200)
        let info = MediaInfo(name: name, duration: kind == .original ? 5 : nil, width: 720, height: 1280, bytes: nil, isImage: ext != "mp4")
        return try await store.add(
            file: file, kind: kind, media: info, sessionID: session, link: link, remoteURL: remoteURL,
            move: true, mediaID: mediaID, keep: true, role: role, itemIndex: itemIndex, libraryID: libraryID, postItems: postItems)
    }

    func file(
        _ id: String, kind: LibraryFile.Kind = .private, source: LibraryFile.Source = .saved,
        name: String = "clip.mp4", url: URL? = nil, role: GalleryRole? = nil, index: Int? = nil,
        mediaName: String? = nil, at seconds: Double = 100
    ) -> LibraryFile {
        var f = LibraryFile(
            id: id, kind: kind, source: source, name: name, url: url,
            contentType: kind == .public && mediaName != nil ? "image/webp" : (role == .item || role == .crop ? "image/jpeg" : "video/mp4"),
            bytes: 1_200, width: 720, height: 1280, duration: role == nil ? 5 : nil,
            createdAt: clock.epoch.addingTimeInterval(seconds), mediaName: mediaName, deletable: kind == .public)
        f.galleryRole = role
        f.itemIndex = index
        return f
    }

    func post(
        _ id: String, files: [LibraryFile], session: String? = nil, link: URL? = fdLink,
        kind: MediaKind? = nil, items: Int? = nil, hidden: Bool = false
    ) -> LibraryPost {
        var p = LibraryPost(
            id: id, service: "instagram", link: link, title: nil, duration: 5, width: 720, height: 1280,
            createdAt: files.map(\.createdAt).max() ?? clock.epoch,
            session: session.map {
                LibrarySession(
                    id: $0, status: .ready, expiresAt: clock.epoch.addingTimeInterval(86_400),
                    sourceURL: fdAPIBase.appendingPathComponent("studio/\($0)/source"))
            },
            files: files)
        p.kind = kind
        p.itemCount = items
        p.hidden = hidden
        return p
    }
}

@MainActor
@Suite(.serialized)
struct FinderDeleteEdgeCasesTests {

    // MARK: 1. Active / settled pipeline pins & JobQueue retirement pin leaks + deferred transient pins

    @Test func retiredPipelineJobReleasesStorePinAndAllowsFinderDelete() async throws {
        let rig = try MacAppRig()
        let v = try await rig.save("clip", session: "S1", libraryID: "F1")
        let visiblePath = try #require(rig.mac.record(v.id)?.visiblePath)
        #expect(rig.mac.exists(visiblePath))

        // Simulate a finished pipeline in JobQueue that pinned the stored video and then retired.
        let p = Pipeline(context: rig.ctx)
        p.pinStored(v.id)
        #expect(rig.store.isInUse(v.id))

        // Also test standalone Pipeline.deinit releasing pins when dropped.
        do {
            let ephemeral = Pipeline(context: rig.ctx)
            ephemeral.pinStored(v.id)
        }
        #expect(rig.store.pins[v.id] == 1, "ephemeral Pipeline.deinit released its pin")

        // Releasing the job's pipeline pins (what JobQueue.remove / retireLapsed does) clears isInUse.
        p.releaseStorePins()
        #expect(!rig.store.isInUse(v.id))

        let post = rig.post("S1", files: [rig.file("F1")])
        rig.app.library.posts = [post]
        let outcome = try await rig.app.deleteEverything(rig.app.mediaItem(for: post))
        #expect(outcome == .done)
        #expect(!rig.mac.exists(visiblePath), "Finder file moved to Trash once pin released")
        #expect(rig.mac.trash.items.count == 1)
    }

    @Test func deleteEverythingReleasesSettledPipelinePinAndTrashesFinderFile() async throws {
        let rig = try MacAppRig()
        let v = try await rig.save("settled", session: "S_SETTLED", libraryID: "F_SETTLED")
        let visiblePath = try #require(rig.mac.record(v.id)?.visiblePath)
        #expect(rig.mac.exists(visiblePath))

        // Idle/settled pipeline still holds a pin on the saved video (e.g. finished job still in tray).
        rig.app.queue.idlePipeline.pinStored(v.id)
        #expect(rig.store.isInUse(v.id))

        let post = rig.post("S_SETTLED", files: [rig.file("F_SETTLED")])
        rig.app.library.posts = [post]
        let outcome = try await rig.app.deleteEverything(rig.app.mediaItem(for: post))

        #expect(outcome == .done)
        #expect(!rig.store.isInUse(v.id))
        #expect(rig.mac.record(v.id) == nil)
        #expect(!rig.mac.exists(visiblePath), "settled pipeline pin was released so Finder file was trashed")
        #expect(rig.mac.trash.items.count == 1)
    }

    @Test func deferredDeletionTrashesFinderFileWhenTransientPinDrops() async throws {
        let rig = try MacAppRig()
        let v = try await rig.save("pinned", session: "S_PIN", libraryID: "F_PIN")
        let visiblePath = try #require(rig.mac.record(v.id)?.visiblePath)
        #expect(rig.mac.exists(visiblePath))

        // Simulate a transient pin held by ensurePreviewFrames while deleteEverything runs.
        rig.store.pin(v.id)
        let post = rig.post("S_PIN", files: [rig.file("F_PIN")])
        rig.app.library.posts = [post]
        let outcome = try await rig.app.deleteEverything(rig.app.mediaItem(for: post))
        #expect(outcome == .done)
        #expect(rig.mac.exists(visiblePath), "file stays while transient pin is actively held")

        // The moment the transient pin drops, deferred deletion fires and trashes the Finder file.
        rig.store.unpin(v.id)
        #expect(await eventually(3) { !rig.mac.exists(visiblePath) && rig.mac.record(v.id) == nil })
        #expect(rig.mac.trash.items.count == 1)
    }

    // MARK: 2. Remote / cross-device deletions (LibrarySync + legacy GET /library)

    @Test func remoteSyncGonePostTrashesFinderFileWithoutTouchingLocalOnlyOrHiddenOrHeld() async throws {
        let rig = try MacAppRig()
        let synced = try await rig.save("synced", session: "P_SYNC", libraryID: "F_SYNC")
        let localOnly = try await rig.save("local_only", session: nil, link: nil)
        let hidden = try await rig.save("hidden_clip", session: "P_HIDE", libraryID: "F_HIDE")
        let held = try await rig.save("held_clip", session: "P_HELD", libraryID: "F_HELD")

        let syncedPath = try #require(rig.mac.record(synced.id)?.visiblePath)
        let localOnlyPath = try #require(rig.mac.record(localOnly.id)?.visiblePath)
        let hiddenPath = try #require(rig.mac.record(hidden.id)?.visiblePath)
        let heldPath = try #require(rig.mac.record(held.id)?.visiblePath)

        // Hold P_HELD as an in-flight local session.
        rig.store.sessionIsHeld = { $0 == "P_HELD" }

        let syncStore = try SyncStore(fileURL: rig.mac.sync.appendingPathComponent("library.sqlite"))
        let syncTransport = ScriptedSyncTransport()
        let sync = LibrarySync(store: syncStore, transport: syncTransport, sender: NoopSyncSender())
        rig.app.library.attach(sync)

        let pSync = rig.post("P_SYNC", files: [rig.file("F_SYNC")])
        let pHide = rig.post("P_HIDE", files: [rig.file("F_HIDE")])
        let pHeld = rig.post("P_HELD", files: [rig.file("F_HELD")])

        // Initial pull populates SQLite with all three server posts.
        syncTransport.push(SyncPage(
            seq: 1, more: false, posts: [pSync, pHide, pHeld],
            links: [], collections: [], sets: [], names: [], rules: [], gone: []))
        await sync.start()
        #expect(rig.mac.exists(syncedPath) && rig.mac.exists(localOnlyPath) && rig.mac.exists(hiddenPath) && rig.mac.exists(heldPath))

        // Remote device deletes P_SYNC, hides P_HIDE, and sends gone for P_HELD (which is locally held).
        var pHideHidden = pHide
        pHideHidden.hidden = true
        syncTransport.push(SyncPage(
            seq: 2, more: false, posts: [pHideHidden],
            links: [], collections: [], sets: [], names: [], rules: [],
            gone: [SyncGone(entity: "post", id: "P_SYNC"), SyncGone(entity: "post", id: "P_HELD")]))
        await sync.syncNow()

        #expect(!rig.mac.exists(syncedPath), "remotely deleted post leaves Finder")
        #expect(rig.mac.record(synced.id) == nil)
        #expect(rig.mac.trash.items.count == 1)

        #expect(rig.mac.exists(localOnlyPath), "purely local unsynced file stays untouched")
        #expect(rig.mac.exists(hiddenPath), "hidden post stays on device per contract")
        #expect(rig.mac.exists(heldPath), "in-flight held session stays untouched")
        await sync.stop()
    }

    @Test func remoteSyncSingleFileRemovalTrashesOnlyRemovedRendition() async throws {
        let rig = try MacAppRig()
        let webpURL = fdWebpURL("RmWebp001")
        let orig = try await rig.save("video", kind: .original, session: "P_SPLIT", libraryID: "F_ORIG")
        let webp = try await rig.save(
            "webp", kind: .webp, session: "P_SPLIT", remoteURL: webpURL, mediaID: orig.mediaID, libraryID: "F_WEBP", ext: "webp")
        let origPath = try #require(rig.mac.record(orig.id)?.visiblePath)
        let webpPath = try #require(rig.mac.record(webp.id)?.visiblePath)

        let syncStore = try SyncStore(fileURL: rig.mac.sync.appendingPathComponent("library.sqlite"))
        let syncTransport = ScriptedSyncTransport()
        let sync = LibrarySync(store: syncStore, transport: syncTransport, sender: NoopSyncSender())
        rig.app.library.attach(sync)

        let fOrig = rig.file("F_ORIG")
        let fWebp = rig.file("F_WEBP", kind: .public, source: .webp, name: "RmWebp001.webp", url: webpURL, mediaName: "RmWebp001.webp")
        syncTransport.push(SyncPage(
            seq: 1, more: false, posts: [rig.post("P_SPLIT", files: [fOrig, fWebp])],
            links: [], collections: [], sets: [], names: [], rules: [], gone: []))
        await sync.start()

        // Remote device deletes only the webp; post stays with fOrig.
        syncTransport.push(SyncPage(
            seq: 2, more: false, posts: [rig.post("P_SPLIT", files: [fOrig])],
            links: [], collections: [], sets: [], names: [], rules: [], gone: []))
        await sync.syncNow()

        #expect(!rig.mac.exists(webpPath), "remotely deleted webp leaves Finder")
        #expect(rig.mac.record(webp.id) == nil)
        #expect(rig.mac.exists(origPath), "sibling original stays untouched")
        #expect(rig.mac.record(orig.id) != nil)
        await sync.stop()
    }

    @Test func remoteSyncCursorTooOldRepullTrashesVanishedPostAndKeepsHiddenMovedPost() async throws {
        let rig = try MacAppRig()
        let vanished = try await rig.save("vanished", session: "P_GONE", libraryID: "F_GONE")
        let movedHidden = try await rig.save("moved_hidden", session: "P_MOVED", libraryID: "F_MOVED")
        let vanishedPath = try #require(rig.mac.record(vanished.id)?.visiblePath)
        let movedHiddenPath = try #require(rig.mac.record(movedHidden.id)?.visiblePath)

        let syncStore = try SyncStore(fileURL: rig.mac.sync.appendingPathComponent("library.sqlite"))
        let syncTransport = ScriptedSyncTransport()
        let sync = LibrarySync(store: syncStore, transport: syncTransport, sender: NoopSyncSender())
        rig.app.library.attach(sync)

        let pGone = rig.post("P_GONE", files: [rig.file("F_GONE")])
        let pMoved = rig.post("P_MOVED", files: [rig.file("F_MOVED")])
        syncTransport.push(SyncPage(
            seq: 10, more: false, posts: [pGone, pMoved],
            links: [], collections: [], sets: [], names: [], rules: [], gone: []))
        await sync.start()

        // Next pull hits 410 cursorTooOld; repull from 0 returns only P_MOVED (now hidden).
        var pMovedHidden = pMoved
        pMovedHidden.hidden = true
        syncTransport.pushError(SyncError.cursorTooOld)
        syncTransport.push(SyncPage(
            seq: 20, more: false, posts: [pMovedHidden],
            links: [], collections: [], sets: [], names: [], rules: [], gone: []))
        await sync.syncNow()

        #expect(!rig.mac.exists(vanishedPath), "post absent after 410 repull is trashed from Finder")
        #expect(rig.mac.record(vanished.id) == nil)
        #expect(rig.mac.exists(movedHiddenPath), "post that moved to hidden during repull stays untouched")
        await sync.stop()
    }

    @Test func legacyLibraryRefreshTrashesRemotelyDeletedPostAndFileAndKeepsHidden() async throws {
        let rig = try MacAppRig()
        let v1 = try await rig.save("v1", session: "L_P1", libraryID: "LF1")
        let v2 = try await rig.save("v2", session: "L_P2", libraryID: "LF2")
        let w2URL = fdWebpURL("LegWebp02")
        let w2 = try await rig.save("w2", kind: .webp, session: "L_P2", remoteURL: w2URL, mediaID: v2.mediaID, libraryID: "LW2", ext: "webp")
        let v3 = try await rig.save("v3", session: "L_P3", libraryID: "LF3")

        let v1Path = try #require(rig.mac.record(v1.id)?.visiblePath)
        let v2Path = try #require(rig.mac.record(v2.id)?.visiblePath)
        let w2Path = try #require(rig.mac.record(w2.id)?.visiblePath)
        let v3Path = try #require(rig.mac.record(v3.id)?.visiblePath)

        let p1 = rig.post("L_P1", files: [rig.file("LF1")])
        let f2 = rig.file("LF2")
        let fw2 = rig.file("LW2", kind: .public, source: .webp, name: "LegWebp02.webp", url: w2URL, mediaName: "LegWebp02.webp")
        let p2 = rig.post("L_P2", files: [f2, fw2])
        let p3 = rig.post("L_P3", files: [rig.file("LF3")])

        rig.client.visiblePosts = [p1, p2, p3]
        rig.client.hiddenPosts = []
        await rig.app.library.refresh()
        #expect(rig.app.library.posts.count == 3)

        // Remotely: L_P1 is deleted, LW2 is removed from L_P2, and L_P3 is moved to hidden.
        var p3Hidden = p3
        p3Hidden.hidden = true
        rig.client.visiblePosts = [rig.post("L_P2", files: [f2])]
        rig.client.hiddenPosts = [p3Hidden]
        await rig.app.library.refresh()

        #expect(!rig.mac.exists(v1Path), "deleted post L_P1 trashed after legacy refresh")
        #expect(!rig.mac.exists(w2Path), "removed webp LW2 trashed after legacy refresh")
        #expect(rig.mac.exists(v2Path), "remaining original LF2 stays")
        #expect(rig.mac.exists(v3Path), "hidden post L_P3 stays untouched")
    }

    // MARK: 3. Missing/stale item.local and split local media matching

    @Test func deleteEverythingWithStaleNilLocalAndSplitMediaTrashesAllMatchingFinderFiles() async throws {
        let rig = try MacAppRig()
        let webpURL = fdWebpURL("SplitWebp1")
        // Two separate StoredMedia records (different mediaIDs!) both matching the same server post.
        let orig = try await rig.save("split_orig", kind: .original, session: "S_SPLIT", libraryID: "F_SP1")
        let orphanWebp = try await rig.save(
            "split_webp", kind: .webp, session: nil, remoteURL: webpURL, mediaID: nil, libraryID: "F_SP2", ext: "webp")
        #expect(orig.mediaID != orphanWebp.mediaID)
        let origPath = try #require(rig.mac.record(orig.id)?.visiblePath)
        let webpPath = try #require(rig.mac.record(orphanWebp.id)?.visiblePath)

        let post = rig.post("S_SPLIT", files: [
            rig.file("F_SP1"),
            rig.file("F_SP2", kind: .public, source: .webp, name: "SplitWebp1.webp", url: webpURL, mediaName: "SplitWebp1.webp"),
        ])
        rig.app.library.posts = [post]

        // Build a STALE MediaItem with `local: nil` (as if captured before downloads landed).
        let staleItem = try #require(MediaItem.merge(local: nil, post: post))
        #expect(staleItem.local == nil)

        let outcome = try await rig.app.deleteEverything(staleItem)
        #expect(outcome == .done)
        #expect(!rig.mac.exists(origPath), "original matched by post/session even though item.local was nil")
        #expect(!rig.mac.exists(webpPath), "split second media matched by fileID/webpURL also trashed")
        #expect(rig.store.videos.isEmpty)
        #expect(rig.mac.trash.items.count == 2)
    }

    @Test func deleteWebpWithStaleNilLocalStillTrashesFinderFile() async throws {
        let rig = try MacAppRig()
        let webpURL = fdWebpURL("StaleWebp9")
        let orig = try await rig.save("orig", kind: .original, session: "S_W9", libraryID: "FO9")
        let webp = try await rig.save(
            "webp", kind: .webp, session: "S_W9", remoteURL: webpURL, mediaID: orig.mediaID, libraryID: "FW9", ext: "webp")
        let origPath = try #require(rig.mac.record(orig.id)?.visiblePath)
        let webpPath = try #require(rig.mac.record(webp.id)?.visiblePath)

        let post = rig.post("S_W9", files: [
            rig.file("FO9"),
            rig.file("FW9", kind: .public, source: .webp, name: "StaleWebp9.webp", url: webpURL, mediaName: "StaleWebp9.webp"),
        ])
        let staleItem = try #require(MediaItem.merge(local: nil, post: post))
        let staleWebp = try #require(staleItem.webps.first)
        #expect(staleWebp.local == nil)

        try await rig.app.deleteWebp(staleWebp, of: staleItem)
        #expect(!rig.mac.exists(webpPath), "stale webp with nil local was still trashed")
        #expect(rig.mac.record(webp.id) == nil)
        #expect(rig.mac.exists(origPath), "sibling original untouched")
    }

    // MARK: 4. In-flight downloads & SavePull mid-walk race

    @Test func deleteCancelsInFlightDownloadAndMidLandingRaceNeverLeavesFinderFile() async throws {
        let rig = try MacAppRig()
        let post = rig.post("P_DL", files: [rig.file("F_DL")])
        rig.app.library.posts = [post]
        let item = rig.app.mediaItem(for: post)

        // Start a download via keepOffline.
        rig.app.keepOffline(item)
        let session = try #require(rig.transport.session(OfflineDownloads.sessionIdentifier))
        #expect(session.tasks.count == 1)
        let task = session.tasks[0]

        // Pause inside markNotNew while `land` is mid-flight to test the landing race!
        var pauseContinuation: CheckedContinuation<Void, Never>?
        var markNotNewEntered: CheckedContinuation<Void, Never>?
        rig.app.offlineDownloads.markNotNew = { _ in
            markNotNewEntered?.resume()
            markNotNewEntered = nil
            await withCheckedContinuation { cont in pauseContinuation = cont }
        }

        // Deliver the finished file so `land` enters `markNotNew` and suspends.
        await withCheckedContinuation { (entered: CheckedContinuation<Void, Never>) in
            markNotNewEntered = entered
            session.respond(task: task.id, status: 200, body: Data(repeating: 0x42, count: 900))
        }

        // User deletes the post while `land` is suspended!
        let outcome = try await rig.app.deleteEverything(item)
        #expect(outcome == .done)

        // Resume `land`: it must abort and leave NOTHING in store or Finder.
        pauseContinuation?.resume()
        for _ in 0..<20 { await Task.yield() }

        #expect(rig.store.videos.isEmpty, "cancelled mid-landing download did not add a record")
        #expect(rig.mac.files().isEmpty, "cancelled mid-landing download did not land in Finder")
        #expect(rig.app.offlineDownloads.queue.all().isEmpty)
    }

    @Test func deleteDuringActiveSavePullWalkPreventsEnqueuingDeletedPost() async throws {
        let t = try PullRig()
        await t.check() // arm baseline at t = 0

        let p1 = t.saved("P_DEL_WALK", at: 120)
        let p2 = t.saved("P_KEEP_WALK", at: 180)
        t.publish([p2, p1])

        // Force a 2-page walk and pause on page 2 while p2/p1 are being gathered.
        var pageCalls = 0
        var resumePage2: CheckedContinuation<Void, Never>?
        var enteredPage2: CheckedContinuation<Void, Never>?
        t.pageDelay = {
            pageCalls += 1
            if pageCalls == 1 {
                // Simulate a delete arriving right while the walk is in flight!
                t.pull.noteDeleted(postID: "P_DEL_WALK", fileIDs: ["F-P_DEL_WALK"])
            } else if pageCalls == 2 {
                enteredPage2?.resume()
                enteredPage2 = nil
                await withCheckedContinuation { resumePage2 = $0 }
            }
        }
        // Check runs with noteDeleted firing mid-walk.
        await t.check()
        resumePage2?.resume()

        let requestedPaths = t.tasks.compactMap { $0.request?.url?.path }
        #expect(!requestedPaths.contains { $0.contains("F-P_DEL_WALK") }, "deleted post was dropped before enqueue: \(requestedPaths)")
        #expect(requestedPaths.contains { $0.contains("F-P_KEEP_WALK") }, "non-deleted post still pulled")
        #expect(t.ledger.read().done["F-P_DEL_WALK"]?.why == "deleted")
    }

    // MARK: 5. Single-rendition / gallery photo / made-output deletion & empty gallery folders

    @Test func galleryDeleteItemMadeAndWholePostPrunesEmptyGalleryFolderOnly() async throws {
        let rig = try MacAppRig()
        let p1 = try await rig.save(
            "01", session: "G1", role: .item, itemIndex: 0, libraryID: "GI0", postItems: 2, link: fdGalleryLink, ext: "jpg")
        let p2 = try await rig.save(
            "02", session: "G1", mediaID: p1.mediaID, role: .item, itemIndex: 1, libraryID: "GI1", postItems: 2, link: fdGalleryLink, ext: "jpg")
        let crop = try await rig.save(
            "crop", session: "G1", mediaID: p1.mediaID, role: .crop, libraryID: "GC0", postItems: 2, link: fdGalleryLink, ext: "jpg")

        let p1Path = try #require(rig.mac.record(p1.id)?.visiblePath)
        let p2Path = try #require(rig.mac.record(p2.id)?.visiblePath)
        let cropPath = try #require(rig.mac.record(crop.id)?.visiblePath)
        let galleryDir = rig.mac.folder.appendingPathComponent(p1Path).deletingLastPathComponent()
        #expect(galleryDir.standardizedFileURL.path != rig.mac.folder.standardizedFileURL.path, "gallery files live in a subfolder")

        // Create an unrelated owner subfolder to ensure it is never pruned.
        let ownerDir = rig.mac.folder.appendingPathComponent("My Personal Clips", isDirectory: true)
        try FileManager.default.createDirectory(at: ownerDir, withIntermediateDirectories: true)

        let post = rig.post("G1", files: [
            rig.file("GI0", name: "01.jpg", role: .item, index: 0),
            rig.file("GI1", name: "02.jpg", role: .item, index: 1),
            rig.file("GC0", name: "crop.jpg", role: .crop),
        ], link: fdGalleryLink, kind: .gallery, items: 2)
        rig.app.library.posts = [post]

        // 1) Delete made crop -> only crop trashed, gallery folder remains.
        let item1 = rig.app.mediaItem(for: post)
        let cropRendition = try #require(item1.made.first)
        try await rig.app.deleteMade(cropRendition, of: item1)
        #expect(!rig.mac.exists(cropPath))
        #expect(rig.mac.exists(p1Path) && rig.mac.exists(p2Path))
        #expect(FileManager.default.fileExists(atPath: galleryDir.path))

        // 2) Delete second gallery photo -> only photo 2 trashed, gallery folder remains.
        let item2 = rig.app.mediaItem(for: try #require(rig.app.library.posts.first))
        try await rig.app.deleteItems([1], of: item2)
        #expect(!rig.mac.exists(p2Path))
        #expect(rig.mac.exists(p1Path))
        #expect(FileManager.default.fileExists(atPath: galleryDir.path))

        // 3) Delete whole post -> last photo trashed AND empty cobalt gallery folder pruned!
        let item3 = rig.app.mediaItem(for: try #require(rig.app.library.posts.first))
        let outcome = try await rig.app.deleteEverything(item3)
        #expect(outcome == .done)
        #expect(!rig.mac.exists(p1Path))
        #expect(!FileManager.default.fileExists(atPath: galleryDir.path), "empty cobalt gallery subfolder was pruned")
        #expect(FileManager.default.fileExists(atPath: ownerDir.path), "owner's untagged subfolder was never touched")
    }

    // MARK: 6. Unreachable Mac folder reconnect (pending purge queue)

    @Test func deleteWhileMacFolderUnreachableQueuesPendingPurgeAndTrashesOnReconnect() async throws {
        let rig = try MacAppRig(folderName: "Volumes/Archive/cobalt")
        let a = try await rig.save("away_clip", session: "S_AWAY", libraryID: "F_AWAY")
        let g = try await rig.save(
            "01", session: "G_AWAY", role: .item, itemIndex: 0, libraryID: "FG_AWAY", postItems: 2, link: fdGalleryLink, ext: "jpg")

        let aPath = try #require(rig.mac.record(a.id)?.visiblePath)
        let gPath = try #require(rig.mac.record(g.id)?.visiblePath)
        let gDirRel = (gPath as NSString).deletingLastPathComponent
        #expect(rig.mac.exists(aPath) && rig.mac.exists(gPath))

        // Unplug the external drive.
        let disk = rig.mac.base.appendingPathComponent("Volumes/Archive", isDirectory: true)
        let unplugged = rig.mac.base.appendingPathComponent("Volumes/Archive.unplugged", isDirectory: true)
        try FileManager.default.moveItem(at: disk, to: unplugged)

        // Rename `a`'s file while the drive is unplugged to verify tag-based fallback on reconnect too!
        let unpluggedFolder = unplugged.appendingPathComponent("cobalt", isDirectory: true)
        try FileManager.default.moveItem(
            at: unpluggedFolder.appendingPathComponent(aPath),
            to: unpluggedFolder.appendingPathComponent("renamed_while_offline.mp4"))

        // Contract check: removeOfflineCopy still refuses while unplugged.
        #expect(!(await rig.store.removeOfflineCopy(a.id)))

        // Authoritative deletes while unplugged: records leave immediately and pending purges are persisted.
        let postA = rig.post("S_AWAY", files: [rig.file("F_AWAY")])
        rig.app.library.posts = [postA]
        let outcome = try await rig.app.deleteEverything(rig.app.mediaItem(for: postA))
        #expect(outcome == .done)
        await rig.store.removeDeleted(ids: [g.id], mediaIDs: [g.mediaID])

        #expect(rig.mac.record(a.id) == nil && rig.mac.record(g.id) == nil)
        let pending = OfflinePendingPurges.all(root: rig.mac.hidden)
        #expect(pending.contains { $0.id == a.id } && pending.contains { $0.id == g.id })

        // Reconnect the external drive and reload/scan.
        try FileManager.default.moveItem(at: unplugged, to: disk)
        await rig.store.reload()

        #expect(rig.store.rootState == .ready)
        #expect(!rig.mac.exists("renamed_while_offline.mp4"), "renamed file trashed by OfflineTag on reconnect")
        #expect(!rig.mac.exists(gPath), "gallery file trashed on reconnect")
        #expect(!FileManager.default.fileExists(atPath: rig.mac.folder.appendingPathComponent(gDirRel).path), "empty gallery folder pruned on reconnect")
        #expect(OfflinePendingPurges.all(root: rig.mac.hidden).isEmpty, "pending purges drained cleanly")
        #expect(rig.mac.trash.items.count == 2)

        // Another scan must never resurrect them.
        let report = await rig.store.scanVisibleRoot()
        #expect(report.adopted == 0 && rig.store.videos.isEmpty)
    }

    // MARK: 7. Moved/renamed files, .part sidecar cleanup, and noTrash refusal

    @Test func movedFileAndPartSidecarAreTrashedAndCleanedOnDelete() async throws {
        let rig = try MacAppRig()
        let v = try await rig.save("moved", session: "S_MOV", libraryID: "F_MOV")
        let origPath = try #require(rig.mac.record(v.id)?.visiblePath)

        // Move the tagged file into a custom subfolder and drop a leftover .part sidecar beside it.
        let sub = rig.mac.folder.appendingPathComponent("Edited", isDirectory: true)
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        let movedURL = sub.appendingPathComponent("my_renamed_clip.mp4")
        try FileManager.default.moveItem(at: rig.mac.folder.appendingPathComponent(origPath), to: movedURL)
        let partURL = sub.appendingPathComponent(".cobalt-\(v.id).part")
        try Data(repeating: 7, count: 64).write(to: partURL)

        let post = rig.post("S_MOV", files: [rig.file("F_MOV")])
        rig.app.library.posts = [post]
        let outcome = try await rig.app.deleteEverything(rig.app.mediaItem(for: post))
        #expect(outcome == .done)

        #expect(!FileManager.default.fileExists(atPath: movedURL.path), "moved/renamed file located by OfflineTag and trashed")
        #expect(!FileManager.default.fileExists(atPath: partURL.path), "leftover .part sidecar deleted")
        #expect(rig.mac.trash.items.count == 1)
        #expect(await rig.store.scanVisibleRoot().adopted == 0)
    }

    @Test func noTrashVolumeRefusesVisibleDeleteAndSetsTrashRefused() async throws {
        var ops = TestFileOps()
        ops.noTrash = true
        let rig = try MacAppRig(ops: ops)
        let v = try await rig.save("notrash", session: "S_NT", libraryID: "F_NT")
        let path = try #require(rig.mac.record(v.id)?.visiblePath)
        #expect(rig.mac.exists(path))

        await rig.store.removeDeleted(ids: [v.id], mediaIDs: [v.mediaID])

        #expect(rig.store.trashRefused, "noTrash refusal surfaces trashRefused")
        #expect(rig.mac.exists(path), "file stays untouched when Trash is unavailable")
        #expect(rig.mac.tag(path)?.id == v.id, "tag stays intact so store still knows it")
        #expect(rig.mac.record(v.id) != nil, "record stays when visible delete was refused")
    }
}
