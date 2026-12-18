import Darwin
import Foundation
import os
import Synchronization

// MARK: - Launch Configuration

/// Launch configuration for an automated or manual performance run.
///
/// Activated only when `-perfRun <id>` is present in launch arguments (`UserDefaults.standard`), so normal user
/// launches pay zero runtime cost. Works in both Debug and Release builds so agents can benchmark Release-optimized
/// SwiftUI/Swift performance as well as Debug stall alarms.
public struct PerfConfig: Sendable, Equatable, Codable {
    public enum Mode: String, Sendable, Equatable, Codable {
        /// Deterministic offline preview data (`AppModel.preview`), zero network or auth required.
        case preview
        /// Live signed-in account / backend data (`AppModel.live`).
        case live
    }

    public var runID: String
    public var suite: String
    public var mode: Mode
    public var previewScenarioRaw: String
    public var durationSeconds: Double
    public var outputFileName: String

    public init(
        runID: String,
        suite: String = "golden",
        mode: Mode = .preview,
        previewScenarioRaw: String = "happy",
        durationSeconds: Double = 12,
        outputFileName: String? = nil
    ) {
        self.runID = runID
        self.suite = suite
        self.mode = mode
        self.previewScenarioRaw = previewScenarioRaw
        self.durationSeconds = durationSeconds
        self.outputFileName = outputFileName ?? "\(Self.sanitizedFileStem(runID)).json"
    }

    /// Reads launch arguments from `UserDefaults`. Returns `nil` when `-perfRun` is absent or empty.
    public static func fromDefaults(_ defaults: UserDefaults = .standard) -> PerfConfig? {
        guard let rawRun = defaults.string(forKey: "perfRun")?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !rawRun.isEmpty
        else { return nil }

        let suite = defaults.string(forKey: "perfSuite")?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .nilIfEmpty ?? "golden"

        let modeRaw = defaults.string(forKey: "perfMode")?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let mode: Mode = modeRaw == "live" ? .live : .preview

        let scenario = defaults.string(forKey: "perfScenario")?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .nilIfEmpty ?? "happy"

        let durationRaw = defaults.double(forKey: "perfDuration")
        let duration = durationRaw > 0 ? durationRaw : 12

        let explicitOutput = defaults.string(forKey: "perfOutput")?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .nilIfEmpty

        return PerfConfig(
            runID: rawRun,
            suite: suite,
            mode: mode,
            previewScenarioRaw: scenario,
            durationSeconds: duration,
            outputFileName: explicitOutput
        )
    }

