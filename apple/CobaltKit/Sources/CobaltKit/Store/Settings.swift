import Foundation
import Observation
import Synchronization

/// App group plumbing with the fallbacks section 4.6 pins: no container → this process's
/// Application Support; no suite → `.standard`. macOS has no extension, so it never touches the
/// group container (which would trigger the "access data from other apps" prompt).
///
/// Where everything lives is decided ONCE per process (`location`) and every folder (`Videos`, `Sync`,
/// `Jobs`, `Telemetry`) hangs off that one answer, so reads and writes can never disagree. A sideloaded
/// build re-signed with another certificate (Feather, Sideloadly, AltStore) loses or renames the
/// app-group entitlement: `containerURL` then answers nil, or a folder the process cannot write. Both
/// fall back to the app's own Application Support, which is always there. The share extension then has
/// its own folder and cannot hand files to the app (the app downloads from the server instead).
enum AppGroup {
    static let id = "group.com.capybaraharmony.cobalt"

    static func containerURL() -> URL? {
        #if os(macOS) || os(tvOS)
        return nil
        #else
        return FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: id)
        #endif
    }

    static func defaults() -> UserDefaults {
        #if DEBUG
        if let sandbox = sandboxRoot {
            // a sandboxed run never reads or writes the owner's own preferences (a toggle there would leak into the real app)
            var hash: UInt64 = 0xcbf29ce484222325                                 // FNV-1a: a stable name for the folder
            for byte in sandbox.path.utf8 { hash = (hash ^ UInt64(byte)) &* 0x100000001b3 }
            return UserDefaults(suiteName: "cobalt.sandbox.\(String(hash, radix: 16))") ?? .standard
        }
        #endif
        #if os(macOS) || os(tvOS)
        return .standard
        #else
        return UserDefaults(suiteName: id) ?? .standard
        #endif
    }

    /// DEBUG only: `-cobaltSandboxRoot <dir>` puts everything this process stores under `<dir>` (CONTRACT-OFFLINE.md 13.12):
    /// the store and the ledgers at `<dir>/Application Support/{Videos,Sync,...}` (the layout of the real
    /// `~/Library/Application Support`, so a `ditto` copy of the owner's folders drops straight in), the Mac's default
    /// folder at `<dir>/Movies/cobalt` (`FolderDestination.defaultURL`), and the preferences in a suite of their own. A
    /// build run to look at the Mac folder must never touch the real home. Compiled out of release builds.
    static var sandboxRoot: URL? {
        #if DEBUG
        return sandbox
        #else
        return nil
        #endif
    }

    #if DEBUG
    private static let sandbox: URL? = sandboxRoot(arguments: ProcessInfo.processInfo.arguments)

    /// `-cobaltSandboxRoot <dir>` in `arguments`: the folder, made when it is not there; nil without the flag or a value.
    static func sandboxRoot(arguments args: [String]) -> URL? {
        guard let i = args.firstIndex(of: "-cobaltSandboxRoot"), args.indices.contains(i + 1) else { return nil }
        let path = args[i + 1]
        guard !path.isEmpty, !path.hasPrefix("-") else { return nil }
        let url = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
    #endif

    /// Which folder holds everything this process stores.
    enum RootKind: String, Sendable {
        /// `<app group container>`: shared with the extension.
        case appGroup
        /// This process's Application Support: the group container is missing or unwritable.
        case fallback
        /// Not even Application Support could be written; the temporary directory stands in (nothing
        /// survives a relaunch there).
        case none
    }

    /// The answer of `resolve`: the base folder, which kind it is, and why the group was not used.
    struct Location: Sendable, Equatable {
        var kind: RootKind
        var base: URL
        /// Whether `base` accepted a probe write.
        var writable: Bool
        /// The group container was not used because: `macos`, `no-container` (entitlement missing or
        /// renamed), or `unwritable`. Nil when the group is used.
        var groupSkipped: String?
        /// A folder moved from the fallback into the group when the group became available.
        var migrated: [String] = []

        /// One-line telemetry payload.
        var telemetry: [String: TelemetryValue] {
            var data: [String: TelemetryValue] = ["kind": .string(kind.rawValue), "writable": .bool(writable)]
            if let groupSkipped { data["groupSkipped"] = .string(groupSkipped) }
            if !migrated.isEmpty { data["migrated"] = .string(migrated.joined(separator: ",")) }
            return data
        }
    }

    private static let resolved = Mutex<Location?>(nil)

    /// Decided once per process.
    static var location: Location {
        resolved.withLock { slot in
            if let slot { return slot }
            let made: Location
            if let sandbox = sandboxRoot {
                let base = sandbox.appendingPathComponent("Application Support", isDirectory: true)
                made = Location(kind: .fallback, base: base, writable: writable(base), groupSkipped: "sandbox")
            } else {
                made = resolve(container: containerURL(), applicationSupport: applicationSupportURL())
            }
            slot = made
            return made
        }
    }

    nonisolated private static func applicationSupportURL() -> URL? {
        #if os(tvOS)
        // tvOS sandboxes disallow writing to Application Support on hardware; Caches is persistent across launches.
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
        #else
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        #endif
    }

    /// The Mac has no extension and never opens the group container (that triggers the "access data
    /// from other apps" prompt).
    static var usesGroup: Bool {
        #if os(macOS) || os(tvOS)
        return false
        #else
        return true
        #endif
    }

    /// The decision itself, with its inputs passed in (tests give it a missing, an unwritable and a good container).
    static func resolve(container: URL?, applicationSupport: URL?, usesGroup: Bool = AppGroup.usesGroup) -> Location {
        let fm = FileManager.default
        var skipped: String?
        if !usesGroup {
            skipped = "macos"
        } else if let container {
            if writable(container) {
                var location = Location(kind: .appGroup, base: container, writable: true, groupSkipped: nil)
                if let support = applicationSupport { location.migrated = migrateFallback(from: support, into: container) }
                return location
            }
            skipped = "unwritable"
        } else {
            skipped = "no-container"
        }
        if let support = applicationSupport, writable(support) {
            return Location(kind: .fallback, base: support, writable: true, groupSkipped: skipped)
        }
        return Location(kind: .none, base: fm.temporaryDirectory, writable: writable(fm.temporaryDirectory), groupSkipped: skipped)
    }

    /// Creates the folder when needed and proves it takes a file (a container can exist and still refuse writes).
    static func writable(_ dir: URL) -> Bool {
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let probe = dir.appendingPathComponent(".cobalt-probe-\(UUID().uuidString.prefix(8))")
            try Data("x".utf8).write(to: probe)
            try? fm.removeItem(at: probe)
            return true
        } catch {
            return false
        }
    }

    /// The folders a build that ran without the group left in Application Support move into the group
    /// once it is there (a properly signed build replaces the sideloaded one): only when the group
    /// has no such folder yet, so nothing is ever merged or overwritten. Returns the names moved.
    private static func migrateFallback(from support: URL, into container: URL) -> [String] {
        let fm = FileManager.default
        var moved: [String] = []
        for name in ["Videos", "Sync", "Jobs"] {
            let old = support.appendingPathComponent(name, isDirectory: true)
            let new = container.appendingPathComponent(name, isDirectory: true)
            guard fm.fileExists(atPath: old.path), !fm.fileExists(atPath: new.path) else { continue }
            if (try? fm.moveItem(at: old, to: new)) != nil { moved.append(name) }
        }
        return moved
    }

    /// `<root>/<name>`; created on demand. The root is the group container, else Application Support.
    static func directory(_ name: String) -> URL {
        let dir = location.base.appendingPathComponent(name, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
}

public enum KeyInputError: Error, Sendable {
    case notAKey         // not a lowercase UUID after trimming
    case couldNotSave    // a valid key this device would not store (keychain refused): never "not a key"
}
public enum ServerInputError: Error, Sendable { case notAURL }

/// Where downloads, media probing, and audio leveling execute.
/// - `cloud`: 100% Cloudflare remote server (default; zero Unkernel overhead).
/// - `hybrid`: Local Unkernel fast paths where available, with seamless Cloudflare cloud fallback and sync.
/// - `unkernel`: On-device Unkernel Linux VM primary mode (works offline for local downloads/studio/probing).
public enum ComputeEngineMode: String, Sendable, CaseIterable, Codable {
    case cloud
    case hybrid
    case unkernel
}

@MainActor @Observable
public final class Settings {
    nonisolated public static let defaultServer = URL(string: "https://api.capybaraharmony.com")!

    @ObservationIgnored let defaults: UserDefaults
    @ObservationIgnored let keychain: Keychain
    @ObservationIgnored private var hiddenIndexCache: HiddenIndex?
    nonisolated static let keyAccount = "api-key"
    /// The server the stored key was pasted for ("host" or "host:port"). A key with no record here
    /// (saved by an earlier build) belongs to `defaultServer`: that is the only server it was ever
    /// minted for.
    nonisolated static let keyHostAccount = "api-key-host"

    public private(set) var serverURL: URL
    /// A key is stored AND it belongs to the current server. After pasting another cobalt's address
    /// this is false: the owner's key is never sent there (it stays stored, and counts again when
    /// the original server is set back; `clearAPIKey()` forgets it).
    public private(set) var hasAPIKey: Bool

    /// The scope `hasAPIKey` was last true for ("" when it was false), in the defaults: what the first frame shows while the
    /// keychain is read off the main thread (`Settings.shared()`).
    nonisolated static let keyCacheKey = "apiKey.cachedScope"
    /// The keychain read `shared()` started, while it runs.
    @ObservationIgnored private var keyCheck: Task<Void, Never>?
    /// Counts every answer `hasAPIKey` got here (a paste, a sign-out, a server change), so a keychain read that started
    /// before one of them never puts back what it read.
    @ObservationIgnored private var keyAnswers = 0
    /// Thread-safe mirror of `computeEngineMode` so off-main clients (`HybridCobaltClient`) read the live mode dynamically.
    @ObservationIgnored private nonisolated let computeEngineModeLock: Mutex<ComputeEngineMode>

    public convenience init(defaults: UserDefaults, keychain: Keychain) {
        self.init(defaults: defaults, keychain: keychain, checksKeyLater: false)
    }

    /// `checksKeyLater`: start from the last answer kept in the defaults and read the keychain off the main thread (the
    /// keychain is a securityd round trip, before the first frame in every process that opens Settings). With no last
    /// answer (the first launch of this build) the keychain is read here, as before.
    init(defaults: UserDefaults, keychain: Keychain, checksKeyLater: Bool) {
        self.defaults = defaults
        self.keychain = keychain
        let initialMode = defaults.string(forKey: Settings.computeEngineModeKey)
            .flatMap(ComputeEngineMode.init(rawValue:)) ?? .cloud
        self.computeEngineModeLock = Mutex(initialMode)
        let server = defaults.string(forKey: "serverURL").flatMap(URL.init(string:)) ?? Settings.defaultServer
        self.serverURL = server
        if checksKeyLater, let cached = defaults.string(forKey: Settings.keyCacheKey) {
            self.hasAPIKey = !cached.isEmpty && cached == Settings.keyScope(of: server)
            checkKey()
        } else {
            self.hasAPIKey = Settings.apiKey(in: keychain, forServer: server) != nil
            if checksKeyLater { remember() }                     // the next launch starts from this answer
        }
    }

    /// Waits for the keychain read `shared()` started (at once when there is none). A caller that acts on `hasAPIKey`
    /// right after launch in a way that is not undone by the next answer (removing the Finder domain, resetting the
    /// account) awaits this first.
    public func boot() async {
        guard let keyCheck else { return }
        await keyCheck.value
    }

    private func checkKey() {
        let (keychain, server, answers) = (keychain, serverURL, keyAnswers)
        keyCheck = Task { [weak self] in
            let has = await Task.detached(priority: .userInitiated) { Settings.hasKey(in: keychain, forServer: server) }.value
            guard let self else { return }
            self.keyCheck = nil
            guard self.keyAnswers == answers else { return }      // answered since: that answer is newer
            if self.hasAPIKey != has { self.hasAPIKey = has }
            self.remember()
        }
    }

    /// The keychain read behind `checkKey()`, timed (`launch.keychain`). Synchronous on purpose: called inside the detached
    /// task, so the timing wraps only the read.
    nonisolated private static func hasKey(in keychain: Keychain, forServer server: URL) -> Bool {
        EngineClock.measure("launch.keychain") { apiKey(in: keychain, forServer: server) != nil }
    }

    /// `hasAPIKey` changed here: the new answer, kept for the next launch's first frame.
    private func answerKey(_ has: Bool) {
        keyAnswers &+= 1
        hasAPIKey = has
        remember()
    }

    private func remember() {
        defaults.set(hasAPIKey ? Settings.keyScope(of: serverURL) : "", forKey: Settings.keyCacheKey)
    }

    private static var sharedInstance: Settings?

    /// App-group defaults and the shared keychain.
    public static func shared() -> Settings {
        if let s = sharedInstance { return s }
        #if DEBUG
        // A sandboxed run (`-cobaltSandboxRoot`) never opens the owner's keychain (an unsigned build would raise its access
        // prompt) nor reads their key: it starts with none, and a test key can be pasted in Settings.
        let keychain: Keychain = AppGroup.sandboxRoot == nil ? .shared : .memory()
        #else
        let keychain: Keychain = .shared
        #endif
        let s = Settings(defaults: AppGroup.defaults(), keychain: keychain, checksKeyLater: true)
        sharedInstance = s
        return s
    }

    // MARK: stored preferences (UserDefaults-backed, observable)

    public var webpQuality: WebpQuality {
        get {
            access(keyPath: \.webpQuality)
            return defaults.string(forKey: "webpQuality").flatMap(WebpQuality.init(rawValue:)) ?? .med
        }
        set { withMutation(keyPath: \.webpQuality) { defaults.set(newValue.rawValue, forKey: "webpQuality") } }
    }

    public var webpWidth: Int {
        get {
            access(keyPath: \.webpWidth)
            let w = defaults.integer(forKey: "webpWidth")
            return w > 0 ? w : 480
        }
        set { withMutation(keyPath: \.webpWidth) { defaults.set(newValue, forKey: "webpWidth") } }
    }

    /// "keep new saves offline" (CONTRACT-OFFLINE.md decision 5; the key keeps its old name so the owner's answer
    /// carries over). ON by default. On: every original and webp this device saves lands kept (in Files on
    /// iOS). Off: originals are not downloaded, and webps and plain-cobalt saves land in the cache.
    /// Turning it off deletes nothing.
    public var keepVideosOnDevice: Bool {
        get {
            access(keyPath: \.keepVideosOnDevice)
            return defaults.object(forKey: "keepVideosOnDevice") as? Bool ?? true
        }
        set { withMutation(keyPath: \.keepVideosOnDevice) { defaults.set(newValue, forKey: "keepVideosOnDevice") } }
    }

    /// The CACHE limit (CONTRACT-OFFLINE.md decision 4); .gb5 by default. It bounds only files nobody asked
    /// to keep: kept files are never evicted and do not count against it. Stored in the app-group defaults,
    /// where `OfflineStore` re-reads it inside every enforcement (so the share extension obeys it too).
    public var storageLimit: StorageLimit {
        get {
            access(keyPath: \.storageLimit)
            return LimitDefaults.choice(defaults)
        }
        set {
            withMutation(keyPath: \.storageLimit) {
                defaults.set(newValue.rawValue, forKey: LimitDefaults.key)
                defaults.removeObject(forKey: LimitDefaults.bytesKey)
            }
        }
    }

    public var haptics: Bool {
        get {
            access(keyPath: \.haptics)
            return defaults.object(forKey: "haptics") as? Bool ?? true
        }
        set { withMutation(keyPath: \.haptics) { defaults.set(newValue, forKey: "haptics") } }
    }

    // MARK: power & battery

    nonisolated public static let powerPreferenceKey = "power.preference"

    /// Default power preference for the current platform.
    /// Apple TV is wall-powered and passively cooled (fanless), so `.standard` keeps animated emotes and 7TV
    /// sync active (at 12 fps) during `.serious` thermal while still throttling on memory pressure or `.critical` thermal.
    nonisolated public static var defaultPowerPreference: PowerPreference {
        #if os(tvOS)
        return .standard
        #else
        return .auto
        #endif
    }

    /// User-selected power preference (`auto`, `standard`, `lowPower`, `extreme`). Defaults to `.auto` on iOS/macOS
    /// and `.standard` on tvOS.
    public var powerPreference: PowerPreference {
        get {
            access(keyPath: \.powerPreference)
            return defaults.string(forKey: Settings.powerPreferenceKey)
                .flatMap(PowerPreference.init(rawValue:)) ?? Self.defaultPowerPreference
        }
        set {
            withMutation(keyPath: \.powerPreference) {
                defaults.set(newValue.rawValue, forKey: Settings.powerPreferenceKey)
            }
            AppLifecycle.shared.feed(.powerPreferenceChanged(newValue))
        }
    }

    /// The Mac menu bar icon. On by default. The Mac settings row is the only control; iOS never reads it.
    /// Closing the window leaves the app running while this is on (`MenuBarPresence`).
    ///
    /// The setter ignores the stored value written again. `MenuBarExtra` reports `isInserted` while
    /// its window is created, closed, or miniaturized, including at launch. Notifying for that echo
    /// invalidates the app scene from inside the update that is building `.commands`, and the scene
    /// rebuilds until the main thread overflows its stack.
    public var menuBarExtra: Bool {
        get {
            access(keyPath: \.menuBarExtra)
            return Self.storedMenuBarExtra(defaults)
        }
        set {
            guard Self.storedMenuBarExtra(defaults) != newValue else { return }
            withMutation(keyPath: \.menuBarExtra) { defaults.set(newValue, forKey: Self.menuBarExtraKey) }
        }
    }

    /// "paste from anywhere" (Mac): the keys that save the clipboard while another app is in front. Nil is off, the
    /// default. The Mac settings row is the only control; iOS never reads it.
    public var pasteShortcut: GlobalShortcut? {
        get {
            access(keyPath: \.pasteShortcut)
            guard let data = defaults.data(forKey: Self.pasteShortcutKey) else { return nil }
            return try? JSONDecoder().decode(GlobalShortcut.self, from: data)
        }
        set {
            withMutation(keyPath: \.pasteShortcut) {
                if let newValue, let data = try? JSONEncoder().encode(newValue) {
                    defaults.set(data, forKey: Self.pasteShortcutKey)
                } else {
                    defaults.removeObject(forKey: Self.pasteShortcutKey)
                }
            }
        }
    }

    private static let pasteShortcutKey = "mac.pasteShortcut"

    private static let menuBarExtraKey = "menuBarExtra"

    private static func storedMenuBarExtra(_ defaults: UserDefaults) -> Bool {
        defaults.object(forKey: menuBarExtraKey) as? Bool ?? true
    }

    // MARK: sharing (CONTRACT-VISIBILITY.md decision 3)

    /// "make new saves public": a link save, an upload and the share sheet ask the server for a public link
    /// right away (`public: true`); off, they stay private until the owner switches one on. ON by default
    /// (the owner's call, 2026-10-05). App-group defaults, key `save.newSavesPublic`, so the extension reads
    /// what the app's settings wrote. Only the saves made after the switch are affected.
    public var newSavesPublic: Bool {
        get {
            access(keyPath: \.newSavesPublic)
            return defaults.object(forKey: Settings.newSavesPublicKey) as? Bool ?? true
        }
        set { withMutation(keyPath: \.newSavesPublic) { defaults.set(newValue, forKey: Settings.newSavesPublicKey) } }
    }

    nonisolated static let newSavesPublicKey = "save.newSavesPublic"

    /// "save links with yt-dlp" (APP-API-CONTRACT 49.7): a link save asks the server for yt-dlp only (`engine: "ytdlp"`)
    /// instead of cobalt. OFF by default. App-group defaults, key `save.ytdlp`, so the share sheet reads it too. Used only
    /// while the server has `features.ytdlp`; a gallery's items always go to cobalt.
    public var saveWithYtdlp: Bool {
        get {
            access(keyPath: \.saveWithYtdlp)
            return defaults.object(forKey: Settings.saveWithYtdlpKey) as? Bool ?? false
        }
        set { withMutation(keyPath: \.saveWithYtdlp) { defaults.set(newValue, forKey: Settings.saveWithYtdlpKey) } }
    }

    nonisolated static let saveWithYtdlpKey = "save.ytdlp"

    // MARK: Unkernel on-device compute engine

    /// Thread-safe, nonisolated snapshot of `computeEngineMode` for `HybridCobaltClient` routing off the main thread.
    nonisolated public func currentComputeEngineMode() -> ComputeEngineMode {
        computeEngineModeLock.withLock { $0 }
    }

    /// Where downloads, media probing, and audio leveling execute (`cloud`, `hybrid`, or `unkernel`).
    /// Defaults to `.cloud` so existing installs see zero change until opted in. App-group defaults, key `unkernel.mode`.
    public var computeEngineMode: ComputeEngineMode {
        get {
            access(keyPath: \.computeEngineMode)
            return defaults.string(forKey: Settings.computeEngineModeKey)
                .flatMap(ComputeEngineMode.init(rawValue:)) ?? .cloud
        }
        set {
            withMutation(keyPath: \.computeEngineMode) {
                defaults.set(newValue.rawValue, forKey: Settings.computeEngineModeKey)
                computeEngineModeLock.withLock { $0 = newValue }
            }
        }
    }

    nonisolated static let computeEngineModeKey = "unkernel.mode"

    /// Rootfs / RAM profile for the Unkernel Linux VM (`full` or `workbench`). Defaults to `.full`.
    public var unkernelProfile: UnkernelProfile {
        get {
            access(keyPath: \.unkernelProfile)
            return defaults.string(forKey: Settings.unkernelProfileKey)
                .flatMap(UnkernelProfile.init(rawValue:)) ?? .full
        }
        set {
            withMutation(keyPath: \.unkernelProfile) {
                defaults.set(newValue.rawValue, forKey: Settings.unkernelProfileKey)
            }
        }
    }

    nonisolated static let unkernelProfileKey = "unkernel.profile"

    /// Explicit guest RAM cap override in MiB (`0` uses `unkernelProfile.defaultMemoryCapMB`).
    /// Clamped to `256...1024` when non-zero; UI further clamps to device RAM safety bounds.
    public var unkernelMemoryCapMB: Int {
        get {
            access(keyPath: \.unkernelMemoryCapMB)
            let raw = defaults.integer(forKey: Settings.unkernelMemoryCapMBKey)
            return raw > 0 ? max(256, min(1024, raw)) : 0
        }
        set {
            let stored = newValue > 0 ? max(256, min(1024, newValue)) : 0
            withMutation(keyPath: \.unkernelMemoryCapMB) {
                defaults.set(stored, forKey: Settings.unkernelMemoryCapMBKey)
            }
        }
    }

    nonisolated static let unkernelMemoryCapMBKey = "unkernel.memoryCapMB"

    /// Effective desired guest RAM cap in MiB (`unkernelMemoryCapMB` if explicitly set, else profile default).
    public var effectiveUnkernelMemoryCapMB: Int {
        unkernelMemoryCapMB > 0 ? unkernelMemoryCapMB : unkernelProfile.defaultMemoryCapMB
    }

    /// Whether the Unkernel Wisp egress proxy allows connections to private LAN IP ranges. Defaults to `false`.
    public var unkernelAllowLanEgress: Bool {
        get {
            access(keyPath: \.unkernelAllowLanEgress)
            return defaults.object(forKey: Settings.unkernelAllowLanEgressKey) as? Bool ?? false
        }
        set {
            withMutation(keyPath: \.unkernelAllowLanEgress) {
                defaults.set(newValue, forKey: Settings.unkernelAllowLanEgressKey)
            }
        }
    }

    nonisolated static let unkernelAllowLanEgressKey = "unkernel.allowLanEgress"

    /// Idle auto-sleep timeout in seconds before shutting down an idle Unkernel VM to reclaim RAM. Defaults to `60`.
    public var unkernelIdleSleepSeconds: Int {
        get {
            access(keyPath: \.unkernelIdleSleepSeconds)
            let stored = defaults.object(forKey: Settings.unkernelIdleSleepSecondsKey) as? Int ?? 60
            return max(0, stored)
        }
        set {
            withMutation(keyPath: \.unkernelIdleSleepSeconds) {
                defaults.set(max(0, newValue), forKey: Settings.unkernelIdleSleepSecondsKey)
            }
        }
    }

    nonisolated static let unkernelIdleSleepSecondsKey = "unkernel.idleSleepSeconds"

    /// Whether the local on-device MCP server exposing Unkernel tools is enabled. Defaults to `false`.
    public var unkernelLocalMcpEnabled: Bool {
        get {
            access(keyPath: \.unkernelLocalMcpEnabled)
            return defaults.object(forKey: Settings.unkernelLocalMcpEnabledKey) as? Bool ?? false
        }
        set {
            withMutation(keyPath: \.unkernelLocalMcpEnabled) {
                defaults.set(newValue, forKey: Settings.unkernelLocalMcpEnabledKey)
            }
        }
    }

    nonisolated static let unkernelLocalMcpEnabledKey = "unkernel.localMcp.enabled"

    /// Whether the local MCP listener binds to LAN interfaces in addition to loopback. Defaults to `false`.
    public var unkernelLocalMcpAllowLan: Bool {
        get {
            access(keyPath: \.unkernelLocalMcpAllowLan)
            return defaults.object(forKey: Settings.unkernelLocalMcpAllowLanKey) as? Bool ?? false
        }
        set {
            withMutation(keyPath: \.unkernelLocalMcpAllowLan) {
                defaults.set(newValue, forKey: Settings.unkernelLocalMcpAllowLanKey)
            }
        }
    }

    nonisolated static let unkernelLocalMcpAllowLanKey = "unkernel.localMcp.allowLan"

    /// Whether the remote Kernel Relay client is enabled for bridging Unkernel tools over Cloudflare. Defaults to `false`.
    public var unkernelRelayEnabled: Bool {
        get {
            access(keyPath: \.unkernelRelayEnabled)
            return defaults.object(forKey: Settings.unkernelRelayEnabledKey) as? Bool ?? false
        }
        set {
            withMutation(keyPath: \.unkernelRelayEnabled) {
                defaults.set(newValue, forKey: Settings.unkernelRelayEnabledKey)
            }
        }
    }

    nonisolated static let unkernelRelayEnabledKey = "unkernel.relay.enabled"

    /// Whether remote MCP callers over Kernel Relay may execute `box_run` commands inside the VM. Defaults to `true`.
    public var unkernelRelayAllowRemoteBox: Bool {
        get {
            access(keyPath: \.unkernelRelayAllowRemoteBox)
            return defaults.object(forKey: Settings.unkernelRelayAllowRemoteBoxKey) as? Bool ?? true
        }
        set {
            withMutation(keyPath: \.unkernelRelayAllowRemoteBox) {
                defaults.set(newValue, forKey: Settings.unkernelRelayAllowRemoteBoxKey)
            }
        }
    }

    nonisolated static let unkernelRelayAllowRemoteBoxKey = "unkernel.relay.allowRemoteBox"

    /// Active LLM provider preset for `fx` inside Unkernel Linux (`cloud`, `apple-local`, or `mac-lan`). Defaults to `.appleLocal`.
    public var unkernelLLMPreset: UnkernelLLMProviderPreset {
        get {
            access(keyPath: \.unkernelLLMPreset)
            return defaults.string(forKey: Settings.unkernelLLMPresetKey)
                .flatMap(UnkernelLLMProviderPreset.init(rawValue:)) ?? .appleLocal
        }
        set {
            withMutation(keyPath: \.unkernelLLMPreset) {
                defaults.set(newValue.rawValue, forKey: Settings.unkernelLLMPresetKey)
            }
        }
    }

    nonisolated static let unkernelLLMPresetKey = "unkernel.llm.preset"

    /// Optional Mac / LAN OpenAI-compatible server base URL (e.g. `http://192.168.1.5:11434/v1`). Defaults to `""`.
    public var unkernelLANLLMURL: String {
        get {
            access(keyPath: \.unkernelLANLLMURL)
            return defaults.string(forKey: Settings.unkernelLANLLMURLKey) ?? ""
        }
        set {
            withMutation(keyPath: \.unkernelLANLLMURL) {
                defaults.set(newValue, forKey: Settings.unkernelLANLLMURLKey)
            }
        }
    }

    nonisolated static let unkernelLANLLMURLKey = "unkernel.llm.lanURL"

    /// Model identifier for the Mac / LAN OpenAI-compatible server. Defaults to `"qwen3-coder:30b"`.
    public var unkernelLANLLMModel: String {
        get {
            access(keyPath: \.unkernelLANLLMModel)
            return defaults.string(forKey: Settings.unkernelLANLLMModelKey) ?? "qwen3-coder:30b"
        }
        set {
            withMutation(keyPath: \.unkernelLANLLMModel) {
                defaults.set(newValue, forKey: Settings.unkernelLANLLMModelKey)
            }
        }
    }

    nonisolated static let unkernelLANLLMModelKey = "unkernel.llm.lanModel"

    /// Active cloud provider served via `/cloud/v1/*` when `unkernelLLMPreset == .cloud`. Defaults to `.openrouter`.
    public var unkernelCloudProvider: UnkernelCloudProvider {
        get {
            access(keyPath: \.unkernelCloudProvider)
            return defaults.string(forKey: Settings.unkernelCloudProviderKey)
                .flatMap(UnkernelCloudProvider.init(rawValue:)) ?? .openrouter
        }
        set {
            withMutation(keyPath: \.unkernelCloudProvider) {
                defaults.set(newValue.rawValue, forKey: Settings.unkernelCloudProviderKey)
            }
        }
    }

    nonisolated static let unkernelCloudProviderKey = "unkernel.llm.cloudProvider"

    /// Custom OpenAI-compatible HTTPS base URL used when `unkernelCloudProvider == .custom`. Defaults to `""`.
    public var unkernelCloudCustomURL: String {
        get {
            access(keyPath: \.unkernelCloudCustomURL)
            return defaults.string(forKey: Settings.unkernelCloudCustomURLKey) ?? ""
        }
        set {
            withMutation(keyPath: \.unkernelCloudCustomURL) {
                defaults.set(newValue, forKey: Settings.unkernelCloudCustomURLKey)
            }
        }
    }

    nonisolated static let unkernelCloudCustomURLKey = "unkernel.llm.cloudCustomURL"

    /// Observable revision bumped whenever any cloud provider API key is stored or cleared in Keychain.
    public private(set) var unkernelCloudKeyRevision: Int = 0

    /// Active model ID for the currently selected `unkernelCloudProvider` (persisted independently per provider).
    public var unkernelCloudModel: String {
        get {
            access(keyPath: \.unkernelCloudModel)
            return unkernelCloudModel(for: unkernelCloudProvider)
        }
        set {
            setUnkernelCloudModel(newValue, for: unkernelCloudProvider)
        }
    }

    /// Reads the remembered model ID for a specific cloud provider (falling back to that provider's default model).
    public func unkernelCloudModel(for provider: UnkernelCloudProvider) -> String {
        access(keyPath: \.unkernelCloudModel)
        let stored = defaults.string(forKey: provider.modelDefaultsKey)?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let stored, !stored.isEmpty {
            return stored
        }
        return provider.defaultModelID
    }

    /// Persists the selected model ID for a specific cloud provider.
    public func setUnkernelCloudModel(_ modelID: String, for provider: UnkernelCloudProvider) {
        let trimmed = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        withMutation(keyPath: \.unkernelCloudModel) {
            if trimmed.isEmpty {
                defaults.removeObject(forKey: provider.modelDefaultsKey)
            } else {
                defaults.set(trimmed, forKey: provider.modelDefaultsKey)
            }
        }
    }

    /// Reads the Keychain-stored API key for a specific cloud provider (isolated per provider).
    public func unkernelCloudAPIKey(for provider: UnkernelCloudProvider) -> String? {
        Settings.unkernelCloudAPIKey(in: keychain, for: provider)
    }

    /// Nonisolated Keychain reader for cloud provider API keys (for off-main callers and tests).
    nonisolated public static func unkernelCloudAPIKey(in keychain: Keychain, for provider: UnkernelCloudProvider) -> String? {
        let raw = keychain.string(for: provider.keychainAccount)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (raw?.isEmpty == false) ? raw : nil
    }

    /// Whether a non-empty API key is stored in Apple Keychain for `provider`.
    public func hasUnkernelCloudAPIKey(for provider: UnkernelCloudProvider) -> Bool {
        _ = unkernelCloudKeyRevision
        return unkernelCloudAPIKey(for: provider) != nil
    }

    /// Saves or deletes a cloud provider API key in Apple Keychain (never written to UserDefaults or `.fx/settings.json`).
    public func setUnkernelCloudAPIKey(_ key: String?, for provider: UnkernelCloudProvider) throws {
        let trimmed = key?.trimmingCharacters(in: .whitespacesAndNewlines)
        let valueToStore = (trimmed?.isEmpty == false) ? trimmed : nil
        try keychain.set(valueToStore, for: provider.keychainAccount)
        unkernelCloudKeyRevision &+= 1
    }

    /// Removes the stored API key for `provider` from Apple Keychain.
    public func clearUnkernelCloudAPIKey(for provider: UnkernelCloudProvider) {
        try? keychain.set(nil, for: provider.keychainAccount)
        unkernelCloudKeyRevision &+= 1
    }

    /// Assembles the in-memory `UnkernelCloudConfiguration` for the active (or specified) cloud provider.
    public func unkernelCloudConfiguration(
        for provider: UnkernelCloudProvider? = nil,
        apiKeyOverride: String? = nil
    ) -> UnkernelCloudConfiguration {
        let resolvedProvider = provider ?? unkernelCloudProvider
        let baseURL: URL?
        if resolvedProvider == .custom {
            let trimmed = unkernelCloudCustomURL.trimmingCharacters(in: .whitespacesAndNewlines)
            baseURL = trimmed.isEmpty ? nil : URL(string: trimmed)
        } else {
            baseURL = resolvedProvider.defaultBaseURL
        }
        let modelID = unkernelCloudModel(for: resolvedProvider)
        let key = apiKeyOverride ?? unkernelCloudAPIKey(for: resolvedProvider)
        return UnkernelCloudConfiguration(
            provider: resolvedProvider,
            baseURL: baseURL,
            modelID: modelID,
            apiKey: key
        )
    }

    /// Selected downloadable on-device MLX model identifier (e.g. `"ternary-bonsai-2-4b"`). Defaults to `""` (Apple built-in).
    public var localModelSelectedID: String {
        get {
            access(keyPath: \.localModelSelectedID)
            return defaults.string(forKey: Settings.localModelSelectedIDKey) ?? ""
        }
        set {
            withMutation(keyPath: \.localModelSelectedID) {
                defaults.set(newValue, forKey: Settings.localModelSelectedIDKey)
            }
        }
    }

    nonisolated static let localModelSelectedIDKey = "localModels.selectedID"

    /// Clamped KV context window for on-device MLX models when running `fx` (default 8192).
    public var localModelFxContextCap: Int {
        get {
            access(keyPath: \.localModelFxContextCap)
            let raw = defaults.integer(forKey: Settings.localModelFxContextCapKey)
            return raw > 0 ? raw : 8_192
        }
        set {
            let clamped = max(4_096, min(32_768, newValue))
            withMutation(keyPath: \.localModelFxContextCap) {
                defaults.set(clamped, forKey: Settings.localModelFxContextCapKey)
            }
        }
    }

    nonisolated static let localModelFxContextCapKey = "localModels.fxContextCap"

    /// Live Metal buffer cache limit in MiB (`MLX.Memory.cacheLimit`, default 32 MB, clamped 16...128 MB).
    public var localModelMetalCacheLimitMB: Int {
        get {
            access(keyPath: \.localModelMetalCacheLimitMB)
            let raw = defaults.integer(forKey: Settings.localModelMetalCacheLimitMBKey)
            return raw > 0 ? max(16, min(128, raw)) : 32
        }
        set {
            let clamped = max(16, min(128, newValue))
            withMutation(keyPath: \.localModelMetalCacheLimitMB) {
                defaults.set(clamped, forKey: Settings.localModelMetalCacheLimitMBKey)
            }
        }
    }

    nonisolated static let localModelMetalCacheLimitMBKey = "localModels.metalCacheLimitMB"

    /// Whether thinking/reasoning tokens are disabled by default for `fx` tool loops on downloaded MLX models.
    public var localModelFxDisableThinking: Bool {
        get {
            access(keyPath: \.localModelFxDisableThinking)
            return defaults.object(forKey: Settings.localModelFxDisableThinkingKey) as? Bool ?? true
        }
        set {
            withMutation(keyPath: \.localModelFxDisableThinking) {
                defaults.set(newValue, forKey: Settings.localModelFxDisableThinkingKey)
            }
        }
    }

    nonisolated static let localModelFxDisableThinkingKey = "localModels.fxDisableThinking"

    /// Whether GPU/unified-memory weights are unloaded when the app enters the background (weights stay on disk).
    public var localModelEvictOnBackground: Bool {
        get {
            access(keyPath: \.localModelEvictOnBackground)
            return defaults.object(forKey: Settings.localModelEvictOnBackgroundKey) as? Bool ?? true
        }
        set {
            withMutation(keyPath: \.localModelEvictOnBackground) {
                defaults.set(newValue, forKey: Settings.localModelEvictOnBackgroundKey)
            }
        }
    }

    nonisolated static let localModelEvictOnBackgroundKey = "localModels.evictOnBackground"

    /// Whether multi-GB model downloads may proceed over cellular/5G without prompting. Defaults to `false`.
    public var localModelAllowCellular: Bool {
        get {
            access(keyPath: \.localModelAllowCellular)
            return defaults.object(forKey: Settings.localModelAllowCellularKey) as? Bool ?? false
        }
        set {
            withMutation(keyPath: \.localModelAllowCellular) {
                defaults.set(newValue, forKey: Settings.localModelAllowCellularKey)
            }
        }
    }

    nonisolated static let localModelAllowCellularKey = "localModels.allowCellular"

    /// Whether floating watch controls stay visible while watching a stream in fullscreen.
    /// Defaults to `true` so controls (and the hide-buttons toggle) are discoverable on first entry;
    /// tapping the video or toggling Show/Hide Buttons updates and remembers the user's choice.
    public var twitchFullscreenShowButtons: Bool {
        get {
            access(keyPath: \.twitchFullscreenShowButtons)
            return defaults.object(forKey: Settings.twitchFullscreenShowButtonsKey) as? Bool ?? true
        }
        set {
            withMutation(keyPath: \.twitchFullscreenShowButtons) {
                defaults.set(newValue, forKey: Settings.twitchFullscreenShowButtonsKey)
            }
        }
    }

    nonisolated static let twitchFullscreenShowButtonsKey = "twitch.fullscreenShowButtons"

    /// Current MLX inference policy assembled from persisted settings.
    public var localModelInferenceOptions: LocalModelInferenceOptions {
        LocalModelInferenceOptions(
            contextCap: localModelFxContextCap,
            metalCacheLimitMB: localModelMetalCacheLimitMB,
            disableThinkingForFx: localModelFxDisableThinking,
            evictOnBackground: localModelEvictOnBackground
        )
    }

    /// Whether Cobalt keeps the screen awake while an Unkernel PTY, command, ACP session, or rootfs download is active. Defaults to `true`.
    public var unkernelKeepScreenAwake: Bool {
        get {
            access(keyPath: \.unkernelKeepScreenAwake)
            return defaults.object(forKey: Settings.unkernelKeepScreenAwakeKey) as? Bool ?? true
        }
        set {
            withMutation(keyPath: \.unkernelKeepScreenAwake) {
                defaults.set(newValue, forKey: Settings.unkernelKeepScreenAwakeKey)
            }
        }
    }

    nonisolated static let unkernelKeepScreenAwakeKey = "unkernel.keepScreenAwake"

    // MARK: share sheet and photos album (CONTRACT-SYNC.md section 4)

    /// "continue in background automatically": a link shared into the sheet closes it by itself after
    /// `autoContinueSeconds`. App-group defaults, so the extension reads them. On by default.
    public var autoContinue: Bool {
        get {
            access(keyPath: \.autoContinue)
            return defaults.object(forKey: "autoContinue") as? Bool ?? true
        }
        set { withMutation(keyPath: \.autoContinue) { defaults.set(newValue, forKey: "autoContinue") } }
    }

    /// The wait before the sheet closes: one of `autoContinueChoices`; anything else reads as 5.
    public var autoContinueSeconds: Int {
        get {
            access(keyPath: \.autoContinueSeconds)
            let s = defaults.integer(forKey: "autoContinueSeconds")
            return Settings.autoContinueChoices.contains(s) ? s : 5
        }
        set { withMutation(keyPath: \.autoContinueSeconds) { defaults.set(newValue, forKey: "autoContinueSeconds") } }
    }

    nonisolated public static let autoContinueChoices: [Int] = [3, 5, 10]

    /// "save to a photos album": OFF until the owner turns it on (CONTRACT-OFFLINE.md decision 13, owner's
    /// call 2026-10-06: kept videos live in Files, so new saves no longer go to Photos by themselves; the
    /// manual "save to photos" stays, and nothing already in the album is touched). Before 2026-10-06 an
    /// install with no stored value read ON. That needs no migration: only `PhotosSync.enable()` and
    /// `disable()` (the owner's own taps) ever wrote this key, so a stored `true` is always an explicit
    /// "on" (it stays on) and a stored `false` an explicit "off", while an install that never touched the
    /// toggle has no value and now reads off. The system's permission prompt appears when the owner turns
    /// it on, not at launch. Kept as a key so it can be switched back on.
    public var photosAlbumSync: Bool {
        get {
            access(keyPath: \.photosAlbumSync)
            return defaults.object(forKey: "photosAlbumSync") as? Bool ?? false
        }
        set { withMutation(keyPath: \.photosAlbumSync) { defaults.set(newValue, forKey: "photosAlbumSync") } }
    }

    /// "lock with face id" (APP-API-CONTRACT 37.7): opening the hidden album asks for Face ID / Touch ID / the device
    /// passcode each time. On by default; an install that never touched the switch has no value and reads on. Stored on
    /// this device only ("hidden.lock", app-group defaults).
    public var hiddenLock: Bool {
        get {
            access(keyPath: \.hiddenLock)
            return defaults.object(forKey: "hidden.lock") as? Bool ?? true
        }
        set { withMutation(keyPath: \.hiddenLock) { defaults.set(newValue, forKey: "hidden.lock") } }
    }

    /// The hidden posts this device knows of (`HiddenIndex`, APP-API-CONTRACT 37.7), kept in the app-group defaults
    /// ("hidden.index") so the device lists can leave a hidden post's offline copy out before any network answered.
    /// Cleared on a server change (`LibraryModel.reset`).
    public var hiddenIndex: HiddenIndex {
        get {
            access(keyPath: \.hiddenIndex)
            if let cached = hiddenIndexCache { return cached }
            let loaded = defaults.data(forKey: "hidden.index").flatMap { try? JSONDecoder().decode(HiddenIndex.self, from: $0) } ?? HiddenIndex()
            hiddenIndexCache = loaded
            return loaded
        }
        set {
            withMutation(keyPath: \.hiddenIndex) {
                hiddenIndexCache = newValue
                if newValue.isEmpty { defaults.removeObject(forKey: "hidden.index") }
                else if let data = try? JSONEncoder().encode(newValue) { defaults.set(data, forKey: "hidden.index") }
            }
        }
    }

    /// "include webps": on by default (PhotoKit keeps them as stills; the settings footnote says so). Turned
    /// on later, it applies to webps kept from then on.
    public var photosSyncWebps: Bool {
        get {
            access(keyPath: \.photosSyncWebps)
            return defaults.object(forKey: "photosSyncWebps") as? Bool ?? true
        }
        set { withMutation(keyPath: \.photosSyncWebps) { defaults.set(newValue, forKey: "photosSyncWebps") } }
    }

    // MARK: save to a folder (the Mac; retired in wave M)

    /// The old "save to a folder" switch (macOS). `FolderSync` is gone (CONTRACT-OFFLINE.md 13.3): nothing reads this to
    /// copy any more. Adoption reads the stored value once, to know whether a file FolderSync had not yet copied was on its
    /// way (on unless the owner turned it off). Kept for that and for a downgrade.
    public var folderSync: Bool {
        get {
            access(keyPath: \.folderSync)
            return defaults.object(forKey: "folderSync") as? Bool ?? true
        }
        set { withMutation(keyPath: \.folderSync) { defaults.set(newValue, forKey: "folderSync") } }
    }

    // MARK: diagnostics

    /// "send crash reports and logs to your server": on by default (it is the owner's own server). Off
    /// keeps the log on the device and sends nothing. App-group defaults.
    public var sendTelemetry: Bool {
        get {
            access(keyPath: \.sendTelemetry)
            // a DEBUG sandbox run (`-cobaltSandboxRoot`) sends nothing to the owner's server unless it is switched on there
            return defaults.object(forKey: "sendTelemetry") as? Bool ?? (AppGroup.sandboxRoot == nil)
        }
        set { withMutation(keyPath: \.sendTelemetry) { defaults.set(newValue, forKey: "sendTelemetry") } }
    }

    /// "record sessions" (APP-API-CONTRACT 58): PostHog session replay on iPhone and iPad, with all media masked. On by
    /// default; only matters while `sendTelemetry` is on and the server names a PostHog project. Off keeps PostHog's
    /// events and stops the recordings. App-group defaults.
    public var recordSessions: Bool {
        get {
            access(keyPath: \.recordSessions)
            return defaults.object(forKey: "recordSessions") as? Bool ?? true
        }
        set { withMutation(keyPath: \.recordSessions) { defaults.set(newValue, forKey: "recordSessions") } }
    }

    /// "library sync": the on-device library and its outbox (`SyncFeature`). Off by default. Read once
    /// at launch, so a change takes effect the next time the app opens.
    public var syncEngine: Bool {
        get {
            access(keyPath: \.syncEngine)
            return SyncFeature.isEnabled(defaults)
        }
        set { withMutation(keyPath: \.syncEngine) { defaults.set(newValue, forKey: SyncFeature.defaultsKey) } }
    }

    // MARK: key and server

    /// The stored key, only while it belongs to the current server (see `hasAPIKey`).
    public func apiKey() -> String? { Settings.apiKey(in: keychain, forServer: serverURL) }

    /// The key stored in `keychain`, when it was pasted for `server`'s host (and port). Every live
    /// client reads through this, so a key never reaches a server it was not pasted for.
    nonisolated public static func apiKey(in keychain: Keychain, forServer server: URL) -> String? {
        guard let key = keychain.string(for: keyAccount) else { return nil }
        let owner = keychain.string(for: keyHostAccount) ?? keyScope(of: defaultServer)
        return owner == keyScope(of: server) ? key : nil
    }

    /// "host" or "host:port", lowercased: what a key is bound to.
    nonisolated static func keyScope(of url: URL) -> String {
        let host = (url.host(percentEncoded: false) ?? url.absoluteString).lowercased()
        return url.port.map { "\(host):\($0)" } ?? host
    }

    /// Binds the key to the server that is set right now.
    public func setAPIKey(pasted text: String) throws(KeyInputError) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard trimmed.count == 36, UUID(uuidString: trimmed) != nil else { throw .notAKey }
        let previousKey = keychain.string(for: Settings.keyAccount)
        let previousHost = keychain.string(for: Settings.keyHostAccount)
        do {
            try keychain.set(trimmed, for: Settings.keyAccount)
            try keychain.set(Settings.keyScope(of: serverURL), for: Settings.keyHostAccount)
        } catch {
            // the key is fine, the device would not keep it: put back what was there, say so
            try? keychain.set(previousKey, for: Settings.keyAccount)
            try? keychain.set(previousHost, for: Settings.keyHostAccount)
            throw .couldNotSave
        }
        answerKey(true)
    }

    public func clearAPIKey() {
        try? keychain.set(nil, for: Settings.keyAccount)
        try? keychain.set(nil, for: Settings.keyHostAccount)
        answerKey(false)
    }

    /// First http(s) URL in the text, path dropped.
    public func setServer(pasted text: String) throws(ServerInputError) {
        guard let found = LinkInfo.firstLink(in: text),
              var comps = URLComponents(url: found, resolvingAgainstBaseURL: false),
              let host = comps.host, !host.isEmpty
        else { throw .notAURL }
        comps.path = ""
        comps.query = nil
        comps.fragment = nil
        comps.user = nil
        comps.password = nil
        guard let url = comps.url else { throw .notAURL }
        defaults.set(url.absoluteString, forKey: "serverURL")
        serverURL = url
        answerKey(Settings.apiKey(in: keychain, forServer: url) != nil)
        if defaults.bool(forKey: FinderBridge.enabledDefaultsKey) {
            FinderBridge.noteServer(url)
            FinderLibraryEvents.noteRefresh()
        }
    }

    /// The Finder sidebar switch (Mac). Stored in this process's defaults, not the app group: opening the
    /// group is what raises the macOS prompt, and that waits until the switch is turned on.
    public var finderSidebarEnabled: Bool {
        get { defaults.bool(forKey: FinderBridge.enabledDefaultsKey) }
        set { defaults.set(newValue, forKey: FinderBridge.enabledDefaultsKey) }
    }

    public func resetServer() {
        defaults.removeObject(forKey: "serverURL")
        serverURL = Settings.defaultServer
        answerKey(Settings.apiKey(in: keychain, forServer: serverURL) != nil)
        if defaults.bool(forKey: FinderBridge.enabledDefaultsKey) {
            FinderBridge.noteServer(serverURL)
            FinderLibraryEvents.noteRefresh()
        }
    }
}

