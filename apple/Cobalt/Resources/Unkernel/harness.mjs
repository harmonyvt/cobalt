import {
  checkSupport,
  createKernel,
  wispBackend,
  FsError,
  F_RO,
} from "./vendor/web.mjs";

const SDK_VERSION = "0.3.0-261208-e33fa0c";
const DEFAULT_IMAGE = "alpine-cobalt.erofs";
const STATS_INTERVAL_MS = 30000;
const MAX_LOG_CHARS = 32768;
const MAX_OUTBOUND_QUEUE = 128;

const params = new URLSearchParams(window.location.search);
const ORIGIN = window.location.origin;
const WS_ORIGIN = ORIGIN.replace(/^http/i, "ws");

function resolveToken() {
  const q = params.get("t");
  if (q) return q;
  const m = window.location.pathname.match(/^\/t\/([^/]+)\//);
  return m ? decodeURIComponent(m[1]) : "";
}

const TOKEN = resolveToken();
const INITIAL_IMAGE = params.get("image") || DEFAULT_IMAGE;

const statusEl = document.getElementById("status");
const logEl = document.getElementById("log");

// ============================================================================
// State
// ============================================================================
let ctrlSocket = null;
let ctrlReconnectTimer = null;
let ctrlReconnectDelayMs = 200;
let ctrlDisposed = false;
const outboundQueue = [];

let activeVm = null;
let activeWisp = null;
let activeBlockDev = null;
let bootedImageName = null;
let bootedKernelUname = "";
let bootedBootMs = 0;
let requestedMemoryMiB = 512;
let mountedIO = true;
let lastJspiOk = false;
let cachedPositiveSupport = null;
let statsTimer = null;
let bootInFlight = null;

/** @type {Map<string, { pty: any, reader: any, shell: string, cols: number, rows: number, closed: boolean }>} */
const ptys = new Map();

/** @type {Map<string, { proc: any, writer: any, stdoutReader: any, stderrReader: any, writeChain: Promise<void>, closed: boolean }>} */
const acpSessions = new Map();

// ============================================================================
// Base64 & Error Utilities (stack-safe for multi-MiB payloads)
// ============================================================================
function bytesToBase64(bytes) {
  const u8 = bytes instanceof Uint8Array ? bytes : new Uint8Array(bytes);
  if (u8.byteLength === 0) return "";
  const CHUNK = 0x8000;
  const parts = [];
  for (let i = 0; i < u8.byteLength; i += CHUNK) {
    const slice = u8.subarray(i, Math.min(i + CHUNK, u8.byteLength));
    let s = "";
    for (let j = 0; j < slice.length; j++) {
      s += String.fromCharCode(slice[j]);
    }
    parts.push(s);
  }
  return btoa(parts.join(""));
}

function base64ToBytes(b64) {
  if (!b64) return new Uint8Array(0);
  const bin = atob(b64);
  const out = new Uint8Array(bin.length);
  for (let i = 0; i < bin.length; i++) {
    out[i] = bin.charCodeAt(i);
  }
  return out;
}

class RpcError extends Error {
  constructor(code, message) {
    super(message);
    this.name = "RpcError";
    this.code = code;
  }
}

function normalizeError(err) {
  if (err instanceof RpcError) {
    return { code: err.code, message: err.message };
  }
  if (err && typeof err === "object") {
    const code = typeof err.code === "string" && err.code
      ? err.code
      : typeof err.name === "string" && err.name !== "Error"
        ? err.name
        : "INTERNAL_ERROR";
    const message = typeof err.message === "string" && err.message
      ? err.message
      : String(err);
    return { code, message };
  }
  return { code: "INTERNAL_ERROR", message: String(err) };
}

function authHeaders(extra = {}) {
  return TOKEN
    ? { "X-Unkernel-Token": TOKEN, ...extra }
    : { ...extra };
}

function setStatus(text) {
  if (statusEl) statusEl.textContent = text;
}

function logLine(msg) {
  const line = `[${new Date().toISOString().slice(11, 23)}] ${msg}`;
  if (logEl) {
    const next = logEl.textContent + line + "\n";
    logEl.textContent = next.length > MAX_LOG_CHARS
      ? next.slice(next.length - MAX_LOG_CHARS)
      : next;
  }
}

// ============================================================================
// Control WebSocket Transport (/ctrl?t=<token>, auto-reconnecting)
// ============================================================================
function sendFrame(obj, { droppable = false } = {}) {
  const json = JSON.stringify(obj);
  if (ctrlSocket && ctrlSocket.readyState === WebSocket.OPEN) {
    try {
      ctrlSocket.send(json);
      return true;
    } catch {
      // Fall through to queue
    }
  }
  if (!droppable) {
    if (outboundQueue.length >= MAX_OUTBOUND_QUEUE) {
      outboundQueue.shift();
    }
    outboundQueue.push(json);
  }
  return false;
}

function emitEvent(event, fields = {}, opts = {}) {
  sendFrame({ event, ...fields }, opts);
}

function flushOutboundQueue() {
  if (!ctrlSocket || ctrlSocket.readyState !== WebSocket.OPEN) return;
  while (outboundQueue.length > 0 && ctrlSocket.readyState === WebSocket.OPEN) {
    const next = outboundQueue.shift();
    try {
      ctrlSocket.send(next);
    } catch {
      outboundQueue.unshift(next);
      break;
    }
  }
}

function scheduleCtrlReconnect() {
  if (ctrlDisposed || ctrlReconnectTimer || !TOKEN) return;
  const delay = ctrlReconnectDelayMs;
  ctrlReconnectDelayMs = Math.min(5000, Math.round(ctrlReconnectDelayMs * 1.8));
  ctrlReconnectTimer = setTimeout(() => {
    ctrlReconnectTimer = null;
    connectCtrlSocket();
  }, delay);
}

function connectCtrlSocket() {
  if (ctrlDisposed || !TOKEN) return;
  if (ctrlSocket && (ctrlSocket.readyState === WebSocket.CONNECTING || ctrlSocket.readyState === WebSocket.OPEN)) {
    return;
  }
  const url = `${WS_ORIGIN}/ctrl?t=${encodeURIComponent(TOKEN)}`;
  let ws;
  try {
    ws = new WebSocket(url);
  } catch (err) {
    logLine(`[ctrl] WebSocket init failed: ${err?.message || err}`);
    scheduleCtrlReconnect();
    return;
  }

  ctrlSocket = ws;

  ws.onopen = () => {
    if (ctrlSocket !== ws) return;
    ctrlReconnectDelayMs = 200;
    setStatus(`Bridge connected (${SDK_VERSION}) • vm=${activeVm ? "warm" : "cold"}`);
    logLine(`[ctrl] connected to ${url}`);
    emitEvent("ready", {
      sdkVersion: SDK_VERSION,
      isSecureContext: Boolean(window.isSecureContext),
      crossOriginIsolated: Boolean(window.crossOriginIsolated),
      vmState: activeVm ? "warm" : "cold",
    });
    flushOutboundQueue();
  };

  ws.onmessage = async (ev) => {
    let req;
    try {
      const text = typeof ev.data === "string"
        ? ev.data
        : new TextDecoder().decode(ev.data);
      req = JSON.parse(text);
    } catch (err) {
      logLine(`[ctrl] invalid JSON frame: ${err?.message || err}`);
      return;
    }
    if (!req || typeof req !== "object" || typeof req.method !== "string") {
      return;
    }
    const id = req.id;
    try {
      const result = await dispatchRpc(req.method, req.params ?? {});
      if (id !== undefined) {
        sendFrame({ id, ok: true, result });
      }
    } catch (err) {
      const error = normalizeError(err);
      logLine(`[rpc:${req.method}] error ${error.code}: ${error.message}`);
      if (id !== undefined) {
        sendFrame({ id, ok: false, error });
      }
    }
  };

  ws.onclose = (ev) => {
    if (ctrlSocket === ws) ctrlSocket = null;
    logLine(`[ctrl] disconnected (code=${ev.code}); scheduling reconnect`);
    setStatus(`Bridge reconnecting (${SDK_VERSION})…`);
    scheduleCtrlReconnect();
  };

  ws.onerror = () => {
    // onclose will trigger reconnect
  };
}

// ============================================================================
// 1. Bounded 16 MiB LRU RangeBlockDevice (explicitly NOT HttpBase!)
//    Backed by HEAD/GET /block/<imageName> with Range headers.
// ============================================================================
class RangeBlockDevice {
  static PAGE_SIZE = 64 * 1024; // 64 KiB pages
  static MAX_CACHE_BYTES = 16 * 1024 * 1024; // 16 MiB strict upper bound
  static MAX_PAGES = RangeBlockDevice.MAX_CACHE_BYTES / RangeBlockDevice.PAGE_SIZE; // 256 pages

  constructor(url, size) {
    this.url = url;
    this.size = size;
    this.readOnly = true;
    this.flags = F_RO;
    this.blockSize = 512;
    this.cache = new Map(); // pageIndex -> Uint8Array (LRU via Map insertion order)
    this.inflight = new Map(); // pageIndex -> Promise<void>
    this.stats = {
      requests: 0,
      bytesFetched: 0,
      cacheHits: 0,
      cacheMisses: 0,
      evictions: 0,
      cacheBytes: 0,
      maxCacheBytes: RangeBlockDevice.MAX_CACHE_BYTES,
    };
  }

  static async open(imageName) {
    const url = `${ORIGIN}/block/${encodeURIComponent(imageName)}`;
    const res = await fetch(url, {
      method: "HEAD",
      headers: authHeaders(),
      cache: "no-store",
    });
    if (!res.ok) {
      throw new RpcError("BLOCK_OPEN_FAILED", `HEAD /block/${imageName} failed: HTTP ${res.status}`);
    }
    const len = Number(res.headers.get("content-length"));
    if (!Number.isFinite(len) || len <= 0) {
      throw new RpcError("BLOCK_OPEN_FAILED", `Invalid Content-Length for ${imageName}: ${len}`);
    }
    return new RangeBlockDevice(url, len);
  }

  #getCachedPage(pageIndex) {
    const hit = this.cache.get(pageIndex);
    if (!hit) return null;
    this.cache.delete(pageIndex);
    this.cache.set(pageIndex, hit);
    this.stats.cacheHits++;
    return hit;
  }

  #putCachedPage(pageIndex, bytes) {
    const existing = this.cache.get(pageIndex);
    if (existing) {
      this.cache.delete(pageIndex);
      this.stats.cacheBytes -= existing.byteLength;
    }
    this.cache.set(pageIndex, bytes);
    this.stats.cacheBytes += bytes.byteLength;
    while (this.cache.size > RangeBlockDevice.MAX_PAGES) {
      const oldestKey = this.cache.keys().next().value;
      const oldestVal = this.cache.get(oldestKey);
      this.cache.delete(oldestKey);
      if (oldestVal) this.stats.cacheBytes -= oldestVal.byteLength;
      this.stats.evictions++;
    }
  }

  async #fetchRangePages(firstPage, lastPage) {
    const startByte = firstPage * RangeBlockDevice.PAGE_SIZE;
    const endByte = Math.min(this.size - 1, (lastPage + 1) * RangeBlockDevice.PAGE_SIZE - 1);
    const res = await fetch(this.url, {
      method: "GET",
      headers: authHeaders({ Range: `bytes=${startByte}-${endByte}` }),
      cache: "no-store",
    });
    if (res.status !== 206 && res.status !== 200) {
      throw new Error(`Range GET ${startByte}-${endByte} failed: HTTP ${res.status}`);
    }
    const buf = new Uint8Array(await res.arrayBuffer());
    this.stats.requests++;
    this.stats.bytesFetched += buf.byteLength;

    for (let p = firstPage; p <= lastPage; p++) {
      const sliceStart = (p - firstPage) * RangeBlockDevice.PAGE_SIZE;
      const sliceEnd = Math.min(buf.byteLength, sliceStart + RangeBlockDevice.PAGE_SIZE);
      const pageData = buf.slice(sliceStart, sliceEnd);
      this.#putCachedPage(p, pageData);
    }
  }

  async read(off, views) {
    let totalLen = 0;
    for (const v of views) totalLen += v.byteLength;
    if (totalLen === 0) return;

    const firstPage = Math.floor(off / RangeBlockDevice.PAGE_SIZE);
    const lastPage = Math.floor((off + totalLen - 1) / RangeBlockDevice.PAGE_SIZE);

    const missingRuns = [];
    let runStart = -1;
    const waitPromises = [];

    for (let p = firstPage; p <= lastPage; p++) {
      if (this.#getCachedPage(p)) {
        if (runStart !== -1) {
          missingRuns.push([runStart, p - 1]);
          runStart = -1;
        }
        continue;
      }
      const existing = this.inflight.get(p);
      if (existing) {
        if (runStart !== -1) {
          missingRuns.push([runStart, p - 1]);
          runStart = -1;
        }
        waitPromises.push(existing);
        continue;
      }
      this.stats.cacheMisses++;
      if (runStart === -1) runStart = p;
    }
    if (runStart !== -1) {
      missingRuns.push([runStart, lastPage]);
    }

    for (const [startP, endP] of missingRuns) {
      const fetchPromise = this.#fetchRangePages(startP, endP).finally(() => {
        for (let p = startP; p <= endP; p++) this.inflight.delete(p);
      });
      for (let p = startP; p <= endP; p++) this.inflight.set(p, fetchPromise);
      waitPromises.push(fetchPromise);
    }

    if (waitPromises.length > 0) {
      await Promise.all(waitPromises);
    }

    let cursor = off;
    for (const view of views) {
      let dstOff = 0;
      while (dstOff < view.byteLength) {
        const pageIndex = Math.floor(cursor / RangeBlockDevice.PAGE_SIZE);
        const pageOff = cursor - pageIndex * RangeBlockDevice.PAGE_SIZE;
        const page = this.cache.get(pageIndex);
        if (!page) {
          throw new Error(`Missing cached page ${pageIndex} after fetch`);
        }
        const avail = page.byteLength - pageOff;
        const n = Math.min(view.byteLength - dstOff, avail);
        if (n <= 0) break;
        view.set(page.subarray(pageOff, pageOff + n), dstOff);
        dstOff += n;
        cursor += n;
      }
    }
  }

  write() {
    throw new Error("EROFS: RangeBlockDevice is read-only");
  }
}

