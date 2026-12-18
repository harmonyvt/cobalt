import Foundation
import Observation
import UserNotifications

/// The tabs, in the order they show: save, library, links, 7tv, studio, chat, names, (queue), settings. `queue` is everything
/// cobalt is doing (apple/CONTRACT.md section 12). `links` lists the gallery share links (APP-API-CONTRACT 24) and shows
/// only with `features.share_sets`; `sevenTv` is the "7tv" tab (APP-API-CONTRACT 57.7: sets, search, upload), right after links,
/// and shows only with `features.stage`; `stage` is the "studio" tab, the stream canvas and the viewer store
/// (APP-API-CONTRACT 30), after 7tv, on the same rule; `chat` holds the threads with Claude about the library
/// (APP-API-CONTRACT 27), after the studio, and shows only with `features.chat`. iPhone shows the first four of these
/// (the queue is a sheet there) and a "more" tab for the rest.
public enum AppTab: String, Sendable, CaseIterable {
    case save, library, links, sevenTv, stage, twitch, booru, chat, swarms, names, queue, settings
    /// The iPhone's "tools" tab at its list (nothing pushed): only the iPhone shell writes it, so `selectedTab` is true there
    /// too (apple 04-PHASE4 4.1). Never a tab on the iPad or the Mac (`isAvailable` is false).
    case tools
    /// On-device Unkernel Linux terminal workspace (gated by `unkernel.snapshot.isSupported`; excluded from `allCases`
    /// so existing capability tab tests stay unchanged).
    case terminal

    /// Every tab the iPad and the Mac can show: `.tools` is the iPhone's own, never one of them, so it is left out (and the
    /// `allCases` tests that pin the tabs keep passing).
    public static var allCases: [AppTab] {
        [.save, .library, .links, .sevenTv, .stage, .twitch, .booru, .chat, .swarms, .names, .queue, .settings]
    }

    /// Whether this server lets the tab show: the library needs `features.library`, links need `features.share_sets`,
    /// chat needs `features.chat`, the studio needs `features.stage`, search names need `features.names` (48.6).
    public func isAvailable(with caps: Capabilities) -> Bool {
        switch self {
        case .library, .swarms: return caps.library
        case .links: return caps.shareSets
        case .chat: return caps.chat
        // twitch: the session comes from the studio's Twitch connection (APP-API-CONTRACT 70)
        case .stage, .sevenTv, .twitch: return caps.stage
        case .names: return caps.names
        // booru: Danbooru through the server, at most sensitive (APP-API-CONTRACT 72)
        case .booru: return caps.booru
        case .save, .queue, .settings: return true
        case .tools, .terminal: return false
        }
    }
}

public enum PreviewScenario: String, Sendable, CaseIterable {
    case happy, coldStart, noLink, privatePost, tooBig, renderBusy, renderLost, picker, image,
         shortClip, plainCobalt, legacyFork, revokedKey, emptyOrbit
    /// The media with three webps, a webp-only media and a plain save (CONTRACT-MEDIA 4.4); a render
    /// adds a webp with a link of its own, and "delete everything" answers partial, then done.
    case renditions
    /// `.renditions` on an older deploy of this fork: no `features.delete_post`, so "delete everything"
    /// deletes the webps one by one (CONTRACT-MEDIA 1.12 (a)).
    case renditionsLegacy
    /// `.renditions` where the first `setTitle` for item `PrEvIeWitem000008` fails (rename revert path).
    case renameFails
    /// "keep offline" (CONTRACT-OFFLINE.md): a media kept in full, one kept in part (its video kept, its webp
    /// server-only), one downloading at 40 %, one that failed (gone), one that cannot be fetched (a plain save
    /// with no server copy), and Settings numbers for the two tiers.
    case offline
    /// Galleries (apple/CONTRACT-GALLERY.md; boards `Gallery-Paste`, `Gallery-Combine`): the server has `features.gallery`
    /// and `gallery_make`, and resolves a multi-item post. `galleryInstagram`: 10 photos (`instagram.com/p/Ddy0-gpGg5U`);
    /// `galleryX`: 4 photos of an X post; `galleryMixed`: 2 photos, a 12.4 s video and a 3.2 s gif; `galleryOne`: a single
    /// photo; `galleryPartial`: 10 photos of which the 7th cannot be fetched until `retryItems`; `galleryNoMake`: a server
    /// with `gallery` but not `gallery_make`; `galleryMakeFails`: 10 photos, and the first make fails
    /// (`error.webp.encode_failed`), the second works.
    case galleryInstagram, galleryX, galleryMixed, galleryOne, galleryPartial, galleryNoMake, galleryMakeFails
    /// Gallery share links (APP-API-CONTRACT 24; `PreviewShare.swift`): `.renditions` data on a server with
    /// `features.share_sets` and no links yet. `.happy` and `.renditions` have the same server with three sample links.
    case shareLinksEmpty
    /// Like `.shareLinksEmpty`, but `GET /share/sets` always fails (`503`), so the links tab shows its failed state.
    /// Making a link works.
    case shareLinksFail
    /// Chat (APP-API-CONTRACT 27; `PreviewChat.swift`): `.happy` and `.renditions` have `features.chat` with three sample
    /// threads. `.chatEmpty`: no threads yet. `.chatFail`: `GET /chat/threads` always fails (`503`), so the tab shows its
    /// failed state. `.chatReplyFails`: the sample threads, but every reply ends in `error.chat.model` after a few words.
    case chatEmpty, chatFail, chatReplyFails
    /// The sample threads plus a fifth, "tidy up the timer clips", whose last reply waits on a confirm card (33.5): "delete 3"
    /// deletes and the reply goes on, "cancel" keeps them.
    case chatConfirm
    /// The sample threads plus a sixth, "what's in lia share 11 and 12", whose chat started two helpers (APP-API-CONTRACT 43):
    /// one still running, one done with its report, a few messages between them and the chat, and an agents card.
    case chatAgents
    /// The library's sky map (APP-API-CONTRACT 21, `PreviewSkyMap.swift`): a server with `features.search` whose
    /// `GET /library/map` hands over about 150 mock posts in eight clusters (cats, minecraft, anime, cooking, coffee, the
    /// harbour, guitar, skate). `.happy` and `.renditions` serve the same map but do not advertise `features.search`.
    case skyMap
    /// Stage, the studio tab (APP-API-CONTRACT 30; `PreviewStage.swift`): `.happy` and `.renditions` have `features.stage`
    /// and `stage_twitch` with a connected, on-air stage (a spotlight, five rewards, a few redemptions). `.stageNotConnected`:
    /// off air, Twitch not connected yet (connecting works). `.stageFail`: `GET /stage` always fails (`503`), so the tab shows
    /// its failed state.
    case stageNotConnected, stageFail
    /// The video editor (APP-API-CONTRACT 31; `Editor/PreviewEditor.swift`): `.happy` and `.renditions` have `features.editor` with
    /// two projects ("beach day edit", "cat compilation"). `.editorEmpty`: no projects. `.editorRendering`: "beach day edit" is
    /// rendering, queued to done in about 20 s. `.editorRenderFails`: a render ends `error.edit.render_failed` at 60 %.
    /// `.editorConflict`: the first save answers `409`. `.editorFail`: `GET /edits` always fails (`503`).
    case editorEmpty, editorRendering, editorRenderFails, editorConflict, editorFail
    /// Hidden posts (APP-API-CONTRACT 37; `PreviewHidden.swift`): `.happy` data on a server with `features.hidden`, six hidden
    /// posts (hidden by you, by a rule, by the chat) and three auto-hide rules (upload, `instagram.com/close.friends.acct`,
    /// "selfie" off). `.happy` has the same six posts and rules; every other server with private links has the feature and
    /// starts with none.
    case hidden
    /// Accounts (APP-API-CONTRACT 42; `PreviewAccount.swift`): `.happy` is signed in on a server with `features.accounts`
    /// (five devices, four keys for tools, two of them old pastes). `.signedOut`: the session ended, so the token is refused
    /// and "sign in again" is pinned; signing in (`PreviewWebSignIn`) brings it back. `.firstLaunch`: no token yet, the
    /// sign-in screen. `.moveOver`: a key pasted before accounts and never signed in, so "capystore has accounts now" shows.
    case signedOut, firstLaunch, moveOver
}

