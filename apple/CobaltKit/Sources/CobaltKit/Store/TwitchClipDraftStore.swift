import CoreGraphics
import Foundation
import ImageIO
import Observation

// Off-main storage actor + `@MainActor @Observable` store for Twitch stream clip drafts.
//
// Strictly follows `apple/ARCHITECTURE.md` Rule 1: zero `FileManager`, `Data(contentsOf:)`,
// `.write(to:)`, `JSONDecoder`/`JSONEncoder`, or `CGImageSource*` calls on `@MainActor`.

public enum TwitchClipExportError: Error, Sendable, Equatable, LocalizedError {
    case studioUnavailable
    case missingSourceVideo
    case uploadFailed(String)
    case renderFailed(String)
    case studioCreateFailed(EditError)

    public var errorDescription: String? {
        switch self {
        case .studioUnavailable:
            return "studio editor is not available on this server"
        case .missingSourceVideo:
            return "the clip video file is no longer on this device"
        case .uploadFailed(let msg):
            return msg.isEmpty ? "upload failed" : msg
        case .renderFailed(let msg):
            return msg.isEmpty ? "render failed" : msg
        case .studioCreateFailed(let err):
            return err.localizedDescription
        }
    }
}

public struct TwitchClipRenderJob: Sendable, Equatable, Identifiable {
    public enum State: Sendable, Equatable {
        case queued
        case rendering(progress: Double)
        case uploading(progress: Double)
        case done(itemID: String?, finishedAt: Date)
        case failed(message: String, failedAt: Date)
    }

    public let id: String
    public let draftID: String
    public let title: String
    public let channel: String
    public let orientation: TwitchClipOrientation
    public let duration: Double
    /// Frozen draft snapshot at enqueue time so subsequent edits do not mutate an in-flight render.
    public let draftSnapshot: TwitchClipDraft
    public var state: State
    public let createdAt: Date
    public var startedAt: Date?
    public var updatedAt: Date
    public var stats: TwitchClipRenderStats?

    public init(
        id: String = UUID().uuidString,
        draft: TwitchClipDraft,
        state: State = .queued,
        createdAt: Date = Date(),
        startedAt: Date? = nil,
        updatedAt: Date? = nil,
        stats: TwitchClipRenderStats? = nil
    ) {
        self.id = id
        self.draftID = draft.id
        self.title = draft.title
        self.channel = draft.channel
        self.orientation = draft.edit.orientation
        self.duration = draft.duration
        self.draftSnapshot = draft
        self.state = state
        self.createdAt = createdAt
        self.startedAt = startedAt
        self.updatedAt = updatedAt ?? createdAt
        self.stats = stats
    }

    public var isActive: Bool {
        switch state {
        case .queued, .rendering, .uploading: return true
        case .done, .failed: return false
        }
    }

    public var isWaiting: Bool {
        if case .queued = state { return true }
        return false
    }

    public var isDone: Bool {
        if case .done = state { return true }
        return false
    }

    public var isFailed: Bool {
        if case .failed = state { return true }
        return false
    }

    public var itemID: String? {
        if case .done(let id, _) = state { return id }
        return nil
    }

    public var errorMessage: String? {
        if case .failed(let message, _) = state { return message }
        return nil
    }

    /// Overall 0...1 progress across local H.264 render (0...0.85) and library upload (0.85...1.0).
    public var fraction: Double? {
        switch state {
        case .queued: return nil
        case .rendering(let p): return min(0.85, max(0.01, p * 0.85))
        case .uploading(let p): return 0.85 + 0.15 * min(1, max(0, p))
        case .done: return 1.0
        case .failed: return nil
        }
    }

    public var lastMoment: Date {
        switch state {
        case .done(_, let at): return at
        case .failed(_, let at): return at
        case .queued, .rendering, .uploading: return updatedAt
        }
    }
}

public struct TwitchClipToast: Sendable, Equatable, Identifiable {
    public let id: String
    public let draftID: String
    public let title: String
    public let duration: Double
    public let chatLineCount: Int
    public let wasPartialBuffer: Bool
    public let requestedSeconds: Double?

    public init(result: TwitchClipSaveResult) {
        self.id = result.draft.id
        self.draftID = result.draft.id
        self.title = result.draft.title
        self.duration = result.draft.duration
        self.chatLineCount = result.draft.chatLineCount
        self.wasPartialBuffer = result.wasPartialBuffer
        self.requestedSeconds = result.requestedSeconds
    }
}