// ============================================================================
// 2. Streaming 9P2000.L Fs Backend
//    /mnt/io      -> /io/io/*      (RW, msize = 128 KiB)
//    /mnt/library -> /io/library/* (RO)
// ============================================================================
async function ioJson(prefix, endpoint, body) {
  const res = await fetch(`${ORIGIN}${prefix}${endpoint}`, {
    method: "POST",
    headers: authHeaders({ "Content-Type": "application/json" }),
    body: JSON.stringify(body),
    cache: "no-store",
  });
  const text = await res.text();
  let parsed = {};
  try {
    parsed = text ? JSON.parse(text) : {};
  } catch {
    parsed = { error: text };
  }
  if (!res.ok) {
    if (res.status !== 404) {
      logLine(`[9p:${prefix}] POST ${endpoint} ${JSON.stringify(body)} -> HTTP ${res.status} ${JSON.stringify(parsed)}`);
    }
    throw new FsError(parsed.code || "EIO", parsed.error || `HTTP ${res.status}`);
  }
  return parsed;
}

function normalizeNinePPath(raw) {
  let s = String(raw || "/");
  if (!s.startsWith("/")) s = `/${s}`;
  while (s.length > 1 && s.endsWith("/")) {
    s = s.slice(0, -1);
  }
  return s;
}

class HttpNinePFile {
  constructor(prefix, path, flags, readOnly, openFiles = null) {
    this.prefix = prefix;
    this.path = normalizeNinePPath(path);
    this.flags = flags;
    this.readOnly = readOnly;
    this.openFiles = openFiles;
    if (openFiles) openFiles.add(this);
  }

  async read(offset, length) {
    if (length <= 0) return new Uint8Array(0);
    const end = offset + length - 1;
    const url = `${ORIGIN}${this.prefix}/file?path=${encodeURIComponent(this.path)}`;
    const res = await fetch(url, {
      method: "GET",
      headers: authHeaders({ Range: `bytes=${offset}-${end}` }),
      cache: "no-store",
    });
    if (res.status === 416) {
      return new Uint8Array(0);
    }
    if (!res.ok) {
      let code = "EIO";
      try {
        const j = await res.json();
        if (j.code) code = j.code;
      } catch {}
      throw new FsError(code, `read ${this.path} failed: HTTP ${res.status}`);
    }
    return new Uint8Array(await res.arrayBuffer());
  }

