import Foundation
import Testing
@testable import CobaltKit

@Suite struct PerfHarnessTests {
    @Test func configParsesDefaultsAndSanitizesStem() throws {
        let suiteName = "PerfHarnessTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        #expect(PerfConfig.fromDefaults(defaults) == nil)

        defaults.set("ios/golden run 1", forKey: "perfRun")
        defaults.set("seventv", forKey: "perfSuite")
        defaults.set("live", forKey: "perfMode")
        defaults.set(25.0, forKey: "perfDuration")

        let cfg = try #require(PerfConfig.fromDefaults(defaults))
        #expect(cfg.runID == "ios/golden run 1")
        #expect(cfg.suite == "seventv")
        #expect(cfg.mode == .live)
        #expect(cfg.durationSeconds == 25.0)
        #expect(cfg.outputFileName == "ios_golden_run_1.json")
    }

    @Test func frameSummaryCombinesPhasesAccurately() {
        var s1 = FrameStats()
        s1.tick(timestamp: 1.000, refresh: 1.0 / 60.0)
        s1.tick(timestamp: 1.016, refresh: 1.0 / 60.0)
        s1.tick(timestamp: 1.033, refresh: 1.0 / 60.0)

        var s2 = FrameStats()
        s2.tick(timestamp: 2.000, refresh: 1.0 / 60.0)
        s2.tick(timestamp: 2.060, refresh: 1.0 / 60.0) // 60ms -> severe hitch

        let combined = PerfFrameSummary.combine([
            PerfFrameSummary(from: s1),
            PerfFrameSummary(from: s2),
        ])
        #expect(combined.frames == 3)
        #expect(combined.hitches == 1)
        #expect(combined.severe == 1)
        #expect(combined.worstMs >= 59.0)
        #expect(combined.hz == 60)
    }

    @Test func budgetsFlagHangsMainThreadOpsAndHighHitchRatio() {
        let budgets = PerfBudgets(
            maxHitchRatioMsPerSec: 10,
            maxWorstFrameMs: 100,
            maxHangMs: 100,
            maxEngineOpsOnMain: 0,
            maxPeakMemoryMB: 400,
            maxLaunchFirstFrameMs: 2000
        )

        let clean = budgets.evaluate(
            frames: PerfFrameSummary(frames: 120, hitches: 0, severe: 0, hitchMs: 0, hitchRatio: 0, worstMs: 16.5, spanMs: 2000, fps: 60, hz: 60),
            hangs: [],
            frameHangs: [],
            energy: PerfEnergySummary(wallSeconds: 5, peakFootprintMB: 180),
            engineOps: [PerfEngineOp(name: "store.reconcile", count: 2, totalMs: 12, maxMs: 7, over16: 0, over100: 0, onMain: false)],
            launch: PerfLaunchMetrics(processStartToFirstFrameMs: 650)
        )
        #expect(clean.passed)

        let failing = budgets.evaluate(
            frames: PerfFrameSummary(frames: 120, hitches: 5, severe: 2, hitchMs: 120, hitchRatio: 22.5, worstMs: 130, spanMs: 2000, fps: 55, hz: 60),
            hangs: [PerfHangSample(stallMs: 260, screen: "library")],
            frameHangs: [],
            energy: PerfEnergySummary(wallSeconds: 5, peakFootprintMB: 510),
            engineOps: [PerfEngineOp(name: "library.rows", count: 1, totalMs: 42, maxMs: 42, over16: 1, over100: 0, onMain: true)],
            launch: PerfLaunchMetrics(processStartToFirstFrameMs: 2500)
        )
        #expect(!failing.passed)
        #expect(failing.checks.filter { !$0.passed }.count == 6)
    }

    @Test func harnessWritesReportAndDoneMarkerAtomically() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cobalt-perf-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let config = PerfConfig(runID: "unit-test-run", suite: "golden", mode: .preview)
        let harness = PerfHarness(config: config)
        harness.noteFirstFrame()
        harness.noteFirstContent(source: "preview")
        harness.beginPhase("tab.library", screen: "library")
        harness.sampleMemory()
        var stats = FrameStats()
        stats.tick(timestamp: 10.000, refresh: 1.0 / 60.0)
        stats.tick(timestamp: 10.017, refresh: 1.0 / 60.0)
        stats.tick(timestamp: 10.033, refresh: 1.0 / 60.0)
        harness.endPhase(frames: stats)
        harness.ingestEngineClockValues([
            "store.reconcile_n": .int(3),
            "store.reconcile_ms_total": .double(14.5),
            "store.reconcile_ms_max": .double(6.2),
            "store.reconcile_slow": .int(0),
            "store.reconcile_slow100": .int(0),
            "store.reconcile_main": .bool(false),
        ])

        let reportURL = try #require(await harness.finishAndWrite(directory: tempDir))
        let doneURL = tempDir.appendingPathComponent("unit-test-run.done")
        #expect(FileManager.default.fileExists(atPath: reportURL.path))
        #expect(FileManager.default.fileExists(atPath: doneURL.path))

        let decoded = try JSONDecoder().decode(PerfReport.self, from: Data(contentsOf: reportURL))
        #expect(decoded.runID == "unit-test-run")
        #expect(decoded.suite == "golden")
        #expect(decoded.phases.count == 1)
        #expect(decoded.phases[0].name == "tab.library")
        #expect(decoded.framesOverall.frames == 2)
        #expect(decoded.launch.firstContentSource == "preview")
        // Other parallel tests in the same process may also record into the global EngineClock.
        let reconcile = try #require(decoded.engineOps.first(where: { $0.name == "store.reconcile" }))
        #expect(reconcile.count == 3)
        #expect(!reconcile.onMain)
    }
}