public struct ServerSummary: Sendable, Equatable {
    public var host: String                               // "api.capybaraharmony.com"
    public var kind: ServerKind
    public var version: String?
    public var features: [String]                         // ["studio", "library"] (feature names, lowercase)
    public var key: KeyState
    public var keyName: String?
}

@MainActor @Observable
public final class AppModel {
    public let settings: Settings
    public let store: OfflineStore
    public let jobs: SharedJobStore
    public let library: LibraryModel
    /// The gallery share links (the links tab; the library's select bar makes them). Idle until `refresh()`.
    public let shareSets: ShareSetStore
    /// The chat threads (the chat tab; APP-API-CONTRACT 27). Idle until `refresh()`.
    public let chat: ChatStore
    /// Stage, the studio tab (APP-API-CONTRACT 30). Idle until `load()`.
    public let stage: StageStore
    /// Swarms (APP-API-CONTRACT 59, 61, 62; the swarms tab, "more" on iPhone). Idle until `loadList()`.
    public let swarms: SwarmStore
    /// The auto-hide rules (APP-API-CONTRACT 37; settings › hidden). Idle until `load()`.
    public let hiddenRules: HiddenRulesModel
    /// Audio loudness leveling settings, per-item leveling, and backfill (`features.audio_leveling`).
    public let audioLeveling: AudioLevelStore
    /// Search names (APP-API-CONTRACT 48; library › names). Idle until `load()`.
    public let searchNames: SearchNamesModel
    /// Settings › account (APP-API-CONTRACT 42): who is signed in, the devices and the keys for tools. Idle until `refresh()`.
    public let account: AccountStore
    /// 7TV accounts (APP-API-CONTRACT 57; the 7tv tab): the linked account, its channels, their sets and the uploads.
    public let sevenTv: SevenTvStore
    /// The twitch tab (APP-API-CONTRACT 70): live streams and their chat. Idle until `load()`.
    public let twitch: TwitchStore
    /// Twitch VOD playback metadata, Continue Watching progress, synchronized 7TV chat replay, and VOD clip extraction.
    public let twitchVOD: TwitchVODStore
    /// On-device Twitch stream clips, recordings, synced chat sidecars, and split-frame Studio drafts.
    public let twitchClips: TwitchClipDraftStore
    /// The booru tab (APP-API-CONTRACT 72): Danbooru under this device's level and filters. Idle until `load()`.
    public let booru: BooruStore
    /// The video editor (APP-API-CONTRACT 31): the projects, this key's renders and the open project. Idle until `refresh()`.
    public let editor: EditorStore
    /// Post frames (APP-API-CONTRACT 52): the details of the posts asked about and the framed copies being watched.
    public let postFrames: PostFrameStore
    /// The library as a sky map (APP-API-CONTRACT 21, `GET /library/map`). Idle until `load()`.
    public let skyMap: SkyMapModel
    /// The photos album (CONTRACT-SYNC.md): `PhotosSync.preview(_:)` in previews.
    public let photosSync: PhotosSync
    /// The Mac's Finder folder, the store's visible root (CONTRACT-OFFLINE.md section 13, Folder/MacFolder.swift):
    /// unavailable on iOS and in previews, which get `MacFolder.preview(_:)`.
    public let macFolder: MacFolder
    /// The Mac's pull of saves made anywhere (13.8): unavailable on iOS and in previews.
    public let savePull: SavePull
    /// The menu bar's read-only Finder location. Hidden until `MenuBarFinderWiring` connects it on the Mac.
    public let menuBarFinder = MenuBarFinderModel()
    /// The Finder sidebar switch (Mac). The app target adds and removes the domain; this is the remembered choice.
    public var finderSidebar = false
    /// Why the sidebar could not be added, or why the switch is unavailable. Nil when there is nothing to say.
    public var finderSidebarNote: String?
    /// True only for `AppModel.live()`, so a preview never registers a Finder domain.
    public internal(set) var managesFinderDomain = false
    /// "keep offline" (CONTRACT-OFFLINE.md decision 9): the background downloads and their states.
    public let offlineDownloads: OfflineDownloads
    public internal(set) var capabilities: Capabilities
    public internal(set) var isCheckingServer: Bool = false
    /// Every run of the app (CONTRACT-PARALLEL.md): the jobs, which one is focused, the tray's order, the lines.
    public let queue: JobQueue
    /// The queue tab (apple/CONTRACT.md section 12): the jobs, the server's line, downloads, the photos album and the
    /// search index in one list. Polls `GET /queue` only while the tab is on screen.
    public let unifiedQueue: UnifiedQueue
    /// Everything cobalt is doing, once, with the one count every surface reads (apple 03-PHASE3 3.2): `activity.activeCount`,
    /// `activity.attentionCount`, `activity.items`. Derived from the stores above; keeps no state of its own.
    public let activity: ActivityModel
    /// The one paced poller of the server's background work (apple 03-PHASE3 3.3). A stub until Phase 3 lane (c).
    public let serverActivity: ServerActivityStore
    /// What the System Health Inspector shows (apple 03-PHASE3 3.4.2). A stub until Phase 3 lane (d).
    public let health: SystemHealth
    /// On-device Unkernel Linux VM store (`UnkernelStore.preview()` in previews, live `UnkernelRuntimeFactory` in `AppModel.live()`).
    public let unkernel: UnkernelStore
    /// On-device downloadable MLX model catalog, reliable background downloader, and runtime facade.
    public let localModels: LocalModelStore
    /// What the focus screens read: the focused job's pipeline, or an idle one when nothing is focused. A run started
    /// on it by hand becomes the focused job at once.
    public var pipeline: Pipeline { queue.focused?.pipeline ?? queue.idlePipeline }
    public var selectedTab: AppTab = .save { didSet { tabSets &+= 1 } }
    /// How many times `selectedTab` was written, even to the value it had: iPhone's "more" tab reads it to push a
    /// screen when something asks for the tab that is already the selected one (a deep link while "more" shows its list).
    public private(set) var tabSets = 0
    /// iPhone and iPad: the queue is a sheet over the shell (opened from a toolbar button), not a tab. Use `showQueue()`
    /// to open it from anywhere; the shell presents the sheet while this is true. The Mac keeps the queue as a tab and
    /// never sets this.
    public var queueShown = false

