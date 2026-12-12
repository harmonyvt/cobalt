import Foundation

// MARK: - Persisted Local AI (`fx`) Thread Model

/// One persisted local AI (`fx acp`) conversation thread stored under Application Support.
public struct UnkernelFxThread: Sendable, Equatable, Identifiable, Codable {
    public static let defaultTitle = "new fx chat"

    public let id: String
    public var title: String
    public var hasCustomTitle: Bool
    public var createdAt: Date
    public var updatedAt: Date
    public var messages: [UnkernelACPMessage]
    public var lastModelLabel: String?
    public var lastPreset: UnkernelLLMProviderPreset?
    public var cwd: String
    public var acpSessionId: String?
    public var lastError: String?

    public init(
        id: String = UUID().uuidString.lowercased(),
        title: String = UnkernelFxThread.defaultTitle,
        hasCustomTitle: Bool = false,
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        messages: [UnkernelACPMessage] = [],
        lastModelLabel: String? = nil,
        lastPreset: UnkernelLLMProviderPreset? = nil,
        cwd: String = "/mnt/io",
        acpSessionId: String? = nil,
        lastError: String? = nil
    ) {
        self.id = id
        self.title = title
        self.hasCustomTitle = hasCustomTitle
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.messages = messages
        self.lastModelLabel = lastModelLabel
        self.lastPreset = lastPreset
        self.cwd = cwd
        self.acpSessionId = acpSessionId
        self.lastError = lastError
    }

