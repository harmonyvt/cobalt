import Foundation
import Synchronization
import Testing
@testable import CobaltKit

private let retryAPIBase = URL(string: "https://api.capybaraharmony.com")!
private let retryMediaBase = URL(string: "https://media.capybaraharmony.com/")!
private let retryShareBase = URL(string: "https://share.capybaraharmony.com/")!
private let retrySourceURL = URL(string: "https://www.instagram.com/reel/DeHC9jcpfQW/")!

private final class RetryLinkMockClient: CobaltClient, @unchecked Sendable {
    let baseURL = retryAPIBase

    struct RecordedCreate: Sendable, Equatable {
        var url: URL
        var options: StudioCreateOptions
    }

    struct RecordedShareSetUpdate: Sendable, Equatable {
        var id: String
        var items: [String]?
        var title: ShareSetTitleChange
        var expect: [String]?
    }

    struct State: Sendable {
        var createCalls: [RecordedCreate] = []
        var createResult: Result<StudioCreated, Error> = .success(StudioCreated(id: "new-session", pageURL: nil))
        var sessionReplies: [Result<StudioSession, Error>] = []
        var sessionPollWaits: [Int] = []
        var visiblePosts: [LibraryPost] = []
        var hiddenPosts: [LibraryPost] = []
        var deletedAnchors: [String] = []
        var statusCalls: [(ids: [String], status: PostStatus)] = []
        var shareSets: [ShareSet] = []
        var shareSetUpdates: [RecordedShareSetUpdate] = []
        var onSessionReady: (@Sendable () -> Void)? = nil
    }

    private let state = Mutex(State())

    var createCalls: [RecordedCreate] { state.withLock { $0.createCalls } }
    var sessionPollWaits: [Int] { state.withLock { $0.sessionPollWaits } }
    var deletedAnchors: [String] { state.withLock { $0.deletedAnchors } }
    var statusCalls: [(ids: [String], status: PostStatus)] { state.withLock { $0.statusCalls } }
    var shareSetUpdates: [RecordedShareSetUpdate] { state.withLock { $0.shareSetUpdates } }

    func configure(_ mutate: (inout State) -> Void) {
        state.withLock { mutate(&$0) }
    }

    func capabilities() async -> Capabilities {
        var c = Capabilities.unknown
        c.kind = .fork
        c.key = .valid
        c.studio = true
        c.library = true
        c.deletePost = true
        c.visibility = true
        c.publicDefault = true
        c.titles = true
        c.hidden = true
        c.line = true
        c.ytdlp = true
        c.shareSets = true
        c.shareSetEdit = true
        c.mediaBaseURL = retryMediaBase
        c.shareBaseURL = retryShareBase
        return c
    }