  async write(offset, data) {
    if (this.readOnly) {
      throw new FsError("EROFS", "read-only mount");
    }
    if (!this.flags.write) {
      throw new FsError("EACCES", "file not opened for writing");
    }
    let writeOffset = offset;
    if (this.flags.append) {
      const st = await ioJson(this.prefix, "/stat", { path: this.path });
      writeOffset = st.size || 0;
    }
    const payload = data.buffer instanceof ArrayBuffer
      ? (data.byteOffset === 0 && data.byteLength === data.buffer.byteLength ? data : data.slice())
      : data.slice();
    const url = `${ORIGIN}${this.prefix}/file?path=${encodeURIComponent(this.path)}&offset=${writeOffset}`;
    const res = await fetch(url, {
      method: "PUT",
      headers: authHeaders({ "Content-Type": "application/octet-stream" }),
      body: payload,
      cache: "no-store",
    });
    const j = await res.json().catch(() => ({}));
    if (!res.ok) {
      logLine(`[9p:${this.prefix}] PUT ${this.path} @${writeOffset} (${payload.byteLength}B) HTTP ${res.status}`);
      throw new FsError(j.code || "EIO", j.error || `write failed: HTTP ${res.status}`);
    }
    return j.written ?? payload.byteLength;
  }

  async getattr() {
    return ioJson(this.prefix, "/stat", { path: this.path });
  }

  async setattr(attr) {
    if (this.readOnly) {
      throw new FsError("EROFS", "read-only mount");
    }
    await ioJson(this.prefix, "/setattr", {
      path: this.path,
      mode: attr.mode,
      size: attr.size,
      mtimeMs: attr.mtimeMs,
    });
  }

  async fsync() {}
  async close() {
    if (this.openFiles) {
      this.openFiles.delete(this);
    }
  }
}

function createHttpNinePFs(prefix, { readOnly = false } = {}) {
  /** @type {Set<HttpNinePFile>} */
  const openFiles = new Set();

  const fs = {
    async getattr(path) {
      return ioJson(prefix, "/stat", { path });
    },
    async readdir(path) {
      const res = await ioJson(prefix, "/readdir", { path });
      return res.entries || [];
    },
    async open(path, flags) {
      if (readOnly && (flags.write || flags.truncate || flags.append)) {
        throw new FsError("EROFS", `${path}: read-only file system`);
      }
      const st = await ioJson(prefix, "/stat", { path });
      if (st.type === "dir") {
        throw new FsError("EISDIR", path);
      }
      if (!readOnly && flags.truncate && flags.write) {
        await ioJson(prefix, "/truncate", { path, size: 0 });
      }
      return new HttpNinePFile(prefix, path, flags, readOnly, openFiles);
    },
    async statfs() {
      return {
        bsize: 4096,
        blocks: 262144,
        bfree: readOnly ? 0 : 200000,
        bavail: readOnly ? 0 : 200000,
        files: 65536,
        ffree: readOnly ? 0 : 60000,
        namelen: 255,
      };
    },
    async close() {
      openFiles.clear();
    },
  };

  if (!readOnly) {
    fs.create = async (path, mode) => {
      await ioJson(prefix, "/create", { path, mode });
      return new HttpNinePFile(prefix, path, { read: true, write: true, truncate: false, append: false }, false, openFiles);
    };
    fs.mkdir = async (path, mode) => {
      await ioJson(prefix, "/mkdir", { path, mode });
    };
    fs.remove = async (path, dir) => {
      const url = `${ORIGIN}${prefix}/file?path=${encodeURIComponent(path)}&dir=${dir ? "1" : "0"}`;
      const res = await fetch(url, {
        method: "DELETE",
        headers: authHeaders(),
        cache: "no-store",
      });
      if (!res.ok) {
        const j = await res.json().catch(() => ({}));
        throw new FsError(j.code || "EIO", j.error || `delete failed: HTTP ${res.status}`);
      }
    };
    fs.rename = async (from, to) => {
      await ioJson(prefix, "/rename", { from, to });
      // Update any open HttpNinePFile handles whose path matches or sits beneath a renamed directory
      // (e.g. `fx` holds an open `log.jsonl` handle while renaming `.tmp/<sessionId>` -> `<sessionId>`).
      const fromNorm = normalizeNinePPath(from);
      const toNorm = normalizeNinePPath(to);
      const fromPrefix = fromNorm === "/" ? "/" : `${fromNorm}/`;
      for (const file of openFiles) {
        if (file.path === fromNorm) {
          file.path = toNorm;
        } else if (file.path.startsWith(fromPrefix)) {
          file.path = `${toNorm}${file.path.slice(fromNorm.length)}`;
        }
      }
    };
    fs.link = async (from, to) => {
      await ioJson(prefix, "/link", { from, to });
    };
    fs.setattr = async (path, attr) => {
      await ioJson(prefix, "/setattr", {
        path,
        mode: attr.mode,
        size: attr.size,
        mtimeMs: attr.mtimeMs,
      });
    };
  }

  return fs;
}

// ============================================================================
// 3. Static aarch64 ELF Microbenchmark Builder (400,000,000 exact instructions)
// ============================================================================
function buildAarch64MipsElf() {
  const codeWords = [
    0xd29e1000, // movz x0, #0xf080
    0xf2a05f40, // movk x0, #0x02fa, lsl #16   -> x0 = 50,000,000
    0xd2800021, // movz x1, #1
    0xd2800042, // movz x2, #2
    // loop (8 instructions x 50M = 400M guest instructions):
    0x8b000021, // add  x1, x1, x0
    0xca010042, // eor  x2, x2, x1
    0x91001c21, // add  x1, x1, #7
    0xd1000c42, // sub  x2, x2, #3
    0xca020021, // eor  x1, x1, x2
    0x8b010042, // add  x2, x2, x1
    0xd1000400, // sub  x0, x0, #1
    0xb5ffff20, // cbnz x0, loop (-28 bytes)
    // exit(0):
    0xd2800ba8, // movz x8, #93 (SYS_exit)
    0xd2800000, // movz x0, #0
    0xd4000001, // svc  #0
  ];

  const ehdrSize = 64;
  const phdrSize = 56;
  const codeOffset = ehdrSize + phdrSize;
  const codeSize = codeWords.length * 4;
  const totalSize = codeOffset + codeSize;
  const vaddrBase = 0x400000n;
  const entry = vaddrBase + BigInt(codeOffset);

  const buf = new ArrayBuffer(totalSize);
  const u8 = new Uint8Array(buf);
  const dv = new DataView(buf);

  u8.set([0x7f, 0x45, 0x4c, 0x46, 2, 1, 1, 0], 0);
  dv.setUint16(16, 2, true);
  dv.setUint16(18, 183, true);
  dv.setUint32(20, 1, true);
  dv.setBigUint64(24, entry, true);
  dv.setBigUint64(32, BigInt(ehdrSize), true);
  dv.setBigUint64(40, 0n, true);
  dv.setUint32(48, 0, true);
  dv.setUint16(52, ehdrSize, true);
  dv.setUint16(54, phdrSize, true);
  dv.setUint16(56, 1, true);
  dv.setUint16(58, 0, true);
  dv.setUint16(60, 0, true);
  dv.setUint16(62, 0, true);

  const p = ehdrSize;
  dv.setUint32(p + 0, 1, true);
  dv.setUint32(p + 4, 5, true);
  dv.setBigUint64(p + 8, 0n, true);
  dv.setBigUint64(p + 16, vaddrBase, true);
  dv.setBigUint64(p + 24, vaddrBase, true);
  dv.setBigUint64(p + 32, BigInt(totalSize), true);
  dv.setBigUint64(p + 40, BigInt(totalSize), true);
  dv.setBigUint64(p + 48, 0x1000n, true);

  for (let i = 0; i < codeWords.length; i++) {
    dv.setUint32(codeOffset + i * 4, codeWords[i], true);
  }
  return u8;
}

// ============================================================================
// 4. Stats Normalization & Lifecycle Helpers
// ============================================================================
function buildNormalizedStats() {
  if (!activeVm) {
    return {
      vmState: "cold",
      uptimeMs: 0,
      ramMb: 0,
      memoryCapMb: requestedMemoryMiB,
      cpus: 0,
      jit: null,
      block: null,
      net: null,
      vsock: null,
      ptys: 0,
    };
  }
  const raw = activeVm.stats();
  return {
    vmState: "warm",
    uptimeMs: Math.round(raw.uptimeMs ?? 0),
    ramMb: activeVm.memoryMiB,
    memoryCapMb: requestedMemoryMiB,
    cpus: raw.cpus ?? 1,
    jit: raw.jit ?? null,
    block: raw.block
      ? {
          ...raw.block,
          cache: activeBlockDev?.stats ? { ...activeBlockDev.stats } : null,
        }
      : null,
    net: raw.net ?? null,
    vsock: raw.vsock ?? null,
    ptys: ptys.size,
  };
}

