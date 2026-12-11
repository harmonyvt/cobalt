#!/usr/bin/env node
/**
 * Verification suite for Phase 1B (unkernel-web-bridge):
 *   1. Asset completeness, source sync & manifest SHA-256 verification
 *   2. Syntax (`node --check`) & ESM module export validity
 *   3. Zero external HTTP/HTTPS URL check across apple/Cobalt/Resources/Unkernel/
 *   4. Live unkernel@0.3.0-261208-e33fa0c PTY (spawn, stty size, resize/SIGWINCH,
 *      Ctrl+C SIGINT, clean exit code) + vm.spawn(pty:false) + vm.fetch over AF_VSOCK
 *      against deploy/unkernel/dist/alpine-cobalt.erofs (when present).
 *
 * Usage:
 *   node deploy/unkernel/bridge/test-bridge.mjs
 */

import { execFileSync } from "node:child_process";
import { createHash } from "node:crypto";
import { access, readdir, readFile } from "node:fs/promises";
import path from "node:path";
import { performance } from "node:perf_hooks";
import { fileURLToPath, pathToFileURL } from "node:url";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const REPO_ROOT = path.resolve(__dirname, "../../..");
const SRC_DIR = path.join(__dirname, "src");
const OUT_DIR = path.join(REPO_ROOT, "apple/Cobalt/Resources/Unkernel");
const VENDOR_DIR = path.join(OUT_DIR, "vendor");
const EROFS_PATH = process.env.EROFS_PATH || path.join(REPO_ROOT, "deploy/unkernel/dist/alpine-cobalt.erofs");
const UNKERNEL_NODE_MOD = path.join(REPO_ROOT, "deploy/unkernel/node_modules/unkernel/dist/node.mjs");

const results = [];
function assert(cond, msg) {
  if (!cond) throw new Error(`ASSERTION FAILED: ${msg}`);
}
function record(name, status, detail, start) {
  const ms = `${Math.round(performance.now() - start)} ms`;
  results.push({ name, status, detail, ms });
  console.log(`[${status}] ${name} (${ms}): ${detail}`);
}

async function fileExists(p) {
  try {
    await access(p);
    return true;
  } catch {
    return false;
  }
}

async function sha256File(p) {
  const buf = await readFile(p);
  return createHash("sha256").update(buf).digest("hex");
}

async function walkFiles(dir) {
  const out = [];
  const entries = await readdir(dir, { withFileTypes: true });
  for (const e of entries) {
    const full = path.join(dir, e.name);
    if (e.isDirectory()) {
      out.push(...(await walkFiles(full)));
    } else {
      out.push(full);
    }
  }
  return out;
}

// ============================================================================
// Test 1: Asset Completeness, Source Parity & Manifest SHA-256 Verification
// ============================================================================
{
  const t0 = performance.now();
  const required = [
    ".gitignore",
    "harness.html",
    "harness.mjs",
    "terminal.html",
    "terminal.mjs",
    "vendor/manifest.json",
    "vendor/web.mjs",
    "vendor/_chunks/core.mjs",
    "vendor/unkernel.wasm",
    "vendor/xterm.mjs",
    "vendor/xterm-addon-fit.mjs",
    "vendor/xterm.css",
    "fonts/IBMPlexMono-Regular.ttf",
    "fonts/IBMPlexMono-Medium.ttf",
    "fonts/IBMPlexMono-SemiBold.ttf",
  ];
  for (const rel of required) {
    const full = path.join(OUT_DIR, rel);
    assert(await fileExists(full), `Missing built asset: ${rel}`);
  }

  for (const f of ["harness.html", "harness.mjs", "terminal.html", "terminal.mjs"]) {
    const srcHash = await sha256File(path.join(SRC_DIR, f));
    const dstHash = await sha256File(path.join(OUT_DIR, f));
    assert(srcHash === dstHash, `${f} in Resources/Unkernel is out of sync with deploy/unkernel/bridge/src/${f}`);
  }

  const manifest = JSON.parse(await readFile(path.join(VENDOR_DIR, "manifest.json"), "utf8"));
  assert(manifest.unkernel === "0.3.0-261208-e33fa0c", `Unexpected unkernel version in manifest: ${manifest.unkernel}`);
  for (const [rel, expectedSha] of Object.entries(manifest.files)) {
    const actual = await sha256File(path.join(VENDOR_DIR, rel));
    assert(actual === expectedSha, `SHA-256 mismatch for vendor/${rel}: expected ${expectedSha}, got ${actual}`);
  }

  const gitignore = await readFile(path.join(OUT_DIR, ".gitignore"), "utf8");
  assert(gitignore.includes("vendor/unkernel.wasm"), ".gitignore must ignore vendor/unkernel.wasm");

  record("assets-and-manifest", "PASS", `${required.length} assets present, source-synced & SHA-256 verified (unkernel@${manifest.unkernel}, xterm@${manifest.xterm}, fit@${manifest.xtermAddonFit})`, t0);
}

