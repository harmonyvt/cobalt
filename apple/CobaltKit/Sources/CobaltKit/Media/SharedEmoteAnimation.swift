import Foundation
import Observation
import Synchronization

/// Identifies one decoded animated emote stream at a quantized pixel bucket so chat (`28 pt`), autocomplete (`22 pt`),
/// and picker (`34/38 pt`) share one `MotionBudget` slot, one decoded frame cache, and one tick entry.
public struct EmoteAnimationKey: Hashable, Sendable {
    public let url: URL
    public let maxPixel: Int

    /// Snaps pixel sizes into coarse buckets (`<= 128 -> 96`, `<= 160 -> 160`, else `192`) to prevent key fragmentation
    /// across chat, autocomplete, and emote picker views while staying under `EmoteAnimationDecoder`'s frame-cache cap.
    public static func quantizedPixel(_ raw: Int) -> Int {
        if raw <= 128 { return 96 }
        if raw <= 160 { return 160 }
        return 192
    }

    public init(url: URL, maxPixel: Int) {
        self.url = url
        self.maxPixel = Self.quantizedPixel(maxPixel)
    }
}

/// Off-main actor driving one shared quantized tick loop for all active animated emotes in a `SharedEmoteAnimationHub`.
/// Replaces per-emote `Task.detached` + `Task.sleep` loops with a single aligned clock running at
/// `AppLifecycle.currentPowerPolicy().emoteMaxFPS` (20 Hz `.standard`, 12 Hz `.balanced`, paused in `.lowPower`/`.extreme`),
/// committing all updated frames in one `@MainActor` batch per tick.
private actor SharedEmoteScheduler {
    private var decoders: [EmoteAnimationKey: EmoteAnimationDecoder] = [:]
    private var activeKeys: Set<EmoteAnimationKey> = []
    private var loadTasks: [EmoteAnimationKey: Task<Void, Never>] = [:]
    private var tickTask: Task<Void, Never>?

    func activate(
        key: EmoteAnimationKey,
        memoryData: Data?,
        emotes: EmoteCache,
        onBatch: @escaping @MainActor @Sendable ([(EmoteAnimationKey, ImageBox)]) -> Void
    ) {
        activeKeys.insert(key)
        if decoders[key] != nil {
            ensureTickLoop(onBatch: onBatch)
            return
        }
        if let memoryData, !memoryData.isEmpty {
            if let decoder = EmoteAnimationDecoder(data: memoryData, maxPixel: key.maxPixel) {
                decoders[key] = decoder
                ensureTickLoop(onBatch: onBatch)
            }
            return
        }
        guard loadTasks[key] == nil else { return }
        loadTasks[key] = Task(priority: .userInitiated) { [weak self] in
            let data = await emotes.data(for: key.url)
            guard !Task.isCancelled, let self else { return }
            await self.finishLoad(key: key, data: data, onBatch: onBatch)
        }
    }

    private func finishLoad(
        key: EmoteAnimationKey,
        data: Data?,
        onBatch: @escaping @MainActor @Sendable ([(EmoteAnimationKey, ImageBox)]) -> Void
    ) {
        loadTasks[key] = nil
        guard activeKeys.contains(key), let data, !data.isEmpty else { return }
        guard let decoder = EmoteAnimationDecoder(data: data, maxPixel: key.maxPixel) else { return }
        decoders[key] = decoder
        ensureTickLoop(onBatch: onBatch)
    }

    func deactivate(key: EmoteAnimationKey) {
        activeKeys.remove(key)
        loadTasks.removeValue(forKey: key)?.cancel()
        decoders.removeValue(forKey: key)
        if decoders.isEmpty {
            tickTask?.cancel()
            tickTask = nil
        }
    }

    func stopAll() {
        activeKeys.removeAll()
        for task in loadTasks.values { task.cancel() }
        loadTasks.removeAll()
        decoders.removeAll()
        tickTask?.cancel()
        tickTask = nil
    }

    func refreshPolicy(onBatch: @escaping @MainActor @Sendable ([(EmoteAnimationKey, ImageBox)]) -> Void) {
        let policy = AppLifecycle.currentPowerPolicy()
        let fps = policy.allowAnimatedEmotes ? policy.emoteMaxFPS : 0
        if fps <= 0 {
            tickTask?.cancel()
            tickTask = nil
        } else if !decoders.isEmpty {
            ensureTickLoop(onBatch: onBatch)
        }
    }

    private func ensureTickLoop(
        onBatch: @escaping @MainActor @Sendable ([(EmoteAnimationKey, ImageBox)]) -> Void
    ) {
        guard tickTask == nil, !decoders.isEmpty else { return }
        let policy = AppLifecycle.currentPowerPolicy()
        guard policy.allowAnimatedEmotes, policy.emoteMaxFPS > 0 else { return }
        tickTask = Task.detached(priority: .medium) { [weak self] in
            await self?.runTickLoop(onBatch: onBatch)
        }
    }

    private func runTickLoop(
        onBatch: @escaping @MainActor @Sendable ([(EmoteAnimationKey, ImageBox)]) -> Void
    ) async {
        var lastTick = ContinuousClock.now
        while !Task.isCancelled && !decoders.isEmpty {
            let policy = AppLifecycle.currentPowerPolicy()
            let fps = policy.allowAnimatedEmotes ? policy.emoteMaxFPS : 0
            guard fps > 0 else { break }

            let tickInterval = 1.0 / fps
            let tickStart = ContinuousClock.now
            let elapsed = lastTick.duration(to: tickStart)
            let dt = max(0, Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18)
            lastTick = tickStart

            var batch: [(EmoteAnimationKey, ImageBox)] = []
            batch.reserveCapacity(decoders.count)
            var finishedStatic: [EmoteAnimationKey] = []

            for (key, decoder) in decoders {
                if let frame = decoder.step(dt: dt, minFrameDelay: tickInterval) {
                    batch.append((key, frame))
                }
                if decoder.isStatic, decoder.hasEmittedFirstFrame {
                    finishedStatic.append(key)
                }
            }

            for key in finishedStatic {
                decoders.removeValue(forKey: key)
            }

            if !batch.isEmpty {
                let commit = batch
                await onBatch(commit)
            }

            if decoders.isEmpty { break }

            let spent = tickStart.duration(to: .now)
            let wait = Duration.seconds(tickInterval) - spent
            if wait > .zero {
                try? await Task.sleep(for: wait)
            } else {
                await Task.yield()
            }
        }
        tickTask = nil
    }
}

