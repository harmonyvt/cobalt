import fs from "node:fs";
import path from "node:path";
import { execCapture } from "./targets.mjs";

/**
 * Parses an Instruments `.trace` bundle produced by `xcrun xctrace record` into an agent-friendly JSON summary.
 * Uses `xcrun xctrace export --toc` to discover recorded schemas, then extracts relevant tables
 * (Time Profiler / CPU hotspots, Animation Hitches / Hangs, Cobalt `os_signpost` intervals, SwiftUI body updates).
 */
export function parseTrace(tracePath) {
  if (!fs.existsSync(tracePath)) {
    throw new Error(`Trace file not found: ${tracePath}`);
  }

  const tocRes = execCapture("xcrun", ["xctrace", "export", "--input", tracePath, "--toc"]);
  if (!tocRes.ok) {
    throw new Error(`xctrace export --toc failed: ${tocRes.stderr || tocRes.stdout}`);
  }

  const schemas = extractTableSchemas(tocRes.stdout);
  const summary = {
    tracePath: path.resolve(tracePath),
    schemas,
    hitches: null,
    hangs: null,
    signposts: [],
    topFrames: [],
    swiftUIUpdates: [],
  };

  // 1. Animation hitches / frame hitches
  const hitchSchema = schemas.find((s) => s === "hitches" || s === "animation-hitches" || s.includes("hitch"));
  if (hitchSchema) {
    const xml = exportTable(tracePath, hitchSchema);
    if (xml) summary.hitches = parseHitchesXml(xml);
  }

  // 2. Potential hangs / main-thread unresponsiveness
  const hangSchema = schemas.find((s) => s === "potential-hangs" || s.includes("hang"));
  if (hangSchema) {
    const xml = exportTable(tracePath, hangSchema);
    if (xml) summary.hangs = parseHangsXml(xml);
  }

  // 3. Cobalt os_signpost intervals (`EngineClock` + `PerfHarness`)
  const signpostSchema = schemas.find(
    (s) => s === "OSSignpostIntervals" || s === "os-signpost-interval" || s === "os-signpost"
  );
  if (signpostSchema) {
    const xml = exportTable(tracePath, signpostSchema);
    if (xml) summary.signposts = parseSignpostsXml(xml);
  }

  // 4. Time Profiler / CPU Profile hotspots
  const cpuSchema = schemas.find((s) => s === "time-profile" || s === "cpu-profile");
  if (cpuSchema) {
    const xml = exportTable(tracePath, cpuSchema);
    if (xml) {
      const parsed = parseTimeProfileXml(xml, 15);
      summary.topFrames = parsed.topFrames;
      summary.topAppFrames = parsed.topAppFrames;
    }
  }

  // 5. SwiftUI View Body updates
  const swiftUISchema = schemas.find((s) => s.includes("swiftui") && s.includes("body"));
  if (swiftUISchema) {
    const xml = exportTable(tracePath, swiftUISchema);
    if (xml) summary.swiftUIUpdates = parseSwiftUIBodiesXml(xml, 15);
  }

  return summary;
}

export function extractTableSchemas(tocXml) {
  const schemas = new Set();
  const re = /<table\b[^>]*\bschema="([^"]+)"/g;
  let m;
  while ((m = re.exec(tocXml)) !== null) {
    schemas.add(m[1]);
  }
  return [...schemas];
}

function exportTable(tracePath, schema) {
  const xpath = `/trace-toc/run[@number="1"]/data/table[@schema="${schema}"]`;
  const res = execCapture("xcrun", ["xctrace", "export", "--input", tracePath, "--xpath", xpath]);
  return res.ok ? res.stdout : null;
}