public actor TwitchClipStorage {
    public let directory: URL
    private let indexURL: URL

    public init(directory: URL) {
        self.directory = directory
        self.indexURL = directory.appendingPathComponent("drafts.json")
    }

    public func ensureDirectory() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    public func loadDrafts() -> [TwitchClipDraft] {
        guard FileManager.default.fileExists(atPath: indexURL.path),
              let data = try? Data(contentsOf: indexURL) else {
            return []
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let decoded = try? decoder.decode([TwitchClipDraft].self, from: data) else {
            return []
        }
        // Keep only drafts whose video file is still present on disk.
        return decoded
            .filter { FileManager.default.fileExists(atPath: directory.appendingPathComponent($0.videoFileName).path) }
            .sorted { $0.createdAt > $1.createdAt }
    }

    public func saveDrafts(_ drafts: [TwitchClipDraft]) {
        try? ensureDirectory()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(drafts) else { return }
        try? data.write(to: indexURL, options: .atomic)
    }

    public func hasAsset(at url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path)
    }

    public func removeFiles(for draft: TwitchClipDraft) {
        let fm = FileManager.default
        let names = [draft.videoFileName, draft.chatFileName, draft.thumbnailFileName].compactMap { $0 }
        for name in names {
            let url = directory.appendingPathComponent(name)
            try? fm.removeItem(at: url)
        }
    }

    public func removeFile(at url: URL) {
        try? FileManager.default.removeItem(at: url)
    }

    public func makeExportURL(fileName: String) -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("TwitchClipExports", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let out = dir.appendingPathComponent(fileName)
        try? FileManager.default.removeItem(at: out)
        return out
    }

    public func copyFile(from source: URL, to destination: URL) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: destination.path) {
            try fm.removeItem(at: destination)
        }
        try fm.copyItem(at: source, to: destination)
    }

    public func loadChatLog(fileName: String, channel: String, duration: Double = 0) -> RecordedChatLog {
        let url = directory.appendingPathComponent(fileName)
        guard let data = try? Data(contentsOf: url) else {
            return RecordedChatLog(channel: channel, duration: duration, entries: [])
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode(RecordedChatLog.self, from: data))
            ?? RecordedChatLog(channel: channel, duration: duration, entries: [])
    }

    public func loadThumbnail(fileName: String, maxPixelSize: Int = 480) -> CGImage? {
        let url = directory.appendingPathComponent(fileName)
        guard FileManager.default.fileExists(atPath: url.path),
              let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            return nil
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}

@MainActor @Observable
public final class TwitchClipDraftStore {
    public enum ExportState: Sendable, Equatable {
        case idle
        case sendingToStudio(draftID: String, stage: String)
        case rendering(draftID: String, progress: Double, stage: String)
        case done(draftID: String, message: String)
        case failed(draftID: String, message: String)
    }

    public private(set) var drafts: [TwitchClipDraft] = []
    public var capture: TwitchClipCaptureState = .idle
    /// Selected instant-clip rolling window (`30` or `60` seconds).
    public var selectedClipDuration: Int = 30
    /// Non-blocking save confirmation toast on the Twitch watch view.
    public var toast: TwitchClipToast?
    /// Active Studio handoff / foreground export state.
    public private(set) var exportState: ExportState = .idle
    /// Store-owned background render jobs surfaced in Cobalt's Queue & Activity surfaces.
    public private(set) var renderJobs: [TwitchClipRenderJob] = [] {
        didSet {
            guard renderJobs != oldValue else { return }
            onRenderJobsChanged?(renderJobs)
        }
    }
    /// Set by UI to present a specific draft in the split-frame editor.
    public var presentedDraftID: String?
    /// Render stats from the most recent `renderAndUpload` run (for PostHog telemetry).
    public private(set) var lastRenderStats: TwitchClipRenderStats?

    public nonisolated let directory: URL
    @ObservationIgnored private let storage: TwitchClipStorage
    @ObservationIgnored private let ctx: PipelineContext
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    @ObservationIgnored private var toastTask: Task<Void, Never>?
    @ObservationIgnored private var activeRenderTask: Task<Void, Never>?
    @ObservationIgnored private var activeRenderJobID: String?
    @ObservationIgnored private var holdingBackgroundGrace = false
    @ObservationIgnored private var booted = false