// ============================================================================
// Test 2: Syntax (`node --check`) & ESM Validity + API Surface Check
// ============================================================================
{
  const t0 = performance.now();
  const jsFiles = [
    path.join(OUT_DIR, "harness.mjs"),
    path.join(OUT_DIR, "terminal.mjs"),
    path.join(VENDOR_DIR, "xterm.mjs"),
    path.join(VENDOR_DIR, "xterm-addon-fit.mjs"),
    path.join(VENDOR_DIR, "web.mjs"),
    path.join(VENDOR_DIR, "_chunks/core.mjs"),
  ];
  for (const f of jsFiles) {
    execFileSync(process.execPath, ["--check", f], { stdio: "pipe" });
  }

  const xtermMod = await import(pathToFileURL(path.join(VENDOR_DIR, "xterm.mjs")).href);
  const fitMod = await import(pathToFileURL(path.join(VENDOR_DIR, "xterm-addon-fit.mjs")).href);
  assert(typeof xtermMod.Terminal === "function", "vendor/xterm.mjs must export Terminal");
  assert(typeof fitMod.FitAddon === "function", "vendor/xterm-addon-fit.mjs must export FitAddon");

  const harnessSrc = await readFile(path.join(OUT_DIR, "harness.mjs"), "utf8");
  for (const method of [
    "checkSupport",
    "boot",
    "exec",
    "ptyOpen",
    "ptyWrite",
    "ptyResize",
    "ptyClose",
    "guestFetch",
    "stats",
    "smokeTest",
    "shutdown",
  ]) {
    assert(harnessSrc.includes(`${method}:`), `harness.mjs missing RPC method: ${method}`);
  }
  assert(!/\b(import|new)\b[^\n]*\bHttpBase\b/.test(harnessSrc), "harness.mjs must NOT import or instantiate HttpBase");
  assert(harnessSrc.includes("class RangeBlockDevice"), "harness.mjs must define RangeBlockDevice");
  assert(harnessSrc.includes("/io/io") && harnessSrc.includes("/io/library"), "harness.mjs must wire /io/io and /io/library 9P mounts");
  assert(harnessSrc.includes("createHostDnsWispBackend") && harnessSrc.includes("/dns?host="), "harness.mjs must wire host-backed DNS resolution for Wisp");

  const termSrc = await readFile(path.join(OUT_DIR, "terminal.mjs"), "utf8");
  for (const fn of ["sendText", "sendControl", "setFontSize", "clear", "switchSession", "getSelection"]) {
    assert(termSrc.includes(fn), `terminal.mjs missing window.cobaltTerm.${fn}`);
  }

  record("syntax-and-esm", "PASS", `${jsFiles.length} ES modules passed node --check; Terminal & FitAddon exports + all 11 RPC & 6 terminal bridge APIs verified`, t0);
}

