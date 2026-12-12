import Foundation
import Observation

// "keep offline" (CONTRACT-OFFLINE.md decision 9): the engine that fetches renditions into the offline store.
//
// A background `URLSession` (`…cobalt.bg.offline`) does the transfer, so a download survives the app leaving the
// screen and being killed; `OfflineQueue` (`Sync/offline-queue.json`) is the ledger a fresh process reads to
// re-attach to it. Progress reaches `states` at about 4 Hz. A transfer the system interrupts keeps its resume data
// (`Sync/offline-resume/`) and restarts from it. A finished file moves into the inbox inside the delegate callback
// and is landed (`attach` to its record, or `add` a new one) on the main actor, always `keep: true`, with origin
// `.keepOffline` (the owner's "keep offline") or `.pulled` (the Mac's pull of saves made anywhere, `OfflineJob.origin`,
// CONTRACT-OFFLINE.md 13.8): the photos album never copies either (it is not a new save made here).
//
// Delegate callbacks come on the session's own queue. They go through `OfflineEventSink`, a plain `Sendable` class,
// and hop to the main actor with an explicit `Task { @MainActor … }`: nothing the system calls is inferred
// `@MainActor` (that crashed a build before).
//
// A client that cannot hand over a `URLRequest` (`PreviewClient`, test stubs) is fetched in the foreground with
// `client.download`; the same queue, states and landing apply.
//
// Phase 3 (apple 03-PHASE3): this is the one place the app lists "a download onto this device". Two more kinds of row sit
// beside the queue's own, so `rows`, `states` and the counts (and `JobStatus(download:)` over them) see every pull:
//
// - **a tracked transfer** (`transfer`): a copy the app runs itself and that is not a queue job (origin `.share`: the
//   library's share-sheet copy pass). Nothing is written to the ledger and nothing lands in Files or "kept"; the row exists
//   for the length of the transfer (and, if it failed, until `dismissFailedTransfers`).
// - **a pending original** (`PendingOriginals`, the share sheet's background downloads, key `s:<session>`): read from the
//   ledger the share extension also writes. Read-only here (the ledger's format is the extension's), apart from "stop" and
//   "try again", which go through `OriginalFetcher`. A pipeline's own original uses the same `s:<session>` key and wins.

@MainActor @Observable
public final class OfflineDownloads {
    /// The background session's identifier; `AppModel.handleBackgroundDownloads` routes it here.
    public static let sessionIdentifier = BackgroundSessionID.prefix + "offline"
    /// `OfflineJob.origin` of a pipeline's own original (the save the owner just made, not a "keep offline"): it lands with
    /// `AddOrigin.save`, so the photos album copies it like any save made here, and it is not marked "not new".
    static let saveOrigin = "save"
    /// The ledger's `session` for a foreground fetch (no system task to re-attach to).
    static let foregroundSession = "foreground"
    /// Network losses, 5xx answers and landings that did not work count against this; then `failed`.
    static let maxTries = 5
    /// `showInFilesURL` is shipped only if gate G-O proves `shareddocuments://` opens Files at the folder
    /// (decision 11a). One switch to flip if it does not.
    public static var showInFilesVerified = true

    /// Downloading, waiting and failed renditions, under every key each is known by (`OfflineKey`). Renditions that
    /// are not in the queue are absent: whether one is kept or cached is the store's word.
    public private(set) var states: [String: RenditionOffline] = [:]

    private struct Track {
        var aliases: [String]
        var state: RenditionOffline
        var expected: Int64?
        /// What the queue tab calls it (the post's title, else the file's name), read when the entry was tracked.
        var name: String = ""
        var queuedAt: Date = .distantPast
        var origin: OfflineDownloadRow.Origin = .keepOffline
    }
    private var tracks: [String: Track] = [:]

    /// Renditions downloading or waiting (not failed): the queue badge. Written only when it changes, so the badge is
    /// not redrawn on every progress event.
    public private(set) var unfinishedCount = 0

    /// A copy the app runs itself (`transfer`): how to stop it, and the keys the owner stopped (their failure is not one).
    @ObservationIgnored private var transferStops: [String: @MainActor () -> Void] = [:]
    @ObservationIgnored private var stoppedTransfers: Set<String> = []

    /// The share sheet's pending originals that are still going (not failed, not stored): what `recount` adds. Refreshed by
    /// `pendingChanged`, so a progress event does not read the ledger.
    @ObservationIgnored private var pendingLive = 0
    /// Bumped when the ledger changed (this process's write, or `reconcile`), so a view that read `rows` reads it again.
    private var pendingTick = 0

    private func recount() {
        let own = tracks.values.reduce(0) { count, t in
            if case .failed = t.state { return count }
            return count + 1
        }
        let n = own + pendingLive
        if n != unfinishedCount { unfinishedCount = n }
    }

    /// The ledger of the share sheet's originals moved (or may have, in the other process): read it again.
    func pendingChanged() {
        guard pending != nil else { return }
        pendingLive = pendingRows().filter { !$0.isFailed }.count
        pendingTick &+= 1
        recount()
    }

