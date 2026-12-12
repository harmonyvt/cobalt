import Foundation
import Observation

/// Display-only `@MainActor @Observable` store over `UnkernelACPClient` and `UnkernelFxThreadStore`
/// (`ARCHITECTURE.md` Rules 1, 2 & 9).
///
/// Subscribes to `client.snapshots()` and `threadStore.snapshots()` with strict equality gating so unchanged
/// snapshots never invalidate SwiftUI views, and persists local AI (`fx`) threads off-main automatically on
/// send, turn completion, error, thread switch, and app background/resign.
/// Exposed directly on `UnkernelStore` as `unkernelStore.acp`.
@MainActor
@Observable
public final class UnkernelACPStore {
    public private(set) var snapshot: UnkernelACPSnapshot
    public private(set) var threadsSnapshot: UnkernelFxThreadsSnapshot
    public let client: UnkernelACPClient
    public let threadStore: UnkernelFxThreadStore

    /// Saved threads sorted newest-updated first.
    public var threads: [UnkernelFxThread] { threadsSnapshot.threads }
    /// Currently selected thread identifier, if any.
    public var activeThreadId: String? { threadsSnapshot.activeThreadId }
    /// Currently selected thread value, if any.
    public var activeThread: UnkernelFxThread? { threadsSnapshot.activeThread }

    @ObservationIgnored private var observeTask: Task<Void, Never>?
    @ObservationIgnored private var threadsObserveTask: Task<Void, Never>?
    @ObservationIgnored private var lifecycleAdapter: UnkernelLifecycleAdapter?
    @ObservationIgnored private var activePreset: UnkernelLLMProviderPreset?
    @ObservationIgnored private var activeModelLabel: String?
    @ObservationIgnored private var didRestoreInitialThread = false
    @ObservationIgnored private var threadGeneration = 0

    public init(
        client: UnkernelACPClient,
        threadStore: UnkernelFxThreadStore = .inMemory(),
        initialSnapshot: UnkernelACPSnapshot = .initial,
        initialThreadsSnapshot: UnkernelFxThreadsSnapshot = .initial
    ) {
        self.client = client
        self.threadStore = threadStore
        self.snapshot = initialSnapshot
        self.threadsSnapshot = initialThreadsSnapshot
    }

    public convenience init(
        engine: UnkernelEngine,
        llmServer: UnkernelLLMServer? = nil,
        threadStore: UnkernelFxThreadStore = .inMemory(),
        initialSnapshot: UnkernelACPSnapshot = .initial,
        initialThreadsSnapshot: UnkernelFxThreadsSnapshot = .initial
    ) {
        self.init(
            client: UnkernelACPClient(engine: engine, llmServer: llmServer),
            threadStore: threadStore,
            initialSnapshot: initialSnapshot,
            initialThreadsSnapshot: initialThreadsSnapshot
        )
    }

    /// Registers once with `AppLifecycle` (`.work` order) to flush the active thread on background/resign/terminate.
    public func registerLifecycle(with lifecycle: AppLifecycle? = nil) {
        guard lifecycleAdapter == nil else { return }
        let adapter = UnkernelLifecycleAdapter(
            onLifecycle: { [weak self] event, _ in
                guard let self else { return }
                switch event {
                case .willResignActive, .didEnterBackground, .willTerminate:
                    Task { await self.persistCurrentThread() }
                #if os(macOS)
                case .hidden:
                    Task { await self.persistCurrentThread() }
                #endif
                default:
                    break
                }
            },
            onPurge: { _ in }
        )
        lifecycleAdapter = adapter
        let target = lifecycle ?? AppLifecycle.shared
        target.register(adapter, order: .work)
    }

    /// Updates the current model metadata stamped onto newly created or updated threads.
    public func updateModelContext(preset: UnkernelLLMProviderPreset, modelLabel: String?) {
        activePreset = preset
        if let label = modelLabel?.trimmingCharacters(in: .whitespacesAndNewlines), !label.isEmpty {
            activeModelLabel = label
        } else {
            activeModelLabel = nil
        }
    }