    func resolve(_ link: URL) async throws -> CobaltResult { throw PipelineFailure.unsupported }
    func createStudio(link: URL) async throws -> StudioCreated {
        try await createStudio(url: link, options: StudioCreateOptions())
    }
    func createStudio(url: URL, options: StudioCreateOptions) async throws -> StudioCreated {
        let result = state.withLock { s -> Result<StudioCreated, Error> in
            s.createCalls.append(RecordedCreate(url: url, options: options))
            return s.createResult
        }
        return try result.get()
    }
    func upload(file: URL, name: String, contentType: String, progress: @escaping @Sendable (TransferProgress) -> Void) async throws -> UploadResult {
        throw PipelineFailure.unsupported
    }
    func session(_ id: String, wait: Int) async throws -> StudioSession {
        let (reply, onReady) = state.withLock { s -> (Result<StudioSession, Error>, (@Sendable () -> Void)?) in
            s.sessionPollWaits.append(wait)
            let next = s.sessionReplies.isEmpty
                ? .failure(CobaltError.api(code: "error.studio.not_found", httpStatus: 404))
                : s.sessionReplies.removeFirst()
            return (next, s.onSessionReady)
        }
        let session = try reply.get()
        if session.status == .ready {
            onReady?()
        }
        return session
    }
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
            publicBytes: 0, privateBytes: 0, next: nil, hiddenCount: s.hiddenPosts.count
        )
    }

    func hiddenLibrary(cursor: String?, limit: Int) async throws -> LibraryPage {
        let s = state.withLock { $0 }
        let fileCount = s.hiddenPosts.reduce(0) { $0 + $1.files.count }
        return LibraryPage(
            posts: s.hiddenPosts, postCount: s.hiddenPosts.count, fileCount: fileCount,
            publicBytes: 0, privateBytes: 0, next: nil, hiddenCount: s.hiddenPosts.count
        )
    }

    func deletePost(anchor itemID: String) async throws -> PostDeleteResult {
        state.withLock { s in
            s.deletedAnchors.append(itemID)
            s.visiblePosts.removeAll { post in post.files.contains { $0.id == itemID } }
            s.hiddenPosts.removeAll { post in post.files.contains { $0.id == itemID } }
        }
        return PostDeleteResult(deletedFiles: 1, deletedBytes: 1_000, remaining: [])
    }

    func deleteMedia(name: String) async throws {}

    func setStatus(ids: [String], status: PostStatus) async throws -> StatusChange {
        let changedPosts = state.withLock { s -> [StatusChange.Post] in
            s.statusCalls.append((ids: ids, status: status))
            var out: [StatusChange.Post] = []
            for id in ids {
                if status == .hidden, let idx = s.visiblePosts.firstIndex(where: { $0.id == id }) {
                    var post = s.visiblePosts.remove(at: idx)
                    post.hidden = true
                    post.hiddenBy = .you
                    s.hiddenPosts.insert(post, at: 0)
                    out.append(StatusChange.Post(
                        id: post.id,
                        postKey: post.id,
                        status: .hidden,
                        files: post.files.map { StatusChange.File(id: $0.id, visibility: "private", privateURL: nil) }
                    ))
                }
            }
            return out
        }
        return StatusChange(posts: changedPosts, failed: [])
    }

    func shareSets() async throws -> [ShareSet] {
        state.withLock { $0.shareSets }
    }

    func updateShareSet(
        id: String, items: [String]?, title: ShareSetTitleChange, expect: [String]?
    ) async throws -> ShareSet {
        try state.withLock { s in
            s.shareSetUpdates.append(RecordedShareSetUpdate(id: id, items: items, title: title, expect: expect))
            guard let index = s.shareSets.firstIndex(where: { $0.id == id }) else {
                throw ShareSetError.notFound
            }
            var updated = s.shareSets[index]
            if let items {
                updated.items = items.map { fileID in
                    updated.items.first(where: { $0.id == fileID })
                        ?? ShareSetItem(id: fileID, url: retryMediaBase.appendingPathComponent("\(fileID).mp4"))
                }
            }
            s.shareSets[index] = updated
            return updated
        }
    }

    func registerLiveStartToken(_ token: String, environment: LiveEnvironment) async throws {}
    func registerLiveRun(_ r: LiveRunRegistration) async throws -> LiveRunReply { LiveRunReply(pushing: false, started: false) }
    func relayLiveState(run: UUID, _ state: LiveContentState) async throws {}
    func endLiveRun(_ run: UUID) async throws {}
    func liveSelftest() async throws -> LiveSelftest { LiveSelftest(configured: false) }
    func download(_ file: RemoteFile, to destination: URL, progress: @escaping @Sendable (TransferProgress) -> Void) async throws -> URL {
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 0x11, count: 128).write(to: destination)
        return destination
    }
}

@MainActor
private struct RetryRig {
    let client = RetryLinkMockClient()
    let clock = InstantClock()
    let dir: URL
    let defaults: UserDefaults
    let store: OfflineStore
    let app: AppModel

