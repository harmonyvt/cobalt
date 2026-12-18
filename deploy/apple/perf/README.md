# Cobalt iOS & tvOS Performance Testing Infrastructure

Agent-first performance benchmarking, Instruments (`xctrace`) profiling, and baseline regression gating for both `Cobalt` (iOS / iPadOS) and `CobaltTV` (tvOS).

## Quick Start

```bash
# 1. Check local simulators, tvOS runtimes, paired physical devices, and tools
deploy/apple/cobalt-perf doctor

# 2. Run the deterministic iOS golden performance suite (Release, Simulator)
deploy/apple/cobalt-perf run --platform ios --suite golden

# 3. Run the deterministic tvOS golden performance suite (Release, Simulator)
deploy/apple/cobalt-perf run --platform tvos --suite golden

# 4. Run 3 iterations and save a named baseline
deploy/apple/cobalt-perf run --platform ios --suite golden --runs 3 --save-baseline ios-golden

# 5. Compare a candidate change against a baseline (exits non-zero on regression)
deploy/apple/cobalt-perf run --platform ios --suite golden --runs 3 --baseline ios-golden --json

# 6. Record an Instruments xctrace alongside the run and parse hotspots/hitches/signposts
deploy/apple/cobalt-perf run --platform ios --suite seventv --trace "Animation Hitches"
deploy/apple/cobalt-perf run --platform ios --suite library --trace "Time Profiler"
```

## Architecture

1. **Shared `PerfHarness` (`apple/CobaltKit/Sources/CobaltKit/Telemetry/PerfHarness.swift`)**:
   - Zero runtime cost when `-perfRun <id>` is not passed.
   - Works in both **Release** (accurate Swift/SwiftUI optimizations) and **Debug** (adds `MainThreadGuard` traps and `HangSampler` 100 ms stall alarms).
   - Captures:
     - Launch timing (`processStartToInitMs`, `initToFirstFrameMs`, `processStartToFirstFrameMs`, `initToFirstContentMs`)
     - Per-phase frame pacing via `CADisplayLink` (`FrameStats`: FPS, hitch ratio in ms/s, severe >=50 ms frames, worst frame ms)
     - Interactive `FrameMonitor` stretches & `>=250 ms` frame hangs
     - Main-thread stalls & stack samples via `HangSampler` (shared across both `Cobalt` and `CobaltTV`)
     - Mach process energy & memory (`MachEnergySnapshot`: CPU user/sys/%, GPU ms, interrupt/idle wakeups, start/end/peak physical footprint MB, available Jetsam memory headroom)
     - `EngineClock` operation aggregates (count, total/max ms, `>16 ms`, `>100 ms`, and main-thread violations)
     - `OSSignposter` intervals (`subsystem: com.capybaraharmony.cobalt`, `category: perf` & `engine`) visible in Instruments
     - Automatic verdict against `apple/ARCHITECTURE.md` Rule 7 budgets
   - Atomically writes JSON report + `.done` marker to `Library/Caches/perf/` completely off the main thread.

2. **App Drivers (`Cobalt/App/PerfDriver.swift` & `CobaltTV/App/TVPerfDriver.swift`)**:
   - **iOS suites**: `golden`, `library`, `seventv`, `tabs`, `manual`
   - **tvOS suites**: `golden`, `gallery`, `seventv`, `wallpaper`, `watch`, `tabs`, `manual`
   - **Modes**: `--mode preview` (default, deterministic offline `AppModel.preview(.happy)`, no auth/network needed) or `--mode live` (real signed-in account / live streams).

3. **CLI & Analysis (`deploy/apple/cobalt-perf`)**:
   - Supports Simulators (`--target sim`, default) and paired physical devices (`--target device`, via `xcrun devicectl`).
   - Multi-run median/p95 aggregation (`--runs N`).
   - Instruments `xctrace` recording + XML parsing (`deploy/apple/perf/lib/xctrace.mjs`).
   - Named baselines (`deploy/apple/perf/baselines/`) + regression diffing (`compare`).
   - Run artifacts are stored in `apple/.build/perf-runs/` (gitignored).

## Pairing with `agent-device` (`--suite manual`)

To benchmark custom interactive flows driven by an agent via `agent-device` (or a human):

```bash
deploy/apple/cobalt-perf run --platform ios --suite manual --duration 20 --no-build
```

While the app runs, drive taps/swipes via `agent-device`; when the timer ends, `PerfHarness` writes the full JSON report (including both continuous `CADisplayLink` pacing and every `FrameMonitor` touch stretch).

## tvOS Notes

- If `cobalt-perf doctor` reports no tvOS Simulator runtime installed, install it once with:
  ```bash
  xcodebuild -downloadPlatform tvOS
  ```
- To test directly on a physical Apple TV paired in Xcode:
  ```bash
  deploy/apple/cobalt-perf run --platform tvos --target device --suite golden
  ```