    public static func sanitizedFileStem(_ raw: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_."))
        let cleaned = raw.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" }
        let stem = String(cleaned).trimmingCharacters(in: CharacterSet(charactersIn: "."))
        return stem.isEmpty ? "perf-run" : stem
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

// MARK: - Report Schema

public struct PerfLaunchMetrics: Sendable, Equatable, Codable {
    public var processStartToInitMs: Int?
    public var initToFirstFrameMs: Int?
    public var processStartToFirstFrameMs: Int?
    public var initToFirstContentMs: Int?
    public var firstContentSource: String?

    public init(
        processStartToInitMs: Int? = nil,
        initToFirstFrameMs: Int? = nil,
        processStartToFirstFrameMs: Int? = nil,
        initToFirstContentMs: Int? = nil,
        firstContentSource: String? = nil
    ) {
        self.processStartToInitMs = processStartToInitMs
        self.initToFirstFrameMs = initToFirstFrameMs
        self.processStartToFirstFrameMs = processStartToFirstFrameMs
        self.initToFirstContentMs = initToFirstContentMs
        self.firstContentSource = firstContentSource
    }
}

public struct PerfFrameSummary: Sendable, Equatable, Codable {
    public var frames: Int
    public var hitches: Int
    public var severe: Int
    public var hitchMs: Double
    public var hitchRatio: Double
    public var worstMs: Double
    public var spanMs: Double
    public var fps: Double
    public var hz: Int

    public init(
        frames: Int = 0,
        hitches: Int = 0,
        severe: Int = 0,
        hitchMs: Double = 0,
        hitchRatio: Double = 0,
        worstMs: Double = 0,
        spanMs: Double = 0,
        fps: Double = 0,
        hz: Int = 0
    ) {
        self.frames = frames
        self.hitches = hitches
        self.severe = severe
        self.hitchMs = hitchMs
        self.hitchRatio = hitchRatio
        self.worstMs = worstMs
        self.spanMs = spanMs
        self.fps = fps
        self.hz = hz
    }

    public init(from stats: FrameStats) {
        self.frames = stats.frames
        self.hitches = stats.hitches
        self.severe = stats.severe
        self.hitchMs = Self.round1(stats.hitchMs)
        self.hitchRatio = Self.round2(stats.hitchRatio)
        self.worstMs = Self.round1(stats.worstMs)
        self.spanMs = Self.round1(stats.spanMs)
        self.fps = Self.round1(stats.fps)
        self.hz = stats.hz
    }

    public static func combine(_ summaries: [PerfFrameSummary]) -> PerfFrameSummary {
        var frames = 0
        var hitches = 0
        var severe = 0
        var hitchMs = 0.0
        var worstMs = 0.0
        var spanMs = 0.0
        var hz = 0
        for s in summaries where s.frames > 0 {
            frames += s.frames
            hitches += s.hitches
            severe += s.severe
            hitchMs += s.hitchMs
            worstMs = max(worstMs, s.worstMs)
            spanMs += s.spanMs
            hz = max(hz, s.hz)
        }
        let hitchRatio = spanMs > 0 ? hitchMs / (spanMs / 1000.0) : 0
        let fps = spanMs > 0 ? Double(frames) / (spanMs / 1000.0) : 0
        return PerfFrameSummary(
            frames: frames,
            hitches: hitches,
            severe: severe,
            hitchMs: round1(hitchMs),
            hitchRatio: round2(hitchRatio),
            worstMs: round1(worstMs),
            spanMs: round1(spanMs),
            fps: round1(fps),
            hz: hz
        )
    }

    private static func round1(_ value: Double) -> Double {
        guard value.isFinite else { return 0 }
        return (value * 10).rounded() / 10
    }

    private static func round2(_ value: Double) -> Double {
        guard value.isFinite else { return 0 }
        return (value * 100).rounded() / 100
    }
}

public struct PerfFrameStretch: Sendable, Equatable, Codable {
    public var screen: String
    public var toScreen: String?
    public var kind: String
    public var layoutSwaps: Int
    public var summary: PerfFrameSummary

    public init(
        screen: String,
        toScreen: String? = nil,
        kind: String,
        layoutSwaps: Int = 0,
        summary: PerfFrameSummary
    ) {
        self.screen = screen
        self.toScreen = toScreen
        self.kind = kind
        self.layoutSwaps = layoutSwaps
        self.summary = summary
    }
}

public struct PerfPhaseResult: Sendable, Equatable, Codable {
    public var name: String
    public var screen: String
    public var durationMs: Int
    public var frames: PerfFrameSummary
    public var cpuMs: Double
    public var gpuMs: Double
    public var peakFootprintMB: Double
    public var deltaFootprintMB: Double
    public var interruptWakeups: UInt64
    public var idleWakeups: UInt64

    public init(
        name: String,
        screen: String,
        durationMs: Int,
        frames: PerfFrameSummary,
        cpuMs: Double,
        gpuMs: Double,
        peakFootprintMB: Double,
        deltaFootprintMB: Double,
        interruptWakeups: UInt64,
        idleWakeups: UInt64
    ) {
        self.name = name
        self.screen = screen
        self.durationMs = durationMs
        self.frames = frames
        self.cpuMs = cpuMs
        self.gpuMs = gpuMs
        self.peakFootprintMB = peakFootprintMB
        self.deltaFootprintMB = deltaFootprintMB
        self.interruptWakeups = interruptWakeups
        self.idleWakeups = idleWakeups
    }
}

public struct PerfHangStack: Sendable, Equatable, Codable {
    public var atMs: Int
    public var frames: [String]

    public init(atMs: Int, frames: [String]) {
        self.atMs = atMs
        self.frames = frames
    }
}

public struct PerfHangSample: Sendable, Equatable, Codable {
    public var stallMs: Int
    public var screen: String
    public var breadcrumbs: String
    public var samples: [PerfHangStack]

    public init(stallMs: Int, screen: String, breadcrumbs: String = "", samples: [PerfHangStack] = []) {
        self.stallMs = stallMs
        self.screen = screen
        self.breadcrumbs = breadcrumbs
        self.samples = samples
    }
}

public struct PerfFrameHang: Sendable, Equatable, Codable {
    public var ms: Int
    public var screen: String
    public var breadcrumbs: String

    public init(ms: Int, screen: String, breadcrumbs: String = "") {
        self.ms = ms
        self.screen = screen
        self.breadcrumbs = breadcrumbs
    }
}

public struct PerfEnergySummary: Sendable, Equatable, Codable {
    public var wallSeconds: Double
    public var cpuUserMs: Double
    public var cpuSystemMs: Double
    public var cpuTotalMs: Double
    public var cpuAvgPct: Double
    public var gpuMs: Double
    public var interruptWakeupsPerSec: Double
    public var idleWakeupsPerSec: Double
    public var energyMilliJoules: Double?
    public var startFootprintMB: Double
    public var endFootprintMB: Double
    public var peakFootprintMB: Double
    public var minAvailableMemoryMB: Double?

    public init(
        wallSeconds: Double = 0,
        cpuUserMs: Double = 0,
        cpuSystemMs: Double = 0,
        cpuTotalMs: Double = 0,
        cpuAvgPct: Double = 0,
        gpuMs: Double = 0,
        interruptWakeupsPerSec: Double = 0,
        idleWakeupsPerSec: Double = 0,
        energyMilliJoules: Double? = nil,
        startFootprintMB: Double = 0,
        endFootprintMB: Double = 0,
        peakFootprintMB: Double = 0,
        minAvailableMemoryMB: Double? = nil
    ) {
        self.wallSeconds = wallSeconds
        self.cpuUserMs = cpuUserMs
        self.cpuSystemMs = cpuSystemMs
        self.cpuTotalMs = cpuTotalMs
        self.cpuAvgPct = cpuAvgPct
        self.gpuMs = gpuMs
        self.interruptWakeupsPerSec = interruptWakeupsPerSec
        self.idleWakeupsPerSec = idleWakeupsPerSec
        self.energyMilliJoules = energyMilliJoules
        self.startFootprintMB = startFootprintMB
        self.endFootprintMB = endFootprintMB
        self.peakFootprintMB = peakFootprintMB
        self.minAvailableMemoryMB = minAvailableMemoryMB
    }
}

public struct PerfEngineOp: Sendable, Equatable, Codable {
    public var name: String
    public var count: Int
    public var totalMs: Double
    public var maxMs: Double
    public var over16: Int
    public var over100: Int
    public var onMain: Bool

    public init(
        name: String,
        count: Int,
        totalMs: Double,
        maxMs: Double,
        over16: Int,
        over100: Int,
        onMain: Bool
    ) {
        self.name = name
        self.count = count
        self.totalMs = totalMs
        self.maxMs = maxMs
        self.over16 = over16
        self.over100 = over100
        self.onMain = onMain
    }
}

public struct PerfBudgetCheck: Sendable, Equatable, Codable {
    public var name: String
    public var actual: Double
    public var limit: Double
    public var unit: String
    public var passed: Bool

    public init(name: String, actual: Double, limit: Double, unit: String, passed: Bool) {
        self.name = name
        self.actual = actual
        self.limit = limit
        self.unit = unit
        self.passed = passed
    }
}

public struct PerfBudgetEvaluation: Sendable, Equatable, Codable {
    public var passed: Bool
    public var checks: [PerfBudgetCheck]

    public init(passed: Bool, checks: [PerfBudgetCheck]) {
        self.passed = passed
        self.checks = checks
    }
}

/// Performance budgets derived from `apple/ARCHITECTURE.md` Rule 7.
public struct PerfBudgets: Sendable, Equatable {
    public var maxHitchRatioMsPerSec: Double
    public var maxWorstFrameMs: Double
    public var maxHangMs: Double
    public var maxEngineOpsOnMain: Int
    public var maxPeakMemoryMB: Double
    public var maxLaunchFirstFrameMs: Double

    public init(
        maxHitchRatioMsPerSec: Double = 10.0,
        maxWorstFrameMs: Double = 100.0,
        maxHangMs: Double = 100.0,
        maxEngineOpsOnMain: Int = 0,
        maxPeakMemoryMB: Double = 450.0,
        maxLaunchFirstFrameMs: Double = 2500.0
    ) {
        self.maxHitchRatioMsPerSec = maxHitchRatioMsPerSec
        self.maxWorstFrameMs = maxWorstFrameMs
        self.maxHangMs = maxHangMs
        self.maxEngineOpsOnMain = maxEngineOpsOnMain
        self.maxPeakMemoryMB = maxPeakMemoryMB
        self.maxLaunchFirstFrameMs = maxLaunchFirstFrameMs
    }

    public static func defaults(platform: String, configuration: String) -> PerfBudgets {
        let isDebug = configuration.lowercased() == "debug"
        let isTV = platform.lowercased() == "tvos"
        return PerfBudgets(
            maxHitchRatioMsPerSec: isDebug ? 15.0 : 10.0,
            maxWorstFrameMs: isDebug ? 150.0 : 100.0,
            maxHangMs: 100.0,
            maxEngineOpsOnMain: 0,
            maxPeakMemoryMB: isTV ? 380.0 : 480.0,
            maxLaunchFirstFrameMs: isDebug ? 3500.0 : 2000.0
        )
    }

    public func evaluate(
        frames: PerfFrameSummary,
        hangs: [PerfHangSample],
        frameHangs: [PerfFrameHang],
        energy: PerfEnergySummary,
        engineOps: [PerfEngineOp],
        launch: PerfLaunchMetrics
    ) -> PerfBudgetEvaluation {
        var checks: [PerfBudgetCheck] = []

        if frames.frames > 0 {
            checks.append(PerfBudgetCheck(
                name: "hitch_ratio",
                actual: frames.hitchRatio,
                limit: maxHitchRatioMsPerSec,
                unit: "ms/s",
                passed: frames.hitchRatio <= maxHitchRatioMsPerSec
            ))
            checks.append(PerfBudgetCheck(
                name: "worst_frame",
                actual: frames.worstMs,
                limit: maxWorstFrameMs,
                unit: "ms",
                passed: frames.worstMs <= maxWorstFrameMs
            ))
        }

        let maxHang = max(
            hangs.map(\.stallMs).max() ?? 0,
            frameHangs.map(\.ms).max() ?? 0
        )
        checks.append(PerfBudgetCheck(
            name: "max_hang",
            actual: Double(maxHang),
            limit: maxHangMs,
            unit: "ms",
            passed: Double(maxHang) < maxHangMs
        ))

        let mainOps = engineOps.filter(\.onMain).count
        checks.append(PerfBudgetCheck(
            name: "engine_ops_on_main",
            actual: Double(mainOps),
            limit: Double(maxEngineOpsOnMain),
            unit: "ops",
            passed: mainOps <= maxEngineOpsOnMain
        ))

        if energy.peakFootprintMB > 0 {
            checks.append(PerfBudgetCheck(
                name: "peak_memory",
                actual: energy.peakFootprintMB,
                limit: maxPeakMemoryMB,
                unit: "MB",
                passed: energy.peakFootprintMB <= maxPeakMemoryMB
            ))
        }

        if let firstFrame = launch.processStartToFirstFrameMs ?? launch.initToFirstFrameMs {
            checks.append(PerfBudgetCheck(
                name: "launch_first_frame",
                actual: Double(firstFrame),
                limit: maxLaunchFirstFrameMs,
                unit: "ms",
                passed: Double(firstFrame) <= maxLaunchFirstFrameMs
            ))
        }

        return PerfBudgetEvaluation(
            passed: checks.allSatisfy(\.passed),
            checks: checks
        )
    }
}

public struct PerfReport: Sendable, Equatable, Codable {
    public var schemaVersion: Int
    public var runID: String
    public var platform: String
    public var configuration: String
    public var suite: String
    public var mode: String
    public var device: String
    public var osVersion: String
    public var appVersion: String
    public var appBuild: String
    public var startedAt: String
    public var finishedAt: String
    public var durationMs: Int
    public var launch: PerfLaunchMetrics
    public var phases: [PerfPhaseResult]
    public var framesOverall: PerfFrameSummary
    public var stretches: [PerfFrameStretch]
    public var hangs: [PerfHangSample]
    public var frameHangs: [PerfFrameHang]
    public var energy: PerfEnergySummary
    public var engineOps: [PerfEngineOp]
    public var budgets: PerfBudgetEvaluation

    public init(
        schemaVersion: Int = 1,
        runID: String,
        platform: String,
        configuration: String,
        suite: String,
        mode: String,
        device: String,
        osVersion: String,
        appVersion: String,
        appBuild: String,
        startedAt: String,
        finishedAt: String,
        durationMs: Int,
        launch: PerfLaunchMetrics,
        phases: [PerfPhaseResult],
        framesOverall: PerfFrameSummary,
        stretches: [PerfFrameStretch],
        hangs: [PerfHangSample],
        frameHangs: [PerfFrameHang],
        energy: PerfEnergySummary,
        engineOps: [PerfEngineOp],
        budgets: PerfBudgetEvaluation
    ) {
        self.schemaVersion = schemaVersion
        self.runID = runID
        self.platform = platform
        self.configuration = configuration
        self.suite = suite
        self.mode = mode
        self.device = device
        self.osVersion = osVersion
        self.appVersion = appVersion
        self.appBuild = appBuild
        self.startedAt = startedAt
        self.finishedAt = finishedAt
        self.durationMs = durationMs
        self.launch = launch
        self.phases = phases
        self.framesOverall = framesOverall
        self.stretches = stretches
        self.hangs = hangs
        self.frameHangs = frameHangs
        self.energy = energy
        self.engineOps = engineOps
        self.budgets = budgets
    }
}

// MARK: - PerfHarness Runtime

/// Thread-safe, zero-overhead-when-inactive performance harness shared by `Cobalt` (iOS/macOS) and `CobaltTV` (tvOS).
///
/// Captures launch timing, per-phase frame pacing (`FrameStats`), `FrameMonitor` stretches, `HangSampler` stalls,
/// Mach energy/CPU/GPU/memory snapshots (`MachEnergySnapshot`), and `EngineClock` aggregates, then writes an atomic
/// JSON report to `Library/Caches/perf/<output>.json` off the main thread.
public final class PerfHarness: Sendable {
    public static let shared = PerfHarness(config: PerfConfig.fromDefaults())

    /// Directory name inside `Library/Caches` where reports and `.done` markers are written.
    public static let cachesSubdirectory = "perf"

    public let config: PerfConfig?
    public var isActive: Bool { config != nil }

    private static let logger = Logger(subsystem: "com.capybaraharmony.cobalt", category: "perf")
    private static let signposter = OSSignposter(subsystem: "com.capybaraharmony.cobalt", category: "perf")

    private struct ActivePhase: @unchecked Sendable {
        var name: String
        var screen: String
        var startedNs: UInt64
        var startEnergy: MachEnergySnapshot?
        var peakFootprintBytes: UInt64
        var signpostState: OSSignpostIntervalState
    }

    private struct EngineOpAccum: Sendable {
        var count: Int = 0
        var totalMs: Double = 0
        var maxMs: Double = 0
        var over16: Int = 0
        var over100: Int = 0
        var onMain: Bool = false
    }

    private struct State: Sendable {
        var startedWall: Date = Date()
        var initAtWall: Date?
        var initAtNs: UInt64 = 0
        var firstFrameNs: UInt64?
        var firstFrameWall: Date?
        var firstContentNs: UInt64?
        var firstContentSource: String?
        var startEnergy: MachEnergySnapshot?
        var peakFootprintBytes: UInt64 = 0
        var minAvailableBytes: UInt64?
        var activePhase: ActivePhase?
        var phases: [PerfPhaseResult] = []
        var stretches: [PerfFrameStretch] = []
        var hangs: [PerfHangSample] = []
        var frameHangs: [PerfFrameHang] = []
        var engineOps: [String: EngineOpAccum] = [:]
        var finished = false
    }

    private let state = Mutex(State())
    private let processStartWall: Date?

    public init(config: PerfConfig?) {
        self.config = config
        self.processStartWall = Self.readProcessStartDate()
        if config != nil {
            let energy = MachEnergySnapshot.readCurrent()
            let nowNs = DispatchTime.now().uptimeNanoseconds
            let nowWall = Date()
            state.withLock { s in
                s.startedWall = nowWall
                s.initAtWall = nowWall
                s.initAtNs = nowNs
                s.startEnergy = energy
                if let energy {
                    s.peakFootprintBytes = energy.physFootprintBytes
                    s.minAvailableBytes = energy.availableMemoryBytes
                }
            }
            EngineClock.perfObserver = { [weak self] values in
                self?.ingestEngineClockValues(values)
            }
        }
    }

    /// Marks app initialization when not already captured in `init`.
    public func noteAppInit() {
        guard isActive else { return }
        let nowNs = DispatchTime.now().uptimeNanoseconds
        let nowWall = Date()
        state.withLock { s in
            if s.initAtWall == nil {
                s.initAtWall = nowWall
                s.initAtNs = nowNs
            }
        }
    }

    /// Marks the first rendered frame / root appearance.
    public func noteFirstFrame() {
        guard isActive else { return }
        let nowNs = DispatchTime.now().uptimeNanoseconds
        let nowWall = Date()
        let recorded = state.withLock { s -> Bool in
            guard s.firstFrameNs == nil else { return false }
            s.firstFrameNs = nowNs
            s.firstFrameWall = nowWall
            return true
        }
        if recorded {
            Self.signposter.emitEvent("first_frame")
        }
    }

    /// Marks first content arrival (e.g. library populated).
    public func noteFirstContent(source: String) {
        guard isActive else { return }
        let nowNs = DispatchTime.now().uptimeNanoseconds
        state.withLock { s in
            guard s.firstContentNs == nil else { return }
            s.firstContentNs = nowNs
            s.firstContentSource = source
        }
    }

    /// Begins a named benchmark phase and opens an `OSSignposter` interval visible in Instruments (`xctrace`).
    public func beginPhase(_ name: String, screen: String) {
        guard isActive else { return }
        let energy = MachEnergySnapshot.readCurrent()
        let nowNs = DispatchTime.now().uptimeNanoseconds
        let signpostID = Self.signposter.makeSignpostID()
        let interval = Self.signposter.beginInterval("perf_phase", id: signpostID, "\(name, privacy: .public)")

        state.withLock { s in
            if let energy {
                s.peakFootprintBytes = max(s.peakFootprintBytes, energy.physFootprintBytes)
                if let avail = energy.availableMemoryBytes {
                    s.minAvailableBytes = min(s.minAvailableBytes ?? avail, avail)
                }
            }
            s.activePhase = ActivePhase(
                name: name,
                screen: screen,
                startedNs: nowNs,
                startEnergy: energy,
                peakFootprintBytes: energy?.physFootprintBytes ?? 0,
                signpostState: interval
            )
        }
    }

    /// Samples current memory footprint and headroom during an active run or phase.
    public func sampleMemory() {
        guard isActive, let energy = MachEnergySnapshot.readCurrent() else { return }
        state.withLock { s in
            s.peakFootprintBytes = max(s.peakFootprintBytes, energy.physFootprintBytes)
            if let avail = energy.availableMemoryBytes {
                s.minAvailableBytes = min(s.minAvailableBytes ?? avail, avail)
            }
            if var phase = s.activePhase {
                phase.peakFootprintBytes = max(phase.peakFootprintBytes, energy.physFootprintBytes)
                s.activePhase = phase
            }
        }
    }

    /// Closes the current benchmark phase, attaching its frame pacing summary and energy delta.
    public func endPhase(frames: FrameStats) {
        guard isActive else { return }
        let endEnergy = MachEnergySnapshot.readCurrent()
        let nowNs = DispatchTime.now().uptimeNanoseconds

        let closedSignpost: OSSignpostIntervalState? = state.withLock { s in
            guard let phase = s.activePhase else { return nil }
            s.activePhase = nil

            let durationMs = nowNs >= phase.startedNs ? Int((nowNs - phase.startedNs) / 1_000_000) : 0
            let cpuDeltaNs: UInt64
            let gpuDeltaNs: UInt64
            let intrDelta: UInt64
            let idleDelta: UInt64
            let deltaFootprintBytes: Int64
            let peakBytes: UInt64

            if let start = phase.startEnergy, let end = endEnergy {
                cpuDeltaNs = end.totalCpuNs >= start.totalCpuNs ? (end.totalCpuNs - start.totalCpuNs) : 0
                gpuDeltaNs = end.gpuNs >= start.gpuNs ? (end.gpuNs - start.gpuNs) : 0
                intrDelta = end.interruptWakeups >= start.interruptWakeups ? (end.interruptWakeups - start.interruptWakeups) : 0
                idleDelta = end.idleWakeups >= start.idleWakeups ? (end.idleWakeups - start.idleWakeups) : 0
                deltaFootprintBytes = Int64(end.physFootprintBytes) - Int64(start.physFootprintBytes)
                peakBytes = max(phase.peakFootprintBytes, end.physFootprintBytes)
                s.peakFootprintBytes = max(s.peakFootprintBytes, peakBytes)
                if let avail = end.availableMemoryBytes {
                    s.minAvailableBytes = min(s.minAvailableBytes ?? avail, avail)
                }
            } else {
                cpuDeltaNs = 0
                gpuDeltaNs = 0
                intrDelta = 0
                idleDelta = 0
                deltaFootprintBytes = 0
                peakBytes = phase.peakFootprintBytes
            }

            let result = PerfPhaseResult(
                name: phase.name,
                screen: phase.screen,
                durationMs: durationMs,
                frames: PerfFrameSummary(from: frames),
                cpuMs: Self.round1(Double(cpuDeltaNs) / 1_000_000.0),
                gpuMs: Self.round1(Double(gpuDeltaNs) / 1_000_000.0),
                peakFootprintMB: Self.bytesToMB(peakBytes),
                deltaFootprintMB: Self.signedBytesToMB(deltaFootprintBytes),
                interruptWakeups: intrDelta,
                idleWakeups: idleDelta
            )
            s.phases.append(result)
            return phase.signpostState
        }

        if let closedSignpost {
            Self.signposter.endInterval("perf_phase", closedSignpost)
        }
    }

    /// Records a `FrameMonitor` interaction stretch (touch scroll, swipe, tap, or pane transition).
    public func recordFrameStretch(
        screen: String,
        toScreen: String? = nil,
        kind: String,
        layoutSwaps: Int = 0,
        stats: FrameStats
    ) {
        guard isActive, stats.frames > 0 else { return }
        let stretch = PerfFrameStretch(
            screen: screen,
            toScreen: toScreen,
            kind: kind,
            layoutSwaps: layoutSwaps,
            summary: PerfFrameSummary(from: stats)
        )
        state.withLock { $0.stretches.append(stretch) }
    }

    /// Records a single severe frame hang (>= 250 ms).
    public func recordFrameHang(ms: Int, screen: String, breadcrumbs: String = "") {
        guard isActive else { return }
        state.withLock {
            $0.frameHangs.append(PerfFrameHang(ms: ms, screen: screen, breadcrumbs: breadcrumbs))
        }
    }

    /// Records a main-thread stall sampled by `HangSampler`.
    public func recordHang(
        stallMs: Int,
        screen: String,
        breadcrumbs: String = "",
        samples: [PerfHangStack] = []
    ) {
        guard isActive else { return }
        state.withLock {
            $0.hangs.append(PerfHangSample(
                stallMs: stallMs,
                screen: screen,
                breadcrumbs: breadcrumbs,
                samples: samples
            ))
        }
    }

    /// Ingests drained `EngineClock` values (`<op>_n`, `<op>_ms_total`, `<op>_ms_max`, `<op>_slow`, `<op>_slow100`, `<op>_main`).
    public func ingestEngineClockValues(_ values: [String: TelemetryValue]) {
        guard isActive else { return }
        let parsed = Self.parseEngineOps(from: values)
        guard !parsed.isEmpty else { return }
        state.withLock { s in
            for op in parsed {
                var acc = s.engineOps[op.name] ?? EngineOpAccum()
                acc.count += op.count
                acc.totalMs += op.totalMs
                acc.maxMs = max(acc.maxMs, op.maxMs)
                acc.over16 += op.over16
                acc.over100 += op.over100
                acc.onMain = acc.onMain || op.onMain
                s.engineOps[op.name] = acc
            }
        }
    }

    /// Builds the final `PerfReport`, draining `EngineClock` and computing energy & budget verdicts.
    public func buildReport(budgets overrideBudgets: PerfBudgets? = nil) -> PerfReport? {
        guard let config else { return nil }
        EngineClock.drain()
        let endEnergy = MachEnergySnapshot.readCurrent()
        let nowNs = DispatchTime.now().uptimeNanoseconds
        let nowWall = Date()
        let appInfo = TelemetryAppInfo.current(process: .app)
        let platform = Self.platformName
        let configuration = Self.buildConfigurationName

        let snapshot = state.withLock { s -> (
            startedWall: Date,
            initAtWall: Date?,
            initAtNs: UInt64,
            firstFrameNs: UInt64?,
            firstFrameWall: Date?,
            firstContentNs: UInt64?,
            firstContentSource: String?,
            startEnergy: MachEnergySnapshot?,
            peakFootprintBytes: UInt64,
            minAvailableBytes: UInt64?,
            phases: [PerfPhaseResult],
            stretches: [PerfFrameStretch],
            hangs: [PerfHangSample],
            frameHangs: [PerfFrameHang],
            engineOps: [String: EngineOpAccum]
        ) in
            if let endEnergy {
                s.peakFootprintBytes = max(s.peakFootprintBytes, endEnergy.physFootprintBytes)
                if let avail = endEnergy.availableMemoryBytes {
                    s.minAvailableBytes = min(s.minAvailableBytes ?? avail, avail)
                }
            }
            return (
                s.startedWall,
                s.initAtWall,
                s.initAtNs,
                s.firstFrameNs,
                s.firstFrameWall,
                s.firstContentNs,
                s.firstContentSource,
                s.startEnergy,
                s.peakFootprintBytes,
                s.minAvailableBytes,
                s.phases,
                s.stretches,
                s.hangs,
                s.frameHangs,
                s.engineOps
            )
        }

        let durationMs = nowNs >= snapshot.initAtNs ? Int((nowNs - snapshot.initAtNs) / 1_000_000) : 0
        let wallSec = max(0.001, Double(durationMs) / 1000.0)

        let launch = PerfLaunchMetrics(
            processStartToInitMs: Self.deltaMs(from: processStartWall, to: snapshot.initAtWall),
            initToFirstFrameMs: snapshot.firstFrameNs.map { $0 >= snapshot.initAtNs ? Int(($0 - snapshot.initAtNs) / 1_000_000) : 0 },
            processStartToFirstFrameMs: Self.deltaMs(from: processStartWall, to: snapshot.firstFrameWall),
            initToFirstContentMs: snapshot.firstContentNs.map { $0 >= snapshot.initAtNs ? Int(($0 - snapshot.initAtNs) / 1_000_000) : 0 },
            firstContentSource: snapshot.firstContentSource
        )

        let energy = Self.buildEnergySummary(
            wallSeconds: wallSec,
            start: snapshot.startEnergy,
            end: endEnergy,
            peakFootprintBytes: snapshot.peakFootprintBytes,
            minAvailableBytes: snapshot.minAvailableBytes
        )

        // Prefer phase frames when present (continuous display link per phase); otherwise aggregate stretches.
        let phaseFrameSummaries = snapshot.phases.map(\.frames).filter { $0.frames > 0 }
        let framesOverall = phaseFrameSummaries.isEmpty
            ? PerfFrameSummary.combine(snapshot.stretches.map(\.summary))
            : PerfFrameSummary.combine(phaseFrameSummaries)

        let engineOps = snapshot.engineOps
            .map { name, acc in
                PerfEngineOp(
                    name: name,
                    count: acc.count,
                    totalMs: Self.round1(acc.totalMs),
                    maxMs: Self.round1(acc.maxMs),
                    over16: acc.over16,
                    over100: acc.over100,
                    onMain: acc.onMain
                )
            }
            .sorted { lhs, rhs in
                if lhs.totalMs != rhs.totalMs { return lhs.totalMs > rhs.totalMs }
                return lhs.name < rhs.name
            }

        let budgets = (overrideBudgets ?? PerfBudgets.defaults(platform: platform, configuration: configuration))
            .evaluate(
                frames: framesOverall,
                hangs: snapshot.hangs,
                frameHangs: snapshot.frameHangs,
                energy: energy,
                engineOps: engineOps,
                launch: launch
            )

        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]

        return PerfReport(
            runID: config.runID,
            platform: platform,
            configuration: configuration,
            suite: config.suite,
            mode: config.mode.rawValue,
            device: appInfo.device,
            osVersion: appInfo.os,
            appVersion: appInfo.version,
            appBuild: appInfo.build,
            startedAt: iso.string(from: snapshot.startedWall),
            finishedAt: iso.string(from: nowWall),
            durationMs: durationMs,
            launch: launch,
            phases: snapshot.phases,
            framesOverall: framesOverall,
            stretches: snapshot.stretches,
            hangs: snapshot.hangs,
            frameHangs: snapshot.frameHangs,
            energy: energy,
            engineOps: engineOps,
            budgets: budgets
        )
    }

    /// Finalizes the run and atomically writes the JSON report + `.done` marker into `Library/Caches/perf/` off main.
    @discardableResult
    public func finishAndWrite(directory: URL? = nil, budgets: PerfBudgets? = nil) async -> URL? {
        guard let config else { return nil }
        let shouldFinish = state.withLock { s -> Bool in
            guard !s.finished else { return false }
            s.finished = true
            return true
        }
        guard shouldFinish, let report = buildReport(budgets: budgets) else { return nil }

        let targetDir = directory
        return await Task.detached(priority: .utility) {
            let written = Self.writeReport(report, fileName: config.outputFileName, runID: config.runID, directory: targetDir)
            if let written {
                Self.logger.notice(
                    "[perf] done run=\(config.runID, privacy: .public) passed=\(report.budgets.passed, privacy: .public) hitchRatio=\(report.framesOverall.hitchRatio, privacy: .public) worstMs=\(report.framesOverall.worstMs, privacy: .public) peakMB=\(report.energy.peakFootprintMB, privacy: .public) file=\(written.lastPathComponent, privacy: .public)"
                )
            }
            return written
        }.value
    }

    // MARK: - Helpers (off-main safe)

    static func parseEngineOps(from values: [String: TelemetryValue]) -> [PerfEngineOp] {
        var names: Set<String> = []
        for key in values.keys {
            if key.hasSuffix("_n") {
                names.insert(String(key.dropLast(2)))
            }
        }
        return names.compactMap { name -> PerfEngineOp? in
            guard case .int(let count) = values["\(name)_n"], count > 0 else { return nil }
            let totalMs: Double
            if case .double(let d) = values["\(name)_ms_total"] { totalMs = d }
            else if case .int(let i) = values["\(name)_ms_total"] { totalMs = Double(i) }
            else { totalMs = 0 }

            let maxMs: Double
            if case .double(let d) = values["\(name)_ms_max"] { maxMs = d }
            else if case .int(let i) = values["\(name)_ms_max"] { maxMs = Double(i) }
            else { maxMs = 0 }

            let over16: Int
            if case .int(let i) = values["\(name)_slow"] { over16 = i } else { over16 = 0 }

            let over100: Int
            if case .int(let i) = values["\(name)_slow100"] { over100 = i } else { over100 = 0 }

            let onMain: Bool
            if case .bool(let b) = values["\(name)_main"] { onMain = b } else { onMain = false }

            return PerfEngineOp(
                name: name,
                count: count,
                totalMs: totalMs,
                maxMs: maxMs,
                over16: over16,
                over100: over100,
                onMain: onMain
            )
        }
    }

    private static func writeReport(_ report: PerfReport, fileName: String, runID: String, directory: URL?) -> URL? {
        let fm = FileManager.default
        let baseDir: URL
        if let directory {
            baseDir = directory
        } else {
            guard let caches = try? fm.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            else { return nil }
            baseDir = caches.appendingPathComponent(cachesSubdirectory, isDirectory: true)
        }
        try? fm.createDirectory(at: baseDir, withIntermediateDirectories: true)

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(report) else { return nil }

        let reportURL = baseDir.appendingPathComponent(fileName)
        do {
            try data.write(to: reportURL, options: .atomic)
            let doneStem = PerfConfig.sanitizedFileStem(runID)
            let doneURL = baseDir.appendingPathComponent("\(doneStem).done")
            try Data("\(reportURL.lastPathComponent)\n".utf8).write(to: doneURL, options: .atomic)
            return reportURL
        } catch {
            logger.error("[perf] write failed: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    private static func buildEnergySummary(
        wallSeconds: Double,
        start: MachEnergySnapshot?,
        end: MachEnergySnapshot?,
        peakFootprintBytes: UInt64,
        minAvailableBytes: UInt64?
    ) -> PerfEnergySummary {
        guard let start, let end else {
            return PerfEnergySummary(
                wallSeconds: round2(wallSeconds),
                peakFootprintMB: bytesToMB(peakFootprintBytes),
                minAvailableMemoryMB: minAvailableBytes.map(bytesToMB)
            )
        }

        let userNs = end.userNs >= start.userNs ? (end.userNs - start.userNs) : 0
        let sysNs = end.systemNs >= start.systemNs ? (end.systemNs - start.systemNs) : 0
        let totalCpuNs = userNs &+ sysNs
        let gpuNs = end.gpuNs >= start.gpuNs ? (end.gpuNs - start.gpuNs) : 0
        let intr = end.interruptWakeups >= start.interruptWakeups ? (end.interruptWakeups - start.interruptWakeups) : 0
        let idle = end.idleWakeups >= start.idleWakeups ? (end.idleWakeups - start.idleWakeups) : 0

        let energyMJ: Double?
        if let sE = start.energyNanojoules, let eE = end.energyNanojoules, eE >= sE {
            energyMJ = round2(Double(eE - sE) / 1_000_000.0)
        } else {
            energyMJ = nil
        }

        let cpuTotalMs = Double(totalCpuNs) / 1_000_000.0
        let cpuAvgPct = (cpuTotalMs / (wallSeconds * 1000.0)) * 100.0

        return PerfEnergySummary(
            wallSeconds: round2(wallSeconds),
            cpuUserMs: round1(Double(userNs) / 1_000_000.0),
            cpuSystemMs: round1(Double(sysNs) / 1_000_000.0),
            cpuTotalMs: round1(cpuTotalMs),
            cpuAvgPct: round1(cpuAvgPct),
            gpuMs: round1(Double(gpuNs) / 1_000_000.0),
            interruptWakeupsPerSec: round1(Double(intr) / wallSeconds),
            idleWakeupsPerSec: round1(Double(idle) / wallSeconds),
            energyMilliJoules: energyMJ,
            startFootprintMB: bytesToMB(start.physFootprintBytes),
            endFootprintMB: bytesToMB(end.physFootprintBytes),
            peakFootprintMB: bytesToMB(max(peakFootprintBytes, max(start.physFootprintBytes, end.physFootprintBytes))),
            minAvailableMemoryMB: minAvailableBytes.map(bytesToMB)
        )
    }

    private static func readProcessStartDate() -> Date? {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.size
        let kr = mib.withUnsafeMutableBufferPointer { buf in
            sysctl(buf.baseAddress, UInt32(buf.count), &info, &size, nil, 0)
        }
        guard kr == 0 else { return nil }
        let tv = info.kp_proc.p_starttime
        let seconds = TimeInterval(tv.tv_sec) + TimeInterval(tv.tv_usec) / 1_000_000.0
        guard seconds > 0 else { return nil }
        return Date(timeIntervalSince1970: seconds)
    }

    private static func deltaMs(from start: Date?, to end: Date?) -> Int? {
        guard let start, let end else { return nil }
        let delta = end.timeIntervalSince(start) * 1000.0
        guard delta.isFinite, delta >= 0, delta < 600_000 else { return nil }
        return Int(delta.rounded())
    }

    private static var platformName: String {
        #if os(tvOS)
        return "tvos"
        #elseif os(iOS)
        return "ios"
        #else
        return "macos"
        #endif
    }

    private static var buildConfigurationName: String {
        #if DEBUG
        return "debug"
        #else
        return "release"
        #endif
    }

    private static func bytesToMB(_ bytes: UInt64) -> Double {
        round2(Double(bytes) / 1_048_576.0)
    }

    private static func signedBytesToMB(_ bytes: Int64) -> Double {
        round2(Double(bytes) / 1_048_576.0)
    }

    private static func round1(_ value: Double) -> Double {
        guard value.isFinite else { return 0 }
        return (value * 10).rounded() / 10
    }

    private static func round2(_ value: Double) -> Double {
        guard value.isFinite else { return 0 }
        return (value * 100).rounded() / 100
    }
}