    /// What the queue is doing: renditions left (downloading or waiting), the bytes so far and the bytes in all
    /// (nil while any size is unknown). Settings' "downloading" row.
    public var summary: (left: Int, bytes: Int64, total: Int64?) {
        var left = 0
        var bytes: Int64 = 0
        var total: Int64? = 0
        for track in tracks.values {
            switch track.state {
            case .waiting:
                left += 1
                total = Self.plus(total, track.expected)
            case .downloading(let p):
                left += 1
                bytes += p.bytes
                total = Self.plus(total, p.total ?? track.expected)
            default:
                break
            }
        }
        for row in pendingRows() where !row.isFailed {
            left += 1
            if case .downloading(let p) = row.state { bytes += p.bytes }
            total = Self.plus(total, row.expectedBytes)
        }
        return (left, bytes, left == 0 ? nil : total)
    }

    @ObservationIgnored let store: OfflineStore
    @ObservationIgnored let queue: OfflineQueue
    @ObservationIgnored let transport: (any OfflineTransport)?
    @ObservationIgnored let clock: any PipelineClock
    @ObservationIgnored let client: @MainActor () -> any CobaltClient
    @ObservationIgnored let isPreview: Bool
    /// The share sheet's ledger (`Sync/originals.json`), when this process has one: the app's. Nil in the share extension, in
    /// previews and in tests that do not give one.
    @ObservationIgnored let pending: PendingOriginals?
    @ObservationIgnored private var pendingObserver: UUID?
    /// The photos album and the Mac folder must not copy what lands here: their keys are marked "already there"
    /// before the file lands (set by `AppModel`).
    @ObservationIgnored var markNotNew: (@MainActor ([String]) async -> Void)?
    /// Something landed (the photos sync runs).
    @ObservationIgnored var landed: (@MainActor () async -> Void)?
    /// A download ended `gone` (every place that might have the file said so): the pull writes its ledger entry `skipped`
    /// (CONTRACT-OFFLINE.md 13.8). Only called for that failure.
    @ObservationIgnored var endedGone: (@MainActor (OfflineJob) -> Void)?

    @ObservationIgnored private var sink: OfflineEventSink?
    @ObservationIgnored private var session: (any OfflineSession)?
    @ObservationIgnored private var attached = false
    @ObservationIgnored private var foreground: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var landing: Set<String> = []
    /// Keys cancelled while `land(_:)` was suspended on `markNotNew` or `store.add`/`attach`.
    @ObservationIgnored private var cancelledLanding: Set<String> = []

    init(
        store: OfflineStore, queue: OfflineQueue, transport: (any OfflineTransport)?, clock: any PipelineClock,
        client: @escaping @MainActor () -> any CobaltClient, isPreview: Bool = false, pendingOriginals: PendingOriginals? = nil
    ) {
        self.store = store
        self.queue = queue
        self.transport = transport
        self.clock = clock
        self.client = client
        self.isPreview = isPreview
        // The app builds this with the real background transport and no ledger of its own: it reads the app group's, the one
        // its `OriginalFetcher` writes. A fake transport (tests, previews) never reads the real file.
        self.pending = pendingOriginals ?? (!isPreview && transport is URLSessionOfflineTransport ? PendingOriginals.shared() : nil)
        self.sink = Self.makeSink(self, queue: queue, inboxRoot: store.root, clock: clock)
        loadStates()
        if let pending = self.pending {
            pendingObserver = pending.observe { [weak self] in Task { @MainActor in self?.pendingChanged() } }
            pendingChanged()
        }
    }

    isolated deinit {
        if let pendingObserver { pending?.stopObserving(pendingObserver) }
    }

    /// Built outside the main actor on purpose: the closure it carries is called by the system's delegate queue.
    nonisolated private static func makeSink(
        _ engine: OfflineDownloads, queue: OfflineQueue, inboxRoot: URL, clock: any PipelineClock
    ) -> OfflineEventSink {
        OfflineEventSink(queue: queue, inboxRoot: inboxRoot, now: { clock.now() }) { @Sendable [weak engine] event in
            Task { @MainActor in engine?.handle(event) }
        }
    }

    // MARK: - States

    private func loadStates() {
        for entry in queue.all() {
            switch entry.state {
            case .failed(let f): track(entry, .failed(f))
            default: track(entry, .waiting)
            }
        }
    }

    private func track(_ entry: OfflineEntry, _ state: RenditionOffline) {
        let aliases = Array(Set(entry.job.aliases + [entry.key]))
        var t = tracks[entry.key] ?? Track(
            aliases: aliases, state: state, expected: entry.job.expectedBytes, name: Self.name(of: entry.job, store: store),
            queuedAt: entry.queuedAt, origin: Self.origin(of: entry.job))
        t.state = state
        if case .downloading(let p) = state, let total = p.total { t.expected = total }
        // write only what changed: every library card and the queue observe these
        let old = tracks[entry.key]
        if old == nil || old?.state != t.state || old?.expected != t.expected { tracks[entry.key] = t }
        for alias in t.aliases where states[alias] != state { states[alias] = state }
        recount()
    }

