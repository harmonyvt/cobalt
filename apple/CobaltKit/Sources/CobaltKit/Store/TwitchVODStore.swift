import Foundation
import Observation

// `@MainActor @Observable` store for Twitch VOD discovery, Continue Watching progress,
// synchronized VOD chat snapshots, and VOD clip extraction state.
//
// Strictly complies with `apple/ARCHITECTURE.md` rules 1 & 2: zero disk/JSON/network/decode
// code on `@MainActor` — every operation delegates to off-main actors (`TwitchVODResolver`,
// `TwitchVODProgressStore`, `TwitchVODChatEngine`, `TwitchVODClipExtractor`) and assigns
// equality-gated snapshots only when values change.

@MainActor @Observable
public final class TwitchVODStore {
    public enum ClipExtractionState: Sendable, Equatable {
        case idle
        case extracting(progress: Double, stage: String)
        case failed(String)
    }

    public struct ChannelVideosState: Sendable, Equatable {
        public var items: [TwitchVODInfo] = []
        public var isLoading: Bool = false
        public var loadedAt: Date? = nil
    }

    /// Continue Watching shelf sorted newest-watched first (persisted locally off-main).
    public private(set) var continueWatching: [TwitchVODProgressRecord] = []
    public private(set) var progressBooted = false

    /// Active VOD session metadata & resolved playback bundle.
    public private(set) var activeVODID: String?
    public private(set) var channelHint: String?
    public private(set) var pendingStartSeconds: Double?
    public private(set) var resolvedVOD: TwitchResolvedVOD?
    public private(set) var isLoadingVOD = false
    public private(set) var loadError: String?

    /// Equality-gated synchronized VOD chat replay snapshot + progressive hype rail.
    public private(set) var chat: TwitchVODChatSnapshot = TwitchVODChatSnapshot()

    /// Live clip extraction status when cutting a VOD slice into `TwitchClipDraftStore`.
    public private(set) var clipExtraction: ClipExtractionState = .idle

    /// Cached channel VOD lists keyed by `"<login>|<type>"`.
    public private(set) var channelVideos: [String: ChannelVideosState] = [:]

    @ObservationIgnored private let progressStore: TwitchVODProgressStore
    @ObservationIgnored private let resolver: TwitchVODResolver
    @ObservationIgnored private let extractor: TwitchVODClipExtractor
    @ObservationIgnored private let offlineEmotes: OfflineEmoteSetEngine?
    @ObservationIgnored private var chatEngine: TwitchVODChatEngine?
    @ObservationIgnored private var chatListenTask: Task<Void, Never>?
    @ObservationIgnored private var resolveTask: Task<Void, Never>?
    @ObservationIgnored private var extractTask: Task<TwitchClipSaveResult, Error>?
    @ObservationIgnored private var extractionID: UUID?
    @ObservationIgnored private var generation: UInt64 = 0
    @ObservationIgnored private var chatVersion: UInt64 = 0
    @ObservationIgnored private var lastRecordedProgress: (vodID: String, second: Int)?

    public init(
        progressStore: TwitchVODProgressStore? = nil,
        resolver: TwitchVODResolver = TwitchVODResolver(),
        extractor: TwitchVODClipExtractor = TwitchVODClipExtractor(),
        offlineEmotes: OfflineEmoteSetEngine? = nil,
        isPreview: Bool = false
    ) {
        self.progressStore = progressStore
            ?? ((isPreview || RunningTests.now) ? .ephemeral() : .shared())
        self.resolver = resolver
        self.extractor = extractor
        self.offlineEmotes = offlineEmotes ?? ((isPreview || RunningTests.now) ? nil : .shared)
    }

    // MARK: - Continue Watching

    public func bootProgress() async {
        guard !progressBooted else { return }
        progressBooted = true
        let loaded = await progressStore.load()
        if loaded != continueWatching {
            continueWatching = loaded
        }
    }

    public func savedPosition(for vodID: String) -> Double? {
        continueWatching.first(where: { $0.id == vodID })?.positionSeconds
    }

    public func recordProgress(for info: TwitchVODInfo, positionSeconds: Double, force: Bool = false) {
        let wholeSec = Int(max(0, positionSeconds).rounded(.down))
        if !force, let last = lastRecordedProgress, last.vodID == info.id, abs(last.second - wholeSec) < 5 {
            return
        }
        lastRecordedProgress = (info.id, wholeSec)
        let store = progressStore
        Task { [weak self] in
            let updated = await store.record(info: info, position: positionSeconds)
            guard let self else { return }
            if updated != self.continueWatching {
                self.continueWatching = updated
            }
        }
    }

    public func removeProgress(vodID: String) {
        let store = progressStore
        Task { [weak self] in
            let updated = await store.remove(vodID: vodID)
            guard let self else { return }
            if updated != self.continueWatching {
                self.continueWatching = updated
            }
        }
    }

    // MARK: - Open & Resolve VOD

    /// Stages a VOD address (honoring `?t=` start seconds and optional channel hint) before opening `.twitchVOD(id)`.
    public func prepareOpen(_ address: TwitchVODAddress) {
        channelHint = address.channelHint
        pendingStartSeconds = address.startSeconds
    }