    init(
        studio: Bool = true,
        ytdlp: Bool = true,
        hidden: Bool = true,
        deletePost: Bool = true,
        keepVideosOnDevice: Bool = false
    ) throws {
        dir = try makeTempDirectory()
        let suiteName = "retry-link-tests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        let previewBase = PipelineContext.preview(.happy, timeScale: 1, clock: clock)
        let settings = Settings(defaults: defaults, keychain: previewBase.settings.keychain)
        settings.keepVideosOnDevice = keepVideosOnDevice
        store = OfflineStore(root: dir.appendingPathComponent("Store", isDirectory: true))

        var caps = Capabilities.unknown
        caps.kind = .fork
        caps.key = .valid
        caps.studio = studio
        caps.library = true
        caps.deletePost = deletePost
        caps.visibility = true
        caps.publicDefault = true
        caps.titles = true
        caps.hidden = hidden
        caps.line = true
        caps.ytdlp = ytdlp
        caps.shareSets = true
        caps.shareSetEdit = true
        caps.mediaBaseURL = retryMediaBase
        caps.shareBaseURL = retryShareBase

        let ctx = PipelineContext(
            client: client,
            capabilities: caps,
            settings: settings,
            store: store,
            jobs: SharedJobStore(directory: dir.appendingPathComponent("Jobs", isDirectory: true)),
            tools: previewBase.tools,
            clock: clock,
            photos: previewBase.photos,
            clipboard: previewBase.clipboard,
            intake: previewBase.intake,
            isPreview: false
        )
        let library = LibraryModel(context: ctx, defaults: defaults)
        app = AppModel(context: ctx, library: library, makeClient: { [client] _ in client })
    }
}

/// Clock whose `sleep` returns immediately while advancing `now()`, keeping PollPacer tests fast & deterministic.
private final class InstantClock: PipelineClock, Sendable {
    private let current = Mutex<Date>(Date(timeIntervalSince1970: 1_800_000_000))
    func now() -> Date { current.withLock { $0 } }
    func sleep(seconds: Double) async throws {
        try Task.checkCancellation()
        current.withLock { $0 = $0.addingTimeInterval(max(0, seconds)) }
    }
}

private func makePost(
    id: String,
    fileID: String,
    link: URL? = retrySourceURL,
    customTitle: String? = nil,
    isPublic: Bool = true,
    hidden: Bool = false,
    sessionID: String? = nil
) -> LibraryPost {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let fileURL = isPublic ? retryMediaBase.appendingPathComponent("\(fileID).mp4") : nil
    let file = LibraryFile(
        id: fileID,
        kind: .private,
        source: .studio,
        name: "\(fileID).mp4",
        url: fileURL,
        contentType: "video/mp4",
        bytes: 4_096,
        width: 1080,
        height: 1920,
        duration: 12.0,
        createdAt: now,
        mediaName: "\(fileID).mp4",
        deletable: true,
        posterURL: nil,
        wireVisibility: isPublic ? .public : .private,
        canToggleVisibility: true
    )
    let session = sessionID.map {
        LibrarySession(
            id: $0,
            status: .ready,
            expiresAt: now.addingTimeInterval(3600),
            sourceURL: retryAPIBase.appendingPathComponent("studio/\($0)/source")
        )
    }
    return LibraryPost(
        id: id,
        service: "instagram",
        link: link,
        title: "\(id).mp4",
        duration: 12.0,
        width: 1080,
        height: 1920,
        createdAt: now,
        session: session,
        files: [file],
        customTitle: customTitle,
        posterURL: nil,
        visibility: isPublic ? .public : .private,
        kind: .video,
        hidden: hidden
    )
}

private func makeSession(
    id: String,
    status: SessionStatus,
    step: SaveStep? = nil,
    itemID: String? = nil,
    errorCode: String? = nil
) -> StudioSession {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    return StudioSession(
        id: id,
        status: status,
        link: retrySourceURL.absoluteString,
        service: "instagram",
        title: "video.mp4",
        duration: 12.0,
        width: 1080,
        height: 1920,
        bytes: 4_096,
        createdAt: now,
        expiresAt: now.addingTimeInterval(3600),
        errorCode: errorCode,
        renders: [],
        step: step,
        itemID: itemID
    )
}