    /// A stored media a run link asks the home screen to open (CONTRACT-SHARE-QUICK.md R3): set by
    /// `openRunLink` when the run it names has settled and its original is in the store; the home screen
    /// opens that media's detail and sets this back to nil.
    public var requestedMediaID: String?

    /// A single item a deep link or a Shortcut asks the window's screen pane to open (apple/CONTRACT-PANE.md section 3):
    /// set with `openInPane(_:)` (Pane/AppModel+Pane.swift); the shell opens it and takes it back with `takePaneRequest()`.
    public internal(set) var paneRequest: PaneRequest?

    /// A live stream watch deep link (`cobalt-apple://watch?...`) or macOS quick-open request for the window's pane:
    /// set with `openWatchLink(_:)` / `openStream(_:mode:)`; the shell consumes it via `takeWatchRequest(currentPaneItem:)`.
    public internal(set) var watchRequest: WatchRequest?

    /// Asks the save tab to open the tray fully; the view that shows it sets this back to false. `cobalt-apple://jobs`
    /// (the Hark summary, APP-API-CONTRACT 17.8) used to set it; it now opens the queue tab (apple/CONTRACT.md 12).
    public var requestedJobs = false

    /// The library's rows and kind counts as the views read them (`libraryRows`, `LibraryView.swift`): built off the main
    /// thread whenever an input changes and assigned here only when they changed. The only observed part of the engine.
    var libraryRowsSnapshot = LibraryRowsSnapshot.empty
    /// The rows engine's bookkeeping: what was built, the build in flight, its generation.
    @ObservationIgnored var libraryRowsEngine = LibraryRowsEngine()
    /// `visibleStoredMedia`'s memo (not observed: the inputs it reads are).
    @ObservationIgnored var visibleMediaMemo: VisibleMediaMemo?
    /// Live Activities (iOS only; nil on the Mac, in previews and in tests unless one is injected).
    @ObservationIgnored var liveManager: LiveActivityManager?
    /// The editor's render activities (iOS only; nil on the Mac, in previews and in tests unless one is injected).
    @ObservationIgnored var editLive: EditLiveManager? {
        didSet {
            let feed: @MainActor ([EditRender]) -> Void = { [weak self] renders in
                guard let live = self?.editLive else { return }
                Task { @MainActor in await live.observe(renders) }
            }
            editor.onRenders = editLive == nil ? nil : feed
            unifiedQueue.onEdits = editLive == nil ? nil : feed
        }
    }
    /// Audio loudness leveling Live Activity (iOS only; nil on the Mac, in previews and in tests unless one is injected).
    @ObservationIgnored var audioLevelLive: AudioLevelLiveManager? {
        didSet {
            guard let live = audioLevelLive else { return }
            let current = unifiedQueue.mergedAudioLevels
            if !current.isEmpty {
                Task { @MainActor in await live.observe(current) }
            }
        }
    }
    /// On-device Twitch clip render Live Activity (iOS only; nil on the Mac, in previews and in tests unless one is injected).
    @ObservationIgnored var clipRenderLive: ClipRenderLiveManager? {
        didSet {
            guard let live = clipRenderLive else { return }
            let current = twitchClips.renderJobs
            if !current.isEmpty {
                live.schedule(current)
            }
        }
    }

    /// Crash reports and logs to the owner's server; nil in previews and tests.
    @ObservationIgnored public internal(set) var telemetry: TelemetryService?

    /// Keeps a run going after the app leaves the screen (iOS 26 continued processing); nil on the
    /// Mac, in previews and in tests unless one is injected.
    @ObservationIgnored var continuedProcessing: ContinuedProcessing?
    /// The launch's or an activation's `foreground()` run, while it lasts (`foreground()`, `activated()`).
    @ObservationIgnored var foregrounding: Task<Void, Never>?
    /// The app left the front since the last `foreground()` run began: the next activation runs it again
    /// (`AppModel+Lifecycle.swift`). True until the first run, so an activation before the launch task runs one.
    @ObservationIgnored var activationNeedsForeground = true
    /// When the app last resigned active on macOS (`AppModel+Lifecycle.swift`), so returning after Cmd-Tab or
    /// switching to another window refreshes automatically without thrashing on brief in-app focus blips.
    @ObservationIgnored var resignedAt: Date?
    /// Minimum time spent inactive on macOS before returning to active runs `foreground()`.
    static let macResignRefreshDelay: TimeInterval = 3
    /// The app's listener for activations (`observeLifecycle`); nil in previews and tests unless one is wired.
    @ObservationIgnored var lifecycleHook: AppModelLifecycle?

    @ObservationIgnored let ctx: PipelineContext
    @ObservationIgnored let makeClient: @MainActor (Settings) -> any CobaltClient

    /// Active API client (HTTP, Hybrid, or Preview). Used by cross-device features such as Apple TV handoff.
    public var apiClient: any CobaltClient { ctx.client }