    /// Consumes any staged start timestamp for `vodID` (or falls back to local Continue Watching resume position).
    public func consumeInitialStartSeconds(for vodID: String) -> Double {
        if let explicit = pendingStartSeconds, activeVODID == vodID || activeVODID == nil {
            pendingStartSeconds = nil
            return max(0, explicit)
        }
        return savedPosition(for: vodID) ?? 0
    }

    /// Resolves `vodID` via `TwitchVODResolver` and boots its synchronized `TwitchVODChatEngine`.
    public func open(vodID: String, authToken: String?, forceReload: Bool = false) async {
        let clean = vodID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard TwitchVODAddress.isValidVideoID(clean) else {
            loadError = TwitchVODError.invalidVODID.localizedDescription
            return
        }
        if !forceReload, activeVODID == clean, resolvedVOD != nil {
            return
        }

        await bootProgress()
        stopChatEngine()
        cancelClipExtraction()
        resolveTask?.cancel()
        generation &+= 1
        let gen = generation

        activeVODID = clean
        resolvedVOD = nil
        loadError = nil
        isLoadingVOD = true
        chat = TwitchVODChatSnapshot(vodID: clean, channel: channelHint ?? "", status: .loading)

        let resolver = self.resolver
        let task = Task<TwitchResolvedVOD?, Error> {
            try await resolver.resolveVOD(id: clean, authToken: authToken)
        }
        resolveTask = Task { [weak self] in
            do {
                guard let resolved = try await task.value else { return }
                guard let self, gen == self.generation, self.activeVODID == clean else { return }
                self.resolvedVOD = resolved
                self.isLoadingVOD = false
                self.loadError = nil
                self.startChatEngine(for: resolved)
            } catch is CancellationError {
                return
            } catch {
                guard let self, gen == self.generation, self.activeVODID == clean else { return }
                let message = error.localizedDescription
                self.isLoadingVOD = false
                self.loadError = message
                self.chat = TwitchVODChatSnapshot(vodID: clean, channel: self.channelHint ?? "", status: .failed(message))
                Telemetry.log(.warn, .net, "twitch vod resolve failed", data: [
                    "vod": .string(clean),
                    "error": .string(message),
                ])
            }
        }
        await resolveTask?.value
    }

    /// Merges secondary muted segments detected from an active variant's `.m3u8` playlist (`*-muted.ts`).
    public func refreshMutedSegmentsFromPlaylist(variantURL: URL) {
        guard let current = resolvedVOD else { return }
        let vodID = current.info.id
        let gen = generation
        let resolver = self.resolver
        Task(priority: .utility) { [weak self] in
            guard let playlist = try? await resolver.fetchMediaPlaylist(url: variantURL) else { return }
            let extra = TwitchVODResolver.detectMutedSegments(from: playlist)
            guard !extra.isEmpty else { return }
            await MainActor.run { [weak self] in
                guard let self, gen == self.generation, var vod = self.resolvedVOD, vod.info.id == vodID else { return }
                let merged = TwitchVODMutedSegment.merged(vod.info.mutedSegments + extra)
                if merged != vod.info.mutedSegments {
                    vod.info.mutedSegments = merged
                    self.resolvedVOD = vod
                }
            }
        }
    }

    /// Closes the active VOD session and stops background chat / hype probes.
    public func close() {
        generation &+= 1
        resolveTask?.cancel()
        resolveTask = nil
        cancelClipExtraction()
        stopChatEngine()
        activeVODID = nil
        resolvedVOD = nil
        isLoadingVOD = false
        loadError = nil
        pendingStartSeconds = nil
        channelHint = nil
        chat = TwitchVODChatSnapshot()
    }

    // MARK: - Chat Replay Sync Controls

    public func updatePlayhead(_ seconds: Double, playbackRate: Double = 1.0) {
        guard let engine = chatEngine else { return }
        Task { await engine.updatePlayhead(seconds, playbackRate: playbackRate) }
    }

    public func seekChat(to seconds: Double, immediate: Bool = false) {
        guard let engine = chatEngine else { return }
        Task { await engine.seek(to: seconds, immediate: immediate) }
    }

    public func setPowerPolicy(_ policy: PowerPolicy) {
        guard let engine = chatEngine else { return }
        Task { await engine.setPowerPolicy(policy) }
    }

    /// Retries only the synchronized VOD chat replay engine from the current playhead without interrupting video playback.
    public func retryChat(at playheadSeconds: Double? = nil) {
        guard let resolved = resolvedVOD, activeVODID == resolved.info.id else { return }
        chat = TwitchVODChatSnapshot(vodID: resolved.info.id, channel: resolved.info.channelLogin, status: .loading)
        startChatEngine(for: resolved, initialPlayheadOverride: playheadSeconds)
    }

