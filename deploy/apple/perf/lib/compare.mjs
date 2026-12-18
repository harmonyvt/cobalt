import path from "node:path";

/**
 * Multi-run aggregation, baseline diffing, regression gating, and Markdown rendering
 * for Cobalt iOS & tvOS performance reports.
 */

export const DEFAULT_THRESHOLDS = {
  hitchRatioAbsMsPerSec: 3.0,
  hitchRatioRelPct: 25,
  worstFrameAbsMs: 15.0,
  worstFrameRelPct: 25,
  peakMemoryAbsMB: 25.0,
  peakMemoryRelPct: 12,
  cpuAvgAbsPct: 15.0,
  cpuAvgRelPct: 20,
  launchAbsMs: 250,
  launchRelPct: 20,
  maxHangMs: 100,
};

export function median(values) {
  const nums = values.filter((v) => typeof v === "number" && Number.isFinite(v)).sort((a, b) => a - b);
  if (nums.length === 0) return null;
  const mid = Math.floor(nums.length / 2);
  return nums.length % 2 === 1 ? nums[mid] : round2((nums[mid - 1] + nums[mid]) / 2);
}

export function percentile(values, p) {
  const nums = values.filter((v) => typeof v === "number" && Number.isFinite(v)).sort((a, b) => a - b);
  if (nums.length === 0) return null;
  const idx = Math.min(nums.length - 1, Math.max(0, Math.ceil((p / 100) * nums.length) - 1));
  return round2(nums[idx]);
}

function round1(n) {
  return typeof n === "number" && Number.isFinite(n) ? Math.round(n * 10) / 10 : 0;
}

function round2(n) {
  return typeof n === "number" && Number.isFinite(n) ? Math.round(n * 100) / 100 : 0;
}

export function extractKeyMetrics(report) {
  const maxHangMs = Math.max(
    0,
    ...(report.hangs ?? []).map((h) => h.stallMs ?? 0),
    ...(report.frameHangs ?? []).map((h) => h.ms ?? 0)
  );
  const engineOpsOnMain = (report.engineOps ?? []).filter((o) => o.onMain).length;
  const launchFirstFrameMs =
    report.launch?.processStartToFirstFrameMs ?? report.launch?.initToFirstFrameMs ?? null;

  return {
    hitchRatio: report.framesOverall?.hitchRatio ?? 0,
    worstFrameMs: report.framesOverall?.worstMs ?? 0,
    fps: report.framesOverall?.fps ?? 0,
    severeFrames: report.framesOverall?.severe ?? 0,
    totalFrames: report.framesOverall?.frames ?? 0,
    maxHangMs,
    hangCount: (report.hangs?.length ?? 0) + (report.frameHangs?.length ?? 0),
    peakMemoryMB: report.energy?.peakFootprintMB ?? 0,
    cpuAvgPct: report.energy?.cpuAvgPct ?? 0,
    cpuTotalMs: report.energy?.cpuTotalMs ?? 0,
    gpuMs: report.energy?.gpuMs ?? 0,
    wakeupsPerSec:
      round1((report.energy?.interruptWakeupsPerSec ?? 0) + (report.energy?.idleWakeupsPerSec ?? 0)),
    launchFirstFrameMs,
    engineOpsOnMain,
  };
}

/**
 * Aggregates one or more `PerfReport` runs into a single normalized summary suitable
 * for saving as a baseline or comparing against one.
 */