    init(
        context: PipelineContext, library: LibraryModel, photosSync: PhotosSync? = nil, macFolder: MacFolder? = nil,
        savePull: SavePull? = nil, offlineDownloads: OfflineDownloads? = nil, ledger: JobLedger? = nil,
        unkernel: UnkernelStore? = nil, localModels: LocalModelStore? = nil,
        makeClient: @escaping @MainActor (Settings) -> any CobaltClient
    ) {
        let sync = photosSync ?? PhotosSync.preview(.init(access: .notAsked, enabled: false))
        self.photosSync = sync
        self.macFolder = macFolder ?? MacFolder.preview(.init(available: false))
        self.savePull = savePull ?? SavePull.preview(.init(available: false))
        // Previews and tests fetch in the foreground (no background session); the app passes its own engine.
        let offline = offlineDownloads ?? OfflineDownloads(
            store: context.store,
            queue: OfflineQueue(directory: context.store.root.deletingLastPathComponent().appendingPathComponent("Sync", isDirectory: true)),
            transport: nil, clock: context.clock, client: { context.client }, isPreview: context.isPreview)
        offline.markNotNew = { [sync] keys in
            sync.markNotNew(keys)
        }
        offline.landed = { [sync] in await sync.refresh() }
        self.offlineDownloads = offline
        context.photosSync = sync
        context.offlineDownloads = offline
        self.ctx = context
        self.settings = context.settings
        self.store = context.store
        self.jobs = context.jobs
        self.library = library
        self.shareSets = ShareSetStore(context: context)
        self.chat = ChatStore(context: context)
        self.stage = StageStore(context: context)
        self.swarms = SwarmStore(context: context)
        self.editor = EditorStore(context: context)
        self.postFrames = PostFrameStore(context: context)
        self.skyMap = SkyMapModel(context: context)
        self.hiddenRules = HiddenRulesModel(context: context, library: library)
        self.audioLeveling = AudioLevelStore(context: context, library: library)
        self.searchNames = SearchNamesModel(context: context, library: library)
        self.account = AccountStore(context: context)
        self.sevenTv = SevenTvStore(context: context)
        self.twitch = TwitchStore(context: context)
        self.twitchVOD = TwitchVODStore(isPreview: context.isPreview)
        self.twitchClips = TwitchClipDraftStore(context: context)
        self.booru = BooruStore(context: context)
        self.capabilities = context.capabilities
        // Jobs that have no server session yet (CONTRACT-PARALLEL.md 3.5); previews and tests keep theirs beside the store.
        let jobQueue = JobQueue(
            context: context,
            ledger: ledger ?? JobLedger(
                fileURL: context.store.root.deletingLastPathComponent().appendingPathComponent("job-ledger.json"),
                now: { [clock = context.clock] in clock.now() }))
        self.queue = jobQueue
        let unified = UnifiedQueue(context: context, jobs: jobQueue, offline: offline, photos: sync)
        self.unifiedQueue = unified
        let activityModel = ActivityModel(context: context, queue: jobQueue, offline: offline, unified: unified, photos: sync)
        self.activity = activityModel
        context.activitySummary = { [weak activityModel] in activityModel?.summary ?? .empty }
        self.serverActivity = ServerActivityStore(context: context)
        self.health = SystemHealth(context: context)
        self.unkernel = unkernel ?? UnkernelStore.preview()
        self.localModels = localModels ?? LocalModelStore()
        self.makeClient = makeClient
        unifiedQueue.editRenders = { [weak self] in self?.editor.renders ?? [] }
        unifiedQueue.audioLevels = { [weak self] in self?.audioLeveling.trackedJobs ?? [] }
        unifiedQueue.retryAudioLevel = { [weak self] itemID in
            guard let self else { return }
            _ = try? await self.audioLeveling.levelItem(id: itemID, target: self.audioLeveling.settings.target)
        }
        unifiedQueue.clipRenders = { [weak self] in self?.twitchClips.renderJobs ?? [] }
        unifiedQueue.cancelClipRender = { [weak self] id in self?.twitchClips.cancelRender(id: id) }
        unifiedQueue.retryClipRender = { [weak self] id in self?.twitchClips.retryRender(id: id) }
        unifiedQueue.dismissClipRender = { [weak self] id in self?.twitchClips.dismissRender(id: id) }
        unifiedQueue.emoteSyncJobs = { [weak self] in self?.twitch.offlineEmotes.syncJobs ?? [] }
        unifiedQueue.cancelEmoteSync = { [weak self] channel in self?.twitch.cancelEmoteSync(channel: channel) }
        unifiedQueue.retryEmoteSync = { [weak self] channel in self?.twitch.syncFavoriteEmotes(channel: channel, force: true) }
        unifiedQueue.dismissEmoteSync = { [weak self] channel in self?.twitch.dismissEmoteSync(channel: channel) }
        twitchClips.onRenderCompleted = { [weak self] _ in
            guard let self, self.capabilities.library else { return }
            Task { await self.library.refresh() }
        }
        twitchClips.onRenderJobsChanged = { [weak self] jobs in
            self?.clipRenderLive?.schedule(jobs)
        }
        audioLeveling.onJobsChanged = { [weak self] _ in
            guard let self, let live = self.audioLevelLive else { return }
            let merged = self.unifiedQueue.mergedAudioLevels
            Task { @MainActor in await live.observe(merged) }
        }
        unifiedQueue.onAudioLevels = { [weak self] serverJobs in
            guard let self else { return }
            self.audioLeveling.reconcileFromServer(serverJobs)
            guard let live = self.audioLevelLive else { return }
            let merged = self.unifiedQueue.mergedAudioLevels
            Task { @MainActor in await live.observe(merged) }
        }
        context.keyRejected = { [weak self] in self?.markKeyInvalid() }
        context.capabilitiesChanged = { [weak self] caps in self?.apply(caps) }
        // a gallery saved, or something made from one: the library re-reads the post (its items, its tabs)
        context.galleryChanged = { [weak self] in
            guard let self, self.capabilities.library, self.capabilities.gallery else { return }
            Task { await self.library.refresh() }
        }
        context.webpFinished = { [weak self] in
            guard let self, self.capabilities.library else { return }
            Task { await self.library.refresh() }
        }
        context.libraryDropped = { [weak self] ids in self?.library.drop(files: Set(ids)) }
        // a video save finished: "post frame" on save, for the link's site (APP-API-CONTRACT 52.6)
        context.postFrameAfterSave = { [weak self] itemID, link in self?.postFrameAfterSave(itemID: itemID, link: link) }
        // The Mac's pull reads this model (settings, capabilities, the library, the runs); previews have none to wire.
        self.savePull.wire(pullEnvironment())
        self.library.onRemoteDeletes = { [weak self] delta in
            await self?.handleRemoteDeletes(delta)
        }
    }

