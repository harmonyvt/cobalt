import Foundation
import Testing
@testable import CobaltKit

@Suite struct UnkernelEngineTests {
    private func makeEngine(
        runtime: PreviewUnkernelRuntime = PreviewUnkernelRuntime(),
        idleTimeout: Duration = .seconds(60)
    ) throws -> (engine: UnkernelEngine, runtime: PreviewUnkernelRuntime, bridge: UnkernelNinePBridge, baseDir: URL) {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("unkernel-engine-test-\(UUID().uuidString)", isDirectory: true)
        let ioDir = base.appendingPathComponent("io", isDirectory: true)
        let libDir = base.appendingPathComponent("library", isDirectory: true)
        let bridge = try UnkernelNinePBridge(ioRootURL: ioDir, libraryRootURL: libDir)
        let engine = UnkernelEngine(
            runtime: runtime,
            nineP: bridge,
            idleTimeout: idleTimeout,
            autoRegisterLifecycle: false
        )
        return (engine, runtime, bridge, base)
    }

    @Test func bootPopulatesSnapshotAndExecEmitsActivityEvents() async throws {
        let (engine, runtime, _, base) = try makeEngine()
        defer { try? FileManager.default.removeItem(at: base) }

        let booted = try await engine.boot(profile: .full)
        #expect(booted.isSupported)
        #expect(booted.state == .running)
        #expect(booted.profile == .full)
        #expect(booted.ramMB > 0)
        #expect(booted.loopbackPort == 49152)
        #expect(booted.rootfsVersion == "alpine-cobalt-2026.12")
        #expect(booted.kernelVersion?.contains("Linux 7.3") == true)
        #expect(booted.jitStats.enabled)
        #expect(await runtime.bootCount == 1)

        let result = try await engine.exec("echo hi", caller: .chat, tool: "kernel_exec")
        #expect(result.exitCode == 0)
        #expect(result.stdout == "preview: echo hi\n")

        let events = await engine.currentActivities()
        let event = try #require(events.first)
        #expect(event.caller == .chat)
        #expect(event.tool == "kernel_exec")
        #expect(event.command == "echo hi")
        #expect(event.exitCode == 0)
        #expect(event.stdoutTail == "preview: echo hi\n")
        #expect(!event.running)
    }

    @Test func enforcesThreeConcurrentPTYCapAndSupportsCursorReads() async throws {
        let (engine, runtime, _, base) = try makeEngine()
        defer { try? FileManager.default.removeItem(at: base) }

        _ = try await engine.boot()

        let pty1 = try await engine.openPTY(name: "one")
        let pty2 = try await engine.openPTY(name: "two")
        let pty3 = try await engine.openPTY(name: "three")
        #expect(await engine.currentSnapshot().activePTYs.count == 3)

        // 4th concurrent PTY must fail with ptyLimitReached(max: 3)
        do {
            _ = try await engine.openPTY(name: "four")
            Issue.record("Expected ptyLimitReached on 4th concurrent PTY")
        } catch let error as UnkernelError {
            #expect(error == .ptyLimitReached(max: 3))
        }

        // Emit colored output into pty1 and read with cursor & ANSI stripping
        await runtime.simulatePTYOutput(sessionId: pty1.id, data: Data("\u{1B}[32mok\u{1B}[0m\r\n".utf8))
        for _ in 0..<50 {
            let read = try await engine.readPTY(sessionId: pty1.id, sinceSeq: 0)
            if read.strippedText.contains("ok") { break }
            try await Task.sleep(for: .milliseconds(10))
        }

        let read1 = try await engine.readPTY(sessionId: pty1.id, sinceSeq: 0)
        #expect(read1.strippedText.contains("ok"))
        #expect(read1.nextSeq > 0)

        let read2 = try await engine.readPTY(sessionId: pty1.id, sinceSeq: read1.nextSeq)
        #expect(read2.data.isEmpty)
        #expect(read2.nextSeq == read1.nextSeq)

        // Closing one PTY frees a slot for a new PTY
        try await engine.closePTY(sessionId: pty2.id)
        let pty4 = try await engine.openPTY(name: "four")
        #expect(await engine.currentSnapshot().activePTYs.map(\.id).contains(pty4.id))

        try await engine.closePTY(sessionId: pty1.id)
        try await engine.closePTY(sessionId: pty3.id)
        try await engine.closePTY(sessionId: pty4.id)
    }