export function aggregateReports(reports) {
  if (!reports || reports.length === 0) {
    throw new Error("aggregateReports requires at least one report");
  }
  const first = reports[0];
  const perRunMetrics = reports.map(extractKeyMetrics);

  const summary = {
    hitchRatio: median(perRunMetrics.map((m) => m.hitchRatio)) ?? 0,
    worstFrameMs: median(perRunMetrics.map((m) => m.worstFrameMs)) ?? 0,
    worstFrameP95Ms: percentile(perRunMetrics.map((m) => m.worstFrameMs), 95) ?? 0,
    fps: median(perRunMetrics.map((m) => m.fps)) ?? 0,
    severeFrames: median(perRunMetrics.map((m) => m.severeFrames)) ?? 0,
    totalFrames: Math.round(median(perRunMetrics.map((m) => m.totalFrames)) ?? 0),
    maxHangMs: Math.max(...perRunMetrics.map((m) => m.maxHangMs)),
    hangCount: Math.max(...perRunMetrics.map((m) => m.hangCount)),
    peakMemoryMB: median(perRunMetrics.map((m) => m.peakMemoryMB)) ?? 0,
    cpuAvgPct: median(perRunMetrics.map((m) => m.cpuAvgPct)) ?? 0,
    cpuTotalMs: median(perRunMetrics.map((m) => m.cpuTotalMs)) ?? 0,
    gpuMs: median(perRunMetrics.map((m) => m.gpuMs)) ?? 0,
    wakeupsPerSec: median(perRunMetrics.map((m) => m.wakeupsPerSec)) ?? 0,
    launchFirstFrameMs: median(perRunMetrics.map((m) => m.launchFirstFrameMs)),
    engineOpsOnMain: Math.max(...perRunMetrics.map((m) => m.engineOpsOnMain)),
  };

  // Per-phase medians
  const phaseOrder = [];
  const phaseBuckets = new Map();
  for (const r of reports) {
    for (const p of r.phases ?? []) {
      if (!phaseBuckets.has(p.name)) {
        phaseOrder.push(p.name);
        phaseBuckets.set(p.name, []);
      }
      phaseBuckets.get(p.name).push(p);
    }
  }
  const phases = phaseOrder.map((name) => {
    const items = phaseBuckets.get(name);
    return {
      name,
      screen: items[0].screen,
      durationMs: Math.round(median(items.map((i) => i.durationMs)) ?? 0),
      frames: Math.round(median(items.map((i) => i.frames?.frames ?? 0)) ?? 0),
      hitchRatio: median(items.map((i) => i.frames?.hitchRatio ?? 0)) ?? 0,
      worstFrameMs: median(items.map((i) => i.frames?.worstMs ?? 0)) ?? 0,
      fps: median(items.map((i) => i.frames?.fps ?? 0)) ?? 0,
      cpuMs: median(items.map((i) => i.cpuMs ?? 0)) ?? 0,
      gpuMs: median(items.map((i) => i.gpuMs ?? 0)) ?? 0,
      peakMemoryMB: median(items.map((i) => i.peakFootprintMB ?? 0)) ?? 0,
    };
  });

  // Engine op medians
  const opBuckets = new Map();
  for (const r of reports) {
    for (const op of r.engineOps ?? []) {
      if (!opBuckets.has(op.name)) opBuckets.set(op.name, []);
      opBuckets.get(op.name).push(op);
    }
  }
  const engineOps = [...opBuckets.entries()]
    .map(([name, items]) => ({
      name,
      count: Math.round(median(items.map((i) => i.count)) ?? 0),
      totalMs: median(items.map((i) => i.totalMs)) ?? 0,
      maxMs: median(items.map((i) => i.maxMs)) ?? 0,
      onMain: items.some((i) => i.onMain),
    }))
    .sort((a, b) => b.totalMs - a.totalMs);

  const budgetsPassed = reports.every((r) => r.budgets?.passed !== false);

  return {
    schemaVersion: 1,
    platform: first.platform,
    configuration: first.configuration,
    suite: first.suite,
    mode: first.mode,
    device: first.device,
    osVersion: first.osVersion,
    appVersion: first.appVersion,
    appBuild: first.appBuild,
    runs: reports.length,
    recordedAt: reports[reports.length - 1].finishedAt ?? new Date().toISOString(),
    budgetsPassed,
    budgetChecks: reports[reports.length - 1].budgets?.checks ?? [],
    summary,
    phases,
    engineOps,
    hangs: reports.flatMap((r) => r.hangs ?? []),
    frameHangs: reports.flatMap((r) => r.frameHangs ?? []),
  };
}

/**
 * Normalizes either a raw `PerfReport` or an aggregated summary into the aggregated shape.
 */
export function normalizeToAggregate(input) {
  if (input && input.summary && Array.isArray(input.phases)) {
    return input;
  }
  return aggregateReports([input]);
}

function compareMetric({ name, unit, base, cand, absTol, relPctTol, lowerIsBetter = true }) {
  if (base === null || base === undefined || cand === null || cand === undefined) {
    return null;
  }
  const delta = round2(cand - base);
  const relPct = base > 0 ? round1(((cand - base) / base) * 100) : cand > 0 ? 100 : 0;

  let status = "ok";
  if (lowerIsBetter) {
    if (delta > absTol && (base === 0 || relPct > relPctTol)) {
      status = "regressed";
    } else if (delta < -absTol && (base === 0 || relPct < -relPctTol)) {
      status = "improved";
    }
  } else {
    if (delta < -absTol && relPct < -relPctTol) {
      status = "regressed";
    } else if (delta > absTol && relPct > relPctTol) {
      status = "improved";
    }
  }

  return { name, unit, baseline: base, candidate: cand, delta, relPct, status };
}