    /// The real app: app-group stores, the keychain, the configured server.
    public static func live(
        localModelBackend: (any LocalModelRuntimeBackend)? = nil
    ) -> AppModel {
        Telemetry.start(process: .app)
        LaunchTiming.arm()
        let settings = Settings.shared()
        let keychain = settings.keychain
        let store = OfflineStore.shared()
        let resolvedLocalBackend = localModelBackend ?? UnavailableLocalModelBackend()
        let localModelDownloads = LocalModelDownloadManager()
        let localModelsStore = LocalModelStore(
            downloads: localModelDownloads,
            runtimeBackend: resolvedLocalBackend
        )
        let unkernelRoot = AppGroup.directory("Unkernel")
        let unkernelNineP = (try? UnkernelNinePBridge(
            ioRootURL: unkernelRoot.appendingPathComponent("workspace", isDirectory: true),
            libraryRootURL: store.root.appendingPathComponent("files", isDirectory: true)
        )) ?? (try! UnkernelNinePBridge())
        let unkernelResources = UnkernelRuntimeFactory.defaultResourcesRoot(fallback: unkernelRoot)
        let unkernelRuntime = UnkernelRuntimeFactory.makeDefault(
            resourcesRoot: unkernelResources,
            nineP: unkernelNineP,
            allowLanEgress: settings.unkernelAllowLanEgress
        )
        let unkernelEngine = UnkernelEngine(
            runtime: unkernelRuntime,
            nineP: unkernelNineP,
            profile: settings.unkernelProfile,
            memoryCapMB: settings.unkernelMemoryCapMB > 0 ? settings.unkernelMemoryCapMB : nil,
            idleTimeout: .seconds(max(1, settings.unkernelIdleSleepSeconds)),
            autoRegisterLifecycle: false
        )
        let unkernelLLMServer = UnkernelLLMServer(mlxBackend: resolvedLocalBackend)
        let unkernelStore = UnkernelStore(engine: unkernelEngine, llmServer: unkernelLLMServer)
        let factory: @MainActor (Settings) -> any CobaltClient = { settings in
            let server = settings.serverURL
            #if os(iOS)
            // studio uploads keep going with the app suspended or ended (BackgroundUploads)
            let remote = HTTPCobaltClient(
                baseURL: server, apiKey: { Settings.apiKey(in: keychain, forServer: server) }, backgroundUploads: .shared)
            #else
            let remote = HTTPCobaltClient(baseURL: server, apiKey: { Settings.apiKey(in: keychain, forServer: server) })
            #endif
            return HybridCobaltClient(
                remote: remote,
                engine: unkernelEngine,
                modeProvider: { settings.currentComputeEngineMode() }
            )
        }
        // The first load runs off the main thread (two-step launch): log once it lands.
        Task {
            await store.boot()
            Telemetry.log(.info, .store, "store opened", data: [
                "media": .int(store.media.count), "videos": .int(store.videos.count), "root": .string(AppGroup.location.kind.rawValue),
            ])
        }
        let ctx = PipelineContext(
            client: factory(settings), capabilities: settings.knownCapabilities ?? .unknown, settings: settings, store: store,
            jobs: .shared(), tools: SystemMediaTools(), clock: SystemClock(), photos: SystemPhotosSaver(),
            clipboard: SystemClipboard(), intake: SystemFileIntake(), isPreview: false)
        ctx.recordsJobs = true
        // private videos stream from the server with the current client's key (KeyedStream)
        KeyedStream.requests = { [unowned ctx] in ctx.client as? any RemoteFileRequests }
        ctx.notifier = SystemNotifier()          // asked on the first run, not here (HIG: ask in context)
        ctx.background.activity = SystemAppActivity()
        ctx.background.grace = SystemBackgroundGrace()
        Task { await store.enforceLimit() }      // the owner may have lowered the limit while the app was closed
        // The photos album and the background download of originals (CONTRACT-SYNC.md): the app only.
        let ledger = PhotosLedger.shared()
        ctx.photosLedger = ledger
        let sync = PhotosSync(
            settings: settings, store: store, ledger: ledger, library: SystemPhotoLibrary(),
            isForeground: { [unowned ctx] in ctx.background.activity.isActive })
        let fetcher = OriginalFetcher(
            identifier: BackgroundSessionID.app, transport: URLSessionBackgroundTransport(), pending: .shared(),
            store: store, clock: ctx.clock)
        ctx.originals = fetcher
        // The Mac's folder is the store's visible root; this object reports it and chooses another (unavailable on iOS).
        let folder = MacFolder(store: store, ledger: FolderLedger.shared())
        #if os(macOS)
        folder.observeActivation()               // through AppLifecycle (`.work`)
        #endif
        let offline = OfflineDownloads(
            store: store, queue: OfflineQueue(directory: AppGroup.directory("Sync")), transport: URLSessionOfflineTransport(),
            clock: ctx.clock, client: { [unowned ctx] in ctx.client })
        // The pull of saves made anywhere (13.8): the Mac only (`isAvailable`); its baseline lives in `Sync/pull.json`.
        let pull = SavePull(
            store: store, ledger: PullLedger(directory: AppGroup.directory("Sync")), downloads: offline, clock: ctx.clock,
            scheduler: TimerScheduler())
        let model = AppModel(
            context: ctx, library: LibraryModel(context: ctx), photosSync: sync, macFolder: folder,
            savePull: pull, offlineDownloads: offline, ledger: JobLedger.shared(), unkernel: unkernelStore,
            localModels: localModelsStore,
            makeClient: factory)
        localModelsStore.setActiveModelChangedHandler { [weak model] in
            await model?.syncUnkernelLLMSettings()
        }
        localModelsStore.startObserving()
        unkernelStore.startObserving()
        Task {
            await unkernelStore.setPreferredProfile(settings.unkernelProfile)
            if settings.unkernelIdleSleepSeconds <= 0 {
                await unkernelEngine.setIdleTimeoutSeconds(0)
            }
            await unkernelEngine.registerLifecycle(with: .shared)
            await unkernelStore.relay.registerLifecycle(with: .shared)
            unkernelStore.acp.registerLifecycle(with: .shared)
            await unkernelStore.acp.loadThreadsIfNeeded()
            await localModelsStore.downloads.boot()
            await model.syncUnkernelLLMSettings()
            if settings.unkernelLocalMcpEnabled || settings.unkernelRelayEnabled {
                await settings.boot()
                await unkernelStore.applyBridgeSettings(
                    localMcpEnabled: settings.unkernelLocalMcpEnabled,
                    localMcpAllowLan: settings.unkernelLocalMcpAllowLan,
                    relayEnabled: settings.unkernelRelayEnabled,
                    relayAllowRemoteBox: settings.unkernelRelayAllowRemoteBox,
                    apiBaseURL: settings.serverURL,
                    apiKey: settings.apiKey()
                )
            }
        }
        Task { await model.twitchClips.boot() }
        model.telemetry = TelemetryService.live(settings: settings, capabilities: { [unowned model] in model.capabilities })
        // leaving and coming back, through the app's one listener (the app delegate starts it): the line's summary
        // opt-in, the queue tab's polling, the polling stores, then the server check and pickup on every activation
        model.observeLifecycle()
        // any route that answers `401 error.api.auth.key.invalid` (an ended session): re-read the server (APP-API-CONTRACT 42.6)
        AuthSignal.install { [model] in                 // the live model lives as long as the process
            Task { @MainActor in model.serverRefusedKey() }
        }
        pull.start()                             // the 5 minute tick (a no-op without the Mac folder)
        if SyncFeature.isEnabled(settings.defaults) {
            do {
                let librarySync = try LibrarySync(databaseURL: SyncContract.databaseURL()) { @MainActor [unowned ctx] in
                    (ctx.client as? HybridCobaltClient)?.httpRemote ?? (ctx.client as? HTTPCobaltClient)
                }
                model.library.attach(librarySync)
                Task { await librarySync.start() }
            } catch {
                Telemetry.log(.error, .sync, "sync store failed", data: ["error": .string(String(describing: error))])
            }
        }
        model.managesFinderDomain = true
        model.watchOwnUploads()
        fetcher.isActive = { [unowned ctx] in ctx.background.activity.isActive }
        fetcher.serverHoldsRequests = { [unowned model] in model.capabilities.sourceWait }
        // a gallery found by the foreground (a build with no app group) is followed as a job, not downloaded as one file
        fetcher.adoptGallery = { [unowned model] id, link in model.queue.adoptSharedGallery(session: id, link: link) }
        // photos and videos uploaded from the share sheet (CONTRACT-SHARE-QUICK.md section 10) show in the library at once
        fetcher.uploadsChanged = { [unowned model] in await model.library.refresh() }
        #if os(iOS) && canImport(ActivityKit)
        // First thing at launch, before any run: the push-to-start token observer (CONTRACT-LIVE.md 2.5). Every activity
        // is the job island (CONTRACT-JOBLIVE.md 5): one ActivityKit type, one adapter per manager picking its kinds.
        let manager = LiveActivityManager(context: ctx, adapter: ActivityKitJobAdapter.saves(), environment: LiveEnvironment.current)
        ctx.live = manager
        model.liveManager = manager
        manager.start()
        model.editLive = EditLiveManager(
            adapter: ActivityKitJobAdapter.edits(), environment: LiveEnvironment.current,
            capabilities: { [unowned model] in model.capabilities },
            client: { [unowned ctx] in ctx.client as? any EditorClient },
            now: { [unowned ctx] in ctx.clock.now() })
        model.audioLevelLive = AudioLevelLiveManager(
            adapter: ActivityKitJobAdapter.audio(),
            now: { [unowned ctx] in ctx.clock.now() })
        model.clipRenderLive = ClipRenderLiveManager(
            adapter: ActivityKitJobAdapter.clipRender(),
            now: { [unowned ctx] in ctx.clock.now() })
        let chatLive = ChatLiveManager(
            adapter: ActivityKitJobAdapter.chats(), now: { [unowned ctx] in ctx.clock.now() },
            isAppActive: { [unowned ctx] in ctx.background.activity.isActive },
            environment: LiveEnvironment.current,
            capabilities: { [unowned model] in model.capabilities },
            client: { [unowned ctx] in ctx.client as? any ChatLiveClient })
        model.chat.live = chatLive
        chatLive.start()             // a chat sent from the Mac push-starts its activity here (APP-API-CONTRACT 27.9)
        #endif
        #if os(iOS)
        // The owner leaves mid-run: the system keeps the app working on it (`BGContinuedProcessingTask`),
        // and the server speaks for it through the notify bridge if that task is refused or expires.
        let continued = ContinuedProcessing(context: ctx, scheduler: SystemContinuedScheduler(), home: { [unowned model] in model.pipeline })
        continued.liveActivityCovers = { ActivityKitJobAdapter.activitiesAllowed }
        continued.register()
        ctx.continued = continued
        model.continuedProcessing = continued
        continued.observeLifecycle()             // resign and become-active, through AppLifecycle (`.work`)
        #endif
        return model
    }