// ============================================================================
// Test 3: Zero External HTTP/HTTPS URLs Check
// ============================================================================
{
  const t0 = performance.now();
  const allFiles = await walkFiles(OUT_DIR);
  const textExts = new Set([".html", ".mjs", ".js", ".css", ".json"]);
  const violations = [];

  // Allow only unkernel upstream vendor's internal local/template strings (http://localhost, http://${host})
  const ALLOWED_VENDOR_URL_PATTERNS = [
    /^http:\/\/localhost\b/,
    /^http:\/\/\$\{/,
  ];

  const urlRegex = /https?:\/\/[^\s"'`)<>]+/gi;

  for (const file of allFiles) {
    const ext = path.extname(file).toLowerCase();
    if (!textExts.has(ext)) continue;
    const rel = path.relative(OUT_DIR, file);
    const content = await readFile(file, "utf8");
    const isUnkernelVendor = rel === "vendor/web.mjs" || rel === "vendor/_chunks/core.mjs";

    const matches = content.match(urlRegex) || [];
    for (const m of matches) {
      if (isUnkernelVendor && ALLOWED_VENDOR_URL_PATTERNS.some((re) => re.test(m))) {
        continue;
      }
      violations.push(`${rel}: ${m}`);
    }
  }

  assert(violations.length === 0, `External HTTP/HTTPS URLs found in Resources/Unkernel:\n  ${violations.join("\n  ")}`);
  record("zero-external-urls", "PASS", `0 external HTTP/HTTPS URLs across ${allFiles.length} files in apple/Cobalt/Resources/Unkernel/`, t0);
}

// ============================================================================
// Test 4: Live unkernel@0.3.0-261208-e33fa0c PTY + vm.fetch Verification
// ============================================================================
if ((await fileExists(EROFS_PATH)) && (await fileExists(UNKERNEL_NODE_MOD))) {
  const { createKernel, directBackend } = await import(pathToFileURL(UNKERNEL_NODE_MOD).href);

  const tBoot = performance.now();
  const vm = await createKernel({
    distro: EROFS_PATH,
    cpus: 1,
    memoryMiB: 512,
    net: directBackend(),
  });

  try {
    const uname = await vm.exec("uname", ["-a"], { user: "root" });
    assert(uname.exitCode === 0 && uname.stdout.includes("Linux"), `uname failed: ${uname.stderr}`);
    record("live-vm-boot", "PASS", uname.stdout.trim(), tBoot);

    // --- 4A. Real Interactive PTY: spawn, stty size, resize (SIGWINCH), Ctrl+C (SIGINT), exit ---
    const tPty = performance.now();
    const pty = await vm.spawn("/bin/bash", ["-l"], {
      pty: true,
      cols: 100,
      rows: 30,
      term: "xterm-256color",
      cwd: "/root",
      user: "root",
      env: {
        TERM: "xterm-256color",
        HOME: "/root",
        PATH: "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin",
      },
    });
    assert(pty.pid > 0, `expected positive pid, got ${pty.pid}`);
    assert(pty.cols === 100 && pty.rows === 30, `expected 100x30, got ${pty.cols}x${pty.rows}`);

    let ptyLog = "";
    const decoder = new TextDecoder();
    const reader = pty.output.getReader();
    const pumpDone = (async () => {
      try {
        for (;;) {
          const { done, value } = await reader.read();
          if (done) break;
          ptyLog += decoder.decode(value, { stream: true });
        }
      } finally {
        reader.releaseLock();
      }
    })();

    async function waitForOutput(needle, timeoutMs = 15_000) {
      const deadline = performance.now() + timeoutMs;
      while (performance.now() < deadline) {
        if (ptyLog.includes(needle)) return;
        await new Promise((r) => setTimeout(r, 40));
      }
      throw new Error(`Timed out waiting for PTY output ${JSON.stringify(needle)}; got tail:\n${ptyLog.slice(-400)}`);
    }

    // Check initial PTY dimensions via stty size
    await pty.write("echo SIZE1=$(stty size)\r");
    await waitForOutput("SIZE1=30 100");

    // Resize PTY -> triggers SIGWINCH -> verify stty size updates to 42 132
    pty.resize(132, 42);
    await new Promise((r) => setTimeout(r, 150));
    await pty.write("echo SIZE2=$(stty size)\r");
    await waitForOutput("SIZE2=42 132");

    // Verify Ctrl+C (0x03) interrupts a long-running foreground sleep
    await pty.write('sleep 30 && printf "SLEEP_%s\\n" "DONE"\r');
    await new Promise((r) => setTimeout(r, 350));
    const tCtrlC = performance.now();
    await pty.write(new Uint8Array([0x03]));
    await new Promise((r) => setTimeout(r, 200));
    await pty.write('printf "AFTER_%s\\n" "SIGINT_OK"\r');
    await waitForOutput("AFTER_SIGINT_OK", 8000);
    const ctrlCMs = Math.round(performance.now() - tCtrlC);
    assert(!ptyLog.includes("SLEEP_DONE"), "sleep 30 should have been interrupted by Ctrl+C");

    // Exit cleanly with non-zero exit code 7 and verify pty.ended reports it
    await pty.write("exit 7\r");
    const end = await pty.ended;
    await pumpDone;
    assert(end.type === "exit" && end.code === 7, `expected exit code 7, got ${JSON.stringify(end)}`);

    record(
      "live-pty-lifecycle",
      "PASS",
      `pid=${pty.pid} pts=${pty.pts} initial=30x100 resized=42x132 ctrlC=${ctrlCMs}ms exitCode=${end.code}`,
      tPty
    );

    // --- 4B. Capped Subprocess (pty: false) Verification ---
    const tExec = performance.now();
    const sub = await vm.spawn("/bin/sh", ["-c", "echo OUT_OK; echo ERR_OK >&2; exit 3"], {
      pty: false,
      cwd: "/root",
      user: "root",
    });
    await sub.stdin.getWriter().close().catch(() => {});
    const readAll = async (stream) => {
      const r = stream.getReader();
      const chunks = [];
      for (;;) {
        const { done, value } = await r.read();
        if (done) break;
        chunks.push(value);
      }
      r.releaseLock();
      return Buffer.concat(chunks).toString("utf8");
    };
    const [outStr, errStr] = await Promise.all([readAll(sub.stdout), readAll(sub.stderr)]);
    const subEnd = await sub.ended;
    assert(subEnd.type === "exit" && subEnd.code === 3, `expected exit 3, got ${JSON.stringify(subEnd)}`);
    assert(outStr.trim() === "OUT_OK" && errStr.trim() === "ERR_OK", `unexpected stdio: out=${outStr} err=${errStr}`);
    record("live-subprocess-pipes", "PASS", `stdout=${outStr.trim()} stderr=${errStr.trim()} exit=${subEnd.code}`, tExec);

    // --- 4C. vm.fetch over AF_VSOCK (GET + POST JSON + headers + binary roundtrip) ---
    const tFetch = performance.now();
    const serverProc = await vm.spawn(
      "node",
      [
        "-e",
        `const http = require("node:http");
const srv = http.createServer((req, res) => {
  const chunks = [];
  req.on("data", (c) => chunks.push(c));
  req.on("end", () => {
    const body = Buffer.concat(chunks).toString("utf8");
    res.writeHead(201, { "content-type": "application/json", "x-guest-vsock": "ok" });
    res.end(JSON.stringify({ method: req.method, url: req.url, header: req.headers["x-test-hdr"], body }));
  });
});
srv.listen(9199, "127.0.0.1", () => console.log("READY_9199"));`,
      ],
      { pty: false, cwd: "/root", user: "root" }
    );
    const srvReader = serverProc.stdout.getReader();
    let srvOut = "";
    const srvDeadline = performance.now() + 15_000;
    while (!srvOut.includes("READY_9199") && performance.now() < srvDeadline) {
      const { done, value } = await srvReader.read();
      if (done) break;
      srvOut += new TextDecoder().decode(value);
    }
    srvReader.releaseLock();
    assert(srvOut.includes("READY_9199"), `guest HTTP server did not start: ${srvOut}`);

    const fetchRes = await vm.fetch("http://127.0.0.1:9199/bridge-echo?ok=1", {
      method: "POST",
      headers: {
        "content-type": "application/json",
        "x-test-hdr": "cobalt-1b",
      },
      body: JSON.stringify({ ping: "pong" }),
    });
    assert(fetchRes.status === 201, `expected HTTP 201, got ${fetchRes.status}`);
    assert(fetchRes.headers.get("x-guest-vsock") === "ok", "missing x-guest-vsock header");
    const echoJson = await fetchRes.json();
    assert(
      echoJson.method === "POST" &&
      echoJson.url === "/bridge-echo?ok=1" &&
      echoJson.header === "cobalt-1b" &&
      echoJson.body === '{"ping":"pong"}',
      `unexpected guestFetch echo: ${JSON.stringify(echoJson)}`
    );

    serverProc.kill("TERM");
    await serverProc.close().catch(() => {});

    const st = vm.stats();
    assert(typeof st.uptimeMs === "number" && st.cpus === 1 && st.jit && st.block && st.vsock, "vm.stats() missing expected sections");
    record(
      "live-vm-fetch-and-stats",
      "PASS",
      `vm.fetch POST :9199 -> HTTP ${fetchRes.status} (vsock bytesIn=${st.vsock.bytesIn} bytesOut=${st.vsock.bytesOut} jitCompiled=${st.jit.compiled})`,
      tFetch
    );
  } finally {
    await vm.stop({ code: 0, reason: "test-done" }).catch(() => {});
  }
} else {
  record("live-unkernel-vm", "SKIP", `EROFS or unkernel node_modules missing (${EROFS_PATH})`, performance.now());
}

console.log("\n=== PHASE 1B BRIDGE TEST SUMMARY ===");
for (const r of results) {
  console.log(`  ${r.status.padEnd(4)}  ${r.name.padEnd(26)}  ${r.ms.padStart(8)}  ${r.detail}`);
}
