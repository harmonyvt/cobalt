import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import {
  aggregateReports,
  compareAggregates,
  formatMarkdownSummary,
  normalizeToAggregate,
} from "./compare.mjs";
import {
  buildApp,
  findBuiltApp,
  resolveTarget,
  runDoctor,
  runPerfIteration,
} from "./targets.mjs";
import { parseTrace } from "./xctrace.mjs";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const PERF_DIR = path.resolve(__dirname, "..");
const REPO_ROOT = path.resolve(PERF_DIR, "../../..");
const BASELINES_DIR = path.join(PERF_DIR, "baselines");
const RUNS_DIR = path.join(REPO_ROOT, "apple", ".build", "perf-runs");

function usage() {
  console.log(`cobalt-perf — iOS & tvOS performance benchmarking, Instruments profiling, and regression gating

Usage:
  deploy/apple/cobalt-perf doctor [--json]
  deploy/apple/cobalt-perf run [options]
  deploy/apple/cobalt-perf trace <path-to.trace> [--json]
  deploy/apple/cobalt-perf compare <baseline> <candidate> [--json]
  deploy/apple/cobalt-perf baseline list|show <name>|save <report.json> <name>

Run options:
  --platform ios|tvos|all    Target platform (default: ios)
  --target sim|device        Simulator (default) or paired physical device via devicectl
  --device <name-or-udid>    Specific simulator or physical device name/UDID
  --config Release|Debug     Build configuration (default: Release; Debug enables 100ms stall alarms)
  --suite <name>             Suite to drive (default: golden)
                             iOS:  golden | library | seventv | tabs | manual
                             tvOS: golden | gallery | seventv | wallpaper | watch | tabs | manual
  --mode preview|live        preview (default, deterministic offline) or live (real signed-in account)
  --scenario <name>          PreviewScenario name when --mode preview (default: happy)
  --duration <sec>           Duration for manual or wallpaper soak suites (default: 12)
  --runs <N>                 Iterations to run and aggregate via median (default: 1)
  --timeout <sec>            Per-iteration timeout in seconds (default: 120)
  --trace <template>         Also capture an Instruments xctrace (e.g. "Animation Hitches", "Time Profiler", "SwiftUI")
  --baseline <name-or-path>  Compare against saved baseline and fail on regression
  --save-baseline <name>     Save aggregated result as a named baseline in deploy/apple/perf/baselines/
  --no-build                 Reuse existing built .app from DerivedData
  --json                     Print structured JSON output to stdout (agent-friendly)
`);
}

function parseFlags(argv) {
  const positionals = [];
  const flags = {};
  for (let i = 0; i < argv.length; i++) {
    const a = argv[i];
    if (a === "-h" || a === "--help") {
      flags.help = true;
    } else if (a.startsWith("--")) {
      const key = a.slice(2);
      if (["json", "no-build"].includes(key)) {
        flags[key] = true;
      } else {
        const val = argv[++i];
        if (val === undefined) throw new Error(`Option --${key} requires a value`);
        flags[key] = val;
      }
    } else {
      positionals.push(a);
    }
  }
  return { positionals, flags };
}

function loadJsonOrBaseline(nameOrPath) {
  if (fs.existsSync(nameOrPath)) {
    return JSON.parse(fs.readFileSync(nameOrPath, "utf8"));
  }
  const byName = path.join(BASELINES_DIR, nameOrPath.endsWith(".json") ? nameOrPath : `${nameOrPath}.json`);
  if (fs.existsSync(byName)) {
    return JSON.parse(fs.readFileSync(byName, "utf8"));
  }
  throw new Error(`Report or baseline not found: ${nameOrPath}`);
}

function saveBaseline(name, aggregate) {
  fs.mkdirSync(BASELINES_DIR, { recursive: true });
  const safeName = name.replace(/[^a-zA-Z0-9._-]/g, "_").replace(/\.json$/, "");
  const dest = path.join(BASELINES_DIR, `${safeName}.json`);
  fs.writeFileSync(dest, JSON.stringify(aggregate, null, 2) + "\n");
  return dest;
}