function startStatsEmitter() {
  stopStatsEmitter();
  statsTimer = setInterval(() => {
    if (!activeVm) {
      stopStatsEmitter();
      return;
    }
    try {
      emitEvent("stats", buildNormalizedStats(), { droppable: true });
    } catch {
      // Best-effort telemetry
    }
  }, STATS_INTERVAL_MS);
}

function stopStatsEmitter() {
  if (statsTimer !== null) {
    clearInterval(statsTimer);
    statsTimer = null;
  }
}

async function closeAllPtys() {
  const entries = Array.from(ptys.entries());
  ptys.clear();
  await Promise.all(
    entries.map(async ([, entry]) => {
      entry.closed = true;
      try { entry.pty.kill("HUP"); } catch {}
      try { await entry.reader?.cancel(); } catch {}
      try { await entry.pty.close(); } catch {}
    })
  );
}

async function closeAllAcpSessions() {
  const entries = Array.from(acpSessions.entries());
  acpSessions.clear();
  await Promise.all(
    entries.map(async ([, entry]) => {
      entry.closed = true;
      try { await entry.writer?.close(); } catch {}
      try { entry.writer?.releaseLock(); } catch {}
      try { entry.proc.kill("TERM"); } catch {}
      try { await entry.stdoutReader?.cancel(); } catch {}
      try { await entry.stderrReader?.cancel(); } catch {}
      try { await entry.proc.close(); } catch {}
    })
  );
}

function requireWarmVm() {
  if (!activeVm) {
    throw new RpcError("VM_NOT_BOOTED", "Unkernel VM is not booted; call boot first");
  }
  return activeVm;
}

// ============================================================================
// 5. RPC Methods
// ============================================================================
async function rpcCheckSupport() {
  if (cachedPositiveSupport) {
    return cachedPositiveSupport;
  }
  const support = await checkSupport();
  const isSecureContext = Boolean(window.isSecureContext);
  const crossOriginIsolated = Boolean(window.crossOriginIsolated);
  const sab = typeof SharedArrayBuffer === "function";
  const jspiOk = Boolean(support.ok && support.jspi);
  lastJspiOk = jspiOk;
  const result = {
    ok: Boolean(isSecureContext && crossOriginIsolated && jspiOk),
    jspiOk,
    isSecureContext,
    crossOriginIsolated,
    sab,
    wasm: Boolean(support.wasm),
    bigint: Boolean(support.bigint),
    memory64: Boolean(support.memory64),
    problems: Array.isArray(support.problems) ? support.problems : [],
    sdkVersion: SDK_VERSION,
  };
  if (result.ok) {
    cachedPositiveSupport = result;
  }
  return result;
}

async function rpcShutdown() {
  stopStatsEmitter();
  await closeAllPtys();
  await closeAllAcpSessions();
  const vm = activeVm;
  const wisp = activeWisp;
  activeVm = null;
  activeWisp = null;
  activeBlockDev = null;
  bootedImageName = null;
  bootedKernelUname = "";
  bootedBootMs = 0;

  if (vm) {
    try {
      await vm.stop({ code: 0, reason: "shutdown" });
    } catch {}
  }
  if (wisp) {
    try {
      wisp.close();
    } catch {}
  }
  setStatus(`Bridge connected (${SDK_VERSION}) • vm=cold`);
  return { vmState: "cold", ok: true };
}

const LLM_PROXY_HOSTNAME = "cobalt-llm.internal";
const IPV4_LITERAL_RE = /^\d{1,3}(\.\d{1,3}){3}$/;

/**
 * Wraps `wispBackend` so guest DNS A queries resolve to real host-validated IPv4
 * addresses via `GET /dns?host=<name>` instead of Unkernel's RFC 2544 `198.18.0.0/15`
 * placeholder range (which strict clients like `fx`'s `web_fetch` reject with
 * `NonPublicDnsAnswer`). Keeps `cobalt-llm.internal` and pure IPv6-only hosts on
 * Wisp's synthetic IP map so hostname-based Wisp routing still works.
 */
function createHostDnsWispBackend(wispUrl, opts = {}) {
  const base = wispBackend(wispUrl, opts);
  const inflight = new Map();

  const resolveViaHost = async (rawName) => {
    const name = String(rawName || "").trim().replace(/\.$/, "");
    if (!name) {
      throw Object.assign(new Error("empty hostname"), { code: "ENOTFOUND" });
    }
    if (IPV4_LITERAL_RE.test(name)) {
      return [name];
    }
    const lower = name.toLowerCase();
    if (lower === LLM_PROXY_HOSTNAME || lower.endsWith(`.${LLM_PROXY_HOSTNAME}`)) {
      return base.lookup(lower);
    }

    let res;
    try {
      res = await fetch(`${ORIGIN}/dns?host=${encodeURIComponent(name)}`, {
        method: "GET",
        headers: authHeaders(),
        cache: "no-store",
      });
    } catch {
      return base.lookup(name);
    }

    let body = null;
    try {
      body = await res.json();
    } catch {}

    if (res.ok && body && typeof body === "object") {
      if (Array.isArray(body.ips)) {
        const valid = body.ips.filter((ip) => typeof ip === "string" && IPV4_LITERAL_RE.test(ip));
        if (valid.length > 0) {
          return valid;
        }
      }
      if (body.synthetic === true) {
        return base.lookup(name);
      }
      throw Object.assign(new Error(`no A records for ${name}`), { code: "ENOTFOUND" });
    }

    if (res.status === 400 || res.status === 403 || res.status === 404) {
      const err = new Error(body?.error || `DNS lookup failed for ${name} (HTTP ${res.status})`);
      err.code = "ENOTFOUND";
      throw err;
    }

    return base.lookup(name);
  };

  return {
    connect: (addr, ev) => base.connect(addr, ev),
    ...(base.udp ? { udp: (addr, ev) => base.udp(addr, ev) } : {}),
    lookup(name) {
      const key = String(name || "").trim().toLowerCase();
      let pending = inflight.get(key);
      if (!pending) {
        pending = resolveViaHost(name).finally(() => {
          if (inflight.get(key) === pending) inflight.delete(key);
        });
        inflight.set(key, pending);
      }
      return pending;
    },
    close: () => base.close(),
  };
}