    @Test func restartResetsRuntimeMemoryWhilePreservingIOFiles() async throws {
        let (engine, runtime, _, base) = try makeEngine()
        defer { try? FileManager.default.removeItem(at: base) }

        _ = try await engine.boot()
        _ = try await engine.writeFile(path: "/persisted.txt", data: Data("keep-me".utf8))

        let restarted = try await engine.restart(profile: .workbench)
        #expect(restarted.state == .running)
        #expect(restarted.profile == .workbench)
        #expect(await runtime.shutdownCount == 1)
        #expect(await runtime.bootCount == 2)

        // Workspace file survives restart intact
        let read = try await engine.readFile(mount: .io, path: "/persisted.txt")
        #expect(String(decoding: read.data, as: UTF8.self) == "keep-me")
    }

    @Test func appLifecycleMemoryWarningAndCriticalThermalPurgeRAMAndPreserveDisk() async throws {
        let (engine, runtime, _, base) = try makeEngine()
        defer { try? FileManager.default.removeItem(at: base) }

        let lifecycle = await MainActor.run { AppLifecycle() }
        await engine.registerLifecycle(with: lifecycle)

        _ = try await engine.boot()
        _ = try await engine.writeFile(path: "/important.txt", data: Data("survives-purge".utf8))
        #expect(await engine.currentSnapshot().ramMB > 0)

        // Deliver OS memory warning via AppLifecycle (calls lifecycle + purge)
        await MainActor.run { lifecycle.feed(.memoryWarning) }

        for _ in 0..<50 {
            if await engine.currentSnapshot().state == .suspended { break }
            try await Task.sleep(for: .milliseconds(10))
        }

        let afterMem = await engine.currentSnapshot()
        #expect(afterMem.state == .suspended)
        #expect(afterMem.ramMB == 0)
        #expect(afterMem.jitStats == .empty)
        #expect(await runtime.shutdownCount >= 1)

        // Workspace file on disk is untouched
        let disk = try await engine.readFile(mount: .io, path: "/important.txt")
        #expect(String(decoding: disk.data, as: UTF8.self) == "survives-purge")

        // Boot again, then hit thermal .critical -> throttled
        _ = try await engine.boot()
        #expect(await engine.currentSnapshot().state == .running)

        await MainActor.run { lifecycle.feed(.thermalChanged(.critical)) }
        for _ in 0..<50 {
            if await engine.currentSnapshot().state == .throttled { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await engine.currentSnapshot().state == .throttled)

        // Attempting to boot while throttled fails cleanly
        do {
            _ = try await engine.boot()
            Issue.record("Expected throttled error while thermal is critical")
        } catch let error as UnkernelError {
            if case .throttled = error {
                // expected
            } else {
                Issue.record("Unexpected error: \(error)")
            }
        }

        // Cooling back to nominal clears throttle
        await MainActor.run { lifecycle.feed(.thermalChanged(.nominal)) }
        for _ in 0..<50 {
            if await engine.currentSnapshot().state == .cold { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await engine.currentSnapshot().state == .cold)
    }

    @Test func idleAutoSleepSuspendsWhenIdleAndWaitsWhilePTYIsOpen() async throws {
        let (engine, runtime, _, base) = try makeEngine(idleTimeout: .milliseconds(80))
        defer { try? FileManager.default.removeItem(at: base) }

        _ = try await engine.boot()
        let pty = try await engine.openPTY(name: "keep-awake")

        // While PTY is open, VM must NOT auto-sleep even past idleTimeout
        try await Task.sleep(for: .milliseconds(140))
        #expect(await engine.currentSnapshot().state == .running)
        #expect(await runtime.shutdownCount == 0)

        // Closing the last PTY starts the idle timer -> VM auto-sleeps cleanly
        try await engine.closePTY(sessionId: pty.id)
        for _ in 0..<40 {
            if await engine.currentSnapshot().state == .suspended { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(await engine.currentSnapshot().state == .suspended)
        #expect(await engine.currentSnapshot().ramMB == 0)
        #expect(await runtime.shutdownCount == 1)
    }

    @Test func mcpPauseBlocksMCPCallersWhileAllowingUserCalls() async throws {
        let (engine, _, _, base) = try makeEngine()
        defer { try? FileManager.default.removeItem(at: base) }

        _ = try await engine.boot()
        await engine.setMCPPaused(true)
        #expect(await engine.currentSnapshot().mcpPaused)

        // Both localMCP and relayMCP are rejected with .mcpPaused
        for caller in [UnkernelCaller.localMCP, .relayMCP] {
            do {
                _ = try await engine.exec("ls", caller: caller)
                Issue.record("Expected .mcpPaused for \(caller)")
            } catch let error as UnkernelError {
                #expect(error == .mcpPaused)
            }
        }

        // User calls still work normally
        let userResult = try await engine.exec("pwd", caller: .user)
        #expect(userResult.exitCode == 0)

        // Unpausing re-enables MCP callers
        await engine.setMCPPaused(false)
        let mcpResult = try await engine.exec("ls", caller: .localMCP)
        #expect(mcpResult.exitCode == 0)
    }

    @MainActor
    @Test func storeObservesSnapshotsWithEqualityGating() async throws {
        let store = UnkernelStore.preview()
        store.startObserving()
        defer { store.stopObserving() }

        let snap = try await store.boot(profile: .full)
        #expect(snap.state == .running)
        #expect(store.snapshot.state == .running)

        await store.setMCPPaused(true)
        #expect(store.snapshot.mcpPaused)

        await store.shutdown()
        #expect(store.snapshot.state == .cold)
    }

    @Test func missingRootfsImageSetsImageMissingInsteadOfCrashed() async throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("unkernel-missing-img-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let imagesDir = base.appendingPathComponent("images", isDirectory: true)
        try FileManager.default.createDirectory(at: imagesDir, withIntermediateDirectories: true)

        let bridge = try UnkernelNinePBridge(
            ioRootURL: base.appendingPathComponent("io", isDirectory: true),
            libraryRootURL: base.appendingPathComponent("library", isDirectory: true)
        )
        let runtime = PreviewUnkernelRuntime(requiresInstalledRootfsImage: true)
        let engine = UnkernelEngine(
            runtime: runtime,
            nineP: bridge,
            profile: .full,
            imageSearchDirectories: [imagesDir],
            autoRegisterLifecycle: false
        )

        do {
            _ = try await engine.boot()
            Issue.record("Expected UnkernelError.imageNotInstalled when no .erofs image is installed")
        } catch let error as UnkernelError {
            #expect(error == .imageNotInstalled(name: "alpine-cobalt.erofs"))
        }

        let missingSnap = await engine.currentSnapshot()
        #expect(missingSnap.state == .imageMissing)
        #expect(missingSnap.state != .crashed)
        #expect(await runtime.bootCount == 0)

        // Installing the expected `.erofs` image clears `.imageMissing` and allows boot to succeed
        let imageURL = imagesDir.appendingPathComponent("alpine-cobalt.erofs")
        try Data("fake-erofs-content".utf8).write(to: imageURL)
        await engine.registerInstalledImage(name: "alpine-cobalt.erofs", url: imageURL)
        #expect(await engine.currentSnapshot().state == .cold)

        let booted = try await engine.boot()
        #expect(booted.state == .running)
        #expect(await runtime.bootCount == 1)
    }

    @Test func setPreferredProfileIsHonoredBySubsequentBootWithNilProfile() async throws {
        let (engine, runtime, _, base) = try makeEngine()
        defer { try? FileManager.default.removeItem(at: base) }

        #expect(await engine.currentSnapshot().profile == .full)
        await engine.setPreferredProfile(.workbench)
        #expect(await engine.currentSnapshot().profile == .workbench)
        #expect(await engine.currentSnapshot().memoryCapMB == UnkernelProfile.workbench.defaultMemoryCapMB)

        let booted = try await engine.boot(profile: nil)
        #expect(booted.state == .running)
        #expect(booted.profile == .workbench)
        let opts = try #require(await runtime.lastBootOptions)
        #expect(opts.profile == .workbench)
        #expect(opts.imageName == "alpine-workbench.erofs")
        #expect(opts.memoryMiB == 384)
    }

    @MainActor
    @Test func storeKeepScreenAwakeAndLatestRunningMCPActivityTrackLiveWork() async throws {
        let store = UnkernelStore.preview()
        store.startObserving()
        defer { store.stopObserving() }

        #expect(!store.shouldKeepScreenAwake)
        #expect(store.latestRunningMCPActivity == nil)

        // Opening an interactive PTY keeps screen awake
        let pty = try await store.openPTY(name: "shell-1")
        #expect(store.shouldKeepScreenAwake)

        try await store.closePTY(sessionId: pty.id)
        #expect(!store.shouldKeepScreenAwake)

        // A running MCP activity keeps screen awake and populates latestRunningMCPActivity
        let mcpEvent = UnkernelActivityEvent(
            caller: .relayMCP,
            tool: "kernel_exec",
            command: "yt-dlp --version",
            running: true
        )
        await store.engine.recordActivity(mcpEvent)
        for _ in 0..<40 {
            if store.latestRunningMCPActivity?.id == mcpEvent.id { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(store.latestRunningMCPActivity?.id == mcpEvent.id)
        #expect(store.shouldKeepScreenAwake)

        // Finishing the MCP activity clears both
        var finished = mcpEvent
        finished.running = false
        finished.exitCode = 0
        await store.engine.recordActivity(finished)
        for _ in 0..<40 {
            if store.latestRunningMCPActivity == nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(store.latestRunningMCPActivity == nil)
        #expect(!store.shouldKeepScreenAwake)
    }
}