async function handleRun(flags) {
  const platformArg = (flags.platform ?? "ios").toLowerCase();
  const platforms = platformArg === "all" ? ["ios", "tvos"] : [platformArg];
  for (const p of platforms) {
    if (p !== "ios" && p !== "tvos") {
      throw new Error(`Unsupported --platform '${p}'. Use ios, tvos, or all.`);
    }
  }

  const targetKind = (flags.target ?? "sim").toLowerCase();
  const configuration = flags.config ?? "Release";
  const suite = flags.suite ?? "golden";
  const mode = (flags.mode ?? "preview").toLowerCase();
  const scenario = flags.scenario ?? "happy";
  const duration = Number(flags.duration ?? 12);
  const runs = Math.max(1, Number(flags.runs ?? 1));
  const timeoutSec = Math.max(20, Number(flags.timeout ?? 120));
  const traceTemplate = flags.trace ?? null;
  const noBuild = Boolean(flags["no-build"]);
  const asJson = Boolean(flags.json);

  const allResults = [];
  let overallPassed = true;

  for (const platform of platforms) {
    const target = resolveTarget({ platform, targetKind, deviceQuery: flags.device ?? null });
    const derivedDataPath = flags["derived-data"]
      ? path.resolve(flags["derived-data"])
      : path.join(REPO_ROOT, "apple", ".build", "perf-derived");
    const stamp = new Date().toISOString().replace(/[:.]/g, "-").slice(0, 19);
    const runDir = path.join(RUNS_DIR, `${stamp}-${platform}-${suite}`);
    fs.mkdirSync(runDir, { recursive: true });

    let appPath = null;
    if (noBuild) {
      appPath = findBuiltApp({ platform, targetKind, configuration, derivedDataPath });
      if (!appPath) {
        throw new Error(`--no-build requested, but no built .app found in ${derivedDataPath}`);
      }
    } else {
      if (!asJson) {
        console.error(`==> Building ${platform} (${configuration}, ${target.name})...`);
      }
      const built = buildApp({
        repoRoot: REPO_ROOT,
        platform,
        target,
        configuration,
        derivedDataPath,
        logPath: path.join(runDir, "build.log"),
      });
      appPath = built.appPath;
    }

    const reports = [];
    let traceSummary = null;

    for (let i = 1; i <= runs; i++) {
      const runID = `${platform}-${suite}-${stamp}-r${i}`;
      const recordTraceThisIter = traceTemplate && i === runs;
      const traceOutPath = recordTraceThisIter ? path.join(runDir, `${runID}.trace`) : null;
      if (!asJson) {
        console.error(
          `==> Running ${platform}/${suite} (${mode}) iteration ${i}/${runs} on ${target.name}${recordTraceThisIter ? ` [xctrace: ${traceTemplate}]` : ""}...`
        );
      }

      const iter = await runPerfIteration({
        platform,
        target,
        appPath,
        suite,
        mode,
        scenario,
        duration,
        runID,
        timeoutSec,
        traceTemplate: recordTraceThisIter ? traceTemplate : null,
        traceOutPath,
      });

      const iterFile = path.join(runDir, `run-${i}.json`);
      fs.writeFileSync(iterFile, JSON.stringify(iter.report, null, 2) + "\n");
      reports.push(iter.report);

      if (iter.tracePath && fs.existsSync(iter.tracePath)) {
        try {
          traceSummary = parseTrace(iter.tracePath);
          fs.writeFileSync(
            path.join(runDir, "trace-summary.json"),
            JSON.stringify(traceSummary, null, 2) + "\n"
          );
        } catch (err) {
          if (!asJson) console.error(`Warning: failed to parse xctrace output: ${err.message}`);
        }
      }
    }

    const aggregate = aggregateReports(reports);
    fs.writeFileSync(path.join(runDir, "summary.json"), JSON.stringify(aggregate, null, 2) + "\n");

    let comparison = null;
    if (flags.baseline) {
      const baseData = loadJsonOrBaseline(flags.baseline);
      comparison = compareAggregates(baseData, aggregate);
      fs.writeFileSync(path.join(runDir, "comparison.json"), JSON.stringify(comparison, null, 2) + "\n");
    }

    let savedBaselinePath = null;
    if (flags["save-baseline"]) {
      const baseName =
        platforms.length > 1 ? `${flags["save-baseline"]}-${platform}` : flags["save-baseline"];
      savedBaselinePath = saveBaseline(baseName, aggregate);
    }

    const markdown = formatMarkdownSummary(aggregate, { traceSummary, comparison, runDir });
    fs.writeFileSync(path.join(runDir, "summary.md"), markdown + "\n");

    const passed = aggregate.budgetsPassed && (!comparison || comparison.passed);
    if (!passed) overallPassed = false;

    allResults.push({
      platform,
      target: { kind: target.kind, name: target.name, udid: target.udid, osVersion: target.osVersion },
      runDir,
      passed,
      aggregate,
      traceSummary,
      comparison,
      savedBaselinePath,
      markdown,
    });
  }

  if (asJson) {
    console.log(JSON.stringify(allResults.length === 1 ? allResults[0] : { passed: overallPassed, results: allResults }, null, 2));
  } else {
    for (const r of allResults) {
      console.log(r.markdown);
      if (r.savedBaselinePath) {
        console.log(`Saved baseline: ${r.savedBaselinePath}`);
      }
      console.log("");
    }
  }

  if (!overallPassed) {
    process.exitCode = 1;
  }
}