async function rpcBoot(p = {}) {
  const imageName = String(p.imageName || INITIAL_IMAGE || DEFAULT_IMAGE);
  const memoryMiB = Math.max(128, Math.floor(Number(p.memoryMiB ?? 512)));
  const cpus = Math.max(1, Math.floor(Number(p.cpus ?? 1)));
  const mountIO = p.mountIO !== false;
  const mountLibrary = p.mountLibrary !== false;
  const force = Boolean(p.force);

  if (bootInFlight) {
    return bootInFlight;
  }

  if (activeVm && !force && bootedImageName === imageName) {
    return {
      vmState: "warm",
      bootMs: bootedBootMs,
      kernel: bootedKernelUname,
      ramMb: activeVm.memoryMiB,
      jspiOk: lastJspiOk,
      crossOriginIsolated: Boolean(window.crossOriginIsolated),
    };
  }

  const doBoot = async () => {
    if (activeVm) {
      await rpcShutdown();
    }

    const support = await rpcCheckSupport();
    requestedMemoryMiB = memoryMiB;

    const blockDev = await RangeBlockDevice.open(imageName);
    const wispUrl = `${WS_ORIGIN}/wisp?t=${encodeURIComponent(TOKEN)}`;
    const wisp = createHostDnsWispBackend(wispUrl, { log: (m) => logLine(m) });

    const mounts = {};
    if (mountIO) {
      mounts["/mnt/io"] = createHttpNinePFs("/io/io", { readOnly: false });
    }
    if (mountLibrary) {
      mounts["/mnt/library"] = {
        fs: createHttpNinePFs("/io/library", { readOnly: true }),
        readOnly: true,
      };
    }

    // Build deterministic fallback ladder [memoryMiB, 384, 256] without duplicates
    const candidateMems = [];
    for (const m of [memoryMiB, 384, 256]) {
      if (m > 0 && !candidateMems.includes(m) && m <= memoryMiB) {
        candidateMems.push(m);
      }
    }
    if (candidateMems.length === 0) candidateMems.push(256);

    const t0 = performance.now();
    let vm = null;
    let lastBootErr = null;

    for (let i = 0; i < candidateMems.length; i++) {
      const targetMem = candidateMems[i];
      const fallbackTail = candidateMems.slice(i + 1);
      try {
        vm = await createKernel({
          distro: blockDev,
          net: wisp,
          mounts: Object.keys(mounts).length > 0 ? mounts : undefined,
          cpus,
          memoryMiB: targetMem,
          memoryFallbackMiB: fallbackTail,
          jit: true,
          log: (m) => logLine(m),
          onProgress: (prog) => {
            if (prog?.stage) {
              logLine(`[boot] stage=${prog.stage}`);
            }
          },
        });
        break;
      } catch (err) {
        lastBootErr = err;
        const msg = String(err?.message || err);
        const isMemoryError = err instanceof RangeError || /WebAssembly\.Memory|memory|allocate|OOM/i.test(msg);
        if (!isMemoryError || i === candidateMems.length - 1) {
          try { wisp.close(); } catch {}
          throw err;
        }
        logLine(`[boot] memory=${targetMem} MiB failed (${msg}); retrying with ${candidateMems[i + 1]} MiB`);
      }
    }

    if (!vm) {
      try { wisp.close(); } catch {}
      throw lastBootErr || new RpcError("BOOT_FAILED", "Failed to create Unkernel VM");
    }

    activeVm = vm;
    activeWisp = wisp;
    activeBlockDev = blockDev;
    bootedImageName = imageName;
    mountedIO = mountIO;

    vm.exited.then(async (exitRes) => {
      if (activeVm !== vm) return;
      stopStatsEmitter();
      await closeAllPtys();
      await closeAllAcpSessions();
      activeVm = null;
      activeBlockDev = null;
      bootedImageName = null;
      if (activeWisp === wisp) {
        try { wisp.close(); } catch {}
        activeWisp = null;
      }
      setStatus(`Bridge connected (${SDK_VERSION}) • vm=cold`);
      emitEvent("vmExit", {
        code: exitRes?.code ?? null,
        reason: exitRes?.reason ?? "exited",
      });
    }).catch(() => {});

    const unameRes = await vm.exec("uname", ["-a"], { user: "root" });
    const bootMs = Math.round((performance.now() - t0) * 10) / 10;
    const kernel = (unameRes.stdout || "").trim();

    bootedBootMs = bootMs;
    bootedKernelUname = kernel;

    startStatsEmitter();
    setStatus(`Bridge warm (${SDK_VERSION}) • ${vm.memoryMiB} MiB • ${bootMs} ms`);
    logLine(`[boot] warm in ${bootMs} ms • ${vm.memoryMiB} MiB • ${kernel}`);

    return {
      vmState: "warm",
      bootMs,
      kernel,
      ramMb: vm.memoryMiB,
      jspiOk: support.jspiOk,
      crossOriginIsolated: support.crossOriginIsolated,
    };
  };

  bootInFlight = doBoot().finally(() => {
    bootInFlight = null;
  });
  return bootInFlight;
}

async function rpcExec(p = {}) {
  const vm = requireWarmVm();
  const cmd = p.cmd;
  if (typeof cmd !== "string" || !cmd.length) {
    throw new RpcError("INVALID_PARAMS", "exec requires non-empty string 'cmd'");
  }
  const hasArgs = Array.isArray(p.args);
  const file = hasArgs ? cmd : "/bin/sh";
  const argv = hasArgs ? p.args.map(String) : ["-c", cmd];
  const cwd = typeof p.cwd === "string" && p.cwd.length ? p.cwd : (mountedIO ? "/mnt/io" : "/root");
  const env = p.env && typeof p.env === "object" ? p.env : undefined;
  const timeoutS = Number(p.timeoutS ?? 60);
  const timeoutMs = Number.isFinite(timeoutS) && timeoutS > 0 ? Math.round(timeoutS * 1000) : 0;
  const maxBytes = Math.max(0, Math.floor(Number(p.maxBytes ?? 65536)));

  const t0 = performance.now();
  const controller = new AbortController();
  let proc = null;
  let timedOut = false;
  let killTimer = null;
  let timeoutTimer = null;

  if (timeoutMs > 0) {
    timeoutTimer = setTimeout(() => {
      timedOut = true;
      controller.abort();
      if (proc) {
        try { proc.kill("TERM"); } catch {}
        killTimer = setTimeout(() => {
          try { proc?.kill("KILL"); } catch {}
          proc?.close().catch(() => {});
        }, 1500);
      }
    }, timeoutMs);
  }

  let truncated = false;
  const collectCapped = async (stream) => {
    const reader = stream.getReader();
    const chunks = [];
    let kept = 0;
    try {
      for (;;) {
        const { done, value } = await reader.read();
        if (done) break;
        if (!value || value.byteLength === 0) continue;
        if (kept < maxBytes) {
          const room = maxBytes - kept;
          if (value.byteLength <= room) {
            chunks.push(value);
            kept += value.byteLength;
          } else {
            chunks.push(value.subarray(0, room));
            kept += room;
            truncated = true;
          }
        } else {
          truncated = true;
        }
      }
    } catch {
      // Stream may error when process is killed on timeout
    } finally {
      reader.releaseLock();
    }
    const merged = new Uint8Array(kept);
    let offset = 0;
    for (const c of chunks) {
      merged.set(c, offset);
      offset += c.byteLength;
    }
    return new TextDecoder("utf-8", { fatal: false }).decode(merged);
  };

  try {
    proc = await vm.spawn(file, argv, {
      pty: false,
      cwd,
      user: "root",
      env,
      signal: controller.signal,
    });

    const closeStdin = async () => {
      const w = proc.stdin.getWriter();
      await w.close().catch(() => {});
    };

    const [stdout, stderr] = await Promise.all([
      collectCapped(proc.stdout),
      collectCapped(proc.stderr),
      closeStdin(),
    ]);

    const end = await proc.ended.catch(() => ({ type: "closed" }));
    const ms = Math.round((performance.now() - t0) * 10) / 10;

    let code;
    if (end.type === "exit") {
      code = end.code;
    } else if (end.type === "signal") {
      code = 128 + end.signal;
    } else if (timedOut) {
      code = 124;
    } else {
      code = -1;
    }

    return {
      code,
      stdout,
      stderr,
      timedOut,
      ms,
      truncated,
    };
  } catch (err) {
    if (timedOut) {
      return {
        code: 124,
        stdout: "",
        stderr: "",
        timedOut: true,
        ms: Math.round((performance.now() - t0) * 10) / 10,
        truncated,
      };
    }
    throw err;
  } finally {
    if (timeoutTimer !== null) clearTimeout(timeoutTimer);
    if (killTimer !== null) clearTimeout(killTimer);
  }
}

async function rpcPtyOpen(p = {}) {
  const vm = requireWarmVm();
  const sessionId = String(p.sessionId || "").trim();
  if (!sessionId) {
    throw new RpcError("INVALID_PARAMS", "ptyOpen requires non-empty 'sessionId'");
  }
  if (ptys.has(sessionId)) {
    await rpcPtyClose({ sessionId });
  }

  const requestedShell = typeof p.shell === "string" && p.shell.length ? p.shell : "/bin/bash";
  const cwd = typeof p.cwd === "string" && p.cwd.length ? p.cwd : (mountedIO ? "/mnt/io" : "/root");
  const cols = Math.max(2, Math.min(500, Math.floor(Number(p.cols ?? 100))));
  const rows = Math.max(1, Math.min(200, Math.floor(Number(p.rows ?? 30))));
  const extraEnv = p.env && typeof p.env === "object" ? p.env : {};

  const spawnOpts = {
    pty: true,
    cols,
    rows,
    term: "xterm-256color",
    cwd,
    user: "root",
    env: {
      TERM: "xterm-256color",
      COLORTERM: "truecolor",
      HOME: "/root",
      PATH: "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin",
      ...extraEnv,
    },
  };

  let shellUsed = requestedShell;
  let pty;
  try {
    pty = await vm.spawn(shellUsed, ["-l"], spawnOpts);
  } catch (err) {
    if (
      shellUsed === "/bin/bash" &&
      err?.code === "EREMOTE" &&
      err?.stage === "exec" &&
      err?.guestCode === "ENOENT"
    ) {
      shellUsed = "/bin/sh";
      pty = await vm.spawn(shellUsed, ["-l"], spawnOpts);
    } else {
      throw err;
    }
  }

  const reader = pty.output.getReader();
  const entry = {
    pty,
    reader,
    shell: shellUsed,
    cols: pty.cols,
    rows: pty.rows,
    closed: false,
  };
  ptys.set(sessionId, entry);

  // Continuously drain pty.output so vsock credits keep flowing
  (async () => {
    try {
      for (;;) {
        const { done, value } = await reader.read();
        if (done) break;
        if (value && value.byteLength > 0 && !entry.closed) {
          emitEvent("ptyData", {
            sessionId,
            dataBase64: bytesToBase64(value),
          });
        }
      }
    } catch (err) {
      if (!entry.closed) {
        logLine(`[pty:${sessionId}] output stream error: ${err?.message || err}`);
      }
    } finally {
      reader.releaseLock();
      const end = await pty.ended.catch(() => ({ type: "closed" }));
      if (ptys.get(sessionId) === entry) {
        ptys.delete(sessionId);
      }
      if (!entry.closed) {
        const exitCode = end.type === "exit"
          ? end.code
          : end.type === "signal"
            ? 128 + end.signal
            : 0;
        emitEvent("ptyExit", { sessionId, exitCode });
      }
    }
  })();

  return {
    sessionId,
    pid: pty.pid,
    pts: pty.pts,
    cols: pty.cols,
    rows: pty.rows,
    shell: shellUsed,
  };
}