    private func forget(_ key: String) {
        guard let t = tracks.removeValue(forKey: key) else { return }
        for alias in t.aliases { states[alias] = nil }
        recount()
    }

    /// The queue's entries a rendition's keys name.
    func entries(forKeys keys: [String]) -> [OfflineEntry] {
        let wanted = Set(keys)
        return queue.all().filter { wanted.contains($0.key) || !wanted.isDisjoint(with: $0.job.aliases) }
    }

    // MARK: - The queue tab

    /// Every download the engine is carrying or has given up on, one row per rendition (not per alias), oldest first.
    /// The queue tab's "downloads" section (and its failed ones).
    public var rows: [OfflineDownloadRow] {
        _ = pendingTick                                   // the ledger is not observable: a change in it bumps this
        let own = tracks.map { key, t in
            OfflineDownloadRow(
                id: key, name: t.name, state: t.state, expectedBytes: t.expected, queuedAt: t.queuedAt, origin: t.origin)
        }
        return (own + pendingRows()).sorted { ($0.queuedAt, $0.id) < ($1.queuedAt, $1.id) }
    }

    /// "stop downloading" for one row (a failed row is taken off the list the same way).
    public func stop(key: String) {
        if let stop = transferStops[key] {                        // a tracked transfer: cancel the copy
            stoppedTransfers.insert(key)
            stop()
            return
        }
        if tracks[key]?.origin == .share {                        // a failed tracked transfer: off the list
            forget(key)
            return
        }
        if tracks[key] == nil, let session = Self.session(ofKey: key), pending?.entry(session) != nil {
            pending?.cancel(session: session)
            return
        }
        cancel(keys: [key])
    }

    /// "try again" for a failed row: the same job, queued again (what "keep offline" does for a failed rendition). A pending
    /// original that gave up is started again by its fetcher; a tracked transfer has no job to queue (its caller retries).
    public func retry(key: String) {
        if tracks[key] == nil, let session = Self.session(ofKey: key), pending?.entry(session) != nil {
            pending?.retry(session: session)
            return
        }
        guard let entry = queue.entry(key), case .failed = entry.state else { return }
        enqueue([entry.job])
    }

    private static func origin(of job: OfflineJob) -> OfflineDownloadRow.Origin {
        switch job.origin {
        case OfflineJob.pulledOrigin: return .pulled
        case Self.saveOrigin: return .save
        default: return .keepOffline
        }
    }

    /// `s:<session>` is the session's key (a pipeline's own original, a pending original).
    static func session(ofKey key: String) -> String? {
        key.hasPrefix("s:") && key.count > 2 ? String(key.dropFirst(2)) : nil
    }

    // MARK: - Pending originals (the share sheet's ledger)

    /// The ledger's live and given-up entries as rows, one per session (`s:<id>`). An entry that is stored is done and is not a
    /// row; a key the queue already tracks (the pipeline's own original of that session) is not listed twice.
    func pendingRows() -> [OfflineDownloadRow] {
        guard let pending else { return [] }
        return pending.all().compactMap { entry in
            let key = "s:\(entry.id)"
            guard tracks[key] == nil, let state = Self.rowState(of: entry) else { return nil }
            let name = entry.media?.name.isEmpty == false ? entry.media?.name : entry.link?.host
            return OfflineDownloadRow(
                id: key, name: name ?? "", state: state, expectedBytes: entry.media?.bytes, queuedAt: entry.createdAt,
                origin: .pendingOriginal)
        }
    }

    /// A ledger entry as a download state. The ledger keeps no byte count of a running task (the system does), so a running
    /// original is `downloading` with its size, when known, and no progress: indeterminate. Nil: nothing to show (stored).
    static func rowState(of entry: PendingOriginal) -> RenditionOffline? {
        let total = entry.media?.bytes
        switch entry.state {
        case .stored:
            return nil
        case .queued:
            return .waiting
        case .downloading:
            return .downloading(TransferProgress(bytes: 0, total: total))
        case .arrived:
            return .downloading(TransferProgress(bytes: total ?? 0, total: total))
        case .failed(let code, _):
            return entry.isLive ? .waiting : .failed(Self.failure(ofLedgerCode: code))
        case .gone:
            return .failed(.gone)
        }
    }

    /// The code the ledger keeps (an HTTP status, a URL-loading code, or a POSIX one) as a failure.
    static func failure(ofLedgerCode code: Int) -> OfflineFailure {
        if code == 401 || code == 403 { return .auth }
        if code == Int(ENOSPC) { return .full }
        if OfflineSources.isNetworkLoss(code) { return .unreachable }
        return .other(code)
    }

    // MARK: - Tracked transfers (a copy the app runs itself)