async function main() {
  const { positionals, flags } = parseFlags(process.argv.slice(2));
  const cmd = positionals[0];

  if (!cmd || flags.help) {
    usage();
    return;
  }

  switch (cmd) {
    case "doctor": {
      const info = runDoctor(REPO_ROOT);
      if (flags.json) {
        console.log(JSON.stringify(info, null, 2));
      } else {
        console.log("## Cobalt Perf Doctor\n");
        console.log(`- xcodebuild: ${info.tools.xcodebuild ?? "MISSING"}`);
        console.log(`- xcodegen:   ${info.tools.xcodegen ?? "MISSING"}`);
        console.log(`- xctrace:    ${info.tools.xctrace ?? "MISSING"}`);
        console.log(`- node:       ${info.tools.node}`);
        console.log(`- SDKs:       iOS Sim=${info.sdks.iosSimulator}, tvOS Sim=${info.sdks.tvosSimulator}`);
        console.log(`- iOS Sims:   ${info.simulators.iosCount} available (booted: ${info.simulators.iosBooted.join(", ") || "none"})`);
        console.log(`- tvOS Sims:  ${info.simulators.tvosCount} available (booted: ${info.simulators.tvosBooted.join(", ") || "none"})`);
        console.log(`- Physical:   ${info.physicalDevices.map((d) => `${d.name} [${d.platform}, ${d.state}]`).join(", ") || "none"}`);
        if (info.hints.length > 0) {
          console.log("\nHints:");
          for (const h of info.hints) console.log(`- ${h}`);
        }
      }
      return;
    }

    case "run": {
      await handleRun(flags);
      return;
    }

    case "trace": {
      const tracePath = positionals[1];
      if (!tracePath) throw new Error("Usage: cobalt-perf trace <path-to.trace> [--json]");
      const summary = parseTrace(tracePath);
      if (flags.json) {
        console.log(JSON.stringify(summary, null, 2));
      } else {
        console.log(`## Instruments Trace: ${summary.tracePath}\n`);
        console.log(`Schemas: ${summary.schemas.join(", ")}`);
        if (summary.hitches) {
          console.log(`Hitches: ${summary.hitches.count} (${summary.hitches.severeCount} severe, total ${summary.hitches.totalMs} ms, worst ${summary.hitches.worstMs} ms)`);
        }
        if (summary.hangs) {
          console.log(`Potential hangs: ${summary.hangs.count} (worst ${summary.hangs.worstMs} ms)`);
        }
        if (summary.topAppFrames?.length > 0) {
          console.log("\nTop Cobalt/CobaltTV app CPU frames:");
          for (const f of summary.topAppFrames) console.log(`- ${f.pct}% (${f.samples}) ${f.symbol}`);
        }
        if (summary.topFrames.length > 0) {
          console.log("\nTop leaf CPU frames:");
          for (const f of summary.topFrames) console.log(`- ${f.pct}% (${f.samples}) ${f.symbol}`);
        }
        if (summary.signposts.length > 0) {
          console.log("\nCobalt signposts:");
          for (const s of summary.signposts) console.log(`- ${s.name}: ${s.count}x avg=${s.avgMs}ms max=${s.maxMs}ms`);
        }
      }
      return;
    }

    case "compare": {
      const baseArg = positionals[1];
      const candArg = positionals[2];
      if (!baseArg || !candArg) {
        throw new Error("Usage: cobalt-perf compare <baseline> <candidate> [--json]");
      }
      const base = loadJsonOrBaseline(baseArg);
      const cand = loadJsonOrBaseline(candArg);
      const comparison = compareAggregates(base, cand);
      if (flags.json) {
        console.log(JSON.stringify(comparison, null, 2));
      } else {
        console.log(formatMarkdownSummary(normalizeToAggregate(cand), { comparison }));
      }
      if (!comparison.passed) process.exitCode = 1;
      return;
    }

    case "baseline": {
      const sub = positionals[1];
      if (sub === "list") {
        fs.mkdirSync(BASELINES_DIR, { recursive: true });
        const files = fs.readdirSync(BASELINES_DIR).filter((f) => f.endsWith(".json")).sort();
        if (flags.json) {
          console.log(JSON.stringify(files, null, 2));
        } else if (files.length === 0) {
          console.log("No saved baselines yet. Save one with: cobalt-perf run --save-baseline <name>");
        } else {
          for (const f of files) console.log(f.replace(/\.json$/, ""));
        }
        return;
      }
      if (sub === "show") {
        const name = positionals[2];
        if (!name) throw new Error("Usage: cobalt-perf baseline show <name>");
        const data = loadJsonOrBaseline(name);
        console.log(flags.json ? JSON.stringify(data, null, 2) : formatMarkdownSummary(normalizeToAggregate(data)));
        return;
      }
      if (sub === "save") {
        const reportPath = positionals[2];
        const name = positionals[3];
        if (!reportPath || !name) throw new Error("Usage: cobalt-perf baseline save <report.json> <name>");
        const agg = normalizeToAggregate(loadJsonOrBaseline(reportPath));
        const dest = saveBaseline(name, agg);
        console.log(`Saved baseline '${name}' -> ${dest}`);
        return;
      }
      throw new Error("Usage: cobalt-perf baseline list | show <name> | save <report.json> <name>");
    }

    default:
      throw new Error(`Unknown command '${cmd}'. Run with --help for usage.`);
  }
}

main().catch((err) => {
  console.error(`cobalt-perf: ${err.message}`);
  process.exit(1);
});