async function rpcPtyWrite(p = {}) {
  const sessionId = String(p.sessionId || "").trim();
  const entry = ptys.get(sessionId);
  if (!entry || entry.closed) {
    throw new RpcError("ENOENT", `Unknown PTY session: ${sessionId}`);
  }

  let bytesWritten = 0;

  if (typeof p.signal === "string" && p.signal.length > 0) {
    const sig = p.signal.toUpperCase();
    if (sig === "SIGINT" || sig === "INT" || sig === "CTRL+C") {
      const ctrlC = new Uint8Array([0x03]);
      await entry.pty.write(ctrlC);
      bytesWritten += 1;
    } else if (sig === "EOF" || sig === "EOT" || sig === "CTRL+D") {
      const ctrlD = new Uint8Array([0x04]);
      await entry.pty.write(ctrlD);
      bytesWritten += 1;
    } else if (sig === "SIGTSTP" || sig === "TSTP" || sig === "CTRL+Z") {
      const ctrlZ = new Uint8Array([0x1a]);
      await entry.pty.write(ctrlZ);
      bytesWritten += 1;
    } else if (sig === "SIGQUIT" || sig === "QUIT") {
      const ctrlBackslash = new Uint8Array([0x1c]);
      await entry.pty.write(ctrlBackslash);
      bytesWritten += 1;
    } else {
      entry.pty.kill(sig);
    }
  }

  if (typeof p.dataBase64 === "string" && p.dataBase64.length > 0) {
    const bytes = base64ToBytes(p.dataBase64);
    if (bytes.byteLength > 0) {
      await entry.pty.write(bytes);
      bytesWritten += bytes.byteLength;
    }
  } else if (typeof p.data === "string" && p.data.length > 0) {
    const encoded = new TextEncoder().encode(p.data);
    await entry.pty.write(encoded);
    bytesWritten += encoded.byteLength;
  }

  return { ok: true, bytesWritten };
}

async function rpcPtyResize(p = {}) {
  const sessionId = String(p.sessionId || "").trim();
  const entry = ptys.get(sessionId);
  if (!entry || entry.closed) {
    throw new RpcError("ENOENT", `Unknown PTY session: ${sessionId}`);
  }
  const cols = Math.max(2, Math.min(500, Math.floor(Number(p.cols ?? 80))));
  const rows = Math.max(1, Math.min(200, Math.floor(Number(p.rows ?? 24))));
  entry.pty.resize(cols, rows);
  entry.cols = cols;
  entry.rows = rows;
  return { sessionId, cols, rows };
}

async function rpcPtyClose(p = {}) {
  const sessionId = String(p.sessionId || "").trim();
  const entry = ptys.get(sessionId);
  if (!entry) {
    return { sessionId, closed: true };
  }
  entry.closed = true;
  ptys.delete(sessionId);
  try { entry.pty.kill("HUP"); } catch {}
  try { await entry.reader?.cancel(); } catch {}
  try { await entry.pty.close(); } catch {}
  return { sessionId, closed: true };
}

async function rpcAcpOpen(p = {}) {
  const vm = requireWarmVm();
  const sessionId = String(p.sessionId || "").trim();
  if (!sessionId) {
    throw new RpcError("INVALID_PARAMS", "acpOpen requires non-empty 'sessionId'");
  }
  if (acpSessions.has(sessionId)) {
    await rpcAcpClose({ sessionId });
  }

  const cmd = typeof p.cmd === "string" && p.cmd.length ? p.cmd : "/usr/local/bin/fx";
  const args = Array.isArray(p.args) ? p.args.map(String) : ["acp"];
  const cwd = typeof p.cwd === "string" && p.cwd.length ? p.cwd : (mountedIO ? "/mnt/io" : "/root");
  const extraEnv = p.env && typeof p.env === "object" ? p.env : {};

  const proc = await vm.spawn(cmd, args, {
    pty: false,
    cwd,
    user: "root",
    env: {
      HOME: "/root",
      PATH: "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin",
      ...extraEnv,
    },
  });

  const writer = proc.stdin.getWriter();
  const stdoutReader = proc.stdout.getReader();
  const stderrReader = proc.stderr.getReader();
  const entry = {
    proc,
    writer,
    stdoutReader,
    stderrReader,
    writeChain: Promise.resolve(),
    closed: false,
  };
  acpSessions.set(sessionId, entry);

  const pumpLines = async (reader, eventName) => {
    const decoder = new TextDecoder("utf-8", { fatal: false });
    let carry = "";
    try {
      for (;;) {
        const { done, value } = await reader.read();
        if (done) break;
        if (!value || value.byteLength === 0) continue;
        carry += decoder.decode(value, { stream: true });
        let nlIdx;
        while ((nlIdx = carry.indexOf("\n")) !== -1) {
          let line = carry.slice(0, nlIdx);
          carry = carry.slice(nlIdx + 1);
          if (line.endsWith("\r")) line = line.slice(0, -1);
          if (line.length > 0 && !entry.closed) {
            emitEvent(eventName, { sessionId, line });
          }
        }
      }
      carry += decoder.decode();
      if (carry.endsWith("\r")) carry = carry.slice(0, -1);
      if (carry.length > 0 && !entry.closed) {
        emitEvent(eventName, { sessionId, line: carry });
      }
    } catch (err) {
      if (!entry.closed) {
        logLine(`[acp:${sessionId}] ${eventName} stream error: ${err?.message || err}`);
      }
    } finally {
      try { reader.releaseLock(); } catch {}
    }
  };

  (async () => {
    try {
      await Promise.all([
        pumpLines(stdoutReader, "acpMessage"),
        pumpLines(stderrReader, "acpStderr"),
      ]);
    } finally {
      const end = await proc.ended.catch(() => ({ type: "closed" }));
      try { writer.releaseLock(); } catch {}
      if (acpSessions.get(sessionId) === entry) {
        acpSessions.delete(sessionId);
      }
      entry.closed = true;
      const exitCode = end.type === "exit"
        ? end.code
        : end.type === "signal"
          ? 128 + end.signal
          : 0;
      emitEvent("acpExit", { sessionId, exitCode });
    }
  })();

  return {
    sessionId,
    pid: proc.pid,
  };
}

async function rpcAcpSend(p = {}) {
  const sessionId = String(p.sessionId || "").trim();
  const entry = acpSessions.get(sessionId);
  if (!entry || entry.closed) {
    throw new RpcError("ENOENT", `Unknown ACP session: ${sessionId}`);
  }
  if (typeof p.line !== "string") {
    throw new RpcError("INVALID_PARAMS", "acpSend requires string 'line'");
  }

  const text = p.line.endsWith("\n") ? p.line : `${p.line}\n`;
  const payload = new TextEncoder().encode(text);
  const writeOp = entry.writeChain.then(async () => {
    if (entry.closed) {
      throw new RpcError("EPIPE", `ACP session closed: ${sessionId}`);
    }
    await entry.writer.ready;
    await entry.writer.write(payload);
  });
  entry.writeChain = writeOp.catch(() => {});
  await writeOp;

  return { ok: true, bytesWritten: payload.byteLength };
}

async function rpcAcpClose(p = {}) {
  const sessionId = String(p.sessionId || "").trim();
  const entry = acpSessions.get(sessionId);
  if (!entry) {
    return { sessionId, closed: true };
  }
  entry.closed = true;
  acpSessions.delete(sessionId);
  try { await entry.writer?.close(); } catch {}
  try { entry.writer?.releaseLock(); } catch {}
  try { entry.proc.kill("TERM"); } catch {}
  try { await entry.stdoutReader?.cancel(); } catch {}
  try { await entry.stderrReader?.cancel(); } catch {}
  try { await entry.proc.close(); } catch {}
  return { sessionId, closed: true };
}