function decodeXmlEntities(str) {
  return str
    .replace(/&lt;/g, "<")
    .replace(/&gt;/g, ">")
    .replace(/&amp;/g, "&")
    .replace(/&quot;/g, '"')
    .replace(/&#39;/g, "'");
}

function parseDurationMs(rawValue, fmt) {
  if (rawValue !== undefined && rawValue !== null && rawValue !== "") {
    const num = Number(rawValue);
    if (Number.isFinite(num)) {
      // xctrace raw duration values are in nanoseconds.
      return num / 1_000_000;
    }
  }
  if (!fmt) return null;
  const m = String(fmt).match(/([0-9.]+)\s*(ns|µs|us|ms|s)/i);
  if (!m) return null;
  const v = Number(m[1]);
  const unit = m[2].toLowerCase();
  if (unit === "ns") return v / 1_000_000;
  if (unit === "µs" || unit === "us") return v / 1000;
  if (unit === "ms") return v;
  if (unit === "s") return v * 1000;
  return null;
}

export function parseHitchesXml(xml) {
  const rows = xml.match(/<row>[\s\S]*?<\/row>/g) ?? [];
  let count = 0;
  let totalMs = 0;
  let worstMs = 0;
  let severeCount = 0;

  for (const row of rows) {
    const durMatch = row.match(/<duration\b[^>]*?(?:fmt="([^"]*)")?[^>]*>([^<]*)<\/duration>/);
    const ms = durMatch ? parseDurationMs(durMatch[2], durMatch[1]) : null;
    if (ms === null || ms <= 0) continue;
    count += 1;
    totalMs += ms;
    if (ms > worstMs) worstMs = ms;
    if (ms >= 50) severeCount += 1;
  }

  return {
    count,
    severeCount,
    totalMs: round1(totalMs),
    worstMs: round1(worstMs),
  };
}

export function parseHangsXml(xml) {
  const rows = xml.match(/<row>[\s\S]*?<\/row>/g) ?? [];
  const items = [];
  for (const row of rows) {
    const durMatch = row.match(/<duration\b[^>]*?(?:fmt="([^"]*)")?[^>]*>([^<]*)<\/duration>/);
    const ms = durMatch ? parseDurationMs(durMatch[2], durMatch[1]) : null;
    if (ms === null || ms <= 0) continue;
    const typeMatch = row.match(/<hang-type\b[^>]*fmt="([^"]*)"/);
    items.push({
      ms: round1(ms),
      kind: typeMatch ? decodeXmlEntities(typeMatch[1]) : "hang",
    });
  }
  return {
    count: items.length,
    worstMs: items.length ? Math.max(...items.map((i) => i.ms)) : 0,
    items: items.slice(0, 20),
  };
}

export function parseSignpostsXml(xml) {
  // Build id -> value lookup for xctrace XML ref compression
  const refValues = buildRefMap(xml);
  const rows = xml.match(/<row>[\s\S]*?<\/row>/g) ?? [];
  const grouped = new Map();

  for (const row of rows) {
    const subsystem = resolveTagText(row, "subsystem", refValues) ?? "";
    if (subsystem && !subsystem.includes("com.capybaraharmony.cobalt")) continue;
    const name =
      resolveTagText(row, "signpost-name", refValues) ??
      resolveTagText(row, "os-signpost-name", refValues) ??
      resolveTagText(row, "name", refValues);
    if (!name) continue;
    const category = resolveTagText(row, "category", refValues) ?? "";
    const durMatch = row.match(/<duration\b[^>]*?(?:fmt="([^"]*)")?[^>]*>([^<]*)<\/duration>/);
    const ms = durMatch ? parseDurationMs(durMatch[2], durMatch[1]) : null;
    if (ms === null) continue;

    const key = category ? `${category}:${name}` : name;
    let entry = grouped.get(key);
    if (!entry) {
      entry = { name: key, count: 0, totalMs: 0, maxMs: 0 };
      grouped.set(key, entry);
    }
    entry.count += 1;
    entry.totalMs += ms;
    if (ms > entry.maxMs) entry.maxMs = ms;
  }

  return [...grouped.values()]
    .map((e) => ({
      name: e.name,
      count: e.count,
      totalMs: round1(e.totalMs),
      avgMs: round1(e.totalMs / Math.max(1, e.count)),
      maxMs: round1(e.maxMs),
    }))
    .sort((a, b) => b.totalMs - a.totalMs)
    .slice(0, 30);
}