export function compareAggregates(baselineInput, candidateInput, customThresholds = {}) {
  const base = normalizeToAggregate(baselineInput);
  const cand = normalizeToAggregate(candidateInput);
  const t = { ...DEFAULT_THRESHOLDS, ...customThresholds };

  const deltas = [
    compareMetric({
      name: "hitch_ratio",
      unit: "ms/s",
      base: base.summary.hitchRatio,
      cand: cand.summary.hitchRatio,
      absTol: t.hitchRatioAbsMsPerSec,
      relPctTol: t.hitchRatioRelPct,
    }),
    compareMetric({
      name: "worst_frame",
      unit: "ms",
      base: base.summary.worstFrameMs,
      cand: cand.summary.worstFrameMs,
      absTol: t.worstFrameAbsMs,
      relPctTol: t.worstFrameRelPct,
    }),
    compareMetric({
      name: "peak_memory",
      unit: "MB",
      base: base.summary.peakMemoryMB,
      cand: cand.summary.peakMemoryMB,
      absTol: t.peakMemoryAbsMB,
      relPctTol: t.peakMemoryRelPct,
    }),
    compareMetric({
      name: "cpu_avg",
      unit: "%",
      base: base.summary.cpuAvgPct,
      cand: cand.summary.cpuAvgPct,
      absTol: t.cpuAvgAbsPct,
      relPctTol: t.cpuAvgRelPct,
    }),
    compareMetric({
      name: "launch_first_frame",
      unit: "ms",
      base: base.summary.launchFirstFrameMs,
      cand: cand.summary.launchFirstFrameMs,
      absTol: t.launchAbsMs,
      relPctTol: t.launchRelPct,
    }),
  ].filter(Boolean);

  const hardFailures = [];
  if (cand.summary.maxHangMs >= t.maxHangMs && cand.summary.maxHangMs > base.summary.maxHangMs) {
    hardFailures.push(`New main-thread hang: ${cand.summary.maxHangMs} ms (baseline ${base.summary.maxHangMs} ms)`);
  }
  if (cand.summary.engineOpsOnMain > base.summary.engineOpsOnMain) {
    hardFailures.push(
      `New engine ops on main thread: ${cand.summary.engineOpsOnMain} (baseline ${base.summary.engineOpsOnMain})`
    );
  }

  const regressions = deltas.filter((d) => d.status === "regressed");
  const improvements = deltas.filter((d) => d.status === "improved");

  return {
    passed: regressions.length === 0 && hardFailures.length === 0,
    platform: cand.platform,
    suite: cand.suite,
    deltas,
    regressions,
    improvements,
    hardFailures,
  };
}