async function rpcGuestFetch(p = {}) {
  const vm = requireWarmVm();
  let url = typeof p.url === "string" ? p.url.trim() : "";
  if (!url && p.port !== undefined && p.port !== null) {
    const port = Math.floor(Number(p.port));
    if (!Number.isFinite(port) || port <= 0 || port > 65535) {
      throw new RpcError("INVALID_PARAMS", `guestFetch invalid 'port': ${p.port}`);
    }
    const rawPath = typeof p.path === "string" && p.path.length > 0 ? p.path : "/";
    const normalizedPath = rawPath.startsWith("/") ? rawPath : `/${rawPath}`;
    url = ["http", "://", "127.0.0.1:", String(port), normalizedPath].join("");
  }
  if (!url) {
    throw new RpcError("INVALID_PARAMS", "guestFetch requires 'url' or 'port' + 'path'");
  }
  const method = String(p.method || "GET").toUpperCase();
  const headers = p.headers && typeof p.headers === "object" ? p.headers : {};
  const timeoutMs = Math.max(1000, Math.floor(Number(p.timeoutMs ?? 60000)));

  const t0 = performance.now();
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), timeoutMs);

  let body;
  if (typeof p.bodyBase64 === "string" && p.bodyBase64.length > 0 && method !== "GET" && method !== "HEAD") {
    body = base64ToBytes(p.bodyBase64);
  }

  try {
    const res = await vm.fetch(url, {
      method,
      headers,
      body,
      signal: controller.signal,
    });
    const respBytes = new Uint8Array(await res.arrayBuffer());
    const respHeaders = {};
    res.headers.forEach((value, key) => {
      if (key in respHeaders) {
        respHeaders[key] = `${respHeaders[key]}, ${value}`;
      } else {
        respHeaders[key] = value;
      }
    });
    return {
      status: res.status,
      statusText: res.statusText,
      headers: respHeaders,
      bodyBase64: bytesToBase64(respBytes),
      elapsedMs: Math.max(0, Math.round(performance.now() - t0)),
    };
  } finally {
    clearTimeout(timer);
  }
}

async function rpcStats() {
  return buildNormalizedStats();
}