export function parseTimeProfileXml(xml, limit = 15) {
  const binaryDefs = new Map();
  const binRe = /<binary\b[^>]*\bid="([^"]+)"[^>]*\bname="([^"]+)"/g;
  let m;
  while ((m = binRe.exec(xml)) !== null) {
    binaryDefs.set(m[1], decodeXmlEntities(m[2]));
  }

  const frameDefs = new Map();
  const frameBlockRe = /<frame\b([^>]*\bid="([^"]+)"[^>]*)>([\s\S]*?)<\/frame>|<frame\b([^>]*\bid="([^"]+)"[^>]*)\/>/g;
  while ((m = frameBlockRe.exec(xml)) !== null) {
    const attrs = m[1] ?? m[4] ?? "";
    const id = m[2] ?? m[5];
    const inner = m[3] ?? "";
    const nameMatch = attrs.match(/\bname="([^"]+)"/);
    if (!id || !nameMatch) continue;
    let binName = null;
    const binInline = inner.match(/<binary\b[^>]*\bname="([^"]+)"/);
    const binRef = inner.match(/<binary\b[^>]*\bref="([^"]+)"/);
    if (binInline) binName = decodeXmlEntities(binInline[1]);
    else if (binRef) binName = binaryDefs.get(binRef[1]) ?? null;
    frameDefs.set(id, { name: decodeXmlEntities(nameMatch[1]), binary: binName });
  }

  const btDefs = new Map();
  const leafCounts = new Map();
  const appCounts = new Map();
  let totalSamples = 0;

  const isAppBinary = (bin) =>
    Boolean(bin) && /^(cobalt|Cobalt|CobaltTV|CobaltKit)$/i.test(bin.trim());

  function extractFramesFromBacktrace(body) {
    const list = [];
    const fRe = /<frame\b([^>]*?)(?:\/>|>([\s\S]*?)<\/frame>)/g;
    let fm;
    while ((fm = fRe.exec(body)) !== null) {
      const attrs = fm[1];
      const inner = fm[2] ?? "";
      const refM = attrs.match(/\bref="([^"]+)"/);
      if (refM && frameDefs.has(refM[1])) {
        list.push(frameDefs.get(refM[1]));
        continue;
      }
      const nameM = attrs.match(/\bname="([^"]+)"/);
      if (!nameM) continue;
      let binName = null;
      const binInline = inner.match(/<binary\b[^>]*\bname="([^"]+)"/);
      const binRef = inner.match(/<binary\b[^>]*\bref="([^"]+)"/);
      if (binInline) binName = decodeXmlEntities(binInline[1]);
      else if (binRef) binName = binaryDefs.get(binRef[1]) ?? null;
      list.push({ name: decodeXmlEntities(nameM[1]), binary: binName });
    }
    return list;
  }

  function tallyFrames(frames) {
    if (!frames || frames.length === 0) return;
    totalSamples += 1;
    const leaf = frames[0];
    leafCounts.set(leaf.name, (leafCounts.get(leaf.name) ?? 0) + 1);
    const appFrame = frames.find((f) => isAppBinary(f.binary));
    if (appFrame) {
      appCounts.set(appFrame.name, (appCounts.get(appFrame.name) ?? 0) + 1);
    }
  }

  const btTagRe = /<(?:tagged-)?backtrace\b([^>]*?)(?:\/>|>([\s\S]*?)<\/(?:tagged-)?backtrace>)/g;
  while ((m = btTagRe.exec(xml)) !== null) {
    const attrs = m[1];
    const body = m[2];
    const idM = attrs.match(/\bid="([^"]+)"/);
    const refM = attrs.match(/\bref="([^"]+)"/);
    if (refM && !body) {
      tallyFrames(btDefs.get(refM[1]));
    } else if (body) {
      const frames = extractFramesFromBacktrace(body);
      if (idM) btDefs.set(idM[1], frames);
      tallyFrames(frames);
    }
  }

  const formatTop = (map) =>
    [...map.entries()]
      .sort((a, b) => b[1] - a[1])
      .slice(0, limit)
      .map(([symbol, samples]) => ({
        symbol,
        samples,
        pct: totalSamples > 0 ? round1((samples / totalSamples) * 100) : 0,
      }));

  return {
    topFrames: formatTop(leafCounts),
    topAppFrames: formatTop(appCounts),
  };
}

export function parseSwiftUIBodiesXml(xml, limit = 15) {
  const refValues = buildRefMap(xml);
  const rows = xml.match(/<row>[\s\S]*?<\/row>/g) ?? [];
  const counts = new Map();

  for (const row of rows) {
    const name =
      resolveTagText(row, "string", refValues) ??
      resolveTagText(row, "view-name", refValues) ??
      resolveTagText(row, "name", refValues);
    if (!name) continue;
    const durMatch = row.match(/<duration\b[^>]*?(?:fmt="([^"]*)")?[^>]*>([^<]*)<\/duration>/);
    const ms = durMatch ? (parseDurationMs(durMatch[2], durMatch[1]) ?? 0) : 0;
    let entry = counts.get(name);
    if (!entry) {
      entry = { view: name, count: 0, totalMs: 0, maxMs: 0 };
      counts.set(name, entry);
    }
    entry.count += 1;
    entry.totalMs += ms;
    if (ms > entry.maxMs) entry.maxMs = ms;
  }

  return [...counts.values()]
    .sort((a, b) => b.totalMs - a.totalMs || b.count - a.count)
    .slice(0, limit)
    .map((e) => ({
      view: e.view,
      count: e.count,
      totalMs: round1(e.totalMs),
      maxMs: round1(e.maxMs),
    }));
}

function buildRefMap(xml) {
  const map = new Map();
  const re = /<([a-zA-Z0-9_-]+)\b[^>]*\bid="([^"]+)"[^>]*?(?:\bfmt="([^"]*)")?[^>]*>([^<]*)<\/\1>/g;
  let m;
  while ((m = re.exec(xml)) !== null) {
    const text = decodeXmlEntities((m[3] || m[4] || "").trim());
    if (text) map.set(m[2], text);
  }
  return map;
}

function resolveTagText(row, tag, refValues) {
  const inline = row.match(new RegExp(`<${tag}\\b[^>]*?(?:\\bfmt="([^"]*)")?[^>]*>([^<]*)</${tag}>`));
  if (inline) {
    const val = decodeXmlEntities((inline[1] || inline[2] || "").trim());
    if (val) return val;
  }
  const ref = row.match(new RegExp(`<${tag}\\b[^>]*\\bref="([^"]+)"[^>]*/?>`));
  if (ref && refValues.has(ref[1])) {
    return refValues.get(ref[1]);
  }
  return null;
}

function round1(n) {
  return Number.isFinite(n) ? Math.round(n * 10) / 10 : 0;
}
