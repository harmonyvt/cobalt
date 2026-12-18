import assert from "node:assert/strict";
import test from "node:test";
import { aggregateReports, compareAggregates, formatMarkdownSummary } from "../lib/compare.mjs";
import {
  extractTableSchemas,
  parseHangsXml,
  parseHitchesXml,
  parseSignpostsXml,
  parseTimeProfileXml,
} from "../lib/xctrace.mjs";

function makeReport(overrides = {}) {
  return {
    schemaVersion: 1,
    runID: "test-run",
    platform: "ios",
    configuration: "release",
    suite: "golden",
    mode: "preview",
    device: "iPhone18,1",
    osVersion: "27.0",
    appVersion: "11.5",
    appBuild: "27",
    startedAt: "2026-12-18T00:00:00Z",
    finishedAt: "2026-12-18T00:00:10Z",
    durationMs: 10000,
    launch: { processStartToFirstFrameMs: 800, initToFirstFrameMs: 420 },
    phases: [
      {
        name: "tab.library",
        screen: "library",
        durationMs: 2500,
        frames: { frames: 150, hitches: 1, severe: 0, hitchMs: 8, hitchRatio: 3.2, worstMs: 22, spanMs: 2500, fps: 60, hz: 60 },
        cpuMs: 320,
        gpuMs: 40,
        peakFootprintMB: 145,
        deltaFootprintMB: 12,
        interruptWakeups: 120,
        idleWakeups: 40,
      },
    ],
    framesOverall: { frames: 150, hitches: 1, severe: 0, hitchMs: 8, hitchRatio: 3.2, worstMs: 22, spanMs: 2500, fps: 60, hz: 60 },
    stretches: [],
    hangs: [],
    frameHangs: [],
    energy: {
      wallSeconds: 10,
      cpuUserMs: 900,
      cpuSystemMs: 200,
      cpuTotalMs: 1100,
      cpuAvgPct: 11.0,
      gpuMs: 50,
      interruptWakeupsPerSec: 12,
      idleWakeupsPerSec: 4,
      startFootprintMB: 120,
      endFootprintMB: 145,
      peakFootprintMB: 150,
    },
    engineOps: [{ name: "store.reconcile", count: 2, totalMs: 14.2, maxMs: 8.1, over16: 0, over100: 0, onMain: false }],
    budgets: {
      passed: true,
      checks: [
        { name: "hitch_ratio", actual: 3.2, limit: 10, unit: "ms/s", passed: true },
        { name: "worst_frame", actual: 22, limit: 100, unit: "ms", passed: true },
        { name: "max_hang", actual: 0, limit: 100, unit: "ms", passed: true },
        { name: "engine_ops_on_main", actual: 0, limit: 0, unit: "ops", passed: true },
        { name: "peak_memory", actual: 150, limit: 480, unit: "MB", passed: true },
      ],
    },
    ...overrides,
  };
}

test("aggregateReports computes medians across multiple runs", () => {
  const r1 = makeReport({ framesOverall: { frames: 150, hitches: 1, severe: 0, hitchMs: 5, hitchRatio: 2.0, worstMs: 20, spanMs: 2500, fps: 60, hz: 60 } });
  const r2 = makeReport({ framesOverall: { frames: 150, hitches: 2, severe: 0, hitchMs: 10, hitchRatio: 4.0, worstMs: 30, spanMs: 2500, fps: 59, hz: 60 } });
  const r3 = makeReport({ framesOverall: { frames: 150, hitches: 5, severe: 1, hitchMs: 25, hitchRatio: 12.0, worstMs: 65, spanMs: 2500, fps: 55, hz: 60 } });

  const agg = aggregateReports([r1, r2, r3]);
  assert.equal(agg.runs, 3);
  assert.equal(agg.summary.hitchRatio, 4.0);
  assert.equal(agg.summary.worstFrameMs, 30);
  assert.equal(agg.summary.fps, 59);
  assert.equal(agg.phases.length, 1);
});

test("compareAggregates detects regressions and improvements", () => {
  const base = aggregateReports([makeReport()]);
  const regressed = aggregateReports([
    makeReport({
      framesOverall: { frames: 150, hitches: 10, severe: 3, hitchMs: 60, hitchRatio: 24.0, worstMs: 88, spanMs: 2500, fps: 50, hz: 60 },
      hangs: [{ stallMs: 180, screen: "library", breadcrumbs: "", samples: [] }],
      engineOps: [{ name: "library.rows", count: 1, totalMs: 40, maxMs: 40, over16: 1, over100: 0, onMain: true }],
    }),
  ]);

  const diff = compareAggregates(base, regressed);
  assert.equal(diff.passed, false);
  assert.ok(diff.regressions.some((r) => r.name === "hitch_ratio"));
  assert.ok(diff.regressions.some((r) => r.name === "worst_frame"));
  assert.equal(diff.hardFailures.length, 2);

  const md = formatMarkdownSummary(regressed, { comparison: diff });
  assert.ok(md.includes("## Cobalt Perf [FAIL]"));
  assert.ok(md.includes("Baseline Comparison (REGRESSION)"));
});

test("xctrace XML parsers extract schemas, hitches, hangs, signposts, and top frames", () => {
  const toc = `<trace-toc><run number="1"><data><table schema="time-profile"/><table schema="hitches"/><table schema="os-signpost-interval"/></data></run></trace-toc>`;
  assert.deepEqual(extractTableSchemas(toc), ["time-profile", "hitches", "os-signpost-interval"]);

  const hitchesXml = `<rows><row><duration fmt="18.0 ms">18000000</duration></row><row><duration fmt="62.0 ms">62000000</duration></row></rows>`;
  const hitches = parseHitchesXml(hitchesXml);
  assert.equal(hitches.count, 2);
  assert.equal(hitches.severeCount, 1);
  assert.equal(hitches.worstMs, 62);

  const hangsXml = `<rows><row><duration fmt="310.0 ms">310000000</duration><hang-type fmt="Microhang"/></row></rows>`;
  const hangs = parseHangsXml(hangsXml);
  assert.equal(hangs.count, 1);
  assert.equal(hangs.worstMs, 310);

  const spXml = `<rows><row><subsystem id="1" fmt="com.capybaraharmony.cobalt">com.capybaraharmony.cobalt</subsystem><category id="2" fmt="engine">engine</category><os-signpost-name id="3" fmt="store.reconcile">store.reconcile</os-signpost-name><duration fmt="12.5 ms">12500000</duration></row><row><subsystem ref="1"/><category ref="2"/><os-signpost-name ref="3"/><duration fmt="7.5 ms">7500000</duration></row></rows>`;
  const signposts = parseSignpostsXml(spXml);
  assert.equal(signposts.length, 1);
  assert.equal(signposts[0].name, "engine:store.reconcile");
  assert.equal(signposts[0].count, 2);
  assert.equal(signposts[0].totalMs, 20);

  const tpXml = `<rows><row><tagged-backtrace id="50"><frame id="10" name="LibraryView.body"><binary id="1" name="cobalt"/></frame><frame id="11" name="main"/></tagged-backtrace></row><row><tagged-backtrace ref="50"/></row><row><tagged-backtrace id="51"><frame id="12" name="ImageLoader.decode"><binary ref="1"/></frame></tagged-backtrace></row></rows>`;
  const tp = parseTimeProfileXml(tpXml);
  assert.equal(tp.topFrames[0].symbol, "LibraryView.body");
  assert.equal(tp.topFrames[0].samples, 2);
  assert.equal(tp.topAppFrames[0].symbol, "LibraryView.body");
  assert.equal(tp.topAppFrames[0].samples, 2);
});