@Suite("RetryLink")
@MainActor
struct RetryLinkTests {
    @Test func retryableLinkFiltersSchemesAndChecksStudioCapability() throws {
        let rig = try RetryRig(studio: true)

        let httpsPost = makePost(id: "p-https", fileID: "f-https", link: retrySourceURL)
        #expect(rig.app.retryableLink(for: rig.app.mediaItem(for: httpsPost)) == retrySourceURL)

        let httpURL = URL(string: "http://example.com/clip")!
        let httpPost = makePost(id: "p-http", fileID: "f-http", link: httpURL)
        #expect(rig.app.retryableLink(for: rig.app.mediaItem(for: httpPost)) == httpURL)

        let ftpPost = makePost(id: "p-ftp", fileID: "f-ftp", link: URL(string: "ftp://example.com/clip.mp4")!)
        #expect(rig.app.retryableLink(for: rig.app.mediaItem(for: ftpPost)) == nil)

        let uploadPost = makePost(id: "p-upload", fileID: "f-upload", link: URL(string: "upload:abc123")!)
        #expect(rig.app.retryableLink(for: rig.app.mediaItem(for: uploadPost)) == nil)

        let filePost = makePost(id: "p-file", fileID: "f-file", link: URL(string: "file:///tmp/video.mp4")!)
        #expect(rig.app.retryableLink(for: rig.app.mediaItem(for: filePost)) == nil)

        let noLinkPost = makePost(id: "p-none", fileID: "f-none", link: nil)
        #expect(rig.app.retryableLink(for: rig.app.mediaItem(for: noLinkPost)) == nil)

        let noStudioRig = try RetryRig(studio: false)
        #expect(noStudioRig.app.retryableLink(for: noStudioRig.app.mediaItem(for: httpsPost)) == nil)
    }

    @Test func successfulRetryPreservesMetadataUsesEnginePollsAndReplacesOldPost() async throws {
        let rig = try RetryRig(studio: true, ytdlp: true)

        let oldPost = makePost(
            id: "old-post",
            fileID: "old-file",
            link: retrySourceURL,
            customTitle: "My Saved Reel",
            isPublic: true,
            sessionID: "old-post"
        )
        let newPost = makePost(
            id: "new-post",
            fileID: "new-file",
            link: retrySourceURL,
            customTitle: "My Saved Reel",
            isPublic: true,
            sessionID: "new-session"
        )

        // Seed a local file for the old post to verify local cleanup too.
        let tempVideo = try makeTempFile("old-video.mp4", bytes: 512)
        _ = try await rig.store.add(
            file: tempVideo,
            kind: .original,
            media: MediaInfo(name: "old-video", duration: 12, width: 1080, height: 1920, bytes: 512, isImage: false),
            sessionID: "old-post",
            link: retrySourceURL,
            remoteURL: nil,
            move: true,
            keep: false
        )

        rig.client.configure { s in
            s.visiblePosts = [oldPost]
            s.createResult = .success(StudioCreated(id: "new-session", pageURL: nil, queued: true, queueAhead: 1))
            s.sessionReplies = [
                .success(makeSession(id: "new-session", status: .saving, step: .queued)),
                .failure(CobaltError.invalidResponse(httpStatus: 503)), // transient error retried automatically
                .success(makeSession(id: "new-session", status: .saving, step: .fetching)),
                .success(makeSession(id: "new-session", status: .saving, step: .storing)),
                .success(makeSession(id: "new-session", status: .ready, itemID: "new-file")),
            ]
            s.onSessionReady = { [weak client = rig.client] in
                client?.configure { inner in
                    inner.visiblePosts = [newPost, oldPost]
                }
            }
        }

        await rig.app.library.refresh()
        let item = rig.app.mediaItem(for: oldPost)
        #expect(item.local != nil)

        var observedSteps: [SaveStep?] = []
        let result = try await rig.app.retryAndReplaceLink(item, engine: "ytdlp") { step in
            observedSteps.append(step)
        }

        #expect(result.newPostID == "new-post")
        #expect(result.replacedOld == true)
        #expect(result.session.status == .ready)

        // Verify POST /studio request preserved customTitle, makePublic, queue, and engine.
        #expect(rig.client.createCalls.count == 1)
        let create = try #require(rig.client.createCalls.first)
        #expect(create.url == retrySourceURL)
        #expect(create.options.title == "My Saved Reel")
        #expect(create.options.makePublic == true)
        #expect(create.options.queue == true)
        #expect(create.options.engine == "ytdlp")

        // Verify polling used wait=25 and reported steps.
        #expect(rig.client.sessionPollWaits.allSatisfy { $0 == 25 })
        #expect(observedSteps.contains(.queued))
        #expect(observedSteps.contains(.fetching))
        #expect(observedSteps.contains(.storing))

        // Verify old post deleted from server, library, and local store while new post remains.
        #expect(rig.client.deletedAnchors == ["old-file"])
        #expect(rig.app.library.post(id: "old-post") == nil)
        #expect(rig.app.library.post(id: "new-post") != nil)
        #expect(rig.store.media.isEmpty)
    }

