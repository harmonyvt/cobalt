import Foundation
import Observation

/// Display-only `@MainActor @Observable` store over `UnkernelACPClient` (ARCHITECTURE.md Rules 1 & 2).
///
/// Subscribes to `client.snapshots()` with strict equality gating so unchanged snapshots never invalidate SwiftUI views.
/// Exposed directly on `UnkernelStore` as `unkernelStore.acp`.
@MainActor
@Observable
public final class UnkernelACPStore {
    public private(set) var snapshot: UnkernelACPSnapshot
    public let client: UnkernelACPClient

    @ObservationIgnored private var observeTask: Task<Void, Never>?

    public init(
        client: UnkernelACPClient,
        initialSnapshot: UnkernelACPSnapshot = .initial
    ) {
        self.client = client
        self.snapshot = initialSnapshot
    }

    public convenience init(
        engine: UnkernelEngine,
        llmServer: UnkernelLLMServer? = nil,
        initialSnapshot: UnkernelACPSnapshot = .initial
    ) {
        self.init(
            client: UnkernelACPClient(engine: engine, llmServer: llmServer),
            initialSnapshot: initialSnapshot
        )
    }

    /// Begins observing `client.snapshots()` with equality-gated updates.
    public func startObserving() {
        guard observeTask == nil else { return }
        let acpClient = client
        observeTask = Task { [weak self] in
            let stream = await acpClient.snapshots()
            for await next in stream {
                guard let self, !Task.isCancelled else { break }
                if next != self.snapshot {
                    self.snapshot = next
                }
            }
        }
    }

    /// Stops observing `client.snapshots()`.
    public func stopObserving() {
        observeTask?.cancel()
        observeTask = nil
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
            throw error
        }
    }

    @discardableResult
    public func sendPrompt(_ text: String) async throws -> UnkernelACPSnapshot {
        startObserving()
        do {
            let next = try await client.sendPrompt(text)
            if next != snapshot { snapshot = next }
            return next
        } catch {
            let latest = await client.currentSnapshot()
            if latest != snapshot { snapshot = latest }
            throw error
        }
    }

    public func cancelPrompt() async {
        await client.cancelPrompt()
        let next = await client.currentSnapshot()
        if next != snapshot { snapshot = next }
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
        do {
            let next = try await client.resetSession()
            if next != snapshot { snapshot = next }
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
    }
}