// MARK: - Last known server

extension Settings {
    private struct KnownCapabilities: Codable {
        var server: String
        var capabilities: Capabilities
    }

    nonisolated static let knownCapabilitiesKey = "server.lastCapabilities"

    /// What the current server last answered, so a launch draws the tabs and controls it had instead of growing
    /// them when `/capabilities` answers. Nil for another server, or when nothing was stored.
    var knownCapabilities: Capabilities? {
        guard let data = defaults.data(forKey: Settings.knownCapabilitiesKey),
              let known = try? JSONDecoder().decode(KnownCapabilities.self, from: data),
              known.server == serverURL.absoluteString
        else { return nil }
        return known.capabilities
    }

    /// The link to hand out for a public file, by what the current server last said: its rich link page when the server
    /// has them (APP-API-CONTRACT 22), else the file's URL. For the extensions, which have no app model.
    public func shareLink(for url: URL) -> URL { (knownCapabilities ?? .unknown).shareLink(for: url) }

    /// Remembers a cobalt's answer for the current server; anything else (not cobalt, unreachable) keeps or clears it.
    func remember(_ caps: Capabilities) {
        switch caps.kind {
        case .fork, .legacyFork, .plainCobalt:
            let known = KnownCapabilities(server: serverURL.absoluteString, capabilities: caps)
            if let data = try? JSONEncoder().encode(known) { defaults.set(data, forKey: Settings.knownCapabilitiesKey) }
        case .notCobalt:
            defaults.removeObject(forKey: Settings.knownCapabilitiesKey)
        case .unreachable:
            break
        }
    }
}
