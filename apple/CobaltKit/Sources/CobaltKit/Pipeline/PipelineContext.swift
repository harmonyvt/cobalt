import CoreGraphics
import Foundation

/// Everything a pipeline (and the library model) reaches out to, in one place so live, preview and
/// test wiring differ only here. Not public: UI sees `AppModel`, `Pipeline` and `LibraryModel`.
@MainActor
final class PipelineContext {
    var client: any CobaltClient
    var capabilities: Capabilities
    let settings: Settings
    let store: OfflineStore
    let jobs: SharedJobStore
    /// Titles whose send failed, retried on foreground, on `library.refresh()` and with the next run.
    /// Lives next to the store's index (the app group's, shared with the extension).
    let titles: TitleQueue
    let tools: any MediaTools
    let clock: any PipelineClock
    let photos: any PhotosSaver
    let clipboard: any Clipboard
    let intake: any FileIntake
    /// Previews skip side effects a real run has (keeping the original on the device).
    let isPreview: Bool
    /// The app (not the extension, not previews) keeps a `SharedJob` per run with server work in
    /// flight, so a relaunch can pick it up (`AppModel.pickUpSharedJobs`).
    var recordsJobs = false

    /// What carries on without the screen. Phase 3: nothing is hidden here any more (`Pipeline.detach()` keeps a run with work in
    /// flight in the queue, `JobQueue.letGo`); this holds the queue's unfocused pipelines for continued processing, the grace
    /// period after the app leaves, and the share extension's `allowsDetach = false`.
    let background = BackgroundRuns()

    /// Mirrors the pipeline's run into a Live Activity (the app) or a relay (the share sheet);
    /// nil in previews and tests unless a fake is injected (CONTRACT-LIVE.md 2.5). Pipelines talk to it through
    /// `liveRouter`, which keeps the pipelines of unfocused batch jobs from ending the focused run's activity
    /// (Jobs/LiveRouter.swift).
    var live: (any LiveSink)? {
        get { liveRouter.sink == nil ? nil : liveRouter }
        set { liveRouter.sink = newValue }
    }
    let liveRouter = LiveRouter()

    /// The one count of what cobalt is doing (`AppModel.activity.summary`), for code that has the context and not the model (the
    /// Live Activity's busy period, apple 03-PHASE3 3.2). Set by `AppModel`; nil in the share extension and in contexts a test builds
    /// without a model.
    var activitySummary: (@MainActor () -> ActivitySummary)?

    /// The app's job queue (nil in the share extension): the device line and the server line live there.
    weak var jobQueue: JobQueue?
    /// The line a pipeline waits in: the server's mirror when the server has `features.line`, else the device's.
    /// Nil in the share extension, which never queues.
    var line: (any JobLine)? { jobQueue?.activeLine }
    /// Concurrency caps shared by every pipeline of the app (3 link checks, 2 uploads, 2 frame reads).
    let gates = JobGates()
    /// What `GET /studio/recent` says (this key's share-sheet saves), for the relaunch pickup; the app wires its
    /// client's call, previews and tests wire a fake. Nil: nothing to adopt.
    var recentShares: (@MainActor () async -> [StudioSession])?
    /// A video save finished on the server (its library item and the page it came from): the app asks for a framed copy when
    /// "post frame" is on for that site (APP-API-CONTRACT 52.6). Nil in the share extension, previews' own contexts and tests.
    var postFrameAfterSave: (@MainActor (_ itemID: String, _ link: URL) -> Void)?

    /// The background download of originals (CONTRACT-SYNC.md decision 6): the app's, or the sheet's
    /// own. Nil in previews and tests unless one is injected.
    var originals: OriginalFetcher?
    /// The app's offline engine: this run's original is queued there when "keep videos on device" is on, so it is a background
    /// transfer with byte progress, failure tracking and retry (apple 02-PHASE2 2.2.4). Set by `AppModel`; nil in the share
    /// sheet, previews and tests, where the original is fetched in the foreground. Weak: `AppModel` owns it.
    weak var offlineDownloads: OfflineDownloads?
    /// The photos ledger (shared by the app and the extension) and, in the app only, the sync.
    var photosLedger: PhotosLedger?
    var photosSync: PhotosSync?

    /// "save to photos": the file goes to Photos (into the album when the app's sync has it on) and
    /// the item's key is recorded so the sync never adds it again.
    func savePhoto(fileURL original: URL, isImage hint: Bool, key: String?) async throws {
        // Photos goes by the name: a file without an extension (or a misnamed one) gets one that matches its bytes.
        let ready = try await FileSniff.photosReady(original, isImage: hint)
        do {
            try await save(ready.url, isImage: ready.isImage, key: key)
        } catch {
            await FileSniff.discardPhotosCopy(ready)
            throw error
        }
        await FileSniff.discardPhotosCopy(ready)
    }

    private func save(_ fileURL: URL, isImage: Bool, key: String?) async throws {
        if let sync = photosSync, sync.hasEngine {
            try await sync.manualSave(fileURL: fileURL, isImage: isImage, key: key, saver: photos)
            return
        }
        let asset = try await photos.save(fileURL: fileURL, isImage: isImage)
        if let key, let ledger = photosLedger { ledger.recordManual(key, asset: asset, inAlbum: .no, now: clock.now()) }
    }