    /// Every screen previews against this: the boards' data and timings, nothing on the network.
    public static func preview(_ scenario: PreviewScenario = .happy) -> AppModel {
        makePreview(scenario, timeScale: 1, clock: SystemClock())
    }

    static func makePreview(_ scenario: PreviewScenario, timeScale: Double, clock: any PipelineClock) -> AppModel {
        let ctx = PipelineContext.preview(scenario, timeScale: timeScale, clock: clock)
        let client = ctx.client
        let model = AppModel(
            context: ctx, library: LibraryModel(context: ctx, seed: PreviewData.libraryPage(now: clock.now())),
            photosSync: PhotosSync.preview(.init(access: .album, enabled: false)),
            macFolder: MacFolder.preview(.init(available: MacFolder.platformHasFolder)),
            savePull: SavePull.preview(.init(available: MacFolder.platformHasFolder)),
            unkernel: UnkernelStore.preview(),
            makeClient: { _ in client })
        if scenario == .offline { model.seedOfflinePreviewStates() }
        if scenario.hasHiddenSeed { model.library.seedHidden(PreviewData.hiddenPosts(now: clock.now())) }
        return model
    }

    /// True for `AppModel.preview(...)`: system prompts and sheets that ask for permissions stay away.
    public var isPreview: Bool { ctx.isPreview }

    public var serverSummary: ServerSummary {
        var features: [String] = []
        if capabilities.studio { features.append("studio") }
        if capabilities.library { features.append("library") }
        return ServerSummary(
            host: settings.serverURL.host(percentEncoded: false) ?? settings.serverURL.absoluteString,
            kind: capabilities.kind, version: capabilities.cobaltVersion, features: features,
            key: capabilities.key, keyName: capabilities.keyName)
    }

    // MARK: - Server

    /// Launch, foreground, server or key change.
    public func refreshServer() async {
        isCheckingServer = true
        defer { isCheckingServer = false }
        let previous = capabilities
        var fresh = await ctx.client.capabilities()
        // Offline: keep what we knew about this server (the circles must not vanish on a bad train).
        if fresh.kind == .unreachable, [.fork, .legacyFork, .plainCobalt].contains(previous.kind) { fresh = previous }
        apply(fresh)
        // the device's memory of what is hidden is read true once the server is known (and again when the count moved)
        if fresh.hidden { Task { await library.syncHiddenIndex() } }
        Telemetry.log(.info, .net, "server checked", data: ["kind": .string(fresh.kind.rawValue), "telemetry": .bool(fresh.telemetry), "key": .string(fresh.key.rawValue)])
        telemetry?.uploadSoon()
    }

    func apply(_ caps: Capabilities) {
        capabilities = caps
        ctx.capabilities = caps
        if !ctx.isPreview { settings.remember(caps) }
        if selectedTab == .library, !caps.library, caps.kind != .unreachable { selectedTab = .save }
        if selectedTab == .links, !caps.shareSets, caps.kind != .unreachable { selectedTab = .save }
        if selectedTab == .chat, !caps.chat, caps.kind != .unreachable { selectedTab = .save }
        if selectedTab == .stage, !caps.stage, caps.kind != .unreachable { selectedTab = .save }
        if selectedTab == .swarms, !caps.library, caps.kind != .unreachable { selectedTab = .save }
        if !caps.hidden, library.showingHidden { library.showingHidden = false }       // `features.hidden` went: the album closes
        liveManager?.capabilitiesChanged()
        unifiedQueue.capabilitiesChanged()            // `features.queue` came or went: poll, or stop
        savePull.capabilitiesChanged()                // a check that waited for the server runs now
        editor.capabilitiesChanged()                  // `features.editor` went: close the editor
        if let editLive { Task { await editLive.capabilitiesChanged() } }
        if !caps.audioLeveling, caps.kind != .unreachable, let audioLevelLive {
            Task { await audioLevelLive.stopAll() }
        }
        if caps.audioLeveling, caps.key == .valid, !audioLeveling.loaded {
            Task { await audioLeveling.load() }
        }
    }