    @Test func failedRetryLeavesExistingPostAndLocalFilesIntact() async throws {
        let rig = try RetryRig(studio: true, ytdlp: true)

        let oldPost = makePost(
            id: "old-post",
            fileID: "old-file",
            link: retrySourceURL,
            customTitle: "Keep Me Safe",
            isPublic: true,
            sessionID: "old-post"
        )
        let tempVideo = try makeTempFile("safe-video.mp4", bytes: 512)
        let stored = try await rig.store.add(
            file: tempVideo,
            kind: .original,
            media: MediaInfo(name: "safe-video", duration: 12, width: 1080, height: 1920, bytes: 512, isImage: false),
            sessionID: "old-post",
            link: retrySourceURL,
            remoteURL: nil,
            move: true,
            keep: true
        )

        rig.client.configure { s in
            s.visiblePosts = [oldPost]
            s.createResult = .success(StudioCreated(id: "failed-session", pageURL: nil))
            s.sessionReplies = [
                .success(makeSession(id: "failed-session", status: .saving, step: .fetching)),
                .success(makeSession(id: "failed-session", status: .error, errorCode: "error.api.content.video.private")),
            ]
        }

        await rig.app.library.refresh()
        let item = rig.app.mediaItem(for: oldPost)

        await #expect(throws: PipelineFailure.fetchFailed(code: "error.api.content.video.private")) {
            _ = try await rig.app.retryAndReplaceLink(item)
        }

