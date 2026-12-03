import Foundation
import Observation
import Synchronization

/// Identifies one decoded animated emote stream at a specific pixel size so multiple visible copies of the same emote
/// (e.g. repeated emotes in Twitch chat or across chat + emote picker) share one `MotionBudget` slot and one
/// off-main `MediaAnimation` decode loop.
public struct EmoteAnimationKey: Hashable, Sendable {
    public let url: URL
    public let maxPixel: Int

    public init(url: URL, maxPixel: Int) {
        self.url = url
        self.maxPixel = maxPixel
    }
}

/// Shared playback state for one active `(url, maxPixel)` animated emote.
///
/// Multiple `EmotePicture` views observing the same `SharedEmoteAnimation` stay in lockstep sync, consume only one
/// `MotionTicket`, decode the WebP/GIF bitstream once off-main, and animate immediately when a new chat line repeats
/// an emote already playing on screen.
@MainActor @Observable
public final class SharedEmoteAnimation {
    public private(set) var image: ImageBox?
    public private(set) var hasFrame = false

    public var isGranted: Bool { ticket.granted }

    @ObservationIgnored public let key: EmoteAnimationKey
    @ObservationIgnored let ticket = MotionTicket()
    @ObservationIgnored private let emotes: EmoteCache
    @ObservationIgnored private let slot = MediaAnimationSlot()
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var isPlaying = false
    @ObservationIgnored var refCount = 0

    init(key: EmoteAnimationKey, emotes: EmoteCache) {
        self.key = key
        self.emotes = emotes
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
        // Fast path: bytes already in RAM (e.g. warmed from pinned offline emote set) start decoding immediately
        // with zero actor hop or disk I/O delay.
        if let data = emotes.memoryData(for: key.url) {
            beginDecoding(data)
            return
        }
        let url = key.url
        let emotes = self.emotes
        loadTask?.cancel()
        loadTask = Task(priority: .userInitiated) { [weak self] in
            guard let data = await emotes.data(for: url), !Task.isCancelled else { return }
            guard let self, self.isPlaying, self.ticket.granted else { return }
            self.beginDecoding(data)
        }
    }

    private func beginDecoding(_ data: Data) {
        slot.set(MediaAnimation.play(data: data, maxPixel: key.maxPixel) { [weak self] frame in
            guard let self, self.isPlaying else { return }
            self.image = frame
            if !self.hasFrame {
                self.hasFrame = true
            }
        })
    }

    func stopPlayback() {
        isPlaying = false
        loadTask?.cancel()
        loadTask = nil
        slot.stop()
        if hasFrame { hasFrame = false }
        if image != nil { image = nil }
    }
}

/// Process-wide coordinator that deduplicates visible animated emotes by `(url, maxPixel)` so chat spam or grids
/// never starve `MotionBudget` with duplicate decode tasks.
@MainActor
public final class SharedEmoteAnimationHub: Purgeable {
    public static let shared: SharedEmoteAnimationHub = {
        let hub = SharedEmoteAnimationHub(budget: .shared, emotes: .shared)
        AppLifecycle.shared.register(purgeable: hub)
        return hub
    }()

    private let budget: MotionBudget
    private let emotes: EmoteCache
    private var entries: [EmoteAnimationKey: SharedEmoteAnimation] = [:]

    public init(budget: MotionBudget, emotes: EmoteCache = .shared) {
        self.budget = budget
        self.emotes = emotes
    }

    /// Number of unique `(url, maxPixel)` animated emotes currently leased (tests and diagnostics).
    public var activeEntryCount: Int { entries.count }

    /// Retains a shared animation for `key`, requesting a `MotionBudget` slot on the first viewer.
    public func retain(_ key: EmoteAnimationKey) -> SharedEmoteAnimation {
        if let existing = entries[key] {
            existing.refCount += 1
            return existing
        }
        let entry = SharedEmoteAnimation(key: key, emotes: emotes)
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

    public func purge(_ level: PurgeLevel) {
        switch level {
        case .background:
            for entry in entries.values {
                entry.stopPlayback()
            }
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