    /// Display-ready title falling back to `defaultTitle` when empty.
    public var displayTitle: String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? Self.defaultTitle : trimmed
    }

    /// Compact single-line preview snippet from the latest meaningful message, tool call, or error.
    public var previewText: String {
        for message in messages.reversed() {
            let cleaned = Self.collapseWhitespace(message.text)
            if !cleaned.isEmpty {
                return Self.truncate(cleaned, maxLength: 140)
            }
            if let lastTool = message.toolCalls.last {
                let toolText = Self.collapseWhitespace(lastTool.title)
                if !toolText.isEmpty {
                    return Self.truncate(toolText, maxLength: 140)
                }
            }
            let thought = Self.collapseWhitespace(message.thought)
            if !thought.isEmpty {
                return Self.truncate(thought, maxLength: 140)
            }
        }
        if let err = lastError {
            let cleaned = Self.collapseWhitespace(err)
            if !cleaned.isEmpty {
                return Self.truncate(cleaned, maxLength: 140)
            }
        }
        return ""
    }

    /// Concise badge label for the model/preset last used in this thread.
    public var modelBadgeLabel: String? {
        if let label = lastModelLabel?.trimmingCharacters(in: .whitespacesAndNewlines), !label.isEmpty {
            return label
        }
        guard let preset = lastPreset else { return nil }
        switch preset {
        case .appleLocal: return "apple local"
        case .onDeviceMLX: return "local mlx"
        case .macLan: return "mac lan"
        case .cloud: return "cloud"
        }
    }

    public var isEmpty: Bool {
        messages.isEmpty && (lastError?.isEmpty ?? true)
    }

    /// Derives a concise, readable thread title from the first user prompt.
    public static func autoTitle(from prompt: String, maxLength: Int = 52) -> String {
        var cleaned = collapseWhitespace(prompt)
        // Strip leading markdown heading / bullet prefixes if present.
        while let first = cleaned.first, first == "#" || first == ">" || first == "-" || first == "*" {
            cleaned.removeFirst()
            cleaned = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !cleaned.isEmpty else { return defaultTitle }
        return truncate(cleaned, maxLength: maxLength)
    }

    /// Normalizes a user-supplied thread title, returning `nil` if blank.
    public static func cleanTitle(_ raw: String, maxLength: Int = 80) -> String? {
        let collapsed = collapseWhitespace(raw)
        guard !collapsed.isEmpty else { return nil }
        if collapsed.count <= maxLength {
            return collapsed
        }
        return String(collapsed.prefix(maxLength)).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func collapseWhitespace(_ text: String) -> String {
        text.components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    private static func truncate(_ text: String, maxLength: Int) -> String {
        guard maxLength > 1, text.count > maxLength else { return text }
        let limitIndex = text.index(text.startIndex, offsetBy: maxLength - 1)
        let prefix = String(text[..<limitIndex])
        if let lastSpace = prefix.lastIndex(of: " "),
           prefix.distance(from: prefix.startIndex, to: lastSpace) >= max(8, maxLength / 2)
        {
            return String(prefix[..<lastSpace]).trimmingCharacters(in: .whitespacesAndNewlines) + "…"
        }
        return prefix.trimmingCharacters(in: .whitespacesAndNewlines) + "…"
    }
}

// MARK: - Threads Snapshot

/// Immutable, equality-gated snapshot published by `UnkernelFxThreadStore` (ARCHITECTURE.md Rule 2).
public struct UnkernelFxThreadsSnapshot: Sendable, Equatable {
    public var threads: [UnkernelFxThread]
    public var activeThreadId: String?
    public var isLoaded: Bool

    public static let initial = UnkernelFxThreadsSnapshot()

    public init(
        threads: [UnkernelFxThread] = [],
        activeThreadId: String? = nil,
        isLoaded: Bool = false
    ) {
        self.threads = threads
        self.activeThreadId = activeThreadId
        self.isLoaded = isLoaded
    }

    public var activeThread: UnkernelFxThread? {
        guard let activeThreadId else { return nil }
        return threads.first(where: { $0.id == activeThreadId })
    }
}

// MARK: - Durable Off-Main Thread Store Actor

/// Durable, atomic JSON-backed actor storing multiple Local AI (`fx acp`) threads under Application Support.
///
/// All disk I/O and JSON encoding/decoding stay strictly off the main thread (`ARCHITECTURE.md` Rule 1),
/// publishing equality-gated `UnkernelFxThreadsSnapshot` values (`Rule 2`).
public actor UnkernelFxThreadStore {
    public enum StorageMode: Sendable, Equatable {
        case defaultDisk
        case customDisk(URL)
        case inMemory
    }

    private struct PersistedPayload: Codable {
        static let currentSchemaVersion = 1

        var schemaVersion: Int
        var activeThreadId: String?
        var threads: [UnkernelFxThread]
    }

    private let storageMode: StorageMode
    private let now: @Sendable () -> Date

    private var snapshot: UnkernelFxThreadsSnapshot = .initial
    private var lastPublishedSnapshot: UnkernelFxThreadsSnapshot?
    private var continuations: [UUID: AsyncStream<UnkernelFxThreadsSnapshot>.Continuation] = [:]
    private var resolvedDiskURL: URL?

    public init(
        storageMode: StorageMode = .defaultDisk,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.storageMode = storageMode
        self.now = now
    }

    public init(
        storageURL: URL,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.storageMode = .customDisk(storageURL)
        self.now = now
    }

    /// Ephemeral in-memory store for previews and isolated unit tests.
    public static func inMemory(
        now: @escaping @Sendable () -> Date = { Date() }
    ) -> UnkernelFxThreadStore {
        UnkernelFxThreadStore(storageMode: .inMemory, now: now)
    }

    // MARK: - Snapshots

    public func currentSnapshot() -> UnkernelFxThreadsSnapshot {
        snapshot
    }

    /// Equality-gated stream of immutable `UnkernelFxThreadsSnapshot` values (`bufferingNewest(1)`).
    public func snapshots() -> AsyncStream<UnkernelFxThreadsSnapshot> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<UnkernelFxThreadsSnapshot>.makeStream(bufferingPolicy: .bufferingNewest(1))
        continuations[id] = continuation
        continuation.yield(snapshot)
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeSubscriber(id) }
        }
        return stream
    }

    // MARK: - Load & Persist

    /// Loads persisted threads from disk once (idempotent if already loaded).
    @discardableResult
    public func loadIfNeeded() async -> UnkernelFxThreadsSnapshot {
        if snapshot.isLoaded {
            return snapshot
        }
        return await reload()
    }

    /// Reads persisted threads from disk (or marks loaded for in-memory mode), sanitizing any interrupted streams.
    @discardableResult
    public func reload() async -> UnkernelFxThreadsSnapshot {
        MainThreadGuard.assertOffMain()

        guard let url = resolveStorageURL() else {
            snapshot.isLoaded = true
            publishSnapshot()
            return snapshot
        }

        let loadedPayload: PersistedPayload? = EngineClock.measure("unkernel.fx_threads.load") {
            guard FileManager.default.fileExists(atPath: url.path) else { return nil }
            guard let data = try? Data(contentsOf: url), !data.isEmpty else { return nil }
            let decoder = Self.makeDecoder()
            return try? decoder.decode(PersistedPayload.self, from: data)
        }

        if let payload = loadedPayload {
            let sanitized = payload.threads.map(Self.sanitizingPersistedThread)
            let sorted = Self.sortedThreads(sanitized)
            let validActiveId: String?
            if let savedActive = payload.activeThreadId, sorted.contains(where: { $0.id == savedActive }) {
                validActiveId = savedActive
            } else {
                validActiveId = sorted.first?.id
            }
            snapshot = UnkernelFxThreadsSnapshot(
                threads: sorted,
                activeThreadId: validActiveId,
                isLoaded: true
            )
        } else {
            snapshot.isLoaded = true
        }

        publishSnapshot()
        return snapshot
    }

    /// Forces an atomic write of the current in-memory state to disk.
    public func flush() async {
        MainThreadGuard.assertOffMain()
        saveToDiskIfConfigured()
    }

    // MARK: - CRUD Operations

    /// Creates a new thread, marks it active, and persists immediately.
    @discardableResult
    public func createThread(
        title: String? = nil,
        cwd: String = "/mnt/io",
        preset: UnkernelLLMProviderPreset? = nil,
        modelLabel: String? = nil
    ) async -> UnkernelFxThread {
        MainThreadGuard.assertOffMain()
        if !snapshot.isLoaded {
            _ = await reload()
        }

        let timestamp = now()
        let cleanedTitle = title.flatMap { UnkernelFxThread.cleanTitle($0) }
        let thread = UnkernelFxThread(
            id: UUID().uuidString.lowercased(),
            title: cleanedTitle ?? UnkernelFxThread.defaultTitle,
            hasCustomTitle: cleanedTitle != nil,
            createdAt: timestamp,
            updatedAt: timestamp,
            messages: [],
            lastModelLabel: modelLabel,
            lastPreset: preset,
            cwd: cwd.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "/mnt/io" : cwd,
            acpSessionId: nil,
            lastError: nil
        )

        snapshot.threads.insert(thread, at: 0)
        snapshot.threads = Self.sortedThreads(snapshot.threads)
        snapshot.activeThreadId = thread.id
        snapshot.isLoaded = true
        saveToDiskIfConfigured()
        publishSnapshot()
        return thread
    }

    /// Selects an existing thread as active and persists the selection.
    @discardableResult
    public func selectThread(id: String) async -> UnkernelFxThread? {
        MainThreadGuard.assertOffMain()
        if !snapshot.isLoaded {
            _ = await reload()
        }
        guard let thread = snapshot.threads.first(where: { $0.id == id }) else {
            return nil
        }
        if snapshot.activeThreadId != id {
            snapshot.activeThreadId = id
            saveToDiskIfConfigured()
            publishSnapshot()
        }
        return thread
    }

    /// Updates an existing thread (or lazily creates one on first content) with the latest ACP state and saves atomically.
    @discardableResult
    public func upsertThreadState(
        threadId: String?,
        messages: [UnkernelACPMessage],
        acpSessionId: String?,
        cwd: String,
        lastError: String?,
        preset: UnkernelLLMProviderPreset?,
        modelLabel: String?,
        preserveEmpty: Bool = false
    ) async -> UnkernelFxThread? {
        MainThreadGuard.assertOffMain()
        if !snapshot.isLoaded {
            _ = await reload()
        }

        let normalizedCwd = cwd.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "/mnt/io" : cwd
        let targetId = threadId ?? snapshot.activeThreadId

        if let targetId, let index = snapshot.threads.firstIndex(where: { $0.id == targetId }) {
            var updated = snapshot.threads[index]
            let contentChanged = updated.messages != messages || updated.lastError != lastError
            let sessionChanged = (acpSessionId != nil && updated.acpSessionId != acpSessionId)
            let cwdChanged = updated.cwd != normalizedCwd
            let presetChanged = (preset != nil && updated.lastPreset != preset)
            let modelChanged = (modelLabel != nil && updated.lastModelLabel != modelLabel)

            updated.messages = messages
            updated.lastError = lastError
            if let acpSessionId, !acpSessionId.isEmpty {
                updated.acpSessionId = acpSessionId
            }
            updated.cwd = normalizedCwd
            if let preset {
                updated.lastPreset = preset
            }
            if let modelLabel, !modelLabel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                updated.lastModelLabel = modelLabel
            }

            // Auto-title once from the first user prompt if the user hasn't explicitly renamed the thread.
            var titleChanged = false
            if !updated.hasCustomTitle,
               (updated.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || updated.title == UnkernelFxThread.defaultTitle),
               let firstUserText = messages.first(where: { $0.role == .user && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })?.text
            {
                let generated = UnkernelFxThread.autoTitle(from: firstUserText)
                if generated != updated.title {
                    updated.title = generated
                    titleChanged = true
                }
            }

            if contentChanged || titleChanged {
                updated.updatedAt = now()
            }

            let anythingChanged = contentChanged || sessionChanged || cwdChanged || presetChanged || modelChanged || titleChanged
            if anythingChanged {
                snapshot.threads[index] = updated
                snapshot.threads = Self.sortedThreads(snapshot.threads)
                saveToDiskIfConfigured()
                publishSnapshot()
            }
            return updated
        }

        // No existing thread yet: only lazily create one if there is actual content or caller asked to preserve empty.
        guard !messages.isEmpty || (lastError?.isEmpty == false) || preserveEmpty else {
            return nil
        }

        let timestamp = now()
        let autoTitle: String
        if let firstUserText = messages.first(where: { $0.role == .user && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })?.text {
            autoTitle = UnkernelFxThread.autoTitle(from: firstUserText)
        } else {
            autoTitle = UnkernelFxThread.defaultTitle
        }

        let created = UnkernelFxThread(
            id: targetId ?? UUID().uuidString.lowercased(),
            title: autoTitle,
            hasCustomTitle: false,
            createdAt: timestamp,
            updatedAt: timestamp,
            messages: messages,
            lastModelLabel: modelLabel,
            lastPreset: preset,
            cwd: normalizedCwd,
            acpSessionId: acpSessionId,
            lastError: lastError
        )
        snapshot.threads.insert(created, at: 0)
        snapshot.threads = Self.sortedThreads(snapshot.threads)
        snapshot.activeThreadId = created.id
        snapshot.isLoaded = true
        saveToDiskIfConfigured()
        publishSnapshot()
        return created
    }

    /// Renames a thread and marks it as custom-titled so auto-titling never overwrites the user's title.
    @discardableResult
    public func renameThread(id: String, title: String) async -> UnkernelFxThread? {
        MainThreadGuard.assertOffMain()
        if !snapshot.isLoaded {
            _ = await reload()
        }
        guard let cleaned = UnkernelFxThread.cleanTitle(title),
              let index = snapshot.threads.firstIndex(where: { $0.id == id })
        else {
            return nil
        }

        var updated = snapshot.threads[index]
        updated.title = cleaned
        updated.hasCustomTitle = true
        snapshot.threads[index] = updated
        saveToDiskIfConfigured()
        publishSnapshot()
        return updated
    }

    /// Deletes a thread and returns the newly selected active thread (if any remain).
    @discardableResult
    public func deleteThread(id: String) async -> UnkernelFxThread? {
        MainThreadGuard.assertOffMain()
        if !snapshot.isLoaded {
            _ = await reload()
        }
        let wasActive = snapshot.activeThreadId == id
        let beforeCount = snapshot.threads.count
        snapshot.threads.removeAll { $0.id == id }
        guard snapshot.threads.count != beforeCount else {
            return snapshot.activeThread
        }

        if wasActive {
            snapshot.activeThreadId = snapshot.threads.first?.id
        }
        saveToDiskIfConfigured()
        publishSnapshot()
        return snapshot.activeThread
    }

    /// Returns the thread with the given `id`, if present.
    public func thread(id: String) -> UnkernelFxThread? {
        snapshot.threads.first(where: { $0.id == id })
    }

    // MARK: - Internal Helpers

    private func resolveStorageURL() -> URL? {
        if let resolvedDiskURL {
            return resolvedDiskURL
        }
        switch storageMode {
        case .inMemory:
            return nil
        case let .customDisk(url):
            resolvedDiskURL = url
            return url
        case .defaultDisk:
            let base = (try? FileManager.default.url(
                for: .applicationSupportDirectory,
                in: .userDomainMask,
                appropriateFor: nil,
                create: true
            )) ?? FileManager.default.temporaryDirectory
            let url = base
                .appendingPathComponent("cobalt", isDirectory: true)
                .appendingPathComponent("fx-threads.json", isDirectory: false)
            resolvedDiskURL = url
            return url
        }
    }

    private func saveToDiskIfConfigured() {
        guard let url = resolveStorageURL() else { return }
        let payload = PersistedPayload(
            schemaVersion: PersistedPayload.currentSchemaVersion,
            activeThreadId: snapshot.activeThreadId,
            threads: snapshot.threads
        )
        EngineClock.measure("unkernel.fx_threads.save") {
            let parent = url.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
            let encoder = Self.makeEncoder()
            guard let data = try? encoder.encode(payload) else { return }
            try? data.write(to: url, options: [.atomic])
        }
    }

    private func publishSnapshot() {
        guard lastPublishedSnapshot != snapshot else { return }
        lastPublishedSnapshot = snapshot
        for continuation in continuations.values {
            continuation.yield(snapshot)
        }
    }

    private func removeSubscriber(_ id: UUID) {
        continuations.removeValue(forKey: id)
    }

    private static func sanitizingPersistedThread(_ thread: UnkernelFxThread) -> UnkernelFxThread {
        var copy = thread
        for idx in copy.messages.indices where copy.messages[idx].isStreaming {
            copy.messages[idx].isStreaming = false
        }
        return copy
    }

    private static func sortedThreads(_ threads: [UnkernelFxThread]) -> [UnkernelFxThread] {
        threads.sorted { lhs, rhs in
            if lhs.updatedAt != rhs.updatedAt {
                return lhs.updatedAt > rhs.updatedAt
            }
            if lhs.createdAt != rhs.createdAt {
                return lhs.createdAt > rhs.createdAt
            }
            return lhs.id < rhs.id
        }
    }

    private static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }

    private static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}