/// Shared playback state for one active `(url, maxPixel)` animated emote.
///
/// Multiple `EmotePicture` views observing the same `SharedEmoteAnimation` stay in lockstep sync, consume only one
/// `MotionTicket`, decode the WebP/GIF bitstream once off-main on the hub's shared quantized tick loop, and animate
/// immediately when a new chat line repeats an emote already playing on screen.
@MainActor @Observable
public final class SharedEmoteAnimation {
    public private(set) var image: ImageBox?
    public private(set) var hasFrame = false

    public var isGranted: Bool { ticket.granted }

    @ObservationIgnored public let key: EmoteAnimationKey
    @ObservationIgnored let ticket = MotionTicket()
    @ObservationIgnored private weak var hub: SharedEmoteAnimationHub?
    @ObservationIgnored private var isPlaying = false
    @ObservationIgnored var refCount = 0

    init(key: EmoteAnimationKey, hub: SharedEmoteAnimationHub) {
        self.key = key
        self.hub = hub
        self.ticket.onChange = { [weak self] granted in
            self?.handleGrantChanged(granted)
        }
    }

    func handleGrantChanged(_ granted: Bool) {
        if granted {
            startPlayback()
        } else {
            stopPlayback()
        }
    }

    private func startPlayback() {
        guard !isPlaying, refCount > 0 else { return }
        isPlaying = true
        hub?.activatePlayback(for: key)
    }

    func applyFrame(_ frame: ImageBox) {
        guard isPlaying, ticket.granted else { return }
        image = frame
        if !hasFrame {
            hasFrame = true
        }
    }

    func stopPlayback() {
        let wasPlaying = isPlaying
        isPlaying = false
        if wasPlaying {
            hub?.deactivatePlayback(for: key)
        }
        if hasFrame { hasFrame = false }
        if image != nil { image = nil }
    }
}

/// Process-wide coordinator that deduplicates visible animated emotes by quantized `(url, maxPixel)` and advances all
/// active emotes on a single shared quantized tick scheduler.
@MainActor
public final class SharedEmoteAnimationHub: Purgeable, LifecycleAware {
    public static let shared: SharedEmoteAnimationHub = {
        let hub = SharedEmoteAnimationHub(budget: .shared, emotes: .shared)
        AppLifecycle.shared.register(purgeable: hub)
        AppLifecycle.shared.register(hub, order: .media)
        return hub
    }()

    private let budget: MotionBudget
    private let emotes: EmoteCache
    private let scheduler = SharedEmoteScheduler()
    private var entries: [EmoteAnimationKey: SharedEmoteAnimation] = [:]

    public init(budget: MotionBudget, emotes: EmoteCache = .shared) {
        self.budget = budget
        self.emotes = emotes
    }

    /// Number of unique quantized `(url, maxPixel)` animated emotes currently leased (tests and diagnostics).
    public var activeEntryCount: Int { entries.count }

