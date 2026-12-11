import Foundation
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
    /// Maximum number of recent activity events kept in memory for the Terminal activity tab.
    private static let maxActivityEvents = 200
    /// Maximum UTF-8 bytes captured per stdout/stderr tail in an activity event.
    private static let maxActivityTailBytes = 4096

    public let runtime: any UnkernelRuntime
    public let nineP: UnkernelNinePBridge

    private var idleTimeout: Duration?
    private let now: @Sendable () -> Date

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
    private var llmProxyPort: UInt16?
    private var activeImageName: String?
    private var extraImageSearchDirectories: [URL]

    private var lifecycleRegistered = false
    private var lifecycleAdapter: UnkernelLifecycleAdapter?

    public init(
        runtime: any UnkernelRuntime,
        nineP: UnkernelNinePBridge,
        profile: UnkernelProfile = .full,
        idleTimeout: Duration = UnkernelEngine.defaultIdleTimeout,
        imageSearchDirectories: [URL] = [],
        autoRegisterLifecycle: Bool = true,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.runtime = runtime
        self.nineP = nineP
        self.idleTimeout = idleTimeout
        self.extraImageSearchDirectories = imageSearchDirectories
        self.now = now
        self.snapshot = UnkernelSnapshot(
            isSupported: true,
            state: .cold,
            profile: profile,
            cpus: 1,
            ramMB: 0,
            memoryCapMB: profile.defaultMemoryCapMB,
            jetsamLimitMB: Self.currentJetsamLimitMB()
        )
        if autoRegisterLifecycle && !RunningTests.now {
            Task { [weak self] in
                await self?.registerLifecycle()
            }
        }
    }

    deinit {
        idleSleepTask?.cancel()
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

        let adapter = await MainActor.run {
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
            return bridge
        }
        self.lifecycleAdapter = adapter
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

    /// Updates the default profile used by subsequent `boot(profile: nil)` calls and keeps the snapshot in sync.
    public func setPreferredProfile(_ profile: UnkernelProfile) {
        let profileChanged = snapshot.profile != profile
        snapshot.profile = profile
        snapshot.memoryCapMB = profile.defaultMemoryCapMB
        if profileChanged {
            activeImageName = nil
            if snapshot.state == .imageMissing {
                snapshot.state = .cold
                snapshot.lastError = nil
            }
        }
        publishSnapshot()
    }

    public func checkSupport() async throws -> UnkernelSupportReport {
        MainThreadGuard.assertOffMain()
        startEventLoopIfNeeded()
        let report = try await runtime.checkSupport()
        snapshot.isSupported = report.supported
        if !report.supported {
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
        try await bootImpl(
            profile: profile,
            imageName: imageName,
            allowLanEgress: allowLanEgress,
            successStage: "boot_ok"
        )
    }

    private func bootImpl(
        profile: UnkernelProfile?,
        imageName: String?,
        allowLanEgress: Bool?,
        successStage: String
    ) async throws -> UnkernelSnapshot {
        MainThreadGuard.assertOffMain()
        startEventLoopIfNeeded()
        await attachLoopbackPTYHandlerIfAvailable()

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
            await ensureGuestLLMRelay()
            return snapshot
        }

        // Verify the required `.erofs` rootfs image exists on disk BEFORE spawning WebKit or hitting a 404.
        if runtime.requiresInstalledRootfsImage {
            let available = await installedImageDetails()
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

        cancelIdleSleepTimer()
        snapshot.profile = chosenProfile
        snapshot.memoryCapMB = chosenProfile.defaultMemoryCapMB
        snapshot.jetsamLimitMB = Self.currentJetsamLimitMB()
        snapshot.state = .booting
        snapshot.lastError = nil
        publishSnapshot()

        if let server = runtime.loopbackServer {
            await server.setLLMProxyPort(llmProxyPort)
        }

        let options = UnkernelBootOptions(
            profile: chosenProfile,
            imageName: chosenImage,
            cpus: 1,
            memoryMiB: chosenProfile.defaultMemoryCapMB,
            allowLanEgress: self.allowLanEgress
        )
        let bootStart = ContinuousClock.now

        do {
            let result = try await EngineClock.measure("unkernel.boot") {
                let support = try await self.runtime.checkSupport()
                guard support.supported else {
                    throw UnkernelError.unsupported(support.problems.joined(separator: "; "))
                }
                return try await self.runtime.boot(options)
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
                snapshot.jitStats = liveStats.jit
                if liveStats.ramMB > 0 {
                    snapshot.ramMB = liveStats.ramMB
                }
                if !liveStats.services.runningServices.isEmpty || liveStats.services.helperReady {
                    snapshot.services = liveStats.services
                }
            }

            publishSnapshot()
            let bootMs = result.bootMs > 0
                ? Int(result.bootMs.rounded())
                : UnkernelTelemetry.elapsedMs(since: bootStart)
            UnkernelTelemetry.capture("unkernel_vm", [
                "stage": .string(successStage),
                "profile": .string(snapshot.profile.rawValue),
                "memory_cap_mb": .int(snapshot.memoryCapMB),
                "ram_mb": .int(snapshot.ramMB),
                "boot_ms": .int(bootMs),
                "ok": .bool(true),
                "allow_lan_egress": .bool(self.allowLanEgress),
                "active_ptys": .int(openPTYCount()),
                "services_count": .int(activeServicesCount()),
            ])
            await ensureGuestLLMRelay()
            scheduleIdleSleepIfEligible()
            return snapshot
        } catch let error as UnkernelError {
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
    public func restart(profile: UnkernelProfile? = nil) async throws -> UnkernelSnapshot {
        MainThreadGuard.assertOffMain()
        await shutdown(nextState: .cold, reason: .restart)
        return try await bootImpl(
            profile: profile,
            imageName: nil,
            allowLanEgress: nil,
            successStage: "restarted"
        )
    }

    /// Shuts down the VM cleanly, reclaims RAM, and preserves `/mnt/io` on disk.
    public func shutdown() async {
        MainThreadGuard.assertOffMain()
        await shutdown(nextState: .cold, reason: .shutdown)
    }

    private func shutdown(
        nextState: UnkernelVMState,
        reason: ShutdownTelemetryReason = .shutdown
    ) async {
        let priorRamMB = snapshot.ramMB
        let priorPTYs = openPTYCount()
        let priorServices = activeServicesCount()

        cancelIdleSleepTimer()
        abortNonInteractiveWork()

        if let server = runtime.loopbackServer {
            for sessionId in ptyBuffers.keys {
                await server.unregisterPTYBuffer(sessionId: sessionId)
            }
        }
        ptyBuffers.removeAll()
        ptyOpenedAt.removeAll()
        let dyingACP = activeACPSessions
        activeACPSessions.removeAll()
        for sessionId in dyingACP {
            publishACPEvent(.exit(sessionId: sessionId, exitCode: -1))
        }

        await runtime.shutdown()

        snapshot.state = snapshot.isSupported ? nextState : .unsupported
        snapshot.ramMB = 0
        snapshot.jitStats = .empty
        snapshot.activePTYs = []
        snapshot.services = .empty
        snapshot.loopbackPort = nil
        publishSnapshot()

        switch reason {
        case .shutdown:
            UnkernelTelemetry.capture("unkernel_vm", [
                "stage": .string("shutdown"),
                "profile": .string(snapshot.profile.rawValue),
                "memory_cap_mb": .int(snapshot.memoryCapMB),
                "ram_mb": .int(priorRamMB),
                "active_ptys": .int(priorPTYs),
                "services_count": .int(priorServices),
            ])
        case .idleSleep:
            UnkernelTelemetry.capture("unkernel_vm", [
                "stage": .string("idle_sleep"),
                "profile": .string(snapshot.profile.rawValue),
                "memory_cap_mb": .int(snapshot.memoryCapMB),
                "ram_mb": .int(priorRamMB),
                "active_ptys": .int(priorPTYs),
                "services_count": .int(priorServices),
            ])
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
            return result
        } catch {
            let elapsed = max(0, Int((now().timeIntervalSince(startedAt) * 1000).rounded()))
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

        let info = try await runtime.ptyOpen(
            name: displayName,
            shell: shell,
            cwd: cwd,
            cols: max(10, cols),
            rows: max(4, rows),
            env: env,
            origin: origin
        )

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
        try? await runtime.ptyClose(sessionId: sessionId)
        snapshot.activePTYs.removeAll { $0.id == sessionId }
        ptyBuffers.removeValue(forKey: sessionId)
        if let server = runtime.loopbackServer {
            await server.unregisterPTYBuffer(sessionId: sessionId)
        }
        publishSnapshot()
        if let openedAt = ptyOpenedAt.removeValue(forKey: sessionId) {
            emitPTYClosed(caller: existing.origin, openedAt: openedAt, exitCode: existing.exitCode)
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
        if normalized != nil, snapshot.state.isReady {
            await ensureGuestLLMRelay()
        }
    }

    /// Currently registered isolated host `UnkernelLLMServer` port, if any.
    public func currentLLMProxyPort() -> UInt16? {
        llmProxyPort
    }

    /// Best-effort, idempotent guest relay starter (`127.0.0.1:11435` → `cobalt-llm.internal:80`).
    /// `fx` v0.0.20 strictly requires plain-HTTP provider `base_url` hosts to be `localhost`, `127.0.0.1`,
    /// or `[::1]`. Runs a minimal `python3 -S` `socket`+`select` forwarder (~9 MB RSS, ~250 ms startup,
    /// zero `asyncio` import overhead) and waits until the listening socket is bound before returning.
    public func ensureGuestLLMRelay() async {
        MainThreadGuard.assertOffMain()
        guard let port = llmProxyPort, port > 0, snapshot.state.isReady else {
            return
        }
        _ = try? await runtime.exec(
            command: Self.guestLLMRelayBootstrapCommand,
            cwd: "/tmp",
            env: nil,
            timeoutMs: 8_000
        )
    }

    /// Writes/merges `/mnt/io/.fx/settings.json` strictly off-main, preserving existing cloud API keys and providers.
    public func syncFxSettings(
        preset: UnkernelLLMProviderPreset,
        appleStatus: UnkernelAppleModelStatus,
        mlxStatus: UnkernelLocalMLXStatus = .unconfigured,
        lanModelName: String
    ) async throws {
        MainThreadGuard.assertOffMain()
        let config = FxSettingsWriter.Configuration(
            appleStatus: appleStatus,
            mlxStatus: mlxStatus,
            lanModelName: lanModelName,
            activePreset: preset
        )
        _ = try FxSettingsWriter.writeSettings(
            workspaceRoot: nineP.ioRootURL,
            configuration: config
        )
    }

    private static let guestLLMRelayBootstrapCommand = """
    if [ -f /tmp/cobalt-llm-relay.pid ] && [ -f /tmp/cobalt-llm-relay.ready ] && kill -0 "$(cat /tmp/cobalt-llm-relay.pid 2>/dev/null)" 2>/dev/null; then exit 0; fi
    command -v python3 >/dev/null 2>&1 || exit 0
    rm -f /tmp/cobalt-llm-relay.ready
    cat <<'PY' >/tmp/cobalt-llm-relay.py
    import os, select, signal, socket, sys

    LISTEN_HOST = "127.0.0.1"
    LISTEN_PORT = 11435
    TARGET_HOST = "cobalt-llm.internal"
    TARGET_PORT = 80
    PID_FILE = "/tmp/cobalt-llm-relay.pid"
    READY_FILE = "/tmp/cobalt-llm-relay.ready"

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

        def close_pair(s):
            p = peers.pop(s, None)
            bufs.pop(s, None)
            eof_in.discard(s)
            shut_out.discard(s)
            try:
                s.close()
            except Exception:
                pass
            if p is not None:
                peers.pop(p, None)
                bufs.pop(p, None)
                eof_in.discard(p)
                shut_out.discard(p)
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
            rlist = [srv] + [s for s in peers if s not in eof_in]
            wlist = [s for s, b in bufs.items() if b and s in peers]
            try:
                rs, ws, _ = select.select(rlist, wlist, [], 30.0)
            except Exception:
                continue
            for s in rs:
                if s is srv:
                    c = None
                    try:
                        c, _ = srv.accept()
                        c.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
                        u = socket.create_connection((TARGET_HOST, TARGET_PORT), timeout=10)
                        u.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
                        c.setblocking(False)
                        u.setblocking(False)
                        peers[c] = u
                        peers[u] = c
                        bufs[c] = bytearray()
                        bufs[u] = bytearray()
                    except Exception:
                        if c is not None:
                            try:
                                c.close()
                            except Exception:
                                pass
                elif s in peers:
                    try:
                        data = s.recv(65536)
                    except BlockingIOError:
                        continue
                    except Exception:
                        close_pair(s)
                        continue
                    p = peers.get(s)
                    if p is None:
                        continue
                    if not data:
                        eof_in.add(s)
                        maybe_finish_half_close(p)
                    else:
                        bufs[p].extend(data)
            for s in ws:
                if s not in peers:
                    continue
                b = bufs.get(s)
                if not b:
                    maybe_finish_half_close(s)
                    continue
                try:
                    n = s.send(b)
                    if n > 0:
                        del b[:n]
                except BlockingIOError:
                    pass
                except Exception:
                    close_pair(s)
                    continue
                maybe_finish_half_close(s)

    if __name__ == "__main__":
        try:
            main()
        except Exception:
            sys.exit(0)
    PY
    python3 -S /tmp/cobalt-llm-relay.py </dev/null >/dev/null 2>&1 &
    PID=$!
    echo "$PID" >/tmp/cobalt-llm-relay.pid
    i=0
    while [ "$i" -lt 40 ]; do
        [ -f /tmp/cobalt-llm-relay.ready ] && exit 0
        kill -0 "$PID" 2>/dev/null || exit 0
        i=$((i + 1))
        sleep 0.05
    done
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

    /// Ensures a named guest service (e.g. `.helper`, `.ytdlp`, `.ffmpeg`) is booted and ready.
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

        // Probe or start via guest command when not yet marked running.
        let serviceStart = ContinuousClock.now
        let probeCmd: String
        switch service {
        case .helper:
            probeCmd = "pgrep -f unkernel-helper >/dev/null 2>&1 || (/usr/local/bin/unkernel-helper &)"
        case .ytdlp:
            probeCmd = "command -v yt-dlp"
        case .ffmpeg:
            probeCmd = "command -v ffmpeg"
        case .python:
            probeCmd = "command -v python3"
        case .node:
            probeCmd = "command -v node"
        default:
            probeCmd = "command -v \(service.rawValue)"
        }
        do {
            let result = try await exec(probeCmd, caller: .helper, tool: "ensure_service")
            guard result.exitCode == 0 else {
                let err = UnkernelError.rpcError(
                    code: "SERVICE_UNAVAILABLE",
                    message: "Service '\(service.rawValue)' unavailable: \(result.stderr.isEmpty ? result.stdout : result.stderr)"
                )
                UnkernelTelemetry.capture("unkernel_pty", [
                    "stage": .string("service_started"),
                    "service": .string(service.rawValue),
                    "ok": .bool(false),
                    "ms": .int(UnkernelTelemetry.elapsedMs(since: serviceStart)),
                    "error_code": .string(UnkernelTelemetry.errorCode(err)),
                ])
                throw err
            }
            if !snapshot.services.runningServices.contains(service.rawValue) {
                snapshot.services.runningServices.append(service.rawValue)
                snapshot.services.runningServices.sort()
            }
            if service == .helper {
                snapshot.services.helperReady = true
            }
            publishSnapshot()
            UnkernelTelemetry.capture("unkernel_pty", [
                "stage": .string("service_started"),
                "service": .string(service.rawValue),
                "ok": .bool(true),
                "ms": .int(UnkernelTelemetry.elapsedMs(since: serviceStart)),
            ])
            return snapshot.services
        } catch let err as UnkernelError {
            if case .rpcError(let code, _) = err, code == "SERVICE_UNAVAILABLE" {
                throw err
            }
            UnkernelTelemetry.capture("unkernel_pty", [
                "stage": .string("service_started"),
                "service": .string(service.rawValue),
                "ok": .bool(false),
                "ms": .int(UnkernelTelemetry.elapsedMs(since: serviceStart)),
                "error_code": .string(UnkernelTelemetry.errorCode(err)),
            ])
            throw err
        } catch {
            UnkernelTelemetry.capture("unkernel_pty", [
                "stage": .string("service_started"),
                "service": .string(service.rawValue),
                "ok": .bool(false),
                "ms": .int(UnkernelTelemetry.elapsedMs(since: serviceStart)),
                "error_code": .string(UnkernelTelemetry.errorCode(error)),
            ])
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
            "transport": .string("local_http"),
            "paused": .bool(paused),
        ])
    }

    public func setMCPAttachedCount(_ count: Int) {
        let clamped = max(0, count)
        guard snapshot.mcpAttachedCount != clamped else { return }
        snapshot.mcpAttachedCount = clamped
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
        _ = lifecycleSnapshot
        switch event {
        case .memoryWarning:
            await shutdown(nextState: .suspended, reason: .backgroundSleep("memory_warning"))

        case let .thermalChanged(state):
            if state == .critical {
                await shutdown(nextState: .throttled, reason: .backgroundSleep("throttled"))
            } else if snapshot.state == .throttled {
                snapshot.state = .cold
                snapshot.lastError = nil
                publishSnapshot()
            }

        case .willTerminate:
            await shutdown(nextState: .cold, reason: .shutdown)

        default:
            break
        }
    }

    /// Reclaims 100% of guest RAM by cleanly tearing down the `WKWebView` runtime while preserving `/mnt/io` on disk.
    public func purge(_ level: PurgeLevel) async {
        switch level {
        case .memoryWarning:
            await shutdown(nextState: .suspended, reason: .backgroundSleep("memory_warning"))
        case .background:
            if snapshot.state.isReady || snapshot.state == .booting {
                await shutdown(nextState: .suspended, reason: .backgroundSleep(nil))
            }
        }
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
                    emitPTYClosed(caller: caller, openedAt: openedAt, exitCode: exitCode)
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
            let priorRamMB = snapshot.ramMB
            let priorPTYs = openPTYCount()
            let priorServices = activeServicesCount()
            cancelIdleSleepTimer()
            abortNonInteractiveWork()
            if let server = runtime.loopbackServer {
                for sessionId in ptyBuffers.keys {
                    await server.unregisterPTYBuffer(sessionId: sessionId)
                }
            }
            ptyBuffers.removeAll()
            ptyOpenedAt.removeAll()
            let dyingACP = activeACPSessions
            activeACPSessions.removeAll()
            for sessionId in dyingACP {
                publishACPEvent(.exit(sessionId: sessionId, exitCode: -1))
            }
            snapshot.state = .crashed
            snapshot.ramMB = 0
            snapshot.jitStats = .empty
            snapshot.activePTYs = []
            snapshot.services = .empty
            snapshot.lastError = reason
            publishSnapshot()
            UnkernelTelemetry.capture("unkernel_vm", [
                "stage": .string("crashed"),
                "profile": .string(snapshot.profile.rawValue),
                "memory_cap_mb": .int(snapshot.memoryCapMB),
                "ram_mb": .int(priorRamMB),
                "ok": .bool(false),
                "error_code": .string("web_content_terminated"),
                "active_ptys": .int(priorPTYs),
                "services_count": .int(priorServices),
            ])
            Telemetry.log(.error, .app, "unkernel vm crashed", data: [
                "profile": .string(snapshot.profile.rawValue),
                "ram_mb": .int(priorRamMB),
                "active_ptys": .int(priorPTYs),
                "error_code": .string("web_content_terminated"),
            ])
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

    private func emitPTYClosed(caller: UnkernelCaller, openedAt: ContinuousClock.Instant, exitCode: Int32?) {
        let elapsedMs = UnkernelTelemetry.elapsedMs(since: openedAt)
        let durationS = ((Double(elapsedMs) / 1000.0) * 10.0).rounded() / 10.0
        var values: [String: TelemetryValue] = [
            "stage": .string("closed"),
            "caller": .string(caller.rawValue),
            "duration_s": .double(durationS),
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
}