    /// Runs `operation` (a download the caller owns, for example the library's copy for the share sheet) as a row of this
    /// engine: listed in `rows` and `states` under `key` while it runs, with the bytes `operation` reports, and gone when it
    /// ends. Origin `.share`: it never touches the queue's ledger, Files or "kept"; what the caller downloaded stays the
    /// caller's. A failure leaves the row as `failed` (so the activity list says so) until `dismissFailedTransfers()` or a
    /// new `transfer` with the same key; "stop" on the row cancels `operation`'s task, which then throws.
    @discardableResult
    public func transfer<T: Sendable>(
        key: String, name: String, expectedBytes: Int64? = nil,
        operation: @escaping @MainActor (_ progress: @escaping @Sendable (TransferProgress) -> Void) async throws -> T
    ) async throws -> T {
        stoppedTransfers.remove(key)
        let first = TransferProgress(bytes: 0, total: expectedBytes)
        tracks[key] = Track(
            aliases: [key], state: .downloading(first), expected: expectedBytes, name: name, queuedAt: clock.now(), origin: .share)
        states[key] = .downloading(first)
        recount()
        let relay = MainActorRelay<TransferProgress> { [weak self] p in self?.transferProgressed(key, p) }
        let task = Task { @MainActor in try await operation { relay.push($0) } }
        transferStops[key] = { task.cancel() }
        do {
            let value = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
            transferStops[key] = nil
            forget(key)
            return value
        } catch {
            transferStops[key] = nil
            let stopped = stoppedTransfers.remove(key) != nil
            if stopped || Self.isCancellation(error) {
                forget(key)                                       // the owner stopped it: nothing failed
            } else if tracks[key] != nil {
                let failure = Self.failure(of: error)
                tracks[key]?.state = .failed(failure)
                states[key] = .failed(failure)
                recount()
                Telemetry.log(.warn, .sync, "transfer failed", data: ["reason": .string("\(failure)")])
            }
            throw error
        }
    }

    /// The key the library's share copy of post `id` is tracked under (`transfer`).
    public static func shareKey(_ id: String) -> String { "share:\(id)" }

    private func transferProgressed(_ key: String, _ p: TransferProgress) {
        guard transferStops[key] != nil, var t = tracks[key] else { return }
        if let total = p.total { t.expected = total }
        t.state = .downloading(p)
        tracks[key] = t
        states[key] = t.state
    }

    /// The tracked transfers that failed leave the list (the caller's pass is over, or the owner dismissed them).
    public func dismissFailedTransfers() {
        for (key, t) in tracks where t.origin == .share && transferStops[key] == nil { forget(key) }
    }