async function rpcSmokeTest(p = {}) {
  const iterations = Math.max(1, Math.floor(Number(p.iterations ?? 5)));
  const imageName = String(p.imageName || bootedImageName || INITIAL_IMAGE || DEFAULT_IMAGE);
  const memoryMiB = Math.max(128, Math.floor(Number(p.memoryMiB ?? 512)));
  const keepWarm = p.shutdownAfter !== true;

  const progress = (checkId, status, headline, detail, extra = {}) => {
    emitEvent("smokeProgress", { checkId, status, headline, detail, ...extra });
  };

  const report = {
    ok: false,
    timestamp: new Date().toISOString(),
    userAgent: navigator.userAgent,
    sdkVersion: SDK_VERSION,
    context: null,
    boot: null,
    jit: null,
    wisp: null,
    nineP: null,
    gc: null,
    error: null,
  };

  try {
    // Check 1: Context & JSPI
    progress("context", "running", "Checking context & JSPI…", "checkSupport()");
    const ctx = await rpcCheckSupport();
    report.context = ctx;
    progress(
      "context",
      ctx.ok ? "pass" : "fail",
      ctx.ok ? "Secure + Isolated + JSPI OK" : "Context/JSPI check failed",
      `secure=${ctx.isSecureContext} isolated=${ctx.crossOriginIsolated} jspi=${ctx.jspiOk} sab=${ctx.sab}`
    );
    if (!ctx.ok) {
      throw new RpcError("UNSUPPORTED_ENV", `Environment unsupported: ${JSON.stringify(ctx)}`);
    }

    // Check 2: Boot (reuse warm VM if same image, else boot cleanly)
    progress("boot", "running", "Booting Linux…", `image=${imageName} mem=${memoryMiB} MiB`);
    const bootRes = await rpcBoot({
      imageName,
      memoryMiB,
      cpus: 1,
      mountIO: true,
      mountLibrary: Boolean(p.mountLibrary ?? false),
      force: Boolean(p.reboot),
    });
    const vm = requireWarmVm();
    const bootOk = bootRes.vmState === "warm" && bootRes.kernel.includes("Linux");
    report.boot = {
      ok: bootOk,
      bootMs: bootRes.bootMs,
      memoryMiB: bootRes.ramMb,
      uname: bootRes.kernel,
      imageName,
      blockRequests: activeBlockDev?.stats?.requests ?? 0,
      blockBytesFetched: activeBlockDev?.stats?.bytesFetched ?? 0,
      blockCacheMaxBytes: activeBlockDev?.stats?.maxCacheBytes ?? RangeBlockDevice.MAX_CACHE_BYTES,
    };
    progress(
      "boot",
      bootOk ? "pass" : "fail",
      `${bootRes.bootMs} ms • ${bootRes.ramMb} MiB`,
      bootRes.kernel
    );

    // Check 3: 400M-insn aarch64 ELF MIPS microbenchmark + gzip
    progress("jit", "running", "Benchmarking ARM64 JIT…", "400M-insn aarch64 ELF + gzip");
    const elfBytes = buildAarch64MipsElf();
    const putElfRes = await fetch(
      `${ORIGIN}/io/io/file?path=${encodeURIComponent("/mipsbench")}&offset=0&truncate=1`,
      {
        method: "PUT",
        headers: authHeaders({ "Content-Type": "application/octet-stream" }),
        body: elfBytes,
        cache: "no-store",
      }
    );
    if (!putElfRes.ok) {
      throw new Error(`Failed to stage /mnt/io/mipsbench: HTTP ${putElfRes.status}`);
    }
    const stageRes = await vm.exec("sh", ["-c", "cp /mnt/io/mipsbench /tmp/mipsbench && chmod 755 /tmp/mipsbench"], { user: "root" });
    if (stageRes.exitCode !== 0) {
      throw new Error(`Failed to stage /tmp/mipsbench: ${stageRes.stderr}`);
    }

    const tElf0 = performance.now();
    const elfRun = await vm.exec("/tmp/mipsbench", [], { user: "root" });
    const elfWallMs = performance.now() - tElf0;
    if (elfRun.exitCode !== 0) {
      throw new Error(`mipsbench exited ${elfRun.exitCode}: ${elfRun.stderr}`);
    }
    const mips = 400.0 / (Math.max(1, elfWallMs) / 1000.0);

    const tGzip0 = performance.now();
    await vm.exec("sh", ["-c", "seq 100000 | gzip -c | gunzip -c | wc -c"], { user: "root" });
    const gzipMs = performance.now() - tGzip0;

    const jitAfterBench = vm.stats().jit;
    const jitOk = Boolean(jitAfterBench.enabled && jitAfterBench.requested && jitAfterBench.compiled > 0 && mips > 500);
    report.jit = {
      ok: jitOk,
      mips: Math.round(mips * 10) / 10,
      elfMs: Math.round(elfWallMs * 10) / 10,
      gzipMs: Math.round(gzipMs * 10) / 10,
      jitCompiled: jitAfterBench.compiled,
      jitEnabled: jitAfterBench.enabled,
      jitRequested: jitAfterBench.requested,
    };
    progress("jit", jitOk ? "pass" : "fail", `${report.jit.mips} MIPS`, `compiled=${jitAfterBench.compiled}`);

    // Check 4: Wisp TLS + private IP block (constructed from host tuples; guest-only probe)
    progress("wisp", "running", "Testing Wisp TLS…", "Guest HTTPS + link-local block");
    const tlsSpecs = Array.isArray(p.tlsTargets) && p.tlsTargets.length > 0
      ? p.tlsTargets
      : [
          { scheme: "https", host: "cloudflare.com", path: "/cdn-cgi/trace" },
          { scheme: "https", host: "example.com", path: "/" },
        ];
    let httpsOk = false;
    let usedTarget = "";
    let latencyMs = 0;
    let snippet = "";

    for (const spec of tlsSpecs) {
      const target = typeof spec === "string"
        ? spec
        : `${spec.scheme}://${spec.host}${spec.path}`;
      usedTarget = target;
      const tNet0 = performance.now();
      const res = await vm.exec("sh", [
        "-c",
        `if command -v curl >/dev/null 2>&1; then curl -fsSL --max-time 15 "$1"; else wget -qO- -T 15 "$1"; fi`,
        "sh",
        target,
      ], { user: "root" });
      latencyMs = performance.now() - tNet0;
      const out = (res.stdout || "").trim();
      if (res.exitCode === 0 && out.length > 0) {
        httpsOk = true;
        snippet = out.split("\n").slice(0, 4).join(" | ").slice(0, 180);
        break;
      }
    }

    const linkLocalTarget = ["http", "://", "169.254.169.254", "/latest/meta-data/"].join("");
    const tBlk0 = performance.now();
    const blockRes = await vm.exec("sh", [
      "-c",
      `if command -v curl >/dev/null 2>&1; then curl -fsSL --max-time 5 "$1" 2>&1; else wget -qO- -T 5 "$1" 2>&1; fi; echo EXIT=$?`,
      "sh",
      linkLocalTarget,
    ], { user: "root" });
    const blkMs = Math.round(performance.now() - tBlk0);
    const blkOut = (blockRes.stdout || "").trim();
    const privateBlockOk = !blkOut.includes("EXIT=0");

    const wispOk = httpsOk && privateBlockOk;
    report.wisp = {
      ok: wispOk,
      httpsOk,
      url: usedTarget,
      latencyMs: Math.round(latencyMs * 10) / 10,
      responseSnippet: snippet,
      privateBlockOk,
      privateBlockMs: blkMs,
    };
    progress("wisp", wispOk ? "pass" : "fail", httpsOk ? `TLS OK (${report.wisp.latencyMs} ms)` : "TLS failed", `privateBlocked=${privateBlockOk}`);

    // Check 5: 9P /mnt/io 4 MiB Write + Read + SHA-256 Roundtrip
    progress("ninep", "running", "Testing 9P /mnt/io…", "4 MiB SHA-256 roundtrip");
    const testFileGuest = "/mnt/io/gate0-test.bin";
    const testFileVirtual = "/gate0-test.bin";
    const expectedBytes = 4 * 1024 * 1024;

    const tIo0 = performance.now();
    const writeRes = await vm.exec("sh", [
      "-c",
      `dd if=/dev/urandom of=${testFileGuest} bs=131072 count=32 2>&1 && sha256sum ${testFileGuest}`,
    ], { user: "root" });
    const writeMs = performance.now() - tIo0;
    const shaLine = (writeRes.stdout || "").trim().split("\n").pop() || "";
    const guestSha256 = (shaLine.trim().split(/\s+/)[0] || "").toLowerCase();

    const readBackRes = await vm.exec("sh", ["-c", `sha256sum ${testFileGuest}`], { user: "root" });
    const readBackSha = ((readBackRes.stdout || "").trim().split(/\s+/)[0] || "").toLowerCase();

    const hostHash = await ioJson("/io/io", "/sha256", { path: testFileVirtual });
    const hostSha256 = (hostHash.sha256 || "").toLowerCase();

    await vm.exec("rm", ["-f", testFileGuest, "/mnt/io/mipsbench", "/tmp/mipsbench"], { user: "root" }).catch(() => {});

    const throughputMBps = (expectedBytes / (1024 * 1024)) / (Math.max(1, writeMs) / 1000.0);
    const readBackMatch = guestSha256.length === 64 && guestSha256 === readBackSha;
    const ninePOk =
      writeRes.exitCode === 0 &&
      hostHash.size === expectedBytes &&
      guestSha256.length === 64 &&
      guestSha256 === hostSha256 &&
      readBackMatch;

    report.nineP = {
      ok: ninePOk,
      bytesWritten: hostHash.size || 0,
      writeMs: Math.round(writeMs * 10) / 10,
      throughputMBps: Math.round(throughputMBps * 100) / 100,
      guestSha256,
      hostSha256,
      readBackMatch,
    };
    progress("ninep", ninePOk ? "pass" : "fail", `${report.nineP.throughputMBps} MB/s`, `SHA-256 ${ninePOk ? "MATCH" : "MISMATCH"}`);

    // Check 6: Repeated Workload Loop & JIT GC Pressure
    progress("gc", "running", `Running ${iterations}x JIT GC loop…`, "Checking jit.retained < 1000");
    const probeTools = await vm.exec("sh", [
      "-c",
      'for b in busybox awk gzip sort sed tar node yt-dlp ffmpeg; do p="$(command -v "$b" 2>/dev/null || true)"; case "$p" in ""|/usr/lib/kw/bin/*) ;; *) echo "$b" ;; esac; done',
    ], { user: "root" });
    const tools = (probeTools.stdout || "").trim().split(/\s+/).filter(Boolean);
    const hasNode = tools.includes("node");
    const hasYtDlp = tools.includes("yt-dlp");

    const perIterationRetained = [];
    for (let i = 1; i <= iterations; i++) {
      let cmd =
        "seq 50000 | sort -r | head -n 4000 | sed 's/0/a/g;s/1/b/g' | gzip -c | gunzip -c | sha256sum >/dev/null && " +
        "awk 'BEGIN{s=0;for(i=0;i<300000;i++)s=(s*31+i)%1000000007;print s}' >/dev/null && " +
        "tar -cf /tmp/jit_iter.tar /etc/passwd /etc/group 2>/dev/null && gzip -c /tmp/jit_iter.tar | gunzip -c | wc -c >/dev/null && rm -f /tmp/jit_iter.tar";
      if (hasNode) cmd += " && node -e 'console.log(process.version)' >/dev/null";
      if (hasYtDlp) cmd += " && yt-dlp --version >/dev/null";
      await vm.exec("sh", ["-c", cmd], { user: "root" });
      const jitSnap = vm.stats().jit;
      perIterationRetained.push(jitSnap.retained);
      progress("gc", "running", `Iter ${i}/${iterations} • retained=${jitSnap.retained}`, `compiled=${jitSnap.compiled} nudges=${jitSnap.gcNudges}`);
    }

    const finalJit = vm.stats().jit;
    const gcOk = finalJit.compiled > 0 && finalJit.retained < 1000 && finalJit.refused === 0;
    report.gc = {
      ok: gcOk,
      iterations,
      workloadTools: tools,
      jit: finalJit,
      perIterationRetained,
    };
    progress("gc", gcOk ? "pass" : "fail", `${iterations}x • retained=${finalJit.retained}`, `refused=${finalJit.refused}`);

    report.ok = Boolean(
      report.context?.ok &&
      report.boot?.ok &&
      report.jit?.ok &&
      report.wisp?.ok &&
      report.nineP?.ok &&
      report.gc?.ok
    );
  } catch (err) {
    report.ok = false;
    report.error = err?.message ? `${err.name || "Error"}: ${err.message}` : String(err);
  } finally {
    if (!keepWarm) {
      await rpcShutdown();
    }
  }

  return report;
}

// ============================================================================
// 6. JSON-RPC Method Dispatcher
// ============================================================================
const RPC_HANDLERS = {
  checkSupport: rpcCheckSupport,
  boot: rpcBoot,
  exec: rpcExec,
  ptyOpen: rpcPtyOpen,
  ptyWrite: rpcPtyWrite,
  ptyResize: rpcPtyResize,
  ptyClose: rpcPtyClose,
  acpOpen: rpcAcpOpen,
  acpSend: rpcAcpSend,
  acpClose: rpcAcpClose,
  guestFetch: rpcGuestFetch,
  stats: rpcStats,
  smokeTest: rpcSmokeTest,
  shutdown: rpcShutdown,
};

async function dispatchRpc(method, rpcParams) {
  const fn = RPC_HANDLERS[method];
  if (!fn) {
    throw new RpcError("UNKNOWN_METHOD", `Unknown RPC method: ${method}`);
  }
  return fn(rpcParams ?? {});
}

// Expose read/debug handle for Swift WKWebView or Web Inspector
window.UnkernelBridge = {
  sdkVersion: SDK_VERSION,
  call: dispatchRpc,
  getState: () => ({
    sdkVersion: SDK_VERSION,
    vmState: activeVm ? "warm" : "cold",
    imageName: bootedImageName,
    ptys: Array.from(ptys.keys()),
    acpSessions: Array.from(acpSessions.keys()),
    ctrlConnected: Boolean(ctrlSocket && ctrlSocket.readyState === WebSocket.OPEN),
  }),
};

window.addEventListener("pagehide", () => {
  ctrlDisposed = true;
  if (ctrlReconnectTimer) clearTimeout(ctrlReconnectTimer);
  stopStatsEmitter();
});

connectCtrlSocket();
setStatus(`Bridge ready (${SDK_VERSION}) • secure=${window.isSecureContext} • isolated=${window.crossOriginIsolated}`);
logLine(`Bridge initialized: origin=${ORIGIN} token=${TOKEN ? "present" : "missing"}`);