    /// Called by `AppModel` whenever `renderJobs` changes so Live Activities stay synchronized.
    @ObservationIgnored var onRenderJobsChanged: (@MainActor ([TwitchClipRenderJob]) -> Void)?
    /// Called by `AppModel` when a queued render completes so the Library refreshes automatically.
    @ObservationIgnored var onRenderCompleted: (@MainActor (TwitchClipRenderJob) -> Void)?
    /// Called by the app layer to emit analytics when a queued render succeeds or fails.
    @ObservationIgnored public var onRenderTelemetry: (@MainActor (TwitchClipRenderJob) -> Void)?
    /// Test injection point for the off-main MP4 renderer.
    @ObservationIgnored var renderMP4: @Sendable (
        URL, RecordedChatLog, TwitchClipEditConfig, Double, URL, (@Sendable (Double) -> Void)?
    ) async throws -> TwitchClipRenderStats = { videoURL, log, config, duration, outputURL, progress in
        try await TwitchClipRenderer.renderCompositeMP4(
            videoURL: videoURL,
            log: log,
            config: config,
            duration: duration,
            outputURL: outputURL,
            progress: progress
        )
    }

    public var unreadCount: Int { drafts.count(where: { $0.isFresh }) }

    public var isExporting: Bool {
        switch exportState {
        case .sendingToStudio, .rendering: return true
        case .idle, .done, .failed: return false
        }
    }

    public var activeRenderCount: Int {
        renderJobs.count(where: \.isActive)
    }

    public func activeRenderJob(for draftID: String) -> TwitchClipRenderJob? {
        renderJobs.first { $0.draftID == draftID && $0.isActive }
    }

    init(context: PipelineContext, directory: URL? = nil) {
        self.ctx = context
        let dir = directory
            ?? context.store.root.deletingLastPathComponent().appendingPathComponent("TwitchClips", isDirectory: true)
        self.directory = dir
        self.storage = TwitchClipStorage(directory: dir)
    }

    /// Loads persisted drafts off the main thread. Safe to call repeatedly.
    public func boot() async {
        guard !booted else { return }
        booted = true
        let loaded = await storage.loadDrafts()
        if !loaded.isEmpty {
            // Merge any drafts created during this session before boot finished.
            let existingIDs = Set(drafts.map(\.id))
            let combined = (drafts + loaded.filter { !existingIDs.contains($0.id) })
                .sorted { $0.createdAt > $1.createdAt }
            drafts = combined
        }
    }

    public func draft(id: String) -> TwitchClipDraft? {
        drafts.first { $0.id == id }
    }

    public func videoURL(for draft: TwitchClipDraft) -> URL {
        directory.appendingPathComponent(draft.videoFileName)
    }

    public func chatURL(for draft: TwitchClipDraft) -> URL {
        directory.appendingPathComponent(draft.chatFileName)
    }

    public func thumbnailURL(for draft: TwitchClipDraft) -> URL? {
        draft.thumbnailFileName.map { directory.appendingPathComponent($0) }
    }

    public func loadChatLog(for draft: TwitchClipDraft) async -> RecordedChatLog {
        await storage.loadChatLog(fileName: draft.chatFileName, channel: draft.channel, duration: draft.duration)
    }

    public func loadThumbnail(for draft: TwitchClipDraft, maxPixelSize: Int = 480) async -> CGImage? {
        guard let name = draft.thumbnailFileName else { return nil }
        return await storage.loadThumbnail(fileName: name, maxPixelSize: maxPixelSize)
    }

    /// Inserts a newly recorded clip/recording draft, persists the index off-main, and shows a non-blocking toast.
    public func recordSaved(_ result: TwitchClipSaveResult) {
        drafts.removeAll { $0.id == result.draft.id }
        drafts.insert(result.draft, at: 0)
        persistSoon(immediate: true)
        showToast(TwitchClipToast(result: result))
    }

    public func dismissToast() {
        toastTask?.cancel()
        toastTask = nil
        toast = nil
    }