    func markKeyInvalid() {
        var caps = capabilities
        caps.key = .invalid
        caps.keyName = nil
        apply(caps)
    }

    public func setServer(pasted text: String) async throws(ServerInputError) {
        try settings.setServer(pasted: text)
        serverChanged()
        await refreshServer()
    }

    public func setAPIKey(pasted text: String) async throws(KeyInputError) {
        try settings.setAPIKey(pasted: text)
        await refreshServer()
    }

    /// New server: a new client, nothing known, nothing cached.
    func serverChanged() {
        queue.serverChanged()                    // first: every job's Live Activity ends against the server it belonged to
        if let audioLevelLive { Task { await audioLevelLive.stopAll() } }
        savePull.serverChanged()                 // another library: a new baseline for the pull
        unifiedQueue.serverChanged()             // nothing from the old server's queue is kept
        ctx.client = makeClient(settings)
        apply(.unknown)
        library.reset()
        if let sync = library.sync { Task { await sync.invalidate() } }
        shareSets.reset()
        chat.reset()
        stage.reset()
        swarms.reset()
        editor.reset()
        postFrames.reset()
        skyMap.reset()
        hiddenRules.reset()
        audioLeveling.reset()
        searchNames.reset()
        account.reset()
        sevenTv.reset()
        twitch.reset()
        booru.reset()
    }

    // MARK: - Links, handoffs

    /// Shows the queue: the Mac selects its tab, iPhone and iPad present the queue sheet (apple/CONTRACT.md section 12).
    public func showQueue() {
        #if os(macOS)
        selectedTab = .queue
        #else
        queueShown = true
        #endif
    }

    /// `cobalt-apple://job/<uuid>`, `cobalt-apple://library` ("your webp is ready"), `cobalt-apple://stage` (the Twitch
    /// sign-in's return), `cobalt-apple://watch?...` (live streams), `cobalt-apple://chat/<thread>` (a chat reply's
    /// Live Activity) and `cobalt-apple://open`.
    public func open(_ url: URL) {
        guard url.scheme?.lowercased() == "cobalt-apple" else { return }
        // the sign-in's return (APP-API-CONTRACT 42.3) belongs to the Access sheet, which keeps it; never move the screen for it
        if AccountAuth.isCallback(url) { return }
        if openWatchLink(url) { return }
        queueShown = false                              // a link to somewhere else leaves the queue sheet behind
        selectedTab = .save
        if url.host(percentEncoded: false)?.lowercased() == "library" {
            if capabilities.library || capabilities.kind == .unreachable { selectedTab = .library }
            return
        }
        if url.host(percentEncoded: false)?.lowercased() == "stage" {
            // the Twitch sign-in's return (APP-API-CONTRACT 30.4): `cobalt-apple://stage?twitch=connected|failed`. The studio tab
            // reads the stage again either way, so the card shows what Twitch did.
            if capabilities.stage || capabilities.kind == .unreachable { selectedTab = .stage }
            if capabilities.stage { Task { await self.stage.load() } }
            return
        }
        if url.host(percentEncoded: false)?.lowercased() == "chat" {
            // a chat reply's Live Activity: `cobalt-apple://chat/<thread>` opens that thread in the chat tab
            if capabilities.chat || capabilities.kind == .unreachable { selectedTab = .chat }
            let thread = url.lastPathComponent
            if !thread.isEmpty, thread != "/" {
                chat.openThreadID = thread
                Task { await self.chat.load(thread) }
            }
            return
        }
        if url.host(percentEncoded: false)?.lowercased() == "jobs" {
            showQueue()                                 // the Hark summary (APP-API-CONTRACT 17.8): the queue (a tab on the Mac, a sheet elsewhere)
            return
        }
        guard url.host(percentEncoded: false)?.lowercased() == "job",
              let id = UUID(uuidString: url.lastPathComponent),
              !ctx.background.owns(job: id),            // a queued run of this process is still carrying it
              let job = jobs.all().first(where: { $0.id == id })
        else { return }
        // Mid-run (saving, reading, rendering, a picker, a trim in progress) the home pipeline is
        // busy: taking the job would cancel what the owner is waiting on. It stays in the store
        // (and a stale notification for a job this run already follows has nothing to add);
        // `pickUpSharedJobs` takes it once the pipeline is quiet. A result on screen is replaced
        // here, because opening the job link is the owner asking for exactly that; so is a clip
        // sitting at the ready card when the job is a "trim in cobalt" one (that clip stays in the
        // library and the orbit).
        guard isPipelineFree || (job.wantsTrim && pipelineIsReady) else {
            // busy home: with a tray on screen the run joins it instead of being ignored (CONTRACT-PARALLEL.md 3.3);
            // without one it stays in the store until the home screen is quiet
            if queue.trayIsShown { queue.add([.shared(job)], via: .share) }
            return
        }
        take(job)
    }

    /// The home pipeline follows `job`; its notifications have nothing left to say.
    private func take(_ job: SharedJob) {
        pipeline.resume(job)
        if !ctx.isPreview { Notifications.clear(jobID: job.id) }
    }

    /// Launch and every activation: the server check, then whatever the share extension left. Calls that overlap
    /// (the launch task and the first activation) share one run instead of checking and reloading twice at once; an
    /// activation right after a run began starts none (`activated()`).
    public func foreground() async {
        if let running = foregrounding { return await running.value }
        activationNeedsForeground = false
        resignedAt = nil
        let run = Task { @MainActor in
            await settings.boot()
            await refreshServer()
            await pickUpSharedJobs()
        }
        foregrounding = run
        await run.value
        foregrounding = nil
    }

    /// On every activation (`foreground()`): take over whatever the share extension left.
    public func pickUpSharedJobs() async {
        defer { liveManager?.foreground() }       // start token, push-started activities, orphans (after a handoff took its run)
        if let editLive { Task { await editLive.foreground() } }   // render activities whose end no push brought
        await store.reload()
        store.startWatching()                      // the visible folder, while cobalt is in front (no-op without one)
        Telemetry.log(.info, .store, "store reloaded", data: ["media": .int(store.media.count), "videos": .int(store.videos.count)])
        queue.appForegrounded()                    // the line's one summary opt-in is taken back: the owner is looking
        takePendingJobs()
        await queue.restoreLedger()                // links the server never answered for, from last time (once per launch)
        let needsForQueue = queue.trayIsShown
        let needsForOriginals = ctx.originals.map { $0.discoversShares && $0.keepsOriginals() } ?? false
        let sharedRecent: [StudioSession]? = if needsForQueue || needsForOriginals {
            await (ctx.originals?.recentShares ?? ctx.recentShares)?()
        } else {
            nil
        }
        await queue.adoptRecentShares(sessions: sharedRecent)      // share-sheet saves still running or queued on the server
        if capabilities.titles { await ctx.titles.flush(client: ctx.client) }      // titles that failed to send (decision 4)
        // Then what the share sheet handed to the background download, then the photos album
        // (CONTRACT-SYNC.md): in this order, so a clip that just landed goes into Photos at once.
        await ctx.originals?.reconcile(recentShares: sharedRecent)
        // "keep offline" downloads: what arrived is landed, what waits is restarted, what the system lost is started
        // again (after the store's reload, which just re-read the visible folder).
        await offlineDownloads.reconcile()
        await photosSync.refresh()
        await photosSync.reconcile()
        if let sync = library.sync, sync.isActive {
            Task { await sync.kick(.foreground) }
        } else if capabilities.library {
            Task { await library.refresh() }
        }
        if capabilities.shareSets {
            Task { await shareSets.refresh() }
        }
        // The Mac's pull of saves made anywhere (13.8): at launch and on every activation, once the engine has landed what
        // arrived. Not awaited: a slow library never holds the foregrounding.
        Task { @MainActor [savePull] in await savePull.check() }
    }