export function formatMarkdownSummary(agg, { traceSummary = null, comparison = null, runDir = null } = {}) {
  const lines = [];
  const verdict = agg.budgetsPassed && (!comparison || comparison.passed) ? "PASS" : "FAIL";
  lines.push(
    `## Cobalt Perf [${verdict}] — ${agg.platform} · ${agg.suite} (${agg.configuration}, ${agg.mode}, ${agg.runs} run${agg.runs === 1 ? "" : "s"})`
  );
  lines.push(
    `Device: \`${agg.device}\` · OS \`${agg.osVersion}\` · App \`${agg.appVersion} (${agg.appBuild})\``
  );
  lines.push("");

  const s = agg.summary;
  lines.push("| Metric | Value | Status |");
  lines.push("| --- | ---: | --- |");
  lines.push(`| Hitch ratio | ${s.hitchRatio} ms/s | ${checkStatus(agg, "hitch_ratio")} |`);
  lines.push(`| Worst frame | ${s.worstFrameMs} ms | ${checkStatus(agg, "worst_frame")} |`);
  lines.push(`| Avg FPS | ${s.fps} fps (${s.totalFrames} frames, ${s.severeFrames} severe) | — |`);
  lines.push(`| Max hang | ${s.maxHangMs} ms (${s.hangCount} events) | ${checkStatus(agg, "max_hang")} |`);
  lines.push(`| Peak memory | ${s.peakMemoryMB} MB | ${checkStatus(agg, "peak_memory")} |`);
  lines.push(`| CPU avg / total | ${s.cpuAvgPct}% (${s.cpuTotalMs} ms) | — |`);
  lines.push(`| Wakeups | ${s.wakeupsPerSec}/s | — |`);
  if (s.launchFirstFrameMs !== null && s.launchFirstFrameMs !== undefined) {
    lines.push(`| Launch → 1st frame | ${s.launchFirstFrameMs} ms | ${checkStatus(agg, "launch_first_frame")} |`);
  }
  lines.push(`| Engine ops on main | ${s.engineOpsOnMain} | ${checkStatus(agg, "engine_ops_on_main")} |`);

  if (agg.phases?.length > 0) {
    lines.push("");
    lines.push("### Phases");
    lines.push("| Phase | Screen | Duration | Hitch ratio | Worst frame | FPS | CPU | Peak RAM |");
    lines.push("| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |");
    for (const p of agg.phases) {
      lines.push(
        `| \`${p.name}\` | ${p.screen} | ${p.durationMs} ms | ${p.hitchRatio} ms/s | ${p.worstFrameMs} ms | ${p.fps} | ${p.cpuMs} ms | ${p.peakMemoryMB} MB |`
      );
    }
  }

  if (agg.engineOps?.length > 0) {
    lines.push("");
    lines.push("### Top Engine Ops");
    lines.push("| Operation | Calls | Total | Max | On Main |");
    lines.push("| --- | ---: | ---: | ---: | --- |");
    for (const op of agg.engineOps.slice(0, 10)) {
      lines.push(
        `| \`${op.name}\` | ${op.count} | ${op.totalMs} ms | ${op.maxMs} ms | ${op.onMain ? "YES (violation)" : "no"} |`
      );
    }
  }

  if (agg.hangs?.length > 0) {
    lines.push("");
    lines.push("### Main-Thread Stalls / Hangs");
    for (const h of agg.hangs.slice(0, 5)) {
      const topFrame = h.samples?.[0]?.frames?.slice(0, 3)?.join(" <- ") ?? h.breadcrumbs ?? "";
      lines.push(`- **${h.stallMs} ms** on \`${h.screen}\`${topFrame ? ` — \`${topFrame}\`` : ""}`);
    }
  }

  if (comparison) {
    lines.push("");
    lines.push(`### Baseline Comparison (${comparison.passed ? "PASS" : "REGRESSION"})`);
    lines.push("| Metric | Baseline | Candidate | Delta | Verdict |");
    lines.push("| --- | ---: | ---: | ---: | --- |");
    for (const d of comparison.deltas) {
      const sign = d.delta >= 0 ? "+" : "";
      lines.push(
        `| ${d.name} | ${d.baseline} ${d.unit} | ${d.candidate} ${d.unit} | ${sign}${d.delta} ${d.unit} (${sign}${d.relPct}%) | ${d.status} |`
      );
    }
    for (const f of comparison.hardFailures) {
      lines.push(`- **FAIL**: ${f}`);
    }
  }

  if (traceSummary) {
    lines.push("");
    lines.push(`### Instruments Trace (\`${path.basename(traceSummary.tracePath)}\`)`);
    if (traceSummary.hitches) {
      lines.push(
        `- Hitches: ${traceSummary.hitches.count} (${traceSummary.hitches.severeCount} severe, total ${traceSummary.hitches.totalMs} ms, worst ${traceSummary.hitches.worstMs} ms)`
      );
    }
    if (traceSummary.hangs) {
      lines.push(`- Potential hangs: ${traceSummary.hangs.count} (worst ${traceSummary.hangs.worstMs} ms)`);
    }
    if (traceSummary.topAppFrames?.length > 0) {
      lines.push("- Top Cobalt/CobaltTV app CPU frames:");
      for (const f of traceSummary.topAppFrames.slice(0, 8)) {
        lines.push(`  - \`${f.symbol}\` — ${f.pct}% (${f.samples} samples)`);
      }
    }
    if (traceSummary.topFrames?.length > 0) {
      lines.push("- Top leaf CPU frames:");
      for (const f of traceSummary.topFrames.slice(0, 8)) {
        lines.push(`  - \`${f.symbol}\` — ${f.pct}% (${f.samples} samples)`);
      }
    }
    if (traceSummary.signposts?.length > 0) {
      lines.push("- Cobalt signposts:");
      for (const sp of traceSummary.signposts.slice(0, 8)) {
        lines.push(`  - \`${sp.name}\`: ${sp.count}× (avg ${sp.avgMs} ms, max ${sp.maxMs} ms)`);
      }
    }
  }

  if (runDir) {
    lines.push("");
    lines.push(`Artifacts: \`${runDir}\``);
  }
  return lines.join("\n");
}

function checkStatus(agg, name) {
  const check = (agg.budgetChecks ?? []).find((c) => c.name === name);
  if (!check) return "—";
  return check.passed ? `PASS (<= ${check.limit} ${check.unit})` : `FAIL (> ${check.limit} ${check.unit})`;
}