        // Old post and local files must remain 100% untouched.
        #expect(rig.client.deletedAnchors.isEmpty)
        #expect(rig.app.library.post(id: "old-post") != nil)
        #expect(rig.store.media.count == 1)
        let storedPath = try #require(stored.fileURL?.path)
        #expect(FileManager.default.fileExists(atPath: storedPath))
    }

    @Test func hiddenStatusIsPreservedOntoReplacementPost() async throws {
        let rig = try RetryRig(studio: true, hidden: true)

        let oldHidden = makePost(
            id: "old-hidden",
            fileID: "old-hidden-file",
            link: retrySourceURL,
            customTitle: "Secret Clip",
            isPublic: false,
            hidden: true,
            sessionID: "old-hidden"
        )
        let newVisibleInitially = makePost(
            id: "new-replacement",
            fileID: "new-replacement-file",
            link: retrySourceURL,
            customTitle: "Secret Clip",
            isPublic: false,
            hidden: false,
            sessionID: "new-hidden-session"
        )

        rig.client.configure { s in
            s.hiddenPosts = [oldHidden]
            s.createResult = .success(StudioCreated(id: "new-hidden-session", pageURL: nil))
            s.sessionReplies = [
                .success(makeSession(id: "new-hidden-session", status: .ready, itemID: "new-replacement-file")),
            ]
            s.onSessionReady = { [weak client = rig.client] in
                client?.configure { inner in
                    inner.visiblePosts = [newVisibleInitially]
                }
            }
        }

        await rig.app.library.loadHidden()
        let item = rig.app.mediaItem(for: oldHidden)
        #expect(rig.app.isHiddenPost(item))

        let result = try await rig.app.retryAndReplaceLink(item)

        #expect(result.newPostID == "new-replacement")
        #expect(result.replacedOld == true)

        // Hidden item must never request makePublic: true.
        let create = try #require(rig.client.createCalls.first)
        #expect(create.options.makePublic == nil)
        #expect(create.options.title == "Secret Clip")

        // New post must be hidden and old hidden post deleted.
        #expect(rig.client.statusCalls.count == 1)
        #expect(rig.client.statusCalls.first?.ids == ["new-replacement"])
        #expect(rig.client.statusCalls.first?.status == .hidden)
        #expect(rig.app.library.hiddenPost(id: "new-replacement") != nil)
        #expect(rig.app.library.hiddenPost(id: "old-hidden") == nil)
        #expect(rig.client.deletedAnchors == ["old-hidden-file"])
    }

    @Test func shareSetMembershipIsUpdatedToReplacementFileID() async throws {
        let rig = try RetryRig(studio: true)

        let oldPost = makePost(
            id: "old-post",
            fileID: "old-file",
            link: retrySourceURL,
            isPublic: true,
            sessionID: "old-post"
        )
        let newPost = makePost(
            id: "new-post",
            fileID: "new-file",
            link: retrySourceURL,
            isPublic: true,
            sessionID: "new-set-session"
        )
        let existingSet = ShareSet(
            id: "set-1",
            url: retryShareBase.appendingPathComponent("g/set-1"),
            title: "Favorites",
            createdAt: Date(timeIntervalSince1970: 1_800_000_000),
            items: [
                ShareSetItem(id: "other-file-1", url: retryMediaBase.appendingPathComponent("other-file-1.mp4")),
                ShareSetItem(id: "old-file", url: retryMediaBase.appendingPathComponent("old-file.mp4")),
                ShareSetItem(id: "other-file-2", url: retryMediaBase.appendingPathComponent("other-file-2.mp4")),
            ]
        )

        rig.client.configure { s in
            s.visiblePosts = [oldPost]
            s.shareSets = [existingSet]
            s.createResult = .success(StudioCreated(id: "new-set-session", pageURL: nil))
            s.sessionReplies = [
                .success(makeSession(id: "new-set-session", status: .ready, itemID: "new-file")),
            ]
            s.onSessionReady = { [weak client = rig.client] in
                client?.configure { inner in
                    inner.visiblePosts = [newPost, oldPost]
                }
            }
        }

        await rig.app.library.refresh()
        await rig.app.shareSets.refresh()
        #expect(rig.app.shareSets.sets.first?.items.map(\.id) == ["other-file-1", "old-file", "other-file-2"])

        let item = rig.app.mediaItem(for: oldPost)
        let result = try await rig.app.retryAndReplaceLink(item)

        #expect(result.newPostID == "new-post")
        #expect(result.replacedOld == true)
        #expect(rig.client.shareSetUpdates.count == 1)
        let update = try #require(rig.client.shareSetUpdates.first)
        #expect(update.id == "set-1")
        #expect(update.items == ["other-file-1", "new-file", "other-file-2"])
        #expect(update.expect == ["other-file-1", "old-file", "other-file-2"])
        #expect(update.title == .keep)
        #expect(rig.app.shareSets.sets.first?.items.map(\.id) == ["other-file-1", "new-file", "other-file-2"])
        #expect(rig.client.deletedAnchors == ["old-file"])
    }
}
