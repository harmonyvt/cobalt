import Foundation
import Synchronization
#if os(iOS)
import os
#endif

/// Off-main actor orchestrating the on-device Unkernel Linux VM, interactive PTYs, 9P mounts,
/// guest HTTP services, activity telemetry, idle auto-sleep, and `AppLifecycle` / `Purgeable` memory management.
///
/// Strictly complies with `apple/ARCHITECTURE.md` Rules 1, 2, 6, 7, 9, and 12.
public actor UnkernelEngine {
    /// Maximum number of concurrent live (non-exited) interactive PTY sessions.
    public static let maxConcurrentPTYs = 3
    /// Default idle auto-sleep window once no PTYs or active commands remain.
    public static let defaultIdleTimeout: Duration = .seconds(60)
    /// Default background grace period before tearing down an active VM on backgrounding.
    public static let defaultBackgroundGracePeriod: Duration = .seconds(8)
    /// Minimum live `os_proc_available_memory()` headroom (MiB) required to keep an active foreground
    /// Linux VM (open ACP chat, PTY, or running command) alive when iOS broadcasts a memory warning.
    public static let activeMemoryWarningShutdownThresholdMB = 512
    /// Maximum number of recent activity events kept in memory for the Terminal activity tab.
    private static let maxActivityEvents = 200
    /// Maximum UTF-8 bytes captured per stdout/stderr tail in an activity event.
    private static let maxActivityTailBytes = 4096

    private struct BootKey: Equatable, Sendable {
        let profile: UnkernelProfile
        let imageName: String
        let memoryCapMB: Int
        let allowLanEgress: Bool
    }

    private enum GuestLLMRelayState {
        case idle
        case starting(Task<Bool, Never>)
        case ready
    }

    /// Extension-safe background grace gate using `ProcessInfo.performExpiringActivity`.
    private final class BackgroundGraceGate: Sendable {
        private let slot = Mutex<DispatchSemaphore?>(nil)

        func begin(onExpire: @escaping @Sendable (@escaping @Sendable () -> Void) -> Void) {
            let semaphore = DispatchSemaphore(value: 0)
            let started = slot.withLock { current -> Bool in
                guard current == nil else { return false }
                current = semaphore
                return true
            }
            guard started else { return }
            #if os(iOS)
            ProcessInfo.processInfo.performExpiringActivity(withReason: "unkernel background grace") { expired in
                if expired {
                    let cleanupDone = DispatchSemaphore(value: 0)
                    onExpire {
                        cleanupDone.signal()
                    }
                    // Give non-graceful teardown a bounded window to destroy WKWebView before releasing the assertion.
                    _ = cleanupDone.wait(timeout: .now() + .milliseconds(1500))
                    semaphore.signal()
                } else {
                    semaphore.wait()
                }
            }
            #else
            _ = onExpire
            #endif
        }

        func end() {
            let semaphore = slot.withLock { current -> DispatchSemaphore? in
                defer { current = nil }
                return current
            }
            semaphore?.signal()
        }
    }

    public let runtime: any UnkernelRuntime
    public let nineP: UnkernelNinePBridge

    private var idleTimeout: Duration?
    private let backgroundGracePeriod: Duration
    private let now: @Sendable () -> Date
    private let availableMemoryMBProvider: @Sendable () -> Int?

    private var snapshot: UnkernelSnapshot
    private var lastPublishedSnapshot: UnkernelSnapshot?
    private var snapshotContinuations: [UUID: AsyncStream<UnkernelSnapshot>.Continuation] = [:]

    private var activities: [UnkernelActivityEvent] = []
    private var activityContinuations: [UUID: AsyncStream<[UnkernelActivityEvent]>.Continuation] = [:]

    private var lastRouteReceipt: ComputeRouteReceipt?
    private var routeReceiptContinuations: [UUID: AsyncStream<ComputeRouteReceipt?>.Continuation] = [:]

    private var bootingForCapture = false
    private var bootingForCaptureContinuations: [UUID: AsyncStream<Bool>.Continuation] = [:]

    private var ptyBuffers: [String: UnkernelPTYBuffer] = [:]
    private var ptyOpenedAt: [String: ContinuousClock.Instant] = [:]
    private var activeACPSessions: Set<String> = []
    private var acpEventContinuations: [UUID: AsyncStream<UnkernelACPEvent>.Continuation] = [:]
    private var activeWorkCount = 0
    private var nonInteractiveTasks: [UUID: Task<Void, Never>] = [:]
    private var idleSleepTask: Task<Void, Never>?
    private var eventLoopTask: Task<Void, Never>?
    private var allowLanEgress = false
    private var preferredMemoryCapMB: Int?
    private var llmProxyPort: UInt16?
    private var activeImageName: String?
    private var extraImageSearchDirectories: [URL]

    private var inFlightBoot: (id: UUID, key: BootKey, task: Task<UnkernelSnapshot, Error>)?
    private var bootGeneration: UInt64 = 0
    private var inFlightShutdownTask: Task<Void, Never>?
    private var pendingShutdownNextState: UnkernelVMState?

    private var cachedPositiveSupport: UnkernelSupportReport?

    private var guestLLMRelayState: GuestLLMRelayState = .idle
    private var guestLLMRelayWarmupTask: Task<Void, Never>?

    private var lastLifecyclePhase: AppPhase = .launching
    private var backgroundGraceTask: Task<Void, Never>?
    private var backgroundGraceGate: BackgroundGraceGate?

    private var localMCPAttachedCount = 0
    private var relayMCPAttached = false

    private var lifecycleRegistered = false
    private var lifecycleAdapter: UnkernelLifecycleAdapter?

    public init(
        runtime: any UnkernelRuntime,
        nineP: UnkernelNinePBridge,
        profile: UnkernelProfile = .full,
        memoryCapMB: Int? = nil,
        idleTimeout: Duration = UnkernelEngine.defaultIdleTimeout,
        backgroundGracePeriod: Duration = UnkernelEngine.defaultBackgroundGracePeriod,
        imageSearchDirectories: [URL] = [],
        autoRegisterLifecycle: Bool = true,
        now: @escaping @Sendable () -> Date = { Date() },
        availableMemoryMBProvider: (@Sendable () -> Int?)? = nil
    ) {
        self.runtime = runtime
        self.nineP = nineP
        self.preferredMemoryCapMB = memoryCapMB.flatMap { $0 > 0 ? max(256, min(1024, $0)) : nil }
        self.idleTimeout = idleTimeout
        self.backgroundGracePeriod = backgroundGracePeriod
        self.extraImageSearchDirectories = imageSearchDirectories
        self.now = now
        let memProvider = availableMemoryMBProvider ?? { Self.currentJetsamLimitMB() }
        self.availableMemoryMBProvider = memProvider
        let resolvedCap = self.preferredMemoryCapMB ?? profile.defaultMemoryCapMB
        self.snapshot = UnkernelSnapshot(
            isSupported: true,
            state: .cold,
            profile: profile,
            cpus: 1,
            ramMB: 0,
            memoryCapMB: resolvedCap,
            jetsamLimitMB: memProvider(),
            hostFootprintMB: Self.currentHostFootprintMB()
        )
        if autoRegisterLifecycle && !RunningTests.now {
            Task { [weak self] in
                await self?.registerLifecycle()
            }
        }
    }

    deinit {
        idleSleepTask?.cancel()
        backgroundGraceTask?.cancel()
        backgroundGraceGate?.end()
        guestLLMRelayWarmupTask?.cancel()
        if case let .starting(task) = guestLLMRelayState {
            task.cancel()
        }
        inFlightBoot?.task.cancel()
        eventLoopTask?.cancel()
        for task in nonInteractiveTasks.values {
            task.cancel()
        }
    }

    // MARK: - Lifecycle Registration (Rule 9)

    /// Registers once with `AppLifecycle` (`.work` order + `Purgeable`).
    /// Accepts an injected `AppLifecycle` instance for deterministic unit testing.
    public func registerLifecycle(with lifecycle: AppLifecycle? = nil) async {
        guard !lifecycleRegistered else { return }
        lifecycleRegistered = true

        let (adapter, initialPhase) = await MainActor.run {
            let target = lifecycle ?? AppLifecycle.shared
            let bridge = UnkernelLifecycleAdapter(
                onLifecycle: { [weak self] event, snap in
                    Task { await self?.handleLifecycle(event, snapshot: snap) }
                },
                onPurge: { [weak self] level in
                    Task { await self?.purge(level) }
                }
            )
            target.register(bridge, order: .work)
            target.register(purgeable: bridge)
            return (bridge, target.snapshot.phase)
        }
        self.lifecycleAdapter = adapter
        self.lastLifecyclePhase = initialPhase
    }

    // MARK: - Streams & Snapshots (Rule 2)

    public func currentSnapshot() -> UnkernelSnapshot {
        snapshot
    }

    /// Equality-gated stream of immutable `UnkernelSnapshot` values (`bufferingNewest(1)`).
    public func snapshots() -> AsyncStream<UnkernelSnapshot> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<UnkernelSnapshot>.makeStream(bufferingPolicy: .bufferingNewest(1))
        snapshotContinuations[id] = continuation
        continuation.yield(snapshot)
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeSnapshotSubscriber(id) }
        }
        return stream
    }

    public func currentActivities() -> [UnkernelActivityEvent] {
        activities
    }

    /// Stream of recent command / MCP / service activity events for the Terminal `activity` tab (`bufferingNewest(1)`).
    public func activityStream() -> AsyncStream<[UnkernelActivityEvent]> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<[UnkernelActivityEvent]>.makeStream(bufferingPolicy: .bufferingNewest(1))
        activityContinuations[id] = continuation
        continuation.yield(activities)
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeActivitySubscriber(id) }
        }
        return stream
    }

    public func currentRouteReceipt() -> ComputeRouteReceipt? {
        lastRouteReceipt
    }

    /// Stream of honest Capture execution route receipts (`bufferingNewest(1)`).
    public func routeReceiptStream() -> AsyncStream<ComputeRouteReceipt?> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<ComputeRouteReceipt?>.makeStream(bufferingPolicy: .bufferingNewest(1))
        routeReceiptContinuations[id] = continuation
        continuation.yield(lastRouteReceipt)
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeRouteReceiptSubscriber(id) }
        }
        return stream
    }

    public func recordRouteReceipt(_ receipt: ComputeRouteReceipt) {
        guard lastRouteReceipt != receipt else { return }
        lastRouteReceipt = receipt
        for cont in routeReceiptContinuations.values {
            cont.yield(receipt)
        }
    }

    public func clearRouteReceipt() {
        guard lastRouteReceipt != nil else { return }
        lastRouteReceipt = nil
        for cont in routeReceiptContinuations.values {
            cont.yield(nil)
        }
    }

    public func isBootingForCapture() -> Bool {
        bootingForCapture
    }

    /// Stream indicating whether a Capture request is currently waking the local VM (`bufferingNewest(1)`).
    public func bootingForCaptureStream() -> AsyncStream<Bool> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<Bool>.makeStream(bufferingPolicy: .bufferingNewest(1))
        bootingForCaptureContinuations[id] = continuation
        continuation.yield(bootingForCapture)
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeBootingForCaptureSubscriber(id) }
        }
        return stream
    }

    public func setBootingForCapture(_ booting: Bool) {
        guard bootingForCapture != booting else { return }
        bootingForCapture = booting
        for cont in bootingForCaptureContinuations.values {
            cont.yield(booting)
        }
    }

    // MARK: - VM Lifecycle: Support, Boot, Restart, Shutdown

    private func resolvedMemoryCapMB(for profile: UnkernelProfile) -> Int {
        preferredMemoryCapMB ?? profile.defaultMemoryCapMB
    }

    /// Updates the default profile used by subsequent `boot(profile: nil)` calls and keeps the snapshot in sync.
    public func setPreferredProfile(_ profile: UnkernelProfile) {
        let profileChanged = snapshot.profile != profile
        snapshot.profile = profile
        if !snapshot.state.isReady && snapshot.state != .booting {
            snapshot.memoryCapMB = resolvedMemoryCapMB(for: profile)
        }
        if profileChanged {
            activeImageName = nil
            if snapshot.state == .imageMissing {
                snapshot.state = .cold
                snapshot.lastError = nil
            }
        }
        publishSnapshot()
    }

    /// Updates the desired guest RAM cap override in MiB (`nil` or `0` reverts to the profile default).
    /// Applies immediately on next boot or restart without disturbing a running VM's reported cap.
    public func setPreferredMemoryCapMB(_ memoryCapMB: Int?) {
        let normalized = memoryCapMB.flatMap { $0 > 0 ? max(256, min(1024, $0)) : nil }
        preferredMemoryCapMB = normalized
        if !snapshot.state.isReady && snapshot.state != .booting {
            snapshot.memoryCapMB = resolvedMemoryCapMB(for: snapshot.profile)
            publishSnapshot()
        }
    }

    /// Refreshes live Cobalt host process footprint (`phys_footprint`) and iOS Jetsam headroom off-main.
    public func refreshHostMemoryTelemetry() {
        MainThreadGuard.assertOffMain()
        let nextAvail = availableMemoryMBProvider()
        let nextFootprint = Self.currentHostFootprintMB()
        if snapshot.jetsamLimitMB != nextAvail || snapshot.hostFootprintMB != nextFootprint {
            snapshot.jetsamLimitMB = nextAvail
            snapshot.hostFootprintMB = nextFootprint
            publishSnapshot()
        }
    }

    public func checkSupport() async throws -> UnkernelSupportReport {
        MainThreadGuard.assertOffMain()
        if let cached = cachedPositiveSupport {
            return cached
        }
        startEventLoopIfNeeded()
        let report = try await runtime.checkSupport()
        snapshot.isSupported = report.supported
        if report.supported {
            cachedPositiveSupport = report
        } else {
            snapshot.state = .unsupported
            snapshot.lastError = report.problems.joined(separator: "; ")
        }
        publishSnapshot()
        return report
    }

    private enum ShutdownTelemetryReason {
        case shutdown
        case idleSleep
        case backgroundSleep(String?)
        case restart
    }

    @discardableResult
    public func boot(
        profile: UnkernelProfile? = nil,
        imageName: String? = nil,
        allowLanEgress: Bool? = nil
    ) async throws -> UnkernelSnapshot {
        try await coalescedBoot(
            profile: profile,
            imageName: imageName,
            allowLanEgress: allowLanEgress,
            successStage: "boot_ok"
        )
    }

    private func coalescedBoot(
        profile: UnkernelProfile?,
        imageName: String?,
        allowLanEgress: Bool?,
        successStage: String
    ) async throws -> UnkernelSnapshot {
        MainThreadGuard.assertOffMain()
        cancelBackgroundGrace()

        if let shuttingDown = inFlightShutdownTask {
            await shuttingDown.value
        }

        let chosenProfile = profile ?? snapshot.profile
        let chosenAllowLan = allowLanEgress ?? self.allowLanEgress
        let chosenImage: String
        if let imageName {
            chosenImage = imageName
        } else if let profile, profile != snapshot.profile {
            chosenImage = chosenProfile.defaultImageName
        } else {
            chosenImage = activeImageName ?? chosenProfile.defaultImageName
        }
        let chosenMemoryCapMB = resolvedMemoryCapMB(for: chosenProfile)
        let key = BootKey(
            profile: chosenProfile,
            imageName: chosenImage,
            memoryCapMB: chosenMemoryCapMB,
            allowLanEgress: chosenAllowLan
        )

        while let current = inFlightBoot {
            if current.key == key {
                return try await awaitWithoutCancelling(current.task)
            }
            _ = try? await awaitWithoutCancelling(current.task)
        }

        let expectedGen = bootGeneration
        let bootID = UUID()
        let task = Task<UnkernelSnapshot, Error> {
            defer {
                self.clearInFlightBoot(id: bootID)
            }
            return try await self.bootImpl(
                profile: profile,
                imageName: imageName,
                allowLanEgress: allowLanEgress,
                successStage: successStage,
                expectedGeneration: expectedGen
            )
        }
        inFlightBoot = (id: bootID, key: key, task: task)
        return try await awaitWithoutCancelling(task)
    }

    private func clearInFlightBoot(id: UUID) {
        if inFlightBoot?.id == id {
            inFlightBoot = nil
        }
    }

    private final class BootWaiterGate: @unchecked Sendable {
        let lock = Mutex<(cont: CheckedContinuation<UnkernelSnapshot, Error>?, cancelled: Bool)>((nil, false))
    }

    private func awaitWithoutCancelling(_ task: Task<UnkernelSnapshot, Error>) async throws -> UnkernelSnapshot {
        try Task.checkCancellation()
        let gate = BootWaiterGate()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<UnkernelSnapshot, Error>) in
                let alreadyCancelled = gate.lock.withLock { s -> Bool in
                    if s.cancelled { return true }
                    s.cont = cont
                    return false
                }
                if alreadyCancelled {
                    cont.resume(throwing: CancellationError())
                    return
                }
                Task {
                    do {
                        let value = try await task.value
                        gate.lock.withLock { s -> CheckedContinuation<UnkernelSnapshot, Error>? in
                            let c = s.cont
                            s.cont = nil
                            return c
                        }?.resume(returning: value)
                    } catch {
                        gate.lock.withLock { s -> CheckedContinuation<UnkernelSnapshot, Error>? in
                            let c = s.cont
                            s.cont = nil
                            return c
                        }?.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            let cont = gate.lock.withLock { s -> CheckedContinuation<UnkernelSnapshot, Error>? in
                s.cancelled = true
                let c = s.cont
                s.cont = nil
                return c
            }
            cont?.resume(throwing: CancellationError())
        }
    }

    private func bootImpl(
        profile: UnkernelProfile?,
        imageName: String?,
        allowLanEgress: Bool?,
        successStage: String,
        expectedGeneration: UInt64
    ) async throws -> UnkernelSnapshot {
        MainThreadGuard.assertOffMain()
        startEventLoopIfNeeded()
        await attachLoopbackPTYHandlerIfAvailable()

        guard bootGeneration == expectedGeneration else {
            throw UnkernelError.cancelled
        }

        let chosenProfile = profile ?? snapshot.profile
        if let allowLanEgress {
            self.allowLanEgress = allowLanEgress
        }

        if snapshot.state == .throttled {
            let err = UnkernelError.throttled("Thermal state is critical")
            emitBootFailed(profile: chosenProfile, bootMs: 0, error: err)
            throw err
        }

        if let profile, profile != snapshot.profile, imageName == nil {
            activeImageName = nil
        }
        let chosenImage = imageName ?? activeImageName ?? chosenProfile.defaultImageName
        activeImageName = chosenImage

        if snapshot.state.isReady, snapshot.profile == chosenProfile {
            scheduleGuestLLMRelayWarmup()
            return snapshot
        }

        // Verify the required `.erofs` rootfs image exists on disk BEFORE spawning WebKit or hitting a 404.
        if runtime.requiresInstalledRootfsImage {
            let available = await installedImageDetails()
            guard bootGeneration == expectedGeneration else {
                throw UnkernelError.cancelled
            }
            if !available.contains(where: { $0.name == chosenImage }) {
                let err = UnkernelError.imageNotInstalled(name: chosenImage)
                snapshot.profile = chosenProfile
                snapshot.memoryCapMB = chosenProfile.defaultMemoryCapMB
                snapshot.state = .imageMissing
                snapshot.lastError = err.localizedDescription
                publishSnapshot()
                UnkernelTelemetry.capture("unkernel_vm", [
                    "stage": .string("image_missing"),
                    "profile": .string(chosenProfile.rawValue),
                    "memory_cap_mb": .int(chosenProfile.defaultMemoryCapMB),
                    "ok": .bool(false),
                    "error_code": .string("image_not_installed"),
                ])
                throw err
            }
        }

        let chosenMemoryCapMB = resolvedMemoryCapMB(for: chosenProfile)
        let priorState = snapshot.state
        cancelIdleSleepTimer()
        snapshot.profile = chosenProfile
        snapshot.memoryCapMB = chosenMemoryCapMB
        snapshot.jetsamLimitMB = availableMemoryMBProvider()
        snapshot.hostFootprintMB = Self.currentHostFootprintMB()
        snapshot.state = .booting
        snapshot.lastError = nil
        publishSnapshot()

        if let server = runtime.loopbackServer {
            await server.resetSessionTelemetryCounters()
            await server.setLLMProxyPort(llmProxyPort)
        }

        let options = UnkernelBootOptions(
            profile: chosenProfile,
            imageName: chosenImage,
            cpus: 1,
            memoryMiB: chosenMemoryCapMB,
            allowLanEgress: self.allowLanEgress
        )
        let bootStart = ContinuousClock.now

        do {
            let result = try await EngineClock.measure("unkernel.boot") {
                let support: UnkernelSupportReport
                if let cached = self.cachedPositiveSupport {
                    support = cached
                } else {
                    let probed = try await self.runtime.checkSupport()
                    if probed.supported {
                        self.cachedPositiveSupport = probed
                    }
                    support = probed
                }
                guard support.supported else {
                    throw UnkernelError.unsupported(support.problems.joined(separator: "; "))
                }
                return try await self.runtime.boot(options)
            }

            guard bootGeneration == expectedGeneration else {
                throw UnkernelError.cancelled
            }

            snapshot.isSupported = true
            snapshot.state = .running
            snapshot.rootfsVersion = result.rootfsVersion
            snapshot.kernelVersion = result.kernelVersion
            snapshot.cpus = result.cpus
            snapshot.ramMB = result.memoryMiB
            snapshot.services = result.services
            snapshot.loopbackPort = await runtime.loopbackPort()
            snapshot.jetsamLimitMB = Self.currentJetsamLimitMB()
            snapshot.lastError = nil

            if let liveStats = try? await runtime.stats() {
                guard bootGeneration == expectedGeneration else {
                    throw UnkernelError.cancelled
                }
                snapshot.jitStats = liveStats.jit
                if liveStats.ramMB > 0 {
                    snapshot.ramMB = liveStats.ramMB
                }
                if !liveStats.services.runningServices.isEmpty || liveStats.services.helperReady {
                    snapshot.services = liveStats.services
                }
            }

            guard bootGeneration == expectedGeneration else {
                throw UnkernelError.cancelled
            }

            publishSnapshot()
            let hostBootMs = UnkernelTelemetry.elapsedMs(since: bootStart)
            var bootValues: [String: TelemetryValue] = [
                "stage": .string(successStage),
                "profile": .string(snapshot.profile.rawValue),
                "memory_cap_mb": .int(snapshot.memoryCapMB),
                "ram_mb": .int(snapshot.ramMB),
                "boot_ms": .int(hostBootMs),
                "cold": .bool(priorState == .cold),
                "prior_state": .string(priorState.rawValue),
                "ok": .bool(true),
                "allow_lan_egress": .bool(self.allowLanEgress),
                "active_ptys": .int(openPTYCount()),
                "services_count": .int(activeServicesCount()),
            ]
            if result.bootMs > 0 {
                bootValues["guest_boot_ms"] = .int(Int(result.bootMs.rounded()))
            }
            if let availMB = snapshot.jetsamLimitMB {
                bootValues["os_available_mb"] = .int(availMB)
            }
            UnkernelTelemetry.capture("unkernel_vm", bootValues)
            scheduleGuestLLMRelayWarmup()
            scheduleIdleSleepIfEligible()
            return snapshot
        } catch let error as UnkernelError {
            guard bootGeneration == expectedGeneration else {
                throw error
            }
            let bootMs = UnkernelTelemetry.elapsedMs(since: bootStart)
            switch error {
            case .unsupported:
                snapshot.isSupported = false
                snapshot.state = .unsupported
                emitBootFailed(profile: chosenProfile, bootMs: bootMs, error: error)
            case .imageNotInstalled:
                snapshot.state = .imageMissing
                UnkernelTelemetry.capture("unkernel_vm", [
                    "stage": .string("image_missing"),
                    "profile": .string(chosenProfile.rawValue),
                    "memory_cap_mb": .int(chosenProfile.defaultMemoryCapMB),
                    "ok": .bool(false),
                    "error_code": .string("image_not_installed"),
                ])
            default:
                snapshot.state = .crashed
                emitBootFailed(profile: chosenProfile, bootMs: bootMs, error: error)
            }
            snapshot.lastError = error.localizedDescription
            publishSnapshot()
            throw error
        } catch {
            guard bootGeneration == expectedGeneration else {
                throw error
            }
            let bootMs = UnkernelTelemetry.elapsedMs(since: bootStart)
            snapshot.state = .crashed
            snapshot.lastError = error.localizedDescription
            publishSnapshot()
            emitBootFailed(profile: chosenProfile, bootMs: bootMs, error: error)
            throw error
        }
    }

    private func emitBootFailed(profile: UnkernelProfile, bootMs: Int, error: any Error) {
        let code = UnkernelTelemetry.errorCode(error)
        UnkernelTelemetry.capture("unkernel_vm", [
            "stage": .string("boot_failed"),
            "profile": .string(profile.rawValue),
            "memory_cap_mb": .int(profile.defaultMemoryCapMB),
            "boot_ms": .int(bootMs),
            "ok": .bool(false),
            "error_code": .string(code),
            "allow_lan_egress": .bool(self.allowLanEgress),
        ])
        Telemetry.log(.warn, .app, "unkernel vm boot failed", data: [
            "profile": .string(profile.rawValue),
            "boot_ms": .int(bootMs),
            "error_code": .string(code),
        ])
    }

    /// Cleanly destroys the active VM / WebContent process to reclaim 100% of guest RAM,
    /// preserves `/mnt/io` on disk, and boots a fresh instance.
    @discardableResult
    public func restart(
        profile: UnkernelProfile? = nil,
        memoryCapMB: Int? = nil
    ) async throws -> UnkernelSnapshot {
        MainThreadGuard.assertOffMain()
        if let memoryCapMB {
            preferredMemoryCapMB = memoryCapMB > 0 ? max(256, min(1024, memoryCapMB)) : nil
        }
        await shutdown(nextState: .cold, reason: .restart, graceful: true)
        return try await coalescedBoot(
            profile: profile,
            imageName: nil,
            allowLanEgress: nil,
            successStage: "restarted"
        )
    }

    /// Shuts down the VM cleanly, reclaims RAM, and preserves `/mnt/io` on disk.
    public func shutdown() async {
        MainThreadGuard.assertOffMain()
        await shutdown(nextState: .cold, reason: .shutdown, graceful: true)
    }

    private func shutdownStatePriority(_ state: UnkernelVMState) -> Int {
        switch state {
        case .throttled: 3
        case .suspended: 2
        case .cold: 1
        default: 0
        }
    }

    private func shutdown(
        nextState: UnkernelVMState,
        reason: ShutdownTelemetryReason = .shutdown,
        graceful: Bool = true
    ) async {
        cancelBackgroundGrace()

        if let existing = inFlightShutdownTask {
            if let pending = pendingShutdownNextState {
                if shutdownStatePriority(nextState) > shutdownStatePriority(pending) {
                    pendingShutdownNextState = nextState
                }
            } else {
                pendingShutdownNextState = nextState
            }
            await existing.value
            return
        }

        let wasActive = snapshot.state.isReady || snapshot.state == .booting
        if !wasActive {
            if snapshot.isSupported {
                if nextState == .throttled || (nextState == .cold && (snapshot.state == .suspended || snapshot.state == .crashed)) {
                    snapshot.state = nextState
                    publishSnapshot()
                }
            } else if snapshot.state != .unsupported {
                snapshot.state = .unsupported
                publishSnapshot()
            }
            return
        }

        bootGeneration &+= 1
        inFlightBoot?.task.cancel()
        inFlightBoot = nil
        cancelIdleSleepTimer()
        resetGuestLLMRelayState()
        abortNonInteractiveWork()

        let priorRamMB = snapshot.ramMB
        let priorPTYs = openPTYCount()
        let priorServices = activeServicesCount()
        let closeReason: String
        switch reason {
        case .shutdown, .restart:
            closeReason = "vm_shutdown"
        case .idleSleep:
            closeReason = "vm_idle_sleep"
        case .backgroundSleep:
            closeReason = "vm_background_sleep"
        }

        let remainingPTYs = snapshot.activePTYs
        let remainingOpenedAt = ptyOpenedAt
        ptyOpenedAt.removeAll()
        let ptySessionIDs = Array(ptyBuffers.keys)
        ptyBuffers.removeAll()

        let dyingACP = activeACPSessions
        activeACPSessions.removeAll()

        pendingShutdownNextState = nextState
        snapshot.state = snapshot.isSupported ? nextState : .unsupported
        snapshot.ramMB = 0
        snapshot.jitStats = .empty
        snapshot.activePTYs = []
        snapshot.services = .empty
        snapshot.loopbackPort = nil
        publishSnapshot()

        for (sessionId, openedAt) in remainingOpenedAt {
            let caller = remainingPTYs.first(where: { $0.id == sessionId })?.origin ?? .user
            emitPTYClosed(
                sessionId: sessionId,
                caller: caller,
                openedAt: openedAt,
                exitCode: nil,
                closeReason: closeReason
            )
        }
        let acpShutdownNotice: String?
        switch reason {
        case .backgroundSleep("memory_warning"):
            acpShutdownNotice = "Linux VM paused due to low memory — send your prompt again to resume."
        case .backgroundSleep("throttled"):
            acpShutdownNotice = "Linux VM paused due to thermal throttling."
        case .backgroundSleep:
            acpShutdownNotice = "Linux VM went to sleep in the background — send your prompt again to resume."
        case .idleSleep:
            acpShutdownNotice = "Linux VM went to sleep while idle — send your prompt again to resume."
        case .shutdown, .restart:
            acpShutdownNotice = nil
        }
        for sessionId in dyingACP {
            if let acpShutdownNotice {
                publishACPEvent(.stderr(sessionId: sessionId, line: acpShutdownNotice))
            }
            publishACPEvent(.exit(sessionId: sessionId, exitCode: -1))
        }

        let task = Task<Void, Never> {
            await self.performShutdownTeardown(
                ptySessionIDs: ptySessionIDs,
                priorRamMB: priorRamMB,
                priorPTYs: priorPTYs,
                priorServices: priorServices,
                reason: reason,
                graceful: graceful
            )
        }
        inFlightShutdownTask = task
        await task.value
        if inFlightShutdownTask == task {
            inFlightShutdownTask = nil
        }
        if let finalTarget = pendingShutdownNextState {
            pendingShutdownNextState = nil
            let resolved = snapshot.isSupported ? finalTarget : .unsupported
            if !snapshot.state.isReady && snapshot.state != .booting && snapshot.state != resolved {
                snapshot.state = resolved
                publishSnapshot()
            }
        }
    }

    private func performShutdownTeardown(
        ptySessionIDs: [String],
        priorRamMB: Int,
        priorPTYs: Int,
        priorServices: Int,
        reason: ShutdownTelemetryReason,
        graceful: Bool
    ) async {
        var wispMetrics: UnkernelWispMetrics?
        var ninePErrors: Int?
        if let server = runtime.loopbackServer {
            for sessionId in ptySessionIDs {
                await server.unregisterPTYBuffer(sessionId: sessionId)
            }
            wispMetrics = await server.latestWispMetrics()
            ninePErrors = await server.unexpectedNinePErrorCount()
        }

        await runtime.shutdown(graceful: graceful)

        func attachTeardownFields(_ values: inout [String: TelemetryValue]) {
            if let availMB = Self.currentJetsamLimitMB() {
                values["os_available_mb"] = .int(availMB)
            }
            if let wisp = wispMetrics {
                values["wisp_conns"] = .int(wisp.totalConnections)
                values["wisp_blocked"] = .int(wisp.blockedConnections)
                values["wisp_failed"] = .int(wisp.failedConnections)
                values["wisp_tx_bytes"] = .bytes(wisp.bytesSentToRemote)
                values["wisp_rx_bytes"] = .bytes(wisp.bytesReceivedFromRemote)
            }
            if let ninePErrors {
                values["ninep_errors"] = .int(ninePErrors)
            }
        }

        switch reason {
        case .shutdown:
            var values: [String: TelemetryValue] = [
                "stage": .string("shutdown"),
                "profile": .string(snapshot.profile.rawValue),
                "memory_cap_mb": .int(snapshot.memoryCapMB),
                "ram_mb": .int(priorRamMB),
                "active_ptys": .int(priorPTYs),
                "services_count": .int(priorServices),
            ]
            attachTeardownFields(&values)
            UnkernelTelemetry.capture("unkernel_vm", values)
        case .idleSleep:
            var values: [String: TelemetryValue] = [
                "stage": .string("idle_sleep"),
                "profile": .string(snapshot.profile.rawValue),
                "memory_cap_mb": .int(snapshot.memoryCapMB),
                "ram_mb": .int(priorRamMB),
                "active_ptys": .int(priorPTYs),
                "services_count": .int(priorServices),
            ]
            attachTeardownFields(&values)
            UnkernelTelemetry.capture("unkernel_vm", values)
        case let .backgroundSleep(errorCode):
            var values: [String: TelemetryValue] = [
                "stage": .string("background_sleep"),
                "profile": .string(snapshot.profile.rawValue),
                "memory_cap_mb": .int(snapshot.memoryCapMB),
                "ram_mb": .int(priorRamMB),
                "active_ptys": .int(priorPTYs),
                "services_count": .int(priorServices),
            ]
            if let errorCode {
                values["error_code"] = .string(errorCode)
            }
            attachTeardownFields(&values)
            UnkernelTelemetry.capture("unkernel_vm", values)
        case .restart:
            break
        }
    }

    // MARK: - Command Execution

    public func exec(
        _ command: String,
        cwd: String? = nil,
        env: [String: String]? = nil,
        timeoutMs: Int? = nil,
        caller: UnkernelCaller = .user,
        tool: String = "exec"
    ) async throws -> UnkernelExecResult {
        MainThreadGuard.assertOffMain()
        try enforceCallerPolicy(caller)
        if !snapshot.state.isReady {
            try await boot()
        }

        beginActiveWork()
        let eventID = UUID()
        let startedAt = now()
        let initialEvent = UnkernelActivityEvent(
            id: eventID,
            caller: caller,
            tool: tool,
            command: command,
            startedAt: startedAt,
            elapsedMs: 0,
            exitCode: nil,
            stdoutTail: "",
            stderrTail: "",
            running: true
        )
        upsertActivity(initialEvent)

        let taskID = UUID()
        let isNonInteractive = (caller != .user)
        let workTask = Task<UnkernelExecResult, Error> {
            try await EngineClock.measure("unkernel.exec") {
                try await self.runtime.exec(command: command, cwd: cwd, env: env, timeoutMs: timeoutMs)
            }
        }
        if isNonInteractive {
            nonInteractiveTasks[taskID] = Task {
                _ = try? await workTask.value
            }
        }

        defer {
            if isNonInteractive {
                nonInteractiveTasks.removeValue(forKey: taskID)
            }
            endActiveWork()
        }

        do {
            let result = try await withTaskCancellationHandler {
                try await workTask.value
            } onCancel: {
                workTask.cancel()
            }

            let elapsed = result.elapsedMs > 0
                ? result.elapsedMs
                : max(0, Int((now().timeIntervalSince(startedAt) * 1000).rounded()))
            upsertActivity(UnkernelActivityEvent(
                id: eventID,
                caller: caller,
                tool: tool,
                command: command,
                startedAt: startedAt,
                elapsedMs: elapsed,
                exitCode: result.exitCode,
                stdoutTail: Self.tail(result.stdout),
                stderrTail: Self.tail(result.stderr),
                running: false
            ))
            if result.timedOut {
                Telemetry.log(.warn, .app, "unkernel exec failed", data: [
                    "caller": .string(caller.rawValue),
                    "tool": .string(tool),
                    "error_code": .string("timeout"),
                    "ms": .int(elapsed),
                ])
                UnkernelTelemetry.capture("unkernel_vm", [
                    "stage": .string("exec_failed"),
                    "profile": .string(snapshot.profile.rawValue),
                    "caller": .string(caller.rawValue),
                    "tool": .string(tool),
                    "error_code": .string("timeout"),
                    "ms": .int(elapsed),
                    "ok": .bool(false),
                ])
            }
            return result
        } catch {
            let elapsed = max(0, Int((now().timeIntervalSince(startedAt) * 1000).rounded()))
            let errorCode = UnkernelTelemetry.errorCode(error)
            Telemetry.log(.warn, .app, "unkernel exec failed", data: [
                "caller": .string(caller.rawValue),
                "tool": .string(tool),
                "error_code": .string(errorCode),
                "ms": .int(elapsed),
            ])
            UnkernelTelemetry.capture("unkernel_vm", [
                "stage": .string("exec_failed"),
                "profile": .string(snapshot.profile.rawValue),
                "caller": .string(caller.rawValue),
                "tool": .string(tool),
                "error_code": .string(errorCode),
                "ms": .int(elapsed),
                "ok": .bool(false),
            ])
            upsertActivity(UnkernelActivityEvent(
                id: eventID,
                caller: caller,
                tool: tool,
                command: command,
                startedAt: startedAt,
                elapsedMs: elapsed,
                exitCode: -1,
                stdoutTail: "",
                stderrTail: Self.tail(error.localizedDescription),
                running: false
            ))
            throw error
        }
    }

    // MARK: - Interactive PTY Sessions (Max 3 Concurrent)

    public func openPTY(
        name: String? = nil,
        shell: String = "/bin/sh",
        cwd: String = "/mnt/io",
        cols: Int = 80,
        rows: Int = 24,
        env: [String: String]? = nil,
        origin: UnkernelCaller = .user
    ) async throws -> UnkernelPTYInfo {
        MainThreadGuard.assertOffMain()
        try enforceCallerPolicy(origin)

        let openCount = snapshot.activePTYs.filter { !$0.exited }.count
        guard openCount < Self.maxConcurrentPTYs else {
            throw UnkernelError.ptyLimitReached(max: Self.maxConcurrentPTYs)
        }

        if !snapshot.state.isReady {
            try await boot()
        }

        cancelIdleSleepTimer()
        let displayName = name?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            ? name!
            : "shell-\(snapshot.activePTYs.count + 1)"

        let openStart = ContinuousClock.now
        let info = try await runtime.ptyOpen(
            name: displayName,
            shell: shell,
            cwd: cwd,
            cols: max(10, cols),
            rows: max(4, rows),
            env: env,
            origin: origin
        )
        let openMs = UnkernelTelemetry.elapsedMs(since: openStart)

        let buffer = ptyBuffers[info.id] ?? UnkernelPTYBuffer()
        ptyBuffers[info.id] = buffer
        ptyOpenedAt[info.id] = ContinuousClock.now
        if let server = runtime.loopbackServer {
            await server.registerPTYBuffer(sessionId: info.id, buffer: buffer)
        }

        snapshot.activePTYs.removeAll { $0.id == info.id }
        snapshot.activePTYs.append(info)
        publishSnapshot()

        UnkernelTelemetry.capture("unkernel_pty", [
            "stage": .string("opened"),
            "caller": .string(origin.rawValue),
            "pty_id": .string(info.id),
            "open_ms": .int(openMs),
            "active_ptys": .int(openPTYCount()),
        ])

        recordActivity(UnkernelActivityEvent(
            caller: origin,
            tool: "pty_open",
            command: "\(shell) (\(info.name))",
            startedAt: now(),
            elapsedMs: 0,
            exitCode: 0,
            stdoutTail: "Opened PTY \(info.id) in \(cwd)",
            stderrTail: "",
            running: false
        ))

        return info
    }

    public func writePTY(sessionId: String, data: Data) async throws {
        MainThreadGuard.assertOffMain()
        guard let info = snapshot.activePTYs.first(where: { $0.id == sessionId }), !info.exited else {
            throw UnkernelError.ptyNotFound(sessionId)
        }
        try enforceCallerPolicy(info.origin)
        try await runtime.ptyWrite(sessionId: sessionId, data: data)
    }

    public func writePTY(sessionId: String, text: String) async throws {
        try await writePTY(sessionId: sessionId, data: Data(text.utf8))
    }

    public func readPTY(
        sessionId: String,
        sinceSeq: UInt64 = 0,
        maxBytes: Int? = nil
    ) throws -> UnkernelPTYReadResult {
        MainThreadGuard.assertOffMain()
        guard let buffer = ptyBuffers[sessionId],
              let info = snapshot.activePTYs.first(where: { $0.id == sessionId })
        else {
            throw UnkernelError.ptyNotFound(sessionId)
        }
        let read = buffer.read(sinceSeq: sinceSeq, maxBytes: maxBytes)
        let text = String(decoding: read.data, as: UTF8.self)
        return UnkernelPTYReadResult(
            sessionId: sessionId,
            data: read.data,
            text: text,
            strippedText: UnkernelPTYBuffer.stripANSI(text),
            nextSeq: read.nextSeq,
            droppedBytes: read.droppedBytes,
            exited: info.exited,
            exitCode: info.exitCode
        )
    }

    public func resizePTY(sessionId: String, cols: Int, rows: Int) async throws {
        MainThreadGuard.assertOffMain()
        guard let idx = snapshot.activePTYs.firstIndex(where: { $0.id == sessionId }) else {
            throw UnkernelError.ptyNotFound(sessionId)
        }
        let safeCols = max(10, cols)
        let safeRows = max(4, rows)
        try await runtime.ptyResize(sessionId: sessionId, cols: safeCols, rows: safeRows)
        snapshot.activePTYs[idx].cols = safeCols
        snapshot.activePTYs[idx].rows = safeRows
        publishSnapshot()
    }

    public func signalPTY(sessionId: String, signal: UnkernelPTYSignal) async throws {
        MainThreadGuard.assertOffMain()
        guard snapshot.activePTYs.contains(where: { $0.id == sessionId }) else {
            throw UnkernelError.ptyNotFound(sessionId)
        }
        if let byte = signal.controlByte {
            try await runtime.ptyWrite(sessionId: sessionId, data: Data([byte]))
        } else {
            // SIGTERM falls back to clean PTY close when no out-of-band signal channel exists.
            try await closePTY(sessionId: sessionId)
        }
    }

    public func closePTY(sessionId: String) async throws {
        MainThreadGuard.assertOffMain()
        guard let existing = snapshot.activePTYs.first(where: { $0.id == sessionId }) else {
            throw UnkernelError.ptyNotFound(sessionId)
        }
        let openedAt = ptyOpenedAt.removeValue(forKey: sessionId)
        try? await runtime.ptyClose(sessionId: sessionId)
        snapshot.activePTYs.removeAll { $0.id == sessionId }
        ptyBuffers.removeValue(forKey: sessionId)
        if let server = runtime.loopbackServer {
            await server.unregisterPTYBuffer(sessionId: sessionId)
        }
        publishSnapshot()
        if let openedAt {
            emitPTYClosed(
                sessionId: sessionId,
                caller: existing.origin,
                openedAt: openedAt,
                exitCode: existing.exitCode,
                closeReason: "user_close"
            )
        }
        scheduleIdleSleepIfEligible()
    }

    public func ptyWebSocketURL(sessionId: String) async -> URL? {
        guard let server = runtime.loopbackServer else { return nil }
        return await server.ptyWebSocketURL(sessionId: sessionId)
    }

    public func terminalWebURL(sessionId: String, fontSize: Int = 13) async -> URL? {
        guard let server = runtime.loopbackServer else { return nil }
        return await server.terminalURL(sessionId: sessionId, fontSize: fontSize)
    }

    // MARK: - ACP Non-PTY Stdio Pipe Sessions

    /// Unbounded stream of raw ACP NDJSON events (`message`, `stderr`, `exit`) pushed from the runtime.
    public func acpEventStream() -> AsyncStream<UnkernelACPEvent> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<UnkernelACPEvent>.makeStream(bufferingPolicy: .unbounded)
        acpEventContinuations[id] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeACPEventSubscriber(id) }
        }
        return stream
    }

    /// Spawns a non-PTY ACP stdio process inside the guest (auto-booting the VM if needed) and keeps the VM awake while active.
    public func openACP(
        sessionId: String = "acp-\(UUID().uuidString.prefix(8).lowercased())",
        cmd: String = "/usr/local/bin/fx",
        args: [String] = ["acp"],
        cwd: String = "/mnt/io",
        env: [String: String]? = nil,
        caller: UnkernelCaller = .chat
    ) async throws -> UnkernelACPSessionInfo {
        MainThreadGuard.assertOffMain()
        try enforceCallerPolicy(caller)
        if !snapshot.state.isReady {
            try await boot()
        }
        _ = try? FxAgentsGuideWriter.syncIfManaged(workspaceRoot: nineP.ioRootURL)
        await ensureGuestLLMRelay()
        startEventLoopIfNeeded()
        cancelIdleSleepTimer()

        var mergedEnv = env ?? [:]
        if mergedEnv["HOME"] == nil {
            mergedEnv["HOME"] = "/root"
        }

        let info = try await runtime.acpOpen(
            sessionId: sessionId,
            cmd: cmd,
            args: args,
            cwd: cwd,
            env: mergedEnv
        )
        activeACPSessions.insert(info.sessionId)
        return info
    }

    /// Sends one NDJSON line to an open ACP process's stdin.
    public func sendACP(sessionId: String, line: String) async throws {
        MainThreadGuard.assertOffMain()
        cancelIdleSleepTimer()
        try await runtime.acpSend(sessionId: sessionId, line: line)
    }

    /// Closes an open ACP process and re-evaluates idle auto-sleep eligibility.
    public func closeACP(sessionId: String) async throws {
        MainThreadGuard.assertOffMain()
        activeACPSessions.remove(sessionId)
        try? await runtime.acpClose(sessionId: sessionId)
        scheduleIdleSleepIfEligible()
    }

    /// Number of currently open ACP stdio pipe sessions keeping the VM awake.
    public func activeACPSessionCount() -> Int {
        activeACPSessions.count
    }

    /// Updates the idle auto-sleep timeout dynamically (`<= 0` disables idle auto-sleep / manual mode).
    public func setIdleTimeoutSeconds(_ seconds: Int) {
        if seconds <= 0 {
            idleTimeout = nil
            cancelIdleSleepTimer()
        } else {
            idleTimeout = .seconds(seconds)
            scheduleIdleSleepIfEligible()
        }
    }

    /// Updates LAN egress allowance dynamically on both engine state and active loopback Wisp proxy.
    public func setAllowLanEgress(_ allow: Bool) async {
        self.allowLanEgress = allow
        if let server = runtime.loopbackServer {
            await server.setAllowLanEgress(allow)
        }
    }

    // MARK: - Local LLM Proxy Relay & `fx` Settings Sync

    /// Registers or clears the isolated host `UnkernelLLMServer` port for `cobalt-llm.internal:80` Wisp interception.
    public func setLLMProxyPort(_ port: UInt16?) async {
        let normalized = (port ?? 0) > 0 ? port : nil
        self.llmProxyPort = normalized
        if let server = runtime.loopbackServer {
            await server.setLLMProxyPort(normalized)
        }
        if normalized == nil {
            resetGuestLLMRelayState()
        } else if snapshot.state.isReady {
            await ensureGuestLLMRelay()
        }
    }

    /// Currently registered isolated host `UnkernelLLMServer` port, if any.
    public func currentLLMProxyPort() -> UInt16? {
        llmProxyPort
    }

    private func resetGuestLLMRelayState() {
        guestLLMRelayWarmupTask?.cancel()
        guestLLMRelayWarmupTask = nil
        if case let .starting(task) = guestLLMRelayState {
            task.cancel()
        }
        guestLLMRelayState = .idle
    }

    private func scheduleGuestLLMRelayWarmup() {
        guard let port = llmProxyPort, port > 0, snapshot.state.isReady else { return }
        switch guestLLMRelayState {
        case .ready, .starting:
            return
        case .idle:
            break
        }
        guestLLMRelayWarmupTask?.cancel()
        let expectedGen = bootGeneration
        guestLLMRelayWarmupTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(250))
            } catch {
                return
            }
            await self?.runWarmupRelayIfCurrent(generation: expectedGen)
        }
    }

    private func runWarmupRelayIfCurrent(generation expectedGen: UInt64) async {
        guestLLMRelayWarmupTask = nil
        guard bootGeneration == expectedGen, snapshot.state.isReady else { return }
        await ensureGuestLLMRelay()
    }

    /// Coalesced, idempotent guest relay starter (`127.0.0.1:11435` → `cobalt-llm.internal:80`).
    /// `fx` v0.0.20 strictly requires plain-HTTP provider `base_url` hosts to be `localhost`, `127.0.0.1`,
    /// or `[::1]`. Runs a minimal `python3 -S` `socket`+`select` forwarder (~9 MB RSS, ~250 ms startup,
    /// zero `asyncio` import overhead) and waits until the listening socket is bound before returning.
    public func ensureGuestLLMRelay() async {
        MainThreadGuard.assertOffMain()
        guestLLMRelayWarmupTask?.cancel()
        guestLLMRelayWarmupTask = nil
        guard let port = llmProxyPort, port > 0, snapshot.state.isReady else {
            return
        }
        switch guestLLMRelayState {
        case .ready:
            return
        case let .starting(existing):
            _ = await existing.value
            return
        case .idle:
            break
        }

        let expectedGen = bootGeneration
        let task = Task<Bool, Never> { [weak self] in
            guard let self else { return false }
            return await self.startGuestLLMRelayImpl(generation: expectedGen)
        }
        guestLLMRelayState = .starting(task)
        _ = await task.value
    }

    private func startGuestLLMRelayImpl(generation expectedGen: UInt64) async -> Bool {
        let startedAt = ContinuousClock.now
        do {
            let result = try await runtime.exec(
                command: Self.guestLLMRelayBootstrapCommand,
                cwd: "/tmp",
                env: nil,
                timeoutMs: 8_000
            )
            guard bootGeneration == expectedGen, snapshot.state.isReady else {
                return false
            }
            if result.exitCode == 0, !result.timedOut {
                guestLLMRelayState = .ready
                return true
            }
            guestLLMRelayState = .idle
            let elapsedMs = UnkernelTelemetry.elapsedMs(since: startedAt)
            let errorCode: String
            if result.timedOut {
                errorCode = "relay_exec_timeout"
            } else {
                let token = result.stderr
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .split(whereSeparator: { $0.isWhitespace || $0 == ":" })
                    .first
                    .map(String.init) ?? ""
                switch token {
                case "python3_missing", "relay_exited", "relay_timeout":
                    errorCode = token
                default:
                    errorCode = "relay_exit_\(result.exitCode)"
                }
            }
            Telemetry.log(.warn, .app, "unkernel llm relay failed", data: [
                "error_code": .string(errorCode),
                "exit_code": .int(Int(result.exitCode)),
                "ms": .int(elapsedMs),
            ])
            UnkernelTelemetry.capture("unkernel_vm", [
                "stage": .string("llm_relay_failed"),
                "profile": .string(snapshot.profile.rawValue),
                "ok": .bool(false),
                "error_code": .string(errorCode),
                "exit_code": .int(Int(result.exitCode)),
                "ms": .int(elapsedMs),
            ])
            return false
        } catch {
            guard bootGeneration == expectedGen else { return false }
            guestLLMRelayState = .idle
            let elapsedMs = UnkernelTelemetry.elapsedMs(since: startedAt)
            let errorCode = UnkernelTelemetry.errorCode(error)
            Telemetry.log(.warn, .app, "unkernel llm relay failed", data: [
                "error_code": .string(errorCode),
                "ms": .int(elapsedMs),
            ])
            UnkernelTelemetry.capture("unkernel_vm", [
                "stage": .string("llm_relay_failed"),
                "profile": .string(snapshot.profile.rawValue),
                "ok": .bool(false),
                "error_code": .string(errorCode),
                "ms": .int(elapsedMs),
            ])
            return false
        }
    }

    /// Writes/merges `/mnt/io/.fx/settings.json` strictly off-main, preserving existing manual cloud API keys and providers.
    public func syncFxSettings(
        preset: UnkernelLLMProviderPreset,
        appleStatus: UnkernelAppleModelStatus,
        mlxStatus: UnkernelLocalMLXStatus = .unconfigured,
        cloudStatus: UnkernelCloudStatus = .unconfigured,
        lanModelName: String
    ) async throws {
        MainThreadGuard.assertOffMain()
        let config = FxSettingsWriter.Configuration(
            appleStatus: appleStatus,
            mlxStatus: mlxStatus,
            cloudStatus: cloudStatus,
            lanModelName: lanModelName,
            activePreset: preset
        )
        _ = try FxSettingsWriter.writeSettings(
            workspaceRoot: nineP.ioRootURL,
            configuration: config
        )
        _ = try? FxAgentsGuideWriter.syncIfManaged(workspaceRoot: nineP.ioRootURL)
    }

    private static let guestLLMRelayBootstrapCommand = """
    if [ -f /tmp/cobalt-llm-relay.pid ] && [ -f /tmp/cobalt-llm-relay.ready ] && kill -0 "$(cat /tmp/cobalt-llm-relay.pid 2>/dev/null)" 2>/dev/null; then exit 0; fi
    if ! command -v python3 >/dev/null 2>&1; then echo python3_missing >&2; exit 1; fi
    rm -f /tmp/cobalt-llm-relay.ready
    cat <<'PY' >/tmp/cobalt-llm-relay.py
    import errno, os, select, signal, socket, struct, sys, time

    LISTEN_HOST = "127.0.0.1"
    LISTEN_PORT = 11435
    TARGET_HOST = "cobalt-llm.internal"
    TARGET_PORT = 80
    PID_FILE = "/tmp/cobalt-llm-relay.pid"
    READY_FILE = "/tmp/cobalt-llm-relay.ready"
    CONNECT_TIMEOUT = 10.0

    def main():
        if hasattr(signal, "SIGHUP"):
            signal.signal(signal.SIGHUP, signal.SIG_IGN)
        srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        srv.bind((LISTEN_HOST, LISTEN_PORT))
        srv.listen(32)
        srv.setblocking(False)
        with open(PID_FILE, "w") as f:
            f.write(str(os.getpid()))
        with open(READY_FILE, "w") as f:
            f.write("1")

        peers = {}
        bufs = {}
        eof_in = set()
        shut_out = set()
        clients = set()
        connecting = {}
        connecting_clients = {}
        pending_out = {}
        cached_addr = None

        def resolve_target():
            nonlocal cached_addr
            if cached_addr is not None:
                return cached_addr
            infos = socket.getaddrinfo(TARGET_HOST, TARGET_PORT, socket.AF_INET, socket.SOCK_STREAM)
            if not infos:
                infos = socket.getaddrinfo(TARGET_HOST, TARGET_PORT, socket.AF_UNSPEC, socket.SOCK_STREAM)
            af, socktype, proto, _, sa = infos[0]
            cached_addr = (af, socktype, proto, sa)
            return cached_addr

        def abort_connecting(u_sock):
            entry = connecting.pop(u_sock, None)
            pending_out.pop(u_sock, None)
            try:
                u_sock.close()
            except Exception:
                pass
            if entry is not None:
                c_sock, _ = entry
                connecting_clients.pop(c_sock, None)
                clients.discard(c_sock)
                try:
                    c_sock.close()
                except Exception:
                    pass

        def close_pair(s, abort_peer=False):
            p = peers.pop(s, None)
            bufs.pop(s, None)
            eof_in.discard(s)
            shut_out.discard(s)
            clients.discard(s)
            try:
                s.close()
            except Exception:
                pass
            if p is not None:
                peers.pop(p, None)
                bufs.pop(p, None)
                eof_in.discard(p)
                shut_out.discard(p)
                clients.discard(p)
                if abort_peer:
                    try:
                        p.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
                    except Exception:
                        pass
                try:
                    p.close()
                except Exception:
                    pass

        def maybe_finish_half_close(dst):
            src = peers.get(dst)
            if src is None:
                return
            if src in eof_in and not bufs.get(dst):
                if dst not in shut_out:
                    shut_out.add(dst)
                    try:
                        dst.shutdown(socket.SHUT_WR)
                    except Exception:
                        pass
                if dst in eof_in and not bufs.get(src):
                    close_pair(dst)

        while True:
            rlist = [srv] + [s for s in peers if s not in eof_in] + list(connecting_clients.keys())
            wlist = [s for s, b in bufs.items() if b and s in peers] + list(connecting.keys())
            timeout = 30.0
            if connecting:
                now = time.monotonic()
                soonest = min(dl for _, dl in connecting.values())
                timeout = max(0.05, min(1.0, soonest - now))
            try:
                rs, ws, _ = select.select(rlist, wlist, [], timeout)
            except Exception:
                continue
            for s in rs:
                if s is srv:
                    c = None
                    u = None
                    try:
                        c, _ = srv.accept()
                        c.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
                        c.setblocking(False)
                        af, socktype, proto, sa = resolve_target()
                        u = socket.socket(af, socktype, proto)
                        u.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
                        u.setblocking(False)
                        err = u.connect_ex(sa)
                        if err == 0:
                            clients.add(c)
                            peers[c] = u
                            peers[u] = c
                            bufs[c] = bytearray()
                            bufs[u] = bytearray()
                        elif err in (errno.EINPROGRESS, errno.EWOULDBLOCK, errno.EALREADY):
                            clients.add(c)
                            connecting[u] = (c, time.monotonic() + CONNECT_TIMEOUT)
                            connecting_clients[c] = u
                            pending_out[u] = bytearray()
                        else:
                            cached_addr = None
                            u.close()
                            c.close()
                    except Exception:
                        cached_addr = None
                        if u is not None:
                            try:
                                u.close()
                            except Exception:
                                pass
                        if c is not None:
                            clients.discard(c)
                            try:
                                c.close()
                            except Exception:
                                pass
                elif s in connecting_clients:
                    u = connecting_clients.get(s)
                    if u is None:
                        continue
                    try:
                        data = s.recv(65536)
                    except BlockingIOError:
                        continue
                    except Exception:
                        abort_connecting(u)
                        continue
                    if not data:
                        abort_connecting(u)
                    else:
                        pending_out[u].extend(data)
                elif s in peers:
                    p = peers.get(s)
                    try:
                        data = s.recv(65536)
                    except BlockingIOError:
                        continue
                    except Exception:
                        close_pair(s, abort_peer=(s in clients and p is not None and p not in eof_in))
                        continue
                    if p is None:
                        continue
                    if not data:
                        if s in clients and p not in eof_in:
                            close_pair(s, abort_peer=True)
                        else:
                            eof_in.add(s)
                            maybe_finish_half_close(p)
                    else:
                        bufs[p].extend(data)
            for s in ws:
                if s in connecting:
                    c, _ = connecting.pop(s)
                    connecting_clients.pop(c, None)
                    queued = pending_out.pop(s, bytearray())
                    try:
                        so_err = s.getsockopt(socket.SOL_SOCKET, socket.SO_ERROR)
                    except Exception:
                        so_err = errno.EIO
                    if so_err != 0:
                        cached_addr = None
                        clients.discard(c)
                        try:
                            s.close()
                        except Exception:
                            pass
                        try:
                            c.close()
                        except Exception:
                            pass
                    else:
                        peers[c] = s
                        peers[s] = c
                        bufs[c] = bytearray()
                        bufs[s] = queued
                    continue
                if s not in peers:
                    continue
                b = bufs.get(s)
                if not b:
                    maybe_finish_half_close(s)
                    continue
                p = peers.get(s)
                try:
                    n = s.send(b)
                    if n > 0:
                        del b[:n]
                except BlockingIOError:
                    pass
                except Exception:
                    close_pair(s, abort_peer=(s in clients and p is not None and p not in eof_in))
                    continue
                maybe_finish_half_close(s)
            if connecting:
                now = time.monotonic()
                expired = [u_sock for u_sock, (_, dl) in connecting.items() if now >= dl]
                for u_sock in expired:
                    cached_addr = None
                    abort_connecting(u_sock)

    if __name__ == "__main__":
        try:
            main()
        except Exception as exc:
            try:
                sys.stderr.write(type(exc).__name__ + "\\n")
                sys.stderr.flush()
            except Exception:
                pass
            sys.exit(1)
    PY
    python3 -S /tmp/cobalt-llm-relay.py </dev/null >/dev/null 2>/tmp/cobalt-llm-relay.log &
    PID=$!
    echo "$PID" >/tmp/cobalt-llm-relay.pid
    i=0
    while [ "$i" -lt 40 ]; do
        [ -f /tmp/cobalt-llm-relay.ready ] && exit 0
        if ! kill -0 "$PID" 2>/dev/null; then
            echo relay_exited >&2
            exit 1
        fi
        i=$((i + 1))
        sleep 0.05
    done
    echo relay_timeout >&2
    exit 1
    """

    // MARK: - Guest HTTP & Services

    public func guestFetch(
        port: UInt16,
        method: String = "GET",
        path: String,
        headers: [String: String] = [:],
        body: Data? = nil,
        timeoutMs: Int? = nil,
        caller: UnkernelCaller = .cobalt
    ) async throws -> UnkernelGuestHTTPResponse {
        MainThreadGuard.assertOffMain()
        try enforceCallerPolicy(caller)
        if !snapshot.state.isReady {
            try await boot()
        }

        beginActiveWork()
        defer { endActiveWork() }

        return try await EngineClock.measure("unkernel.fetch") {
            try await self.runtime.guestFetch(
                port: port,
                method: method,
                path: path,
                headers: headers,
                body: body,
                timeoutMs: timeoutMs
            )
        }
    }

    private struct ManagedServiceSpec {
        let port: UInt16
        let healthPath: String
        let acceptedStatuses: Set<Int>
    }

    private static func managedServiceSpec(for service: UnkernelService) -> ManagedServiceSpec? {
        switch service.rawValue {
        case "cobalt":
            ManagedServiceSpec(port: 9000, healthPath: "/", acceptedStatuses: [200])
        case "helper":
            ManagedServiceSpec(port: 9100, healthPath: "/", acceptedStatuses: [200, 403])
        case "ytdlp":
            ManagedServiceSpec(port: 9300, healthPath: "/health", acceptedStatuses: [200])
        default:
            nil
        }
    }

    /// Ensures a named guest service (e.g. `.cobalt`, `.helper`, `.ytdlp`, `.ffmpeg`) is booted and ready.
    @discardableResult
    public func ensureService(_ service: UnkernelService) async throws -> UnkernelServiceStatus {
        MainThreadGuard.assertOffMain()
        if !snapshot.state.isReady {
            try await boot()
        }
        if snapshot.services.isRunning(service) {
            return snapshot.services
        }

        // Refresh live stats from runtime first.
        if let live = try? await runtime.stats() {
            snapshot.jitStats = live.jit
            if live.ramMB > 0 { snapshot.ramMB = live.ramMB }
            snapshot.services = live.services
            publishSnapshot()
            if snapshot.services.isRunning(service) {
                return snapshot.services
            }
        }

        let serviceStart = ContinuousClock.now
        func emitServiceResult(ok: Bool, error: (any Error)? = nil) {
            var values: [String: TelemetryValue] = [
                "stage": .string("service_started"),
                "service": .string(service.rawValue),
                "ok": .bool(ok),
                "ms": .int(UnkernelTelemetry.elapsedMs(since: serviceStart)),
            ]
            if let error {
                values["error_code"] = .string(UnkernelTelemetry.errorCode(error))
            }
            UnkernelTelemetry.capture("unkernel_pty", values)
        }

        do {
            if let spec = Self.managedServiceSpec(for: service) {
                let hasSvc = try await exec(
                    "[ -x /usr/local/bin/cobalt-svc ]",
                    timeoutMs: 5_000,
                    caller: .helper,
                    tool: "ensure_service"
                )
                guard hasSvc.exitCode == 0 else {
                    let err = UnkernelError.rpcError(
                        code: "SERVICE_UNAVAILABLE",
                        message: "Service '\(service.rawValue)' requires full cobalt profile"
                    )
                    emitServiceResult(ok: false, error: err)
                    throw err
                }

                let startRes = try await exec(
                    "/usr/local/bin/cobalt-svc start \(service.rawValue)",
                    timeoutMs: 25_000,
                    caller: .helper,
                    tool: "ensure_service"
                )
                guard startRes.exitCode == 0 else {
                    let detail = startRes.stderr.isEmpty ? startRes.stdout : startRes.stderr
                    let err = UnkernelError.rpcError(
                        code: "SERVICE_UNAVAILABLE",
                        message: "Failed to start service '\(service.rawValue)': \(detail)"
                    )
                    emitServiceResult(ok: false, error: err)
                    throw err
                }

                let deadline = ContinuousClock.now + .seconds(15)
                var ready = false
                while true {
                    try Task.checkCancellation()
                    if let resp = try? await runtime.guestFetch(
                        port: spec.port,
                        method: "GET",
                        path: spec.healthPath,
                        headers: [:],
                        body: nil,
                        timeoutMs: 2_000
                    ), spec.acceptedStatuses.contains(resp.status) {
                        ready = true
                        break
                    }

                    let statusRes = try await exec(
                        "/usr/local/bin/cobalt-svc status \(service.rawValue)",
                        timeoutMs: 5_000,
                        caller: .helper,
                        tool: "ensure_service"
                    )
                    if statusRes.exitCode != 0 {
                        let detail = statusRes.stderr.isEmpty ? statusRes.stdout : statusRes.stderr
                        let err = UnkernelError.rpcError(
                            code: "SERVICE_UNAVAILABLE",
                            message: "Service '\(service.rawValue)' exited before becoming ready: \(detail)"
                        )
                        emitServiceResult(ok: false, error: err)
                        throw err
                    }

                    if ContinuousClock.now >= deadline {
                        break
                    }
                    try await Task.sleep(for: .milliseconds(250))
                }

                guard ready else {
                    let err = UnkernelError.rpcError(
                        code: "SERVICE_UNAVAILABLE",
                        message: "Service '\(service.rawValue)' did not become ready on port \(spec.port)"
                    )
                    emitServiceResult(ok: false, error: err)
                    throw err
                }

                if !snapshot.services.runningServices.contains(service.rawValue) {
                    snapshot.services.runningServices.append(service.rawValue)
                    snapshot.services.runningServices.sort()
                }
                snapshot.services.servicePorts[service.rawValue] = spec.port
                if service == .helper {
                    snapshot.services.helperReady = true
                    snapshot.services.helperPort = spec.port
                }
                publishSnapshot()
                emitServiceResult(ok: true)
                return snapshot.services
            }

            // Probe CLI tools via `command -v`.
            let probeCmd: String
            switch service {
            case .ffmpeg:
                probeCmd = "command -v ffmpeg"
            case .python:
                probeCmd = "command -v python3"
            case .node:
                probeCmd = "command -v node"
            default:
                probeCmd = "command -v \(service.rawValue)"
            }

            let result = try await exec(probeCmd, caller: .helper, tool: "ensure_service")
            guard result.exitCode == 0 else {
                let err = UnkernelError.rpcError(
                    code: "SERVICE_UNAVAILABLE",
                    message: "Service '\(service.rawValue)' unavailable: \(result.stderr.isEmpty ? result.stdout : result.stderr)"
                )
                emitServiceResult(ok: false, error: err)
                throw err
            }
            if !snapshot.services.runningServices.contains(service.rawValue) {
                snapshot.services.runningServices.append(service.rawValue)
                snapshot.services.runningServices.sort()
            }
            publishSnapshot()
            emitServiceResult(ok: true)
            return snapshot.services
        } catch let err as UnkernelError {
            if case .rpcError(let code, _) = err, code == "SERVICE_UNAVAILABLE" {
                throw err
            }
            emitServiceResult(ok: false, error: err)
            throw err
        } catch {
            emitServiceResult(ok: false, error: error)
            throw error
        }
    }

    // MARK: - Host-Side 9P Filesystem Helpers (Direct Swift Access)

    public func listFiles(mount: UnkernelMount = .io, path: String = "/") async throws -> [UnkernelFileEntry] {
        MainThreadGuard.assertOffMain()
        return try await nineP.listFiles(mount: mount, path: path)
    }

    public func readFile(
        mount: UnkernelMount = .io,
        path: String,
        offset: UInt64 = 0,
        maxBytes: Int = 256 * 1024
    ) async throws -> (data: Data, totalSize: UInt64, eof: Bool) {
        MainThreadGuard.assertOffMain()
        return try await nineP.readFile(mount: mount, path: path, offset: offset, maxBytes: maxBytes)
    }

    public func writeFile(
        path: String,
        data: Data,
        append: Bool = false,
        mode: Int? = nil
    ) async throws -> UnkernelNinePWriteResponse {
        MainThreadGuard.assertOffMain()
        return try await nineP.writeFile(path: path, data: data, append: append, mode: mode)
    }

    public func deleteFile(
        mount: UnkernelMount = .io,
        path: String,
        isDirectory: Bool = false
    ) async throws {
        MainThreadGuard.assertOffMain()
        try await nineP.remove(mount: mount, virtualPath: path, isDir: isDirectory)
    }

    public func hostFileURL(mount: UnkernelMount = .io, path: String) throws -> URL {
        MainThreadGuard.assertOffMain()
        return try nineP.resolveJailedURL(mount: mount, for: path)
    }

    // MARK: - Rootfs `.erofs` Image Management (Off-Main)

    /// Copies and verifies a user-selected `.erofs` image into `AppGroup/Unkernel` off the main thread,
    /// marks it excluded from iCloud/iTunes backup, and registers it with the loopback block server.
    public func importRootfsImage(
        from securityScopedURL: URL,
        destinationDirectory: URL? = nil
    ) async throws -> String {
        MainThreadGuard.assertOffMain()
        let accessed = securityScopedURL.startAccessingSecurityScopedResource()
        defer {
            if accessed {
                securityScopedURL.stopAccessingSecurityScopedResource()
            }
        }

        let rawName = securityScopedURL.lastPathComponent
        guard !rawName.isEmpty,
              !rawName.contains("/"),
              !rawName.contains("\\"),
              !rawName.contains(".."),
              rawName.lowercased().hasSuffix(".erofs")
        else {
            throw UnkernelError.invalidResponse("Selected file must be a .erofs image.")
        }

        let fm = FileManager.default
        let attrs = try fm.attributesOfItem(atPath: securityScopedURL.path)
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        guard size > 0 else {
            throw UnkernelError.invalidResponse("Selected .erofs image is empty.")
        }

        let targetDir = destinationDirectory ?? AppGroup.directory("Unkernel")
        try fm.createDirectory(at: targetDir, withIntermediateDirectories: true)

        let destURL = targetDir.appendingPathComponent(rawName)
        let tempURL = targetDir.appendingPathComponent(".\(rawName).\(UUID().uuidString).tmp")
        defer { try? fm.removeItem(at: tempURL) }

        if fm.fileExists(atPath: tempURL.path) {
            try fm.removeItem(at: tempURL)
        }
        try fm.copyItem(at: securityScopedURL, to: tempURL)

        var resourceValues = URLResourceValues()
        resourceValues.isExcludedFromBackup = true
        var mutableTemp = tempURL
        try mutableTemp.setResourceValues(resourceValues)

        if fm.fileExists(atPath: destURL.path) {
            _ = try fm.replaceItemAt(destURL, withItemAt: tempURL)
        } else {
            try fm.moveItem(at: tempURL, to: destURL)
        }

        var mutableDest = destURL
        try? mutableDest.setResourceValues(resourceValues)

        // Persist a fresh streaming SHA-256 sidecar so update detection stays accurate after manual imports.
        if let sha = try? UnkernelRootfsDownloader.streamingSHA256Hex(ofFileAt: destURL) {
            let sidecarURL = UnkernelRootfsDownloader.sha256SidecarURL(forImageAt: destURL)
            try? Data("\(sha)\n".utf8).write(to: sidecarURL, options: [.atomic])
            var mutableSidecar = sidecarURL
            try? mutableSidecar.setResourceValues(resourceValues)
        }

        await registerInstalledImage(name: rawName, url: destURL)
        return rawName
    }

    /// Directory where downloaded/imported `.erofs` rootfs images are stored off-main.
    public func rootfsStorageDirectory() -> URL {
        MainThreadGuard.assertOffMain()
        if let first = extraImageSearchDirectories.first {
            return first
        }
        return AppGroup.directory("Unkernel")
    }

    /// Registers a newly downloaded or imported `.erofs` image with the loopback block server and clears `.imageMissing`.
    public func registerInstalledImage(name: String, url: URL) async {
        MainThreadGuard.assertOffMain()
        if let server = runtime.loopbackServer {
            _ = try? await server.registerBlockImage(name: name, url: url, isBundled: false)
        }
        if snapshot.state == .imageMissing {
            snapshot.state = .cold
            snapshot.lastError = nil
            publishSnapshot()
        }
    }

    /// Checks whether the `.erofs` rootfs image required for the current profile (or `name`) is installed on disk.
    public func hasInstalledImage(named name: String? = nil) async -> Bool {
        MainThreadGuard.assertOffMain()
        guard runtime.requiresInstalledRootfsImage else { return true }
        let target = name ?? activeImageName ?? snapshot.profile.defaultImageName
        let installed = await installedImageDetails()
        return installed.contains(where: { $0.name == target })
    }

    /// Scans `AppGroup/Unkernel` and bundled asset directories off the main thread for installed `.erofs` images
    /// along with their stored `.sha256` sidecars (if present).
    public func installedImageDetails(extraDirectories: [URL] = []) async -> [UnkernelInstalledImage] {
        MainThreadGuard.assertOffMain()
        var byName: [String: UnkernelInstalledImage] = [:]

        if let server = runtime.loopbackServer {
            let discovered = await server.refreshBlockImages()
            for info in discovered {
                let sha = UnkernelRootfsDownloader.readSidecarSHA256(forImageAt: info.url)
                byName[info.name] = UnkernelInstalledImage(
                    name: info.name,
                    bytes: Int64(clamping: info.size),
                    sha256: sha
                )
            }
        }

        var searchDirs: [URL] = extraDirectories + extraImageSearchDirectories
        if !RunningTests.now {
            let root = AppGroup.directory("Unkernel")
            searchDirs.append(root)
            searchDirs.append(root.appendingPathComponent("images", isDirectory: true))
            if let devDist = UnkernelLoopbackServer.devRootfsDistDirectoryURL() {
                searchDirs.append(devDist)
            }
            let webAssets = UnkernelRuntimeFactory.defaultResourcesRoot(fallback: root)
            searchDirs.append(webAssets)
            searchDirs.append(webAssets.appendingPathComponent("vendor", isDirectory: true))
        }

        let fm = FileManager.default
        for dir in searchDirs {
            guard let items = try? fm.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey],
                options: [.skipsHiddenFiles]
            ) else { continue }

            for item in items where item.pathExtension.lowercased() == "erofs" {
                let name = item.lastPathComponent
                if byName[name] != nil { continue }
                if let vals = try? item.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
                   vals.isRegularFile == true,
                   let fileSize = vals.fileSize
                {
                    let sha = UnkernelRootfsDownloader.readSidecarSHA256(forImageAt: item)
                    byName[name] = UnkernelInstalledImage(
                        name: name,
                        bytes: Int64(fileSize),
                        sha256: sha
                    )
                }
            }
        }

        return byName.values.sorted {
            $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    /// Scans `AppGroup/Unkernel` and bundled asset directories off the main thread for installed `.erofs` images.
    public func installedImages(extraDirectories: [URL] = []) async -> [(name: String, bytes: Int64)] {
        await installedImageDetails(extraDirectories: extraDirectories).map {
            (name: $0.name, bytes: $0.bytes)
        }
    }

    // MARK: - Smoke Test

    public func runSmokeTest(imageName: String? = nil, iterations: Int = 5) async throws -> UnkernelSmokeReport {
        MainThreadGuard.assertOffMain()
        startEventLoopIfNeeded()
        beginActiveWork()
        defer { endActiveWork() }

        do {
            let report = try await EngineClock.measure("unkernel.smoke") {
                let report = try await self.runtime.smokeTest(imageName: imageName, iterations: iterations)
                if let jit = report.jitStats {
                    self.snapshot.jitStats = jit
                }
                if let mem = report.memoryMiB, mem > 0 {
                    self.snapshot.ramMB = mem
                }
                self.publishSnapshot()
                return report
            }
            var values: [String: TelemetryValue] = [
                "stage": .string("smoke_test"),
                "profile": .string(snapshot.profile.rawValue),
                "memory_cap_mb": .int(snapshot.memoryCapMB),
                "ram_mb": .int(report.memoryMiB ?? snapshot.ramMB),
                "ok": .bool(report.ok),
                "services_count": .int(activeServicesCount()),
                "smoke_passed": .int(report.checks.filter(\.ok).count),
                "smoke_total": .int(report.checks.count),
            ]
            if let bootMs = report.bootMs {
                values["boot_ms"] = .int(max(0, Int(bootMs.rounded())))
            }
            if let mips = report.jitMips, mips.isFinite {
                values["jit_mips"] = .double((mips * 10.0).rounded() / 10.0)
            }
            if !report.ok {
                values["error_code"] = .string("smoke_failed")
            }
            UnkernelTelemetry.capture("unkernel_vm", values)
            return report
        } catch {
            UnkernelTelemetry.capture("unkernel_vm", [
                "stage": .string("smoke_test"),
                "profile": .string(snapshot.profile.rawValue),
                "memory_cap_mb": .int(snapshot.memoryCapMB),
                "ram_mb": .int(snapshot.ramMB),
                "ok": .bool(false),
                "error_code": .string(UnkernelTelemetry.errorCode(error)),
            ])
            throw error
        }
    }

    // MARK: - MCP State & Activity Feed

    public func setMCPPaused(_ paused: Bool) {
        guard snapshot.mcpPaused != paused else { return }
        snapshot.mcpPaused = paused
        publishSnapshot()
        UnkernelTelemetry.capture("unkernel_mcp", [
            "event": .string("paused_changed"),
            "transport": .string("all"),
            "paused": .bool(paused),
        ])
    }

    public func setLocalMCPAttachedCount(_ count: Int) {
        localMCPAttachedCount = max(0, count)
        recomputeMCPAttachedCount()
    }

    public func setRelayMCPAttached(_ attached: Bool) {
        relayMCPAttached = attached
        recomputeMCPAttachedCount()
    }

    public func setMCPAttachedCount(_ count: Int) {
        setLocalMCPAttachedCount(count)
    }

    private func recomputeMCPAttachedCount() {
        let total = localMCPAttachedCount + (relayMCPAttached ? 1 : 0)
        guard snapshot.mcpAttachedCount != total else { return }
        snapshot.mcpAttachedCount = total
        publishSnapshot()
    }

    public func recordActivity(_ event: UnkernelActivityEvent) {
        upsertActivity(event)
    }

    public func clearActivityHistory() {
        guard !activities.isEmpty else { return }
        activities.removeAll()
        publishActivities()
    }

    // MARK: - AppLifecycle & Purgeable Handlers

    public func handleLifecycle(_ event: LifecycleEvent, snapshot lifecycleSnapshot: LifecycleSnapshot) async {
        lastLifecyclePhase = lifecycleSnapshot.phase
        switch event {
        case .willEnterForeground, .becameActive, .unhidden:
            cancelBackgroundGrace()

        case let .thermalChanged(state):
            if state == .critical {
                if snapshot.state.isReady || snapshot.state == .booting {
                    await shutdown(nextState: .throttled, reason: .backgroundSleep("throttled"), graceful: false)
                } else if snapshot.state != .throttled {
                    snapshot.state = snapshot.isSupported ? .throttled : .unsupported
                    publishSnapshot()
                }
            } else if snapshot.state == .throttled {
                snapshot.state = .cold
                snapshot.lastError = nil
                publishSnapshot()
            }

        case .willTerminate:
            await shutdown(nextState: .cold, reason: .shutdown, graceful: false)

        default:
            break
        }
    }

    /// Reclaims 100% of guest RAM by cleanly tearing down the `WKWebView` runtime while preserving `/mnt/io` on disk.
    ///
    /// When the app is in the foreground with an active interactive session (open `fx acp`, PTY, or running command)
    /// and live Jetsam headroom is comfortably above `activeMemoryWarningShutdownThresholdMB`, a system-wide memory
    /// warning (often fired by out-of-process Apple Foundation Models / WebContent spikes) is deferred rather than
    /// killing the user's in-flight session mid-turn.
    public func purge(_ level: PurgeLevel) async {
        switch level {
        case .memoryWarning:
            cancelBackgroundGrace()
            let isVMRunningOrBooting = snapshot.state.isReady || snapshot.state == .booting
            let hasInteractiveSession = hasActiveACP() || hasOpenPTY() || activeWorkCount > 0
            let isForeground = lastLifecyclePhase != .background
            if isVMRunningOrBooting,
               isForeground,
               hasInteractiveSession,
               let availableMB = availableMemoryMBProvider(),
               availableMB >= Self.activeMemoryWarningShutdownThresholdMB
            {
                UnkernelTelemetry.capture("unkernel_vm", [
                    "stage": .string("memory_warning_deferred"),
                    "profile": .string(snapshot.profile.rawValue),
                    "memory_cap_mb": .int(snapshot.memoryCapMB),
                    "ram_mb": .int(snapshot.ramMB),
                    "active_ptys": .int(openPTYCount()),
                    "active_acp": .int(activeACPSessions.count),
                    "os_available_mb": .int(availableMB),
                ])
                return
            }
            await shutdown(nextState: .suspended, reason: .backgroundSleep("memory_warning"), graceful: false)
        case .background:
            lastLifecyclePhase = .background
            if snapshot.state.isReady || snapshot.state == .booting {
                startBackgroundGrace()
            }
        }
    }

    private func startBackgroundGrace() {
        guard backgroundGraceTask == nil else { return }
        let delay = backgroundGracePeriod
        let gate = BackgroundGraceGate()
        backgroundGraceGate = gate
        gate.begin { [weak self] done in
            guard let self else {
                done()
                return
            }
            Task {
                await self.handleBackgroundGraceExpired()
                done()
            }
        }
        backgroundGraceTask = Task { [weak self] in
            do {
                try await Task.sleep(for: delay)
            } catch {
                return
            }
            await self?.finishBackgroundGraceTimer()
        }
    }

    private func finishBackgroundGraceTimer() async {
        backgroundGraceTask = nil
        defer {
            backgroundGraceGate?.end()
            backgroundGraceGate = nil
        }
        guard !Task.isCancelled,
              lastLifecyclePhase == .background,
              snapshot.state.isReady || snapshot.state == .booting
        else {
            return
        }
        await shutdown(nextState: .suspended, reason: .backgroundSleep(nil), graceful: false)
    }

    private func handleBackgroundGraceExpired() async {
        backgroundGraceTask?.cancel()
        backgroundGraceTask = nil
        defer {
            backgroundGraceGate?.end()
            backgroundGraceGate = nil
        }
        guard snapshot.state.isReady || snapshot.state == .booting else { return }
        await shutdown(nextState: .suspended, reason: .backgroundSleep(nil), graceful: false)
    }

    private func cancelBackgroundGrace() {
        backgroundGraceTask?.cancel()
        backgroundGraceTask = nil
        backgroundGraceGate?.end()
        backgroundGraceGate = nil
    }

    // MARK: - Runtime Event Processing

    private func startEventLoopIfNeeded() {
        guard eventLoopTask == nil else { return }
        let stream = runtime.events
        eventLoopTask = Task { [weak self] in
            for await event in stream {
                guard let self else { break }
                await self.handleRuntimeEvent(event)
            }
        }
    }

    private func attachLoopbackPTYHandlerIfAvailable() async {
        guard let server = runtime.loopbackServer else { return }
        await server.setPTYClientMessageHandler { [weak self] sessionId, message in
            Task { [weak self] in
                await self?.handlePTYClientMessage(sessionId: sessionId, message: message)
            }
        }
    }

    private func handlePTYClientMessage(sessionId: String, message: UnkernelPTYClientMessage) async {
        switch message {
        case let .input(data):
            try? await writePTY(sessionId: sessionId, data: data)
        case let .resize(cols, rows):
            try? await resizePTY(sessionId: sessionId, cols: cols, rows: rows)
        case let .signal(sig):
            try? await signalPTY(sessionId: sessionId, signal: sig)
        }
    }

    private func handleRuntimeEvent(_ event: UnkernelRuntimeEvent) async {
        switch event {
        case .ready:
            break

        case let .ptyData(sessionId, data):
            let buffer = ptyBuffers[sessionId] ?? {
                let created = UnkernelPTYBuffer()
                ptyBuffers[sessionId] = created
                return created
            }()
            buffer.append(data)
            if let server = runtime.loopbackServer {
                await server.broadcastPTYOutput(sessionId: sessionId, data: data)
            }

        case let .ptyExit(sessionId, exitCode):
            if let idx = snapshot.activePTYs.firstIndex(where: { $0.id == sessionId }) {
                let caller = snapshot.activePTYs[idx].origin
                snapshot.activePTYs[idx].exited = true
                snapshot.activePTYs[idx].exitCode = exitCode
                publishSnapshot()
                if let openedAt = ptyOpenedAt.removeValue(forKey: sessionId) {
                    emitPTYClosed(
                        sessionId: sessionId,
                        caller: caller,
                        openedAt: openedAt,
                        exitCode: exitCode,
                        closeReason: "process_exit"
                    )
                }
            }
            if let server = runtime.loopbackServer {
                await server.broadcastPTYExit(sessionId: sessionId, exitCode: exitCode)
            }
            scheduleIdleSleepIfEligible()

        case let .acpMessage(sessionId, line):
            publishACPEvent(.message(sessionId: sessionId, line: line))

        case let .acpStderr(sessionId, line):
            publishACPEvent(.stderr(sessionId: sessionId, line: line))

        case let .acpExit(sessionId, exitCode):
            activeACPSessions.remove(sessionId)
            publishACPEvent(.exit(sessionId: sessionId, exitCode: exitCode))
            scheduleIdleSleepIfEligible()

        case let .stats(jit, ramMB, services):
            snapshot.jitStats = jit
            if ramMB > 0 { snapshot.ramMB = ramMB }
            if let services { snapshot.services = services }
            snapshot.jetsamLimitMB = Self.currentJetsamLimitMB()
            publishSnapshot()

        case let .webContentTerminated(reason):
            bootGeneration &+= 1
            inFlightBoot?.task.cancel()
            inFlightBoot = nil
            cancelIdleSleepTimer()
            cancelBackgroundGrace()
            resetGuestLLMRelayState()
            abortNonInteractiveWork()

            let priorRamMB = snapshot.ramMB
            let priorPTYs = openPTYCount()
            let priorServices = activeServicesCount()
            let remainingPTYs = snapshot.activePTYs
            let remainingOpenedAt = ptyOpenedAt
            ptyOpenedAt.removeAll()
            let ptySessionIDs = Array(ptyBuffers.keys)
            ptyBuffers.removeAll()
            let dyingACP = activeACPSessions
            activeACPSessions.removeAll()

            snapshot.state = .crashed
            snapshot.ramMB = 0
            snapshot.jitStats = .empty
            snapshot.activePTYs = []
            snapshot.services = .empty
            snapshot.loopbackPort = nil
            snapshot.lastError = reason
            publishSnapshot()

            for (sessionId, openedAt) in remainingOpenedAt {
                let caller = remainingPTYs.first(where: { $0.id == sessionId })?.origin ?? .user
                emitPTYClosed(
                    sessionId: sessionId,
                    caller: caller,
                    openedAt: openedAt,
                    exitCode: nil,
                    closeReason: "vm_crashed"
                )
            }
            for sessionId in dyingACP {
                publishACPEvent(.exit(sessionId: sessionId, exitCode: -1))
            }

            var wispMetrics: UnkernelWispMetrics?
            var ninePErrors: Int?
            if let server = runtime.loopbackServer {
                for sessionId in ptySessionIDs {
                    await server.unregisterPTYBuffer(sessionId: sessionId)
                }
                wispMetrics = await server.latestWispMetrics()
                ninePErrors = await server.unexpectedNinePErrorCount()
            }

            var crashValues: [String: TelemetryValue] = [
                "stage": .string("crashed"),
                "profile": .string(snapshot.profile.rawValue),
                "memory_cap_mb": .int(snapshot.memoryCapMB),
                "ram_mb": .int(priorRamMB),
                "ok": .bool(false),
                "error_code": .string("web_content_terminated"),
                "active_ptys": .int(priorPTYs),
                "services_count": .int(priorServices),
            ]
            if let availMB = Self.currentJetsamLimitMB() {
                crashValues["os_available_mb"] = .int(availMB)
            }
            if let wisp = wispMetrics {
                crashValues["wisp_conns"] = .int(wisp.totalConnections)
                crashValues["wisp_blocked"] = .int(wisp.blockedConnections)
                crashValues["wisp_failed"] = .int(wisp.failedConnections)
                crashValues["wisp_tx_bytes"] = .bytes(wisp.bytesSentToRemote)
                crashValues["wisp_rx_bytes"] = .bytes(wisp.bytesReceivedFromRemote)
            }
            if let ninePErrors {
                crashValues["ninep_errors"] = .int(ninePErrors)
            }
            UnkernelTelemetry.capture("unkernel_vm", crashValues)
            Telemetry.log(.error, .app, "unkernel vm crashed", data: [
                "profile": .string(snapshot.profile.rawValue),
                "ram_mb": .int(priorRamMB),
                "active_ptys": .int(priorPTYs),
                "error_code": .string("web_content_terminated"),
            ])

        case let .vmExit(code, reason):
            bootGeneration &+= 1
            inFlightBoot?.task.cancel()
            inFlightBoot = nil
            cancelIdleSleepTimer()
            cancelBackgroundGrace()
            resetGuestLLMRelayState()
            abortNonInteractiveWork()

            let priorRamMB = snapshot.ramMB
            let priorPTYs = openPTYCount()
            let priorServices = activeServicesCount()
            let remainingPTYs = snapshot.activePTYs
            let remainingOpenedAt = ptyOpenedAt
            ptyOpenedAt.removeAll()
            let ptySessionIDs = Array(ptyBuffers.keys)
            ptyBuffers.removeAll()
            let dyingACP = activeACPSessions
            activeACPSessions.removeAll()

            let isCleanExit = (code == 0)
            snapshot.state = isCleanExit ? .cold : .crashed
            snapshot.ramMB = 0
            snapshot.jitStats = .empty
            snapshot.activePTYs = []
            snapshot.services = .empty
            snapshot.loopbackPort = nil
            snapshot.lastError = isCleanExit ? nil : reason
            publishSnapshot()

            for (sessionId, openedAt) in remainingOpenedAt {
                let caller = remainingPTYs.first(where: { $0.id == sessionId })?.origin ?? .user
                emitPTYClosed(
                    sessionId: sessionId,
                    caller: caller,
                    openedAt: openedAt,
                    exitCode: nil,
                    closeReason: "vm_exit"
                )
            }
            for sessionId in dyingACP {
                publishACPEvent(.exit(sessionId: sessionId, exitCode: -1))
            }

            var wispMetrics: UnkernelWispMetrics?
            var ninePErrors: Int?
            if let server = runtime.loopbackServer {
                for sessionId in ptySessionIDs {
                    await server.unregisterPTYBuffer(sessionId: sessionId)
                }
                wispMetrics = await server.latestWispMetrics()
                ninePErrors = await server.unexpectedNinePErrorCount()
            }

            await runtime.shutdown(graceful: false)

            var exitValues: [String: TelemetryValue] = [
                "stage": .string(isCleanExit ? "shutdown" : "crashed"),
                "profile": .string(snapshot.profile.rawValue),
                "memory_cap_mb": .int(snapshot.memoryCapMB),
                "ram_mb": .int(priorRamMB),
                "ok": .bool(isCleanExit),
                "active_ptys": .int(priorPTYs),
                "services_count": .int(priorServices),
            ]
            if !isCleanExit {
                exitValues["error_code"] = .string("vm_exit_\(code ?? -1)")
            }
            if let availMB = Self.currentJetsamLimitMB() {
                exitValues["os_available_mb"] = .int(availMB)
            }
            if let wisp = wispMetrics {
                exitValues["wisp_conns"] = .int(wisp.totalConnections)
                exitValues["wisp_blocked"] = .int(wisp.blockedConnections)
                exitValues["wisp_failed"] = .int(wisp.failedConnections)
                exitValues["wisp_tx_bytes"] = .bytes(wisp.bytesSentToRemote)
                exitValues["wisp_rx_bytes"] = .bytes(wisp.bytesReceivedFromRemote)
            }
            if let ninePErrors {
                exitValues["ninep_errors"] = .int(ninePErrors)
            }
            UnkernelTelemetry.capture("unkernel_vm", exitValues)
        }
    }

    // MARK: - Idle Auto-Sleep & Active Work Tracking

    private func beginActiveWork() {
        activeWorkCount += 1
        cancelIdleSleepTimer()
    }

    private func endActiveWork() {
        activeWorkCount = max(0, activeWorkCount - 1)
        scheduleIdleSleepIfEligible()
    }

    private func hasOpenPTY() -> Bool {
        snapshot.activePTYs.contains { !$0.exited }
    }

    private func openPTYCount() -> Int {
        snapshot.activePTYs.filter { !$0.exited }.count
    }

    private func activeServicesCount() -> Int {
        var count = snapshot.services.runningServices.count
        if snapshot.services.helperReady && !snapshot.services.runningServices.contains(UnkernelService.helper.rawValue) {
            count += 1
        }
        return count
    }

    private func emitPTYClosed(
        sessionId: String,
        caller: UnkernelCaller,
        openedAt: ContinuousClock.Instant,
        exitCode: Int32?,
        closeReason: String
    ) {
        let elapsedMs = UnkernelTelemetry.elapsedMs(since: openedAt)
        let durationS = ((Double(elapsedMs) / 1000.0) * 10.0).rounded() / 10.0
        var values: [String: TelemetryValue] = [
            "stage": .string("closed"),
            "caller": .string(caller.rawValue),
            "pty_id": .string(sessionId),
            "duration_s": .double(durationS),
            "ms": .int(elapsedMs),
            "close_reason": .string(closeReason),
            "active_ptys": .int(openPTYCount()),
        ]
        if let exitCode {
            values["exit_code"] = .int(Int(exitCode))
        }
        UnkernelTelemetry.capture("unkernel_pty", values)
    }

    private func hasActiveACP() -> Bool {
        !activeACPSessions.isEmpty
    }

    private func scheduleIdleSleepIfEligible() {
        cancelIdleSleepTimer()
        guard let delay = idleTimeout, snapshot.state.isReady, activeWorkCount == 0, !hasOpenPTY(), !hasActiveACP() else {
            return
        }
        idleSleepTask = Task { [weak self] in
            do {
                try await Task.sleep(for: delay)
            } catch {
                return
            }
            await self?.performIdleSleepIfStillIdle()
        }
    }

    private func performIdleSleepIfStillIdle() async {
        guard snapshot.state.isReady, activeWorkCount == 0, !hasOpenPTY(), !hasActiveACP() else {
            return
        }
        await shutdown(nextState: .suspended, reason: .idleSleep)
    }

    private func cancelIdleSleepTimer() {
        idleSleepTask?.cancel()
        idleSleepTask = nil
    }

    private func abortNonInteractiveWork() {
        let tasks = nonInteractiveTasks.values
        nonInteractiveTasks.removeAll()
        for task in tasks {
            task.cancel()
        }
    }

    // MARK: - Helpers

    private func enforceCallerPolicy(_ caller: UnkernelCaller) throws {
        if caller.isMCP && snapshot.mcpPaused {
            throw UnkernelError.mcpPaused
        }
    }

    private func upsertActivity(_ event: UnkernelActivityEvent) {
        if let idx = activities.firstIndex(where: { $0.id == event.id }) {
            activities[idx] = event
        } else {
            activities.insert(event, at: 0)
            if activities.count > Self.maxActivityEvents {
                activities.removeLast(activities.count - Self.maxActivityEvents)
            }
        }
        publishActivities()
    }

    private func publishSnapshot() {
        guard lastPublishedSnapshot != snapshot else { return }
        lastPublishedSnapshot = snapshot
        for cont in snapshotContinuations.values {
            cont.yield(snapshot)
        }
    }

    private func publishActivities() {
        for cont in activityContinuations.values {
            cont.yield(activities)
        }
    }

    private func removeSnapshotSubscriber(_ id: UUID) {
        snapshotContinuations.removeValue(forKey: id)
    }

    private func removeActivitySubscriber(_ id: UUID) {
        activityContinuations.removeValue(forKey: id)
    }

    private func removeRouteReceiptSubscriber(_ id: UUID) {
        routeReceiptContinuations.removeValue(forKey: id)
    }

    private func removeBootingForCaptureSubscriber(_ id: UUID) {
        bootingForCaptureContinuations.removeValue(forKey: id)
    }

    private func removeACPEventSubscriber(_ id: UUID) {
        acpEventContinuations.removeValue(forKey: id)
    }

    private func publishACPEvent(_ event: UnkernelACPEvent) {
        for cont in acpEventContinuations.values {
            cont.yield(event)
        }
    }

    private static func tail(_ string: String) -> String {
        guard string.utf8.count > maxActivityTailBytes else { return string }
        let suffixBytes = Array(string.utf8.suffix(maxActivityTailBytes))
        return String(decoding: suffixBytes, as: UTF8.self)
    }

    private static func currentJetsamLimitMB() -> Int? {
        #if os(iOS)
        let bytes = os_proc_available_memory()
        return bytes > 0 ? Int(bytes / (1024 * 1024)) : nil
        #else
        let bytes = ProcessInfo.processInfo.physicalMemory
        return bytes > 0 ? Int(bytes / (1024 * 1024)) : nil
        #endif
    }

    private static func currentHostFootprintMB() -> Int? {
        guard let snap = MachEnergySnapshot.readCurrent(), snap.physFootprintBytes > 0 else { return nil }
        return Int(snap.physFootprintBytes / (1024 * 1024))
    }
}