    /// Begins observing `client.snapshots()` and `threadStore.snapshots()` with equality-gated updates.
    public func startObserving() {
        if observeTask == nil {
            let acpClient = client
            observeTask = Task { [weak self] in
                let stream = await acpClient.snapshots()
                for await next in stream {
                    guard let self, !Task.isCancelled else { break }
                    if next != self.snapshot {
                        let previous = self.snapshot
                        self.snapshot = next
                        let shouldAutoPersist = next.messages.count != previous.messages.count
                            || (previous.isActive && !next.isActive)
                            || next.lastError != previous.lastError
                        if shouldAutoPersist, (!next.messages.isEmpty || next.lastError != nil) {
                            let generation = self.threadGeneration
                            let targetThreadId = self.threadsSnapshot.activeThreadId
                            Task { [weak self] in
                                await self?.persistSnapshot(next, expectedGeneration: generation, threadId: targetThreadId)
                            }
                        }
                    }
                }
            }
        }
        if threadsObserveTask == nil {
            let store = threadStore
            threadsObserveTask = Task { [weak self] in
                let stream = await store.snapshots()
                for await next in stream {
                    guard let self, !Task.isCancelled else { break }
                    if next != self.threadsSnapshot {
                        self.threadsSnapshot = next
                    }
                }
            }
        }
    }

    /// Stops observing `client.snapshots()` and `threadStore.snapshots()`.
    public func stopObserving() {
        observeTask?.cancel()
        observeTask = nil
        threadsObserveTask?.cancel()
        threadsObserveTask = nil
    }

    // MARK: - Multi-Thread Lifecycle & History Intents

    /// Loads persisted threads off-main once and restores the active thread's transcript into `client`
    /// without booting the VM.
    public func loadThreadsIfNeeded() async {
        startObserving()
        let loaded = await threadStore.loadIfNeeded()
        if loaded != threadsSnapshot {
            threadsSnapshot = loaded
        }
        guard !didRestoreInitialThread else { return }
        didRestoreInitialThread = true

        if let active = loaded.activeThread {
            let current = await client.currentSnapshot()
            if current.messages.isEmpty && !current.isActive {
                let restored = await client.restoreThread(
                    messages: active.messages,
                    acpSessionId: active.acpSessionId,
                    cwd: active.cwd,
                    lastError: active.lastError
                )
                if restored != snapshot {
                    snapshot = restored
                }
            }
        }
    }

    /// Saves the outgoing thread and starts a fresh empty thread without losing previous threads.
    @discardableResult
    public func createNewThread(
        title: String? = nil,
        cwd: String = "/mnt/io"
    ) async -> UnkernelFxThread {
        startObserving()
        await loadThreadsIfNeeded()
        await persistCurrentThread()

        threadGeneration += 1
        let created = await threadStore.createThread(
            title: title,
            cwd: cwd,
            preset: activePreset,
            modelLabel: activeModelLabel
        )
        let nextThreads = await threadStore.currentSnapshot()
        if nextThreads != threadsSnapshot {
            threadsSnapshot = nextThreads
        }
        let cleared = await client.prepareForNewThread(cwd: created.cwd)
        if cleared != snapshot {
            snapshot = cleared
        }
        return created
    }

    /// Switches to an existing saved thread, persisting the outgoing thread and restoring the target transcript
    /// immediately (no VM boot until the user sends a prompt).
    public func selectThread(id: String) async {
        startObserving()
        await loadThreadsIfNeeded()

        if threadsSnapshot.activeThreadId == id {
            if let active = threadsSnapshot.activeThread,
               snapshot.messages.isEmpty,
               !active.messages.isEmpty,
               !snapshot.isActive
            {
                let restored = await client.restoreThread(
                    messages: active.messages,
                    acpSessionId: active.acpSessionId,
                    cwd: active.cwd,
                    lastError: active.lastError
                )
                if restored != snapshot {
                    snapshot = restored
                }
            }
            return
        }

        await persistCurrentThread()

        threadGeneration += 1
        guard let target = await threadStore.selectThread(id: id) else { return }
        let nextThreads = await threadStore.currentSnapshot()
        if nextThreads != threadsSnapshot {
            threadsSnapshot = nextThreads
        }
        let restored = await client.restoreThread(
            messages: target.messages,
            acpSessionId: target.acpSessionId,
            cwd: target.cwd,
            lastError: target.lastError
        )
        if restored != snapshot {
            snapshot = restored
        }
    }

    /// Renames a saved thread.
    @discardableResult
    public func renameThread(id: String, title: String) async -> UnkernelFxThread? {
        await loadThreadsIfNeeded()
        let renamed = await threadStore.renameThread(id: id, title: title)
        let nextThreads = await threadStore.currentSnapshot()
        if nextThreads != threadsSnapshot {
            threadsSnapshot = nextThreads
        }
        return renamed
    }