    private func takePendingJobs() {
        // A handoff found on foregrounding never pushes aside a finished result or an image the
        // owner is looking at, nor a run in flight: only an idle or failed home screen takes it
        // (opening its notification, `open(_:)`, is the explicit way to replace a result).
        // The one exception is an explicit "trim in cobalt" handoff, which may replace a clip that is
        // only sitting at the ready card (never a busy state).
        if let job = jobs.nextHandoff(now: ctx.clock.now()), canTakeHandoff(job) {
            selectedTab = .save
            take(job)
            return
        }
        // The app itself was closed (or killed) mid-save or mid-render: the server carried on, so follow every one of
        // them again, newest first. The newest takes the focus when the screen is quiet (today's pickup); the rest go
        // alongside. Jobs this process already runs are left alone.
        let window = SharedJobStore.inFlightWindow + (capabilities.line ? capabilities.limits.lineWait : 0)
        let owned = ctx.background.jobIDs
        let now = ctx.clock.now()
        let inFlight = jobs.all()
            .filter { job in
                guard job.origin == .app, !job.pickedUp, !owned.contains(job.id), now.timeIntervalSince(job.updatedAt) < window
                else { return false }
                switch job.stage {
                case .saving, .rendering: return true
                default: return false
                }
            }
            .sorted { $0.updatedAt > $1.updatedAt }
        guard !inFlight.isEmpty else { return }
        let before = queue.focusedID
        if queue.trayIsShown {
            for job in inFlight { queue.add([.shared(job)], via: .relaunch) }
        } else if isPipelineFree, case .idle = pipeline.state, let newest = inFlight.first {
            queue.add([.shared(newest)], via: .relaunch)       // no tray yet: today's pickup, one run into the focus
        }
        if queue.focusedID != before { selectedTab = .save }
    }

    /// Nothing on the home screen worth keeping: idle, or a failure (which says nothing the new job
    /// would not).
    private func canTakeHandoff(_ job: SharedJob) -> Bool {
        switch pipeline.state {
        case .idle, .failed: return true
        case .ready: return job.wantsTrim
        default: return false
        }
    }

    private var pipelineIsReady: Bool {
        if case .ready = pipeline.state { return true } else { return false }
    }

    private var isPipelineFree: Bool {
        switch pipeline.state {
        case .idle, .done, .failed, .savedLocally, .image: return true
        default: return false
        }
    }

    // MARK: - Background downloads (CONTRACT-SYNC.md decision 6)

    /// The background URLSessions this app and its share extension use: `com.capybaraharmony.cobalt.bg.app`
    /// and `com.capybaraharmony.cobalt.bg.share.<job uuid>`.
    nonisolated public static func ownsBackgroundSession(_ identifier: String) -> Bool {
        identifier.hasPrefix(BackgroundSessionID.prefix)
    }

    /// Syncs `UnkernelLLMServer` and `/mnt/io/.fx/settings.json` with the current preset, Cloud Keychain config,
    /// LAN config, and selected downloaded MLX model (resolving its installed directory off-main).
    public func syncUnkernelLLMSettings() async {
        let trimmedLANURL = settings.unkernelLANLLMURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let lanURL = trimmedLANURL.isEmpty ? nil : URL(string: trimmedLANURL)
        let selectedID = settings.localModelSelectedID.trimmingCharacters(in: .whitespacesAndNewlines)
        let mlxDescriptor: LocalModelDescriptor?
        let mlxDirectory: URL?
        if !selectedID.isEmpty, selectedID != LocalModelCatalog.appleBuiltInID {
            mlxDescriptor = await localModels.downloads.descriptor(for: selectedID)
            mlxDirectory = await localModels.downloads.installedDirectoryURL(for: selectedID)
        } else {
            mlxDescriptor = nil
            mlxDirectory = nil
        }
        let cloudConfig = settings.unkernelCloudConfiguration()
        await unkernel.applyLLMSettings(
            preset: settings.unkernelLLMPreset,
            lanBaseURL: lanURL,
            lanModelName: settings.unkernelLANLLMModel,
            lanAPIKey: nil,
            mlxDescriptor: mlxDescriptor,
            mlxDirectory: mlxDirectory,
            mlxOptions: settings.localModelInferenceOptions,
            cloudConfig: cloudConfig
        )
    }

    /// Selects an on-device model (either Apple built-in or a downloaded MLX model) and updates `UnkernelLLMServer` + `fx`.
    public func selectLocalModel(_ modelID: String) async {
        if modelID == LocalModelCatalog.appleBuiltInID {
            settings.localModelSelectedID = modelID
            settings.unkernelLLMPreset = .appleLocal
        } else {
            settings.localModelSelectedID = modelID
            settings.unkernelLLMPreset = .onDeviceMLX
        }
        await syncUnkernelLLMSettings()
    }

    /// The system woke the app for a finished download of one of those sessions
    /// (`.backgroundTask(.urlSession(matching:))`): the files move into the store, then the photos sync runs.
    public func handleBackgroundDownloads(identifier: String) async {
        if identifier == BackgroundUploads.identifier {
            await BackgroundUploads.shared.handleWake()                       // a studio upload ended (`…bg.upload`)
            return
        }
        if identifier == BackgroundSessionID.localModels || identifier == BackgroundSessionID.localModelsWifi {
            await localModels.handleBackgroundWake(identifier: identifier)    // MLX model weights (`…bg.local-models*`)
            await syncUnkernelLLMSettings()
            return
        }
        if identifier == OfflineDownloads.sessionIdentifier {
            await offlineDownloads.handleWake(identifier: identifier)          // "keep offline" (`…bg.offline`)
        } else {
            await ctx.originals?.handleWake(identifier: identifier)            // share-sheet originals (`…bg.app`, `…bg.share.*`)
        }
        await photosSync.refresh()
        await photosSync.reconcile()
    }

    public func trimNewWebp(from post: LibraryPost) async {
        selectedTab = .save
        pipeline.resumeFromLibrary(post)
    }
}