    /// Retains a shared animation for `key`, requesting a `MotionBudget` slot on the first viewer.
    public func retain(_ key: EmoteAnimationKey) -> SharedEmoteAnimation {
        if let existing = entries[key] {
            existing.refCount += 1
            return existing
        }
        let entry = SharedEmoteAnimation(key: key, hub: self)
        entry.refCount = 1
        entries[key] = entry
        budget.want(entry.ticket, true)
        return entry
    }

    /// Releases one viewer's reference to `key`, stopping playback and returning the `MotionBudget` slot when the last
    /// viewer leaves the screen.
    public func release(_ key: EmoteAnimationKey) {
        guard let entry = entries[key] else { return }
        entry.refCount -= 1
        guard entry.refCount <= 0 else { return }
        entries.removeValue(forKey: key)
        entry.stopPlayback()
        budget.want(entry.ticket, false)
    }

    fileprivate func activatePlayback(for key: EmoteAnimationKey) {
        let memoryData = emotes.memoryData(for: key.url)
        let emotesCache = self.emotes
        let scheduler = self.scheduler
        let onBatch: @MainActor @Sendable ([(EmoteAnimationKey, ImageBox)]) -> Void = { [weak self] batch in
            self?.applyFrameBatch(batch)
        }
        Task {
            await scheduler.activate(key: key, memoryData: memoryData, emotes: emotesCache, onBatch: onBatch)
        }
    }

    fileprivate func deactivatePlayback(for key: EmoteAnimationKey) {
        let scheduler = self.scheduler
        Task {
            await scheduler.deactivate(key: key)
        }
    }

    private func applyFrameBatch(_ batch: [(EmoteAnimationKey, ImageBox)]) {
        for (key, frame) in batch {
            entries[key]?.applyFrame(frame)
        }
    }

    public func lifecycle(_ event: LifecycleEvent, snapshot: LifecycleSnapshot) {
        switch event {
        case .didEnterBackground, .hidden:
            let scheduler = self.scheduler
            Task { await scheduler.stopAll() }
        case .becameActive, .willEnterForeground, .unhidden,
             .lowPowerModeChanged, .thermalChanged, .powerPreferenceChanged, .memoryWarning:
            let scheduler = self.scheduler
            let onBatch: @MainActor @Sendable ([(EmoteAnimationKey, ImageBox)]) -> Void = { [weak self] batch in
                self?.applyFrameBatch(batch)
            }
            Task { await scheduler.refreshPolicy(onBatch: onBatch) }
        case .willResignActive, .willTerminate:
            break
        }
    }

    public func purge(_ level: PurgeLevel) {
        switch level {
        case .background:
            for entry in entries.values {
                entry.stopPlayback()
            }
            let scheduler = self.scheduler
            Task { await scheduler.stopAll() }
        case .memoryWarning:
            for entry in entries.values where !entry.ticket.granted || entry.refCount <= 0 {
                entry.stopPlayback()
            }
        }
    }
}

/// Per-view lease held in `@State` by `AnimatedEmotePicture`. Guarantees the shared animation reference is released
/// even if SwiftUI tears down a row without calling `onDisappear` (apple/ARCHITECTURE.md rule 12).
@MainActor @Observable
public final class EmoteAnimationLease {
    public private(set) var active: SharedEmoteAnimation?

    @ObservationIgnored private let hub: SharedEmoteAnimationHub
    @ObservationIgnored private let held = Mutex<EmoteAnimationKey?>(nil)

    public init(hub: SharedEmoteAnimationHub = .shared) {
        self.hub = hub
    }

    public func update(url: URL, maxPixel: Int, want: Bool) {
        let nextKey: EmoteAnimationKey? = want ? EmoteAnimationKey(url: url, maxPixel: maxPixel) : nil
        let (changed, previous) = held.withLock { current -> (Bool, EmoteAnimationKey?) in
            if current == nextKey { return (false, nil) }
            let old = current
            current = nextKey
            return (true, old)
        }
        guard changed else { return }
        if let previous {
            hub.release(previous)
        }
        if let nextKey {
            active = hub.retain(nextKey)
        } else if active != nil {
            active = nil
        }
    }

    public func release() {
        let previous = held.withLock { current -> EmoteAnimationKey? in
            let old = current
            current = nil
            return old
        }
        if let previous {
            hub.release(previous)
        }
        if active != nil {
            active = nil
        }
    }

    deinit {
        if let key = held.withLock({ current -> EmoteAnimationKey? in
            let old = current
            current = nil
            return old
        }) {
            let hub = self.hub
            Task { @MainActor in
                hub.release(key)
            }
        }
    }
}