    /// Deletes a saved thread; if it was active, switches to the next most-recent thread or clears to an empty state.
    public func deleteThread(id: String) async {
        await loadThreadsIfNeeded()
        let deletingActive = (threadsSnapshot.activeThreadId == id)
        if deletingActive {
            threadGeneration += 1
        }
        let nextActive = await threadStore.deleteThread(id: id)
        let nextThreads = await threadStore.currentSnapshot()
        if nextThreads != threadsSnapshot {
            threadsSnapshot = nextThreads
        }
        if deletingActive {
            if let nextActive {
                let restored = await client.restoreThread(
                    messages: nextActive.messages,
                    acpSessionId: nextActive.acpSessionId,
                    cwd: nextActive.cwd,
                    lastError: nextActive.lastError
                )
                if restored != snapshot {
                    snapshot = restored
                }
            } else {
                let cleared = await client.prepareForNewThread()
                if cleared != snapshot {
                    snapshot = cleared
                }
            }
        }
    }

    /// Flushes the live ACP client snapshot into the active thread and writes atomically to disk.
    public func persistCurrentThread() async {
        let generation = threadGeneration
        let targetThreadId = threadsSnapshot.activeThreadId
        let current = await client.currentSnapshot()
        await persistSnapshot(current, expectedGeneration: generation, threadId: targetThreadId)
    }

    // MARK: - Async Intents for SwiftUI Views

    @discardableResult
    public func connect(
        cwd: String? = nil,
        env: [String: String]? = nil
    ) async throws -> UnkernelACPSnapshot {
        startObserving()
        do {
            let next = try await client.connect(cwd: cwd, env: env)
            if next != snapshot { snapshot = next }
            return next
        } catch {
            let latest = await client.currentSnapshot()
            if latest != snapshot { snapshot = latest }
            await persistCurrentThread()
            throw error
        }
    }

    @discardableResult
    public func sendPrompt(_ text: String) async throws -> UnkernelACPSnapshot {
        startObserving()
        await loadThreadsIfNeeded()
        let generation = threadGeneration
        let targetThreadId = threadsSnapshot.activeThreadId
        do {
            let next = try await client.sendPrompt(text)
            if next != snapshot { snapshot = next }
            await persistSnapshot(next, expectedGeneration: generation, threadId: targetThreadId)
            return next
        } catch {
            let latest = await client.currentSnapshot()
            if latest != snapshot { snapshot = latest }
            await persistSnapshot(latest, expectedGeneration: generation, threadId: targetThreadId)
            throw error
        }
    }

    public func cancelPrompt() async {
        await client.cancelPrompt()
        let next = await client.currentSnapshot()
        if next != snapshot { snapshot = next }
        await persistCurrentThread()
    }

    public func approvePermission(optionId: String) async {
        await client.approvePermission(optionId: optionId)
        let next = await client.currentSnapshot()
        if next != snapshot { snapshot = next }
    }

    public func rejectPermission() async {
        await client.rejectPermission()
        let next = await client.currentSnapshot()
        if next != snapshot { snapshot = next }
    }

    @discardableResult
    public func resetSession() async throws -> UnkernelACPSnapshot {
        startObserving()
        let generation = threadGeneration
        let targetThreadId = threadsSnapshot.activeThreadId
        do {
            let next = try await client.resetSession()
            if next != snapshot { snapshot = next }
            if targetThreadId != nil {
                await persistSnapshot(next, expectedGeneration: generation, threadId: targetThreadId)
            }
            return next
        } catch {
            let latest = await client.currentSnapshot()
            if latest != snapshot { snapshot = latest }
            throw error
        }
    }

    public func disconnect() async {
        await client.disconnect()
        let next = await client.currentSnapshot()
        if next != snapshot { snapshot = next }
        await persistCurrentThread()
    }

    // MARK: - Private Persistence Helper

    private func persistSnapshot(
        _ snap: UnkernelACPSnapshot,
        expectedGeneration: Int,
        threadId: String?
    ) async {
        guard expectedGeneration == threadGeneration else { return }
        let resolvedThreadId = threadId ?? threadsSnapshot.activeThreadId
        if resolvedThreadId == nil && snap.messages.isEmpty && (snap.lastError?.isEmpty ?? true) {
            return
        }
        let cwd = await client.currentCwd()
        _ = await threadStore.upsertThreadState(
            threadId: resolvedThreadId,
            messages: snap.messages,
            acpSessionId: snap.acpSessionId,
            cwd: cwd,
            lastError: snap.lastError,
            preset: activePreset,
            modelLabel: activeModelLabel
        )
        let nextThreads = await threadStore.currentSnapshot()
        if nextThreads != threadsSnapshot {
            threadsSnapshot = nextThreads
        }
    }
}