    private nonisolated static func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if let e = error as? CobaltError { return e == .cancelled || e == .network(.cancelled) }
        return (error as? URLError)?.code == .cancelled
    }

    /// Why a copy that threw did not finish, as the failure a row shows.
    static func failure(of error: Error) -> OfflineFailure {
        if OfflineSources.isDiskFull(error) { return .full }
        if OfflineSources.isGone(error) { return .gone }
        switch error {
        case CobaltError.noAPIKey: return .auth
        case CobaltError.api(let code, let status):
            return status == 401 || status == 403 || code.hasPrefix("error.api.auth.") ? .auth : .other(status)
        case CobaltError.invalidResponse(let status):
            return status == 401 || status == 403 ? .auth : .other(status)
        case CobaltError.network, is URLError: return .unreachable
        case let f as PipelineFailure:
            switch f {
            case .unreachable: return .unreachable
            case .keyInvalid, .keyMissing: return .auth
            case .expired: return .gone
            default: return .other(0)
            }
        default: return .other(0)
        }
    }

    private static func name(of job: OfflineJob, store: OfflineStore) -> String {
        switch job.target {
        case .new(let n):
            if let title = n.title, !title.isEmpty { return title }
            return n.media.name.isEmpty ? job.fileName : n.media.name
        case .existing(let id):
            if let video = store.videos.first(where: { $0.id == id }) {
                if let title = video.title, !title.isEmpty { return title }
                return video.name
            }
            return job.fileName
        }
    }

    // MARK: - Asking

    /// "keep offline": queues the jobs and starts them. A rendition already going is left alone; a failed one is
    /// revived (the retry is the same action).
    func enqueue(_ jobs: [OfflineJob]) {
        let now = clock.now()
        for job in jobs {
            let (entry, isNew) = queue.enqueue(job, now: now)
            guard isNew else { continue }
            cancelledLanding.remove(entry.key)
            queue.clearResume(key: entry.key)
            foreground[entry.key]?.cancel()
            foreground[entry.key] = nil
            track(entry, .waiting)
            Telemetry.log(.info, .sync, "offline queued", data: [
                "kind": .string(Self.kind(of: job)), "sources": .int(job.sources.count), "bytes": .bytes(job.expectedBytes ?? 0)])
            start(entry.key)
        }
    }

    /// "stop downloading": the task is cancelled, its resume data deleted, the entry dropped. A post-only media
    /// whose download was cancelled has no local record (nothing was added).
    func cancel(keys: [String]) {
        for key in keys where landing.contains(key) { cancelledLanding.insert(key) }
        for entry in entries(forKeys: keys) {
            if landing.contains(entry.key) { cancelledLanding.insert(entry.key) }
            // the entry goes first: the cancel's own failure event then finds nothing and is ignored
            queue.remove(entry.key)
            forget(entry.key)
            foreground[entry.key]?.cancel()
            foreground[entry.key] = nil
            switch entry.state {
            case .downloading(let sessionID, let task, _) where sessionID != Self.foregroundSession:
                openSession()?.cancel(task: task)
            case .arrived(let file):
                try? FileManager.default.removeItem(at: file)
            default:
                break
            }
            Telemetry.log(.info, .sync, "offline cancelled")
        }
    }

    /// Cancels every queued, downloading, or mid-landing entry matching any of the given keys, record IDs, media IDs,
    /// session IDs, library file IDs, or remote URLs, plus any matching share-sheet `PendingOriginals` entries.
    func cancelMatching(
        keys: [String] = [], recordIDs: Set<String> = [], mediaIDs: Set<String> = [],
        sessionIDs: Set<String> = [], libraryIDs: Set<String> = [], remoteURLs: Set<URL> = []
    ) {
        var wantedKeys = Set(keys)
        for id in libraryIDs { wantedKeys.insert("f:\(id)") }
        for id in recordIDs { wantedKeys.insert("l:\(id)") }
        for id in sessionIDs { wantedKeys.insert("s:\(id)") }

        var matchedKeys = Array(wantedKeys)
        for entry in queue.all() {
            if wantedKeys.contains(entry.key) || !wantedKeys.isDisjoint(with: entry.job.aliases) {
                matchedKeys.append(entry.key)
                continue
            }
            let hitTarget: Bool = switch entry.job.target {
            case .existing(let id):
                recordIDs.contains(id) || store.videos.first(where: { $0.id == id }).map { v in
                    mediaIDs.contains(v.mediaID)
                        || v.sessionID.map { sessionIDs.contains($0) } == true
                        || v.libraryID.map { libraryIDs.contains($0) } == true
                        || v.remoteURL.map { remoteURLs.contains($0) } == true
                } == true
            case .new(let n):
                n.mediaID.map { mediaIDs.contains($0) } == true
                    || n.sessionID.map { sessionIDs.contains($0) } == true
                    || n.libraryID.map { libraryIDs.contains($0) } == true
                    || n.remoteURL.map { remoteURLs.contains($0) } == true
                    || n.publicURL.map { remoteURLs.contains($0) } == true
            }
            if hitTarget {
                matchedKeys.append(entry.key)
                continue
            }
            let hitSource = entry.job.sources.contains { src in
                switch src {
                case .studioSource(let sid): return sessionIDs.contains(sid)
                case .libraryItem(let fid): return libraryIDs.contains(fid)
                case .open(let url): return remoteURLs.contains(url)
                }
            }
            if hitSource { matchedKeys.append(entry.key) }
        }
        if !matchedKeys.isEmpty { cancel(keys: matchedKeys) }
        for sid in sessionIDs where !sid.isEmpty { pending?.cancel(session: sid) }
    }

    /// "stop all".
    func cancelAll() {
        cancel(keys: queue.all().filter(\.isLive).map(\.key))
    }

    // MARK: - Starting

    private func openSession() -> (any OfflineSession)? {
        if let session { return session }
        guard let transport, let sink else { return nil }
        let made = transport.session(identifier: Self.sessionIdentifier, events: sink)
        session = made
        return made
    }

    private func start(_ key: String) {
        guard let entry = queue.entry(key), case .queued = entry.state else { return }
        guard entry.sourceIndex < entry.job.sources.count else {
            fail(key, .gone)
            return
        }
        let source = entry.job.sources[entry.sourceIndex]
        guard !isPreview, let requests = client() as? any RemoteFileRequests, let session = openSession() else {
            runForeground(key)
            return
        }
        let request: URLRequest
        do {
            request = try requests.urlRequest(for: source.remoteFile)
        } catch {
            fail(key, .auth)                                    // `.noAPIKey`: nothing to ask the server with
            return
        }
        let now = clock.now()
        let task: Int
        if let resume = queue.resumeData(key: key) {
            task = session.resume(resume, label: key)
            queue.clearResume(key: key)
            Telemetry.log(.info, .sync, "offline resumed", data: ["bytes": .bytes(Int64(resume.count))])
        } else {
            task = session.start(request, label: key)
        }
        queue.update(key, now: now) { $0.state = .downloading(session: Self.sessionIdentifier, task: task, since: now) }
    }

    // MARK: - Foreground fetch (no background request available)

    private func runForeground(_ key: String) {
        guard foreground[key] == nil, let entry = queue.entry(key) else { return }
        let now = clock.now()
        queue.update(key, now: now) { $0.state = .downloading(session: Self.foregroundSession, task: 0, since: now) }
        let job = entry.job
        let sources = Array(job.sources[min(entry.sourceIndex, job.sources.count)...].map(\.remoteFile))
        let client = client()
        let dest = store.inboxURL(for: job.fileName)
        let relay = MainActorRelay<TransferProgress> { [weak self] p in self?.progressed(key, p) }
        foreground[key] = Task { @MainActor [weak self] in
            do {
                let file = try await Self.fetch(sources, client: client, to: dest) { relay.push($0) }
                guard let self, !Task.isCancelled, self.queue.entry(key) != nil else {
                    try? FileManager.default.removeItem(at: file)
                    return
                }
                self.queue.update(key, now: self.clock.now()) { $0.state = .arrived(file: file) }
                self.foreground[key] = nil
                await self.land(key)
            } catch {
                guard let self, !(error is CancellationError) else { return }
                self.foreground[key] = nil
                self.foregroundFailed(key, error)
            }
        }
    }

    /// The first place that has it: the sources in order, moving on when one says "not here". Throws the last
    /// error when none has it.
    nonisolated static func fetch(
        _ sources: [RemoteFile], client: any CobaltClient, to destination: URL,
        progress: @escaping @Sendable (TransferProgress) -> Void
    ) async throws -> URL {
        var last: Error = CobaltError.invalidResponse(httpStatus: 404)
        for source in sources {
            try Task.checkCancellation()
            do {
                return try await client.download(source, to: destination, progress: progress)
            } catch {
                if Self.isCancellation(error) {
                    try? FileManager.default.removeItem(at: destination)
                }
                last = error
                guard OfflineSources.isGone(error) else { throw error }
            }
        }
        throw last
    }

    private func foregroundFailed(_ key: String, _ error: Error) {
        guard queue.entry(key) != nil else { return }
        if OfflineSources.isDiskFull(error) { fail(key, .full); return }
        switch error {
        case CobaltError.noAPIKey:
            fail(key, .auth)
        case CobaltError.api(let code, let status):
            if status == 401 || status == 403 || code.hasPrefix("error.api.auth.") { fail(key, .auth) }
            else if OfflineSources.isGone(error) { fail(key, .gone) }
            else { transient(key, .other(status)) }
        case CobaltError.invalidResponse(let status):
            if status == 401 || status == 403 { fail(key, .auth) }
            else if OfflineSources.isGone(error) { fail(key, .gone) }
            else { transient(key, .other(status)) }
        case CobaltError.network(let code):
            if code == .cancelled { return }
            transient(key, .unreachable)
        case CobaltError.cancelled:
            return
        case let e as URLError:
            if e.code == .cancelled { return }
            transient(key, .unreachable)
        default:
            transient(key, .other(0))
        }
    }

    private func progressed(_ key: String, _ p: TransferProgress) {
        guard queue.entry(key) != nil else { return }
        if let entry = queue.entry(key) { track(entry, .downloading(p)) }
    }

    // MARK: - Events from the session (main actor)

    func handle(_ event: OfflineEvent) {
        switch event {
        case .progress(let key, let task, let p):
            guard let entry = queue.entry(key), case .downloading(_, let current, _) = entry.state, current == task else { return }
            track(entry, .downloading(p))
        case .arrived(let key):
            Task { await land(key) }
        case .httpFailed(let key, let task, let status):
            guard let entry = queue.entry(key), OfflineEventSink.isCurrent(entry, task: task) else { return }
            httpFailed(entry, status: status)
        case .failed(let key, let task, let domain, let code, let hadResume):
            guard let entry = queue.entry(key), OfflineEventSink.isCurrent(entry, task: task) else { return }
            taskFailed(entry, domain: domain, code: code, hadResume: hadResume)
        }
    }

    private func httpFailed(_ entry: OfflineEntry, status: Int) {
        let key = entry.key
        switch status {
        case 401, 403:
            fail(key, .auth)
        case 404, 409, 410:
            nextSource(key)
        case 412, 416:
            // the file changed under a resume: start that source over
            queue.clearResume(key: key)
            transient(key, .other(status))
        default:
            transient(key, .other(status))
        }
    }

    private func taskFailed(_ entry: OfflineEntry, domain: String, code: Int, hadResume: Bool) {
        let key = entry.key
        if OfflineSources.isDiskFull(domain: domain, code: code) { fail(key, .full); return }
        if code == NSURLErrorCancelled, domain == NSURLErrorDomain {
            // Our own cancel dropped the entry first, so an entry that is still here was cancelled by the system
            // (the owner swiped the app away): with resume data it restarts from it, without it starts over.
            transient(key, .unreachable)
            return
        }
        transient(key, domain == NSURLErrorDomain && OfflineSources.isNetworkLoss(code) ? .unreachable : .other(code))
    }

    /// 404 / 409 / 410: the next place; none left means gone.
    private func nextSource(_ key: String) {
        queue.clearResume(key: key)
        guard let updated = queue.update(key, now: clock.now(), { e in
            e.sourceIndex += 1
            e.tries = 0
            e.state = .queued
        }) else { return }
        guard updated.sourceIndex < updated.job.sources.count else {
            fail(key, .gone)
            return
        }
        track(updated, .waiting)
        start(key)
    }

    /// A try that did not work and may next time: counted, retried on the next foreground (`reconcile`), and after
    /// `maxTries` it is `failed`.
    private func transient(_ key: String, _ failure: OfflineFailure) {
        guard let updated = queue.update(key, now: clock.now(), { e in
            e.tries += 1
            e.state = e.tries >= Self.maxTries ? .failed(failure) : .queued
        }) else { return }
        if case .failed = updated.state {
            queue.clearResume(key: key)
            track(updated, .failed(failure))
            Telemetry.log(.warn, .sync, "offline failed", data: ["reason": .string("\(failure)"), "tries": .int(updated.tries)])
        } else {
            track(updated, .waiting)
        }
    }

    private func fail(_ key: String, _ failure: OfflineFailure) {
        queue.clearResume(key: key)
        guard let updated = queue.update(key, now: clock.now(), { $0.state = .failed(failure) }) else { return }
        foreground[key] = nil
        track(updated, .failed(failure))
        Telemetry.log(.warn, .sync, "offline failed", data: ["reason": .string("\(failure)")])
        if failure == .gone { endedGone?(updated.job) }
    }

    // MARK: - Landing

    /// The file is in the inbox: into the store, kept, in the visible folder when there is one.
    func land(_ key: String) async {
        guard !landing.contains(key), let entry = queue.entry(key), case .arrived(let file) = entry.state else { return }
        landing.insert(key)
        defer {
            landing.remove(key)
            cancelledLanding.remove(key)
        }
        guard FileManager.default.fileExists(atPath: file.path) else {
            // the inbox was swept: fetch it again
            queue.update(key, now: clock.now()) { $0.state = .queued }
            track(queue.entry(key) ?? entry, .waiting)
            start(key)
            return
        }
        let isOwnSave = entry.job.origin == Self.saveOrigin
        // before the file lands: nothing racing the album's pass sees a "new save" (a save made here is one)
        if !isOwnSave { await markNotNew?(entry.job.notNewKeys(store: store)) }
        guard !cancelledLanding.contains(key), queue.entry(key) != nil else {
            try? FileManager.default.removeItem(at: file)
            forget(key)
            return
        }
        let origin: AddOrigin = entry.job.isPulled ? .pulled : (isOwnSave ? .save : .keepOffline)
        var landedID: String?
        var landedMediaID: String?
        do {
            switch entry.job.target {
            case .existing(let id):
                let video = try await store.attach(file: file, to: id, move: true, keep: true, origin: origin)
                landedID = video.id
                landedMediaID = video.mediaID
            case .new(let n):
                // a made file the pull brings replaces this device's older one of the same kind first (R8, 13.7), so the
                // new file takes the free name
                if entry.job.isPulled { await replaceOlderMade(n) }
                guard !cancelledLanding.contains(key), queue.entry(key) != nil else {
                    try? FileManager.default.removeItem(at: file)
                    forget(key)
                    return
                }
                let video = try await store.add(
                    file: file, kind: n.kind, media: n.media, sessionID: n.sessionID, link: n.link, remoteURL: n.remoteURL,
                    move: true, publicURL: n.publicURL, mediaID: n.mediaID, clip: nil, keep: true, createdAt: n.createdAt,
                    origin: origin, role: n.role, itemIndex: n.itemIndex, madeFrom: n.madeFrom, madeSpec: n.madeSpec,
                    libraryID: n.libraryID, postItems: n.postItems)
                landedID = video.id
                landedMediaID = video.mediaID
                if let title = n.title, !cancelledLanding.contains(key), queue.entry(key) != nil {
                    await store.setTitle(title, media: video.mediaID)
                }
            }
        } catch OfflineStoreError.notFound {
            // the record was removed while it downloaded
            try? FileManager.default.removeItem(at: file)
            queue.remove(key)
            forget(key)
            return
        } catch {
            if cancelledLanding.contains(key) || queue.entry(key) == nil {
                try? FileManager.default.removeItem(at: file)
                forget(key)
                return
            }
            if OfflineSources.isDiskFull(error) {
                try? FileManager.default.removeItem(at: file)
                fail(key, .full)
            } else if let updated = queue.update(key, now: clock.now(), { $0.tries += 1 }) {
                // stays `arrived`: the next foreground tries again
                if updated.tries >= Self.maxTries {
                    try? FileManager.default.removeItem(at: file)
                    fail(key, .other((error as NSError).code))
                }
            }
            return
        }
        if cancelledLanding.contains(key) || queue.entry(key) == nil {
            if let landedID {
                await store.removeDeleted(ids: [landedID], mediaIDs: landedMediaID.map { [$0] } ?? [])
            }
            try? FileManager.default.removeItem(at: file)
            forget(key)
            return
        }
        queue.remove(key)
        forget(key)
        Telemetry.log(.info, .sync, "offline landed", data: ["kind": .string(Self.kind(of: entry.job))])
        await landed?()
    }

    /// R8 for a pulled made file (a slideshow, a gallery image, a crop): this device's records of the same kind, in the same
    /// session or media, that are another library row go first (`OfflineStore.replaceMade`: an untouched file to the Trash on
    /// the Mac, a renamed one left as the owner's). The new row's own record, if there is one, stays.
    ///
    /// Not for a crop: the server replaces exports only (`app-routes.ts`, the made route), so crops accumulate, one per photo
    /// and several per post. A crop landing here is never "the newer one" of another crop.
    private func replaceOlderMade(_ n: OfflineJob.NewRecord) async {
        guard n.role != nil, n.role != .item,
              let kind = MadeKind(role: n.role, spec: n.madeSpec.flatMap { MadeSpec(data: $0) }), kind != .crop else { return }
        let stale = store.videos.filter { old in
            old.madeKind == kind && old.libraryID != n.libraryID
                && ((n.sessionID != nil && old.sessionID == n.sessionID) || (n.mediaID != nil && old.mediaID == n.mediaID))
        }
        for old in stale { await store.replaceMade(old.id) }
    }

    // MARK: - Foreground and wakes

    /// The app is in front (after the store's scan): land what arrived, restart what waits, re-attach to what the
    /// system still holds, and restart what it lost.
    func reconcile() async {
        guard !isPreview else { return }
        pendingChanged()                           // the share extension may have written the ledger since
        let now = clock.now()
        queue.prune(now: now)
        var attaching: [OfflineEntry] = []
        for entry in queue.all() {
            // already on the device and kept (a landing finished in another process): nothing to fetch
            if case .existing(let id) = entry.job.target, store.videos.first(where: { $0.id == id })?.isOffline == true {
                queue.remove(entry.key)
                forget(entry.key)
                continue
            }
            switch entry.state {
            case .arrived: await land(entry.key)
            case .queued: start(entry.key)
            case .failed(let f): track(entry, .failed(f))
            case .downloading(let sessionID, _, _):
                if sessionID == Self.foregroundSession {
                    if foreground[entry.key] == nil {                  // the process that fetched it is gone
                        queue.update(entry.key, now: now) { $0.state = .queued }
                        start(entry.key)
                    }
                } else {
                    attaching.append(entry)
                }
            }
        }
        guard !attaching.isEmpty, let session = openSession() else { return }
        // Events queued while the app was not running arrive once the session is attached (the first time in
        // this process): a task that finished meanwhile must not look lost.
        if !attached {
            attached = true
            await session.waitForEvents(timeout: 1)
        }
        let live = await session.liveTasks()
        for entry in attaching {
            guard let fresh = queue.entry(entry.key) else { continue }
            switch fresh.state {
            case .arrived:
                await land(fresh.key)
            case .downloading(_, let task, _):
                if live[task] == nil {
                    queue.update(fresh.key, now: now) { $0.state = .queued }
                    start(fresh.key)
                } else if tracks[fresh.key]?.state == nil {
                    track(fresh, .waiting)
                }
            default:
                break
            }
        }
    }

    /// The system woke the app for the offline session's finished tasks.
    func handleWake(identifier: String) async {
        guard identifier == Self.sessionIdentifier, let session = openSession() else { return }
        attached = true
        await session.waitForEvents(timeout: 25)
        await store.scanVisibleRoot()
        for entry in queue.all() { if case .arrived = entry.state { await land(entry.key) } }
        pendingChanged()
        await landed?()
    }

    // MARK: - Previews

    /// What `AppModel.preview(.offline)` shows without any transfer: entries in the queue (so "stop downloading" and
    /// the retry work on them) with a fixed state, and no task. `reconcile()` leaves a preview alone.
    func seedPreview(_ seeds: [(job: OfflineJob, state: RenditionOffline)]) {
        let now = clock.now()
        for seed in seeds {
            queue.enqueue(seed.job, now: now)
            queue.update(seed.job.key, now: now) { entry in
                switch seed.state {
                case .failed(let f): entry.state = .failed(f)
                case .downloading: entry.state = .downloading(session: Self.foregroundSession, task: 0, since: now)
                default: break
                }
            }
            if let entry = queue.entry(seed.job.key) { track(entry, seed.state) }
        }
    }

    private static func plus(_ a: Int64?, _ b: Int64?) -> Int64? {
        guard let a, let b else { return nil }
        return a + b
    }

    private static func kind(of job: OfflineJob) -> String {
        switch job.target {
        case .existing: return "existing"
        case .new(let n): return n.kind.rawValue
        }
    }
}