    private func startChatEngine(for resolved: TwitchResolvedVOD, initialPlayheadOverride: Double? = nil) {
        stopChatEngine()
        let gen = generation
        let engine = TwitchVODChatEngine(
            vodID: resolved.info.id,
            channelLogin: resolved.info.channelLogin,
            channelID: resolved.info.channelID,
            durationSeconds: max(1, resolved.info.durationSeconds),
            offlineEmotes: offlineEmotes
        )
        chatEngine = engine
        chatVersion = 0
        let initialTime = initialPlayheadOverride ?? pendingStartSeconds ?? savedPosition(for: resolved.info.id) ?? 0
        chatListenTask = Task { [weak self] in
            await engine.start(initialPlayheadSeconds: initialTime, enableBackgroundProbes: !RunningTests.now)
            for await snap in engine.snapshots {
                guard let self, gen == self.generation else { return }
                if snap.version != self.chatVersion {
                    self.chatVersion = snap.version
                    self.chat = snap
                }
            }
        }
    }

    private func stopChatEngine() {
        chatListenTask?.cancel()
        chatListenTask = nil
        if let engine = chatEngine {
            Task { await engine.stop() }
        }
        chatEngine = nil
    }

    // MARK: - Channel VOD Browser (Helix + Anonymous GQL Fallback)

    public func channelVideosKey(login: String, type: TwitchVODBroadcastType) -> String {
        "\(login.lowercased())|\(type.rawValue)"
    }

    public func channelVideosState(login: String, type: TwitchVODBroadcastType) -> ChannelVideosState {
        channelVideos[channelVideosKey(login: login, type: type)] ?? ChannelVideosState()
    }

    public func loadChannelVideos(
        login: String,
        type: TwitchVODBroadcastType = .archive,
        credentials: TwitchCredentials?,
        force: Bool = false
    ) async {
        let clean = login.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard StreamAddress.isValidTwitchLogin(clean) else { return }
        let key = channelVideosKey(login: clean, type: type)
        if !force, let existing = channelVideos[key], !existing.items.isEmpty,
           let at = existing.loadedAt, Date().timeIntervalSince(at) < 90 {
            return
        }
        var state = channelVideos[key] ?? ChannelVideosState()
        state.isLoading = true
        channelVideos[key] = state

        let resolver = self.resolver
        let fetched: [TwitchVODInfo] = await Task.detached(priority: .userInitiated) {
            if let credentials {
                let helixItems = await TwitchDirectory(credentials: credentials).videos(login: clean, type: type, first: 24)
                if !helixItems.isEmpty { return helixItems }
            }
            return await resolver.fetchChannelVideos(login: clean, type: type, limit: 24)
        }.value

        var next = channelVideos[key] ?? ChannelVideosState()
        next.items = fetched
        next.isLoading = false
        next.loadedAt = Date()
        if channelVideos[key] != next {
            channelVideos[key] = next
        }
    }

    // MARK: - VOD Clip Extraction -> TwitchClipDraftStore

    /// Extracts `[startSeconds, endSeconds]` from the active VOD, saves video + synced chat + thumbnail
    /// into `clipStore`, and returns the saved `TwitchClipDraft` ready for `TwitchClipEditorView`.
    public func extractClip(
        variant: TwitchVariant?,
        startSeconds: Double,
        endSeconds: Double,
        into clipStore: TwitchClipDraftStore,
        title: String? = nil
    ) async -> TwitchClipDraft? {
        guard let vod = resolvedVOD else {
            clipExtraction = .failed("vod isn't loaded yet")
            return nil
        }
        let candidate = variant ?? vod.defaultVariant
        guard let pickedVariant = candidate?.isAudioOnly == true
                ? vod.variants.first(where: { !$0.isAudioOnly }) : candidate else {
            clipExtraction = .failed("no video stream available to clip")
            return nil
        }

        extractTask?.cancel()
        let id = UUID()
        extractionID = id
        defer {
            if extractionID == id {
                extractTask = nil
                extractionID = nil
            }
        }
        clipExtraction = .extracting(progress: 0.02, stage: "preparing vod clip…")
        let extractor = self.extractor
        let engine = self.chatEngine
        let directory = clipStore.directory

        let task = Task<TwitchClipSaveResult, Error> { [weak self] in
            try await extractor.extractClip(
                vod: vod,
                variant: pickedVariant,
                startSeconds: startSeconds,
                endSeconds: endSeconds,
                chatEngine: engine,
                directory: directory,
                title: title,
                progress: { [weak self] frac, stage in
                    Task { @MainActor [weak self] in
                        guard let self, self.extractionID == id else { return }
                        self.clipExtraction = .extracting(progress: frac, stage: stage)
                    }
                }
            )
        }
        extractTask = task

        do {
            let result = try await task.value
            guard extractionID == id else { return nil }
            clipStore.recordSaved(result)
            clipExtraction = .idle
            return result.draft
        } catch is CancellationError {
            guard extractionID == id else { return nil }
            clipExtraction = .idle
            return nil
        } catch {
            guard extractionID == id else { return nil }
            clipExtraction = .failed(error.localizedDescription)
            return nil
        }
    }

    public func cancelClipExtraction() {
        extractionID = nil
        extractTask?.cancel()
        extractTask = nil
        clipExtraction = .idle
    }

    public func clearClipExtractionError() {
        if case .failed = clipExtraction {
            clipExtraction = .idle
        }
    }
}