    func photosPlacement(forKey key: String) -> PhotosPlacement {
        if let sync = photosSync, sync.hasEngine { return sync.placement(key: key) }
        guard let entry = photosLedger?.entry(key), entry.state == .done, entry.inAlbum != .gone else { return .none }
        return entry.inAlbum == .yes ? .inAlbum : .inLibrary
    }

    /// The notify opt-ins this process holds (APP-API-CONTRACT 9).
    let notify = NotifyBridge()

    /// Hears when a run's work starts, moves or ends, so a continued-processing task can keep it alive
    /// while the app is off screen (the app on iOS; nil in the extension, on the Mac, in previews).
    var continued: (any ContinuedWorkSink)?

    /// The long edge, in pixels, of the filmstrip's frames. The share extension has ~120 MB, so it
    /// asks for small ones.
    var frameEdge: CGFloat = 360

    /// Who may be asked for notification permission, once, at the first moment a notification has a
    /// reason to exist: the owner lets go of a run that still has work in flight (`Pipeline.detach()`, `JobQueue.letGo`), or
    /// the share sheet closes mid-render. Never on a plain run. Nil in previews and tests that do not
    /// care. The app sets it live; `ShareCore` sets it for the extension.
    var notifier: (any NotificationPosting)?
    private var askedForNotifications = false

    /// Work is about to carry on without the screen (a run let go of): "your webp is ready" now has a
    /// reason to exist, and the app is active, so the system permission prompt belongs here. Not at
    /// launch and not when a run merely starts (it would cover the focus card).
    func notificationsNowUseful() {
        guard !askedForNotifications, let notifier else { return }
        askedForNotifications = true
        Task { await notifier.requestAuthorization() }
    }

    /// Set by `AppModel`: a server error said the key is revoked.
    var keyRejected: (@MainActor () -> Void)?
    /// Set by `AppModel`: capabilities were re-read by the pipeline.
    var capabilitiesChanged: (@MainActor (Capabilities) -> Void)?
    /// Set by `AppModel`: a gallery finished saving or something was made from one (R8: an older file may be gone), so
    /// the library re-reads the post.
    var galleryChanged: (@MainActor () -> Void)?
    /// Set by `AppModel`: a video WebP render finished on the server, so the library re-reads the post and its new tab.
    var webpFinished: (@MainActor () -> Void)?
    /// Set by `AppModel`: the server deleted these library files (a make replaced them), so the library drops them now.
    var libraryDropped: (@MainActor ([String]) -> Void)?

    init(
        client: any CobaltClient, capabilities: Capabilities, settings: Settings, store: OfflineStore,
        jobs: SharedJobStore, tools: any MediaTools, clock: any PipelineClock, photos: any PhotosSaver,
        clipboard: any Clipboard, intake: any FileIntake, isPreview: Bool
    ) {
        self.client = client
        self.capabilities = capabilities
        self.settings = settings
        self.store = store
        self.jobs = jobs
        self.titles = TitleQueue(fileURL: store.root.appendingPathComponent("titles.json"))
        self.tools = tools
        self.clock = clock
        self.photos = photos
        self.clipboard = clipboard
        self.intake = intake
        self.isPreview = isPreview
    }

    /// One page of `GET /library` in the newest shape the server speaks: `v=3` with `features.gallery` (a gallery's items
    /// and made files, each post's `kind`), else `v=2` with `features.visibility`, else the plain one.
    ///
    /// A post the server calls hidden (`hidden: true`, APP-API-CONTRACT 37.2) never leaves here: the library, the offline pull,
    /// the Shortcuts actions and the gallery lookups all read their pages through this, and none lists a hidden post. (The server
    /// leaves them out of this route already; this is the second lock.)
    func libraryPage(cursor: String?, limit: Int) async throws -> LibraryPage {
        var page: LibraryPage
        if capabilities.gallery { page = try await client.library(cursor: cursor, limit: limit, v3: true) }
        else { page = try await client.library(cursor: cursor, limit: limit, v2: capabilities.visibility) }
        if page.posts.contains(where: \.hidden) { page.posts.removeAll { $0.hidden } }
        return page
    }

    /// `GET /library/search` with the posts in the same shape `libraryPage` asks for.
    func librarySearch(query: String, limit: Int) async throws -> LibrarySearchResult {
        let version: Int? = capabilities.gallery ? 3 : (capabilities.visibility ? 2 : nil)
        return try await client.librarySearch(query: query, limit: limit, version: version)
    }

    /// `GET /library/search?warm=1`: failures are of no interest (the search that follows says them).
    func warmLibrarySearch() async {
        try? await client.warmLibrarySearch()
    }

    /// The `GET /library` shape a search asks its posts in (the same as `libraryPage`'s).
    var searchVersion: Int? { capabilities.gallery ? 3 : (capabilities.visibility ? 2 : nil) }

    func refreshCapabilities() async -> Capabilities {
        let fresh = await client.capabilities()
        capabilities = fresh
        capabilitiesChanged?(fresh)
        return fresh
    }
}