/// One "keep offline" download as the queue tab shows it (`OfflineDownloads.rows`).
public struct OfflineDownloadRow: Sendable, Equatable, Identifiable {
    /// The queue's key (`OfflineKey`): pass it to `stop(key:)` / `retry(key:)`.
    public var id: String
    public var name: String
    /// `.downloading`, `.waiting` or `.failed` (a row is never another state).
    public var state: RenditionOffline
    public var expectedBytes: Int64?
    public var queuedAt: Date
    /// Who asked for it (the activity list words some of these differently, and "try again" means something else on each).
    public var origin: Origin

    public enum Origin: Sendable, Equatable {
        /// The owner's "keep offline".
        case keepOffline
        /// The Mac's pull of saves made anywhere (`SavePull`).
        case pulled
        /// A pipeline's own original (the save the owner just made, kept on this device).
        case save
        /// The library's copy for the share sheet (`OfflineDownloads.transfer`): lands nowhere, the share sheet takes the file.
        case share
        /// An original the share sheet handed to a background download (`PendingOriginals`).
        case pendingOriginal
    }

    public init(
        id: String, name: String, state: RenditionOffline, expectedBytes: Int64? = nil, queuedAt: Date, origin: Origin = .keepOffline
    ) {
        self.id = id; self.name = name; self.state = state; self.expectedBytes = expectedBytes; self.queuedAt = queuedAt
        self.origin = origin
    }

    public var isFailed: Bool {
        if case .failed = state { return true }
        return false
    }
}