    private func showToast(_ item: TwitchClipToast) {
        toastTask?.cancel()
        toast = item
        toastTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(6))
            guard !Task.isCancelled, self?.toast?.id == item.id else { return }
            self?.toast = nil
        }
    }

    /// Updates a draft's split-frame / chat editing configuration and persists with a short debounce.
    public func updateEdit(draftID: String, _ mutate: (inout TwitchClipEditConfig) -> Void) {
        guard let idx = drafts.firstIndex(where: { $0.id == draftID }) else { return }
        var copy = drafts[idx]
        mutate(&copy.edit)
        copy.updatedAt = Date()
        drafts[idx] = copy
        persistSoon(immediate: false)
    }

    /// Immediately flushes any pending debounced draft edit write to disk.
    public func flushPendingSave() {
        guard saveTask != nil else { return }
        persistSoon(immediate: true)
    }

    public func rename(draftID: String, to title: String) {
        let clean = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, let idx = drafts.firstIndex(where: { $0.id == draftID }) else { return }
        drafts[idx].title = String(clean.prefix(60))
        drafts[idx].updatedAt = Date()
        persistSoon(immediate: true)
    }

    public func markSeen(draftID: String) {
        guard let idx = drafts.firstIndex(where: { $0.id == draftID }), drafts[idx].isFresh else { return }
        drafts[idx].isFresh = false
        persistSoon(immediate: true)
    }

    public func markAllSeen() {
        var changed = false
        for i in drafts.indices where drafts[i].isFresh {
            drafts[i].isFresh = false
            changed = true
        }
        if changed { persistSoon(immediate: true) }
    }

    public func delete(draftID: String) {
        let doomedRenderIDs = renderJobs.filter { $0.draftID == draftID && $0.isActive }.map(\.id)
        for id in doomedRenderIDs {
            cancelRender(id: id)
        }
        guard let idx = drafts.firstIndex(where: { $0.id == draftID }) else { return }
        let removed = drafts.remove(at: idx)
        if presentedDraftID == draftID { presentedDraftID = nil }
        persistSoon(immediate: true)
        Task { [storage] in
            await storage.removeFiles(for: removed)
        }
    }

    public func clearExportState() {
        if !isExporting { exportState = .idle }
    }

    // MARK: - Send to Studio (Without Rendering Video!)

    /// Uploads the unrendered 16:9 passthrough MP4 (+ optional event-driven transparent chat GIF for Lane 2),
    /// builds a native Cobalt Editor v2 `EditTimeline` (Lane 0 = B, Lane 1 = A, Lane 2 = Chat),
    /// creates the Studio project, and opens it directly in `EditorStore`.
    public func sendToStudio(
        draft: TwitchClipDraft,
        editor: EditorStore,
        openImmediately: Bool = true
    ) async throws -> EditProject {
        guard editor.isAvailable else {
            let err = TwitchClipExportError.studioUnavailable
            exportState = .failed(draftID: draft.id, message: err.localizedDescription)
            throw err
        }

        let currentDraft = self.draft(id: draft.id) ?? draft
        let localVideoURL = videoURL(for: currentDraft)
        guard await storage.hasAsset(at: localVideoURL) else {
            let err = TwitchClipExportError.missingSourceVideo
            exportState = .failed(draftID: currentDraft.id, message: err.localizedDescription)
            throw err
        }

        let client = ctx.client
        var locals: [(String, URL)] = []

        // Step 1: Upload raw 16:9 MP4 once (no re-encoding) or reuse its library item id.
        let videoItemID: String
        if let existing = currentDraft.uploadedVideoItemID {
            videoItemID = existing
            locals.append((existing, localVideoURL))
        } else {
            exportState = .sendingToStudio(draftID: currentDraft.id, stage: "uploading clip…")
            do {
                let uploaded = try await client.upload(
                    file: localVideoURL,
                    name: Self.safeFilename(currentDraft.title, ext: "mp4"),
                    contentType: "video/mp4",
                    public: false,
                    queue: false,
                    title: currentDraft.title,
                    progress: { _ in }
                )
                videoItemID = uploaded.item.id
                locals.append((videoItemID, localVideoURL))
                setUploadMetadata(draftID: currentDraft.id, videoItemID: videoItemID, studioProjectID: nil)
            } catch {
                let err = TwitchClipExportError.uploadFailed(error.localizedDescription)
                exportState = .failed(draftID: currentDraft.id, message: err.localizedDescription)
                throw err
            }
        }

        // Step 2: If chat is enabled and present, synthesize a compact transparent animated GIF for Lane 2.
        var chatItemID: String?
        if currentDraft.edit.chat.enabled, currentDraft.chatLineCount > 0 {
            exportState = .sendingToStudio(draftID: currentDraft.id, stage: "packing synced chat…")
            let log = await loadChatLog(for: currentDraft)
            if !log.entries.isEmpty {
                let gifURL = directory.appendingPathComponent("\(currentDraft.id)-studio-chat.gif")
                do {
                    _ = try await TwitchClipRenderer.renderChatGIF(
                        log: log,
                        config: currentDraft.edit,
                        duration: currentDraft.duration,
                        to: gifURL
                    )
                    let uploadedChat = try await client.upload(
                        file: gifURL,
                        name: Self.safeFilename("\(currentDraft.title)-chat", ext: "gif"),
                        contentType: "image/gif",
                        public: false,
                        queue: false,
                        title: "\(currentDraft.title) · chat",
                        progress: { _ in }
                    )
                    chatItemID = uploadedChat.item.id
                    locals.append((uploadedChat.item.id, gifURL))
                } catch {
                    // Best-effort: if chat GIF synthesis/upload fails, still hand off the split-frame video to Studio.
                    await storage.removeFile(at: gifURL)
                }
            }
        }

        // Step 3: Build v2 EditTimeline and open in Studio without rendering!
        exportState = .sendingToStudio(draftID: currentDraft.id, stage: "opening in studio…")
        let timeline = TwitchClipTimelineBridge.buildStudioTimeline(
            draft: currentDraft,
            videoItemID: videoItemID,
            chatItemID: chatItemID,
            fps: 30
        )

        do {
            let project = try await editor.create(
                title: currentDraft.title,
                timeline: timeline,
                locals: locals,
                openImmediately: openImmediately
            )
            setUploadMetadata(draftID: currentDraft.id, videoItemID: videoItemID, studioProjectID: project.id)
            exportState = .done(draftID: currentDraft.id, message: "sent to studio")
            return project
        } catch {
            let err = TwitchClipExportError.studioCreateFailed(error)
            exportState = .failed(draftID: currentDraft.id, message: err.localizedDescription)
            throw err
        }
    }

    // MARK: - Background Render Queue (Integrated into Cobalt Queue & Activity)

    /// Enqueues a clip render to run in the background (detached from the clip editor view lifecycle)
    /// and uploads the finished MP4 to the Private Library.
    @discardableResult
    public func enqueueRender(draft: TwitchClipDraft) -> TwitchClipRenderJob {
        flushPendingSave()
        let currentDraft = self.draft(id: draft.id) ?? draft
        let now = ctx.clock.now()
        let job = TwitchClipRenderJob(
            id: UUID().uuidString,
            draft: currentDraft,
            state: .queued,
            createdAt: now,
            startedAt: nil,
            updatedAt: now
        )
        renderJobs.append(job)
        trimSettledRenderJobs()
        pumpRenderQueue()
        return job
    }

    /// Cancels a queued or currently running clip render job and removes it from the queue.
    public func cancelRender(id: String) {
        if activeRenderJobID == id {
            activeRenderTask?.cancel()
            renderJobs.removeAll { $0.id == id }
        } else {
            renderJobs.removeAll { $0.id == id && $0.isWaiting }
        }
        syncBackgroundGrace()
    }

    /// Re-queues a failed clip render job.
    public func retryRender(id: String) {
        guard let idx = renderJobs.firstIndex(where: { $0.id == id && $0.isFailed }) else { return }
        let old = renderJobs[idx]
        let latestDraft = self.draft(id: old.draftID) ?? old.draftSnapshot
        let now = ctx.clock.now()
        let retried = TwitchClipRenderJob(
            id: old.id,
            draft: latestDraft,
            state: .queued,
            createdAt: now,
            startedAt: nil,
            updatedAt: now
        )
        renderJobs.remove(at: idx)
        renderJobs.append(retried)
        pumpRenderQueue()
    }

    /// Removes a finished or failed clip render job from the queue.
    public func dismissRender(id: String) {
        renderJobs.removeAll { $0.id == id && !$0.isActive }
    }

    /// Tests: waits until the currently active background render job (and any queued behind it) finishes.
    func waitForRenderQueue() async {
        while let task = activeRenderTask {
            await task.value
        }
    }

    private func pumpRenderQueue() {
        syncBackgroundGrace()
        guard activeRenderTask == nil else { return }
        guard let nextIdx = renderJobs.firstIndex(where: { $0.isWaiting }) else { return }
        let job = renderJobs[nextIdx]
        let jobID = job.id
        let now = ctx.clock.now()
        renderJobs[nextIdx].state = .rendering(progress: 0.01)
        renderJobs[nextIdx].startedAt = now
        renderJobs[nextIdx].updatedAt = now
        activeRenderJobID = jobID
        syncBackgroundGrace()

        activeRenderTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.runQueuedRender(jobID: jobID, draft: job.draftSnapshot)
            if self.activeRenderJobID == jobID {
                self.activeRenderJobID = nil
                self.activeRenderTask = nil
            }
            self.trimSettledRenderJobs()
            self.pumpRenderQueue()
        }
    }

    private func runQueuedRender(jobID: String, draft currentDraft: TwitchClipDraft) async {
        let localVideoURL = videoURL(for: currentDraft)
        guard await storage.hasAsset(at: localVideoURL) else {
            finishRenderFailed(jobID: jobID, message: TwitchClipExportError.missingSourceVideo.localizedDescription)
            return
        }

        let log = await loadChatLog(for: currentDraft)
        guard !Task.isCancelled else {
            renderJobs.removeAll { $0.id == jobID }
            return
        }

        let outURL = directory.appendingPathComponent("\(jobID)-render.mp4")
        let renderFn = self.renderMP4
        let stats: TwitchClipRenderStats
        do {
            stats = try await renderFn(
                localVideoURL,
                log,
                currentDraft.edit,
                currentDraft.duration,
                outURL,
                { [weak self] frac in
                    Task { @MainActor [weak self] in
                        self?.updateRenderProgress(jobID: jobID, rendering: frac)
                    }
                }
            )
            lastRenderStats = stats
        } catch is CancellationError {
            await storage.removeFile(at: outURL)
            renderJobs.removeAll { $0.id == jobID }
            return
        } catch {
            await storage.removeFile(at: outURL)
            let err = TwitchClipExportError.renderFailed(error.localizedDescription)
            finishRenderFailed(jobID: jobID, message: err.localizedDescription)
            return
        }

        guard !Task.isCancelled else {
            await storage.removeFile(at: outURL)
            renderJobs.removeAll { $0.id == jobID }
            return
        }

        updateRenderUploadProgress(jobID: jobID, progress: 0)
        do {
            let result = try await ctx.client.upload(
                file: outURL,
                name: Self.safeFilename(currentDraft.title, ext: "mp4"),
                contentType: "video/mp4",
                public: false,
                queue: false,
                title: currentDraft.title,
                progress: { [weak self] transfer in
                    guard let total = transfer.total, total > 0 else { return }
                    let frac = min(1, max(0, Double(transfer.bytes) / Double(total)))
                    Task { @MainActor [weak self] in
                        self?.updateRenderUploadProgress(jobID: jobID, progress: frac)
                    }
                }
            )
            await storage.removeFile(at: outURL)
            finishRenderDone(jobID: jobID, itemID: result.item.id, stats: stats)
        } catch is CancellationError {
            await storage.removeFile(at: outURL)
            renderJobs.removeAll { $0.id == jobID }
        } catch {
            await storage.removeFile(at: outURL)
            let err = TwitchClipExportError.uploadFailed(error.localizedDescription)
            finishRenderFailed(jobID: jobID, message: err.localizedDescription, stats: stats)
        }
    }

    private func updateRenderProgress(jobID: String, rendering frac: Double) {
        guard let idx = renderJobs.firstIndex(where: { $0.id == jobID }),
              case .rendering = renderJobs[idx].state else { return }
        renderJobs[idx].state = .rendering(progress: min(1, max(0, frac)))
        renderJobs[idx].updatedAt = ctx.clock.now()
    }

    private func updateRenderUploadProgress(jobID: String, progress frac: Double) {
        guard let idx = renderJobs.firstIndex(where: { $0.id == jobID }),
              renderJobs[idx].isActive else { return }
        renderJobs[idx].state = .uploading(progress: min(1, max(0, frac)))
        renderJobs[idx].updatedAt = ctx.clock.now()
    }

    private func finishRenderDone(jobID: String, itemID: String?, stats: TwitchClipRenderStats) {
        guard let idx = renderJobs.firstIndex(where: { $0.id == jobID }) else { return }
        let now = ctx.clock.now()
        renderJobs[idx].state = .done(itemID: itemID, finishedAt: now)
        renderJobs[idx].updatedAt = now
        renderJobs[idx].stats = stats
        let completed = renderJobs[idx]
        onRenderCompleted?(completed)
        onRenderTelemetry?(completed)
    }

    private func finishRenderFailed(jobID: String, message: String, stats: TwitchClipRenderStats? = nil) {
        guard let idx = renderJobs.firstIndex(where: { $0.id == jobID }) else { return }
        let now = ctx.clock.now()
        renderJobs[idx].state = .failed(message: message, failedAt: now)
        renderJobs[idx].updatedAt = now
        if let stats { renderJobs[idx].stats = stats }
        let failed = renderJobs[idx]
        onRenderTelemetry?(failed)
    }

    private func trimSettledRenderJobs() {
        let settled = renderJobs.filter { !$0.isActive }
        guard settled.count > UnifiedQueue.finishedLimit else { return }
        let keepIDs = Set(
            settled
                .sorted { $0.lastMoment > $1.lastMoment }
                .prefix(UnifiedQueue.finishedLimit)
                .map(\.id)
        )
        renderJobs.removeAll { !$0.isActive && !keepIDs.contains($0.id) }
    }

    private func syncBackgroundGrace() {
        let needsGrace = renderJobs.contains(where: \.isActive)
        if needsGrace && !holdingBackgroundGrace {
            holdingBackgroundGrace = true
            ctx.background.grace.begin()
        } else if !needsGrace && holdingBackgroundGrace {
            holdingBackgroundGrace = false
            ctx.background.grace.end()
        }
    }

    // MARK: - Direct Render to Private Library

    /// Renders the 9:16 (`1080×1920`) or 16:9 (`1920×1080`) composite MP4 (with optional burned-in chat overlay)
    /// and uploads it to the Library as private.
    public func renderAndUpload(draft: TwitchClipDraft) async throws -> UploadResult {
        let currentDraft = self.draft(id: draft.id) ?? draft
        let localVideoURL = videoURL(for: currentDraft)
        guard await storage.hasAsset(at: localVideoURL) else {
            let err = TwitchClipExportError.missingSourceVideo
            exportState = .failed(draftID: currentDraft.id, message: err.localizedDescription)
            throw err
        }

        let aspectLabel = currentDraft.edit.orientation == .landscape ? "16:9" : "9:16"
        let renderStage = "rendering \(aspectLabel)…"
        exportState = .rendering(draftID: currentDraft.id, progress: 0.02, stage: renderStage)
        let log = await loadChatLog(for: currentDraft)
        let outURL = directory.appendingPathComponent("\(currentDraft.id)-render.mp4")

        lastRenderStats = nil
        do {
            lastRenderStats = try await TwitchClipRenderer.renderCompositeMP4(
                videoURL: localVideoURL,
                log: log,
                config: currentDraft.edit,
                duration: currentDraft.duration,
                outputURL: outURL,
                progress: { [weak self] frac in
                    Task { @MainActor [weak self] in
                        self?.exportState = .rendering(
                            draftID: currentDraft.id,
                            progress: min(0.85, max(0.02, frac * 0.85)),
                            stage: renderStage
                        )
                    }
                }
            )
        } catch is CancellationError {
            await storage.removeFile(at: outURL)
            exportState = .idle
            throw CancellationError()
        } catch {
            await storage.removeFile(at: outURL)
            let err = TwitchClipExportError.renderFailed(error.localizedDescription)
            exportState = .failed(draftID: currentDraft.id, message: err.localizedDescription)
            throw err
        }

        exportState = .rendering(draftID: currentDraft.id, progress: 0.88, stage: "saving to library…")
        do {
            let result = try await ctx.client.upload(
                file: outURL,
                name: Self.safeFilename(currentDraft.title, ext: "mp4"),
                contentType: "video/mp4",
                public: false,
                queue: false,
                title: currentDraft.title,
                progress: { [weak self] transfer in
                    guard let total = transfer.total, total > 0 else { return }
                    let frac = 0.88 + 0.12 * min(1, Double(transfer.bytes) / Double(total))
                    Task { @MainActor [weak self] in
                        self?.exportState = .rendering(
                            draftID: currentDraft.id,
                            progress: frac,
                            stage: "saving to library…"
                        )
                    }
                }
            )
            await storage.removeFile(at: outURL)
            exportState = .done(draftID: currentDraft.id, message: "saved to library (private)")
            return result
        } catch is CancellationError {
            await storage.removeFile(at: outURL)
            exportState = .idle
            throw CancellationError()
        } catch {
            await storage.removeFile(at: outURL)
            let err = TwitchClipExportError.uploadFailed(error.localizedDescription)
            exportState = .failed(draftID: currentDraft.id, message: err.localizedDescription)
            throw err
        }
    }

    // MARK: - Local Device Export (Photos / Share / Files)

    /// Renders the composited MP4 (respecting `trimIn`/`trimOut`, reframing, and baked 7TV chat)
    /// into a temporary file URL off the main thread for sharing or saving locally.
    public func renderLocalMP4(
        draft: TwitchClipDraft,
        progress: (@MainActor @Sendable (Double) -> Void)? = nil
    ) async throws -> URL {
        flushPendingSave()
        let currentDraft = self.draft(id: draft.id) ?? draft
        let localVideoURL = videoURL(for: currentDraft)
        guard await storage.hasAsset(at: localVideoURL) else {
            throw TwitchClipExportError.missingSourceVideo
        }

        let log = await loadChatLog(for: currentDraft)
        let outURL = await storage.makeExportURL(fileName: Self.safeFilename(currentDraft.title, ext: "mp4"))
        let renderFn = self.renderMP4
        do {
            lastRenderStats = try await renderFn(
                localVideoURL,
                log,
                currentDraft.edit,
                currentDraft.duration,
                outURL,
                { frac in
                    guard let progress else { return }
                    Task { @MainActor in progress(frac) }
                }
            )
            return outURL
        } catch {
            await storage.removeFile(at: outURL)
            throw error
        }
    }

    /// Renders the composited MP4 and saves it directly into the system Photos library.
    public func saveRenderedClipToPhotos(
        draft: TwitchClipDraft,
        progress: (@MainActor @Sendable (Double) -> Void)? = nil
    ) async throws {
        let outURL = try await renderLocalMP4(draft: draft, progress: progress)
        defer {
            Task { [storage] in
                await storage.removeFile(at: outURL)
            }
        }
        _ = try await ctx.photos.save(fileURL: outURL, isImage: false)
    }

    /// Copies a rendered temporary export file to a user-chosen destination off the main thread.
    public func copyExportFile(from source: URL, to destination: URL) async throws {
        try await storage.copyFile(from: source, to: destination)
    }

    /// Removes a temporary export file off the main thread.
    public func cleanupExportFile(at url: URL) {
        Task { [storage] in
            await storage.removeFile(at: url)
        }
    }

    // MARK: - Helpers

    private func setUploadMetadata(draftID: String, videoItemID: String?, studioProjectID: String?) {
        guard let idx = drafts.firstIndex(where: { $0.id == draftID }) else { return }
        if let videoItemID { drafts[idx].uploadedVideoItemID = videoItemID }
        if let studioProjectID { drafts[idx].studioProjectID = studioProjectID }
        drafts[idx].updatedAt = Date()
        persistSoon(immediate: true)
    }

    private func persistSoon(immediate: Bool) {
        saveTask?.cancel()
        let snapshot = drafts
        let storage = self.storage
        saveTask = Task {
            if !immediate {
                try? await Task.sleep(for: .milliseconds(300))
                guard !Task.isCancelled else { return }
            }
            await storage.saveDrafts(snapshot)
        }
    }

    private static func safeFilename(_ title: String, ext: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_ "))
        let filtered = title.unicodeScalars.filter { allowed.contains($0) }
        let base = String(filtered)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: " ", with: "-")
            .lowercased()
        let stem = base.isEmpty ? "twitch-clip" : String(base.prefix(48))
        return "\(stem).\(ext)"
    }
}
