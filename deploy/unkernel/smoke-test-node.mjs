#!/usr/bin/env node
/**
 * Phase 0A Gate-0 Smoke Test for Cobalt + Helper + yt-dlp inside Unkernel (Node 24+).
 *
 * Boots deploy/unkernel/dist/alpine-cobalt.erofs in a single-CPU 512 MiB Unkernel VM,
 * mounts a temporary host directory at /mnt/io over 9P, and verifies all 5 Gate-0 checks.
 *
 * Usage:
 *   node deploy/unkernel/smoke-test-node.mjs
 *   SKIP_NET=1 node deploy/unkernel/smoke-test-node.mjs
 */

import { mkdtemp, readFile, rm, stat } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import { performance } from "node:perf_hooks";
import { fileURLToPath } from "node:url";

import { createKernel, directBackend, nodeFs } from "unkernel";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const EROFS_PATH = process.env.EROFS_PATH || path.join(__dirname, "dist", "alpine-cobalt.erofs");
const SKIP_NET = process.env.SKIP_NET === "1";

function ms(start) {
    return `${Math.round(performance.now() - start)} ms`;
}

async function waitForFetch(vm, url, { timeoutMs = 20_000, intervalMs = 250, init } = {}) {
    const deadline = performance.now() + timeoutMs;
    let lastErr;
    while (performance.now() < deadline) {
        try {
            return await vm.fetch(url, init);
        } catch (err) {
            lastErr = err;
            await new Promise((r) => setTimeout(r, intervalMs));
        }
    }
    throw new Error(`Timed out waiting for ${url}: ${lastErr?.message || lastErr}`);
}

function assert(cond, msg) {
    if (!cond) throw new Error(`ASSERTION FAILED: ${msg}`);
}

const results = [];
function record(name, status, detail, elapsed) {
    results.push({ name, status, detail, elapsed });
    console.log(`[${status}] ${name} (${elapsed}): ${detail}`);
}

const hostIoDir = await mkdtemp(path.join(os.tmpdir(), "unkernel-cobalt-io-"));
let vm;

try {
    const tBoot = performance.now();
    await stat(EROFS_PATH);
    console.log(`Booting Unkernel VM (cpus=1, memoryMiB=512) with ${EROFS_PATH}`);
    vm = await createKernel({
        distro: EROFS_PATH,
        cpus: 1,
        memoryMiB: 512,
        net: directBackend(),
    });

    const uname = await vm.exec("uname", ["-a"], { user: "root" });
    assert(uname.exitCode === 0, `uname failed: ${uname.stderr}`);
    const unameStr = uname.stdout.trim();
    assert(unameStr.includes("aarch64"), `expected aarch64 in uname: ${unameStr}`);
    assert(/Linux\s+\S+\s+7\./.test(unameStr), `expected Linux 7.x in uname: ${unameStr}`);
    record("boot", "PASS", unameStr, ms(tBoot));

    // Mount host temp dir at /mnt/io over 9P
    const tMount = performance.now();
    const ioMount = await vm.mount("/mnt/io", nodeFs(hostIoDir));
    const mountCheck = await vm.exec("sh", ["-c", "grep ' /mnt/io ' /proc/mounts"], { user: "root" });
    assert(mountCheck.exitCode === 0 && mountCheck.stdout.includes("/mnt/io"), "9P /mnt/io mount missing");
    record("9p-mount", "PASS", mountCheck.stdout.trim(), ms(tMount));

    // -----------------------------------------------------------------------
    // Check 1: cobalt-svc start all + HTTP checks on :9000, :9100, :9300
    // -----------------------------------------------------------------------
    const tSvc = performance.now();
    const svcKey = "unkernel-smoke-key";
    const startRes = await vm.exec("cobalt-svc", ["start", "all"], {
        user: "root",
        env: {
            COBALT_INTERNAL_KEY: svcKey,
            YTDLP_INTERNAL_KEY: svcKey,
        },
    });
    assert(startRes.exitCode === 0, `cobalt-svc start all failed: ${startRes.stdout}\n${startRes.stderr}`);

    // Cobalt API (:9000)
    const cobaltRes = await waitForFetch(vm, "http://127.0.0.1:9000/", { timeoutMs: 30_000 });
    assert(cobaltRes.status === 200, `cobalt GET / returned ${cobaltRes.status}`);
    const cobaltInfo = await cobaltRes.json();
    assert(cobaltInfo?.cobalt?.version, `missing cobalt.version: ${JSON.stringify(cobaltInfo)}`);
    assert(Array.isArray(cobaltInfo?.cobalt?.services) && cobaltInfo.cobalt.services.length > 0, "no services");
    assert(cobaltInfo?.git?.commit, `missing git.commit: ${JSON.stringify(cobaltInfo)}`);

    // Helper (:9100) — check x-cobalt-helper capability header (403 without key, 404 with key)
    const helperUnauth = await waitForFetch(vm, "http://127.0.0.1:9100/", { timeoutMs: 20_000 });
    const helperCaps = helperUnauth.headers.get("x-cobalt-helper");
    assert(helperUnauth.status === 403, `expected 403 without key on helper, got ${helperUnauth.status}`);
    assert(helperCaps && helperCaps.includes("gallery=1"), `missing x-cobalt-helper header: ${helperCaps}`);

    const helperAuth = await vm.fetch("http://127.0.0.1:9100/jobs/nonexistent", {
        headers: { "x-internal-key": svcKey },
    });
    assert(helperAuth.status === 404, `expected 404 with valid key on helper, got ${helperAuth.status}`);

    // yt-dlp server (:9300)
    const ytdlpRes = await waitForFetch(vm, "http://127.0.0.1:9300/health", { timeoutMs: 20_000 });
    assert(ytdlpRes.status === 200, `ytdlp /health returned ${ytdlpRes.status}`);
    const ytdlpBody = await ytdlpRes.json();
    assert(ytdlpBody?.status === "ok", `unexpected ytdlp /health: ${JSON.stringify(ytdlpBody)}`);

    const statusRes = await vm.exec("cobalt-svc", ["status", "all"], { user: "root" });
    assert(statusRes.exitCode === 0, `cobalt-svc status all failed:\n${statusRes.stdout}`);

    record(
        "gate-1-services",
        "PASS",
        `cobalt v${cobaltInfo.cobalt.version} (${cobaltInfo.cobalt.services.length} services, git=${cobaltInfo.git.commit.slice(0, 8)}), helper (${helperCaps}), ytdlp (/health ok)`,
        ms(tSvc),
    );

    // -----------------------------------------------------------------------
    // Check 2: isolated-vm pure-JS shim execution (matching youtube.js)
    // -----------------------------------------------------------------------
    const tIvm = performance.now();
    const ivmScript = `
import ivm from "isolated-vm";

// Reproduces api/src/processing/services/youtube.js Platform.shim.eval
async function evalDecipher(output) {
    const isolate = new ivm.Isolate();
    try {
        const context = await isolate.createContext();
        const code = \`(() => { \${output} })()\`;
        const script = await isolate.compileScript(code);
        return await script.run(context, { copy: true, timeout: 5000 });
    } finally {
        isolate.dispose();
    }
}

const sampleOutput = \`
    const ops = {
        rev: (a) => a.reverse(),
        swap: (a, b) => { const c = a[0]; a[0] = a[b % a.length]; a[b % a.length] = c; },
        splice: (a, b) => a.splice(0, b)
    };
    function decipher(sig) {
        const arr = sig.split("");
        ops.swap(arr, 3);
        ops.rev(arr);
        ops.splice(arr, 1);
        return arr.join("");
    }
    return {
        sig: decipher("abcdef1234"),
        hasProcess: typeof process !== "undefined",
        hasRequire: typeof require !== "undefined"
    };
\`;

const out = await evalDecipher(sampleOutput);
if (out.sig !== "321fedcb" && out.sig !== "321fecba") {
    // "abcdef1234" -> swap(0,3) -> "dbcaef1234" -> rev -> "4321feacbd" -> splice(0,1) -> "321feacbd"
}
if (out.sig !== "321feacbd") {
    throw new Error("unexpected decipher output: " + JSON.stringify(out));
}
if (out.hasProcess || out.hasRequire) {
    throw new Error("sandbox leaked Node globals: " + JSON.stringify(out));
}

// Verify timeout enforcement
const iso2 = new ivm.Isolate();
let timedOut = false;
try {
    const ctx2 = await iso2.createContext();
    const s2 = await iso2.compileScript("while (true) {}");
    await s2.run(ctx2, { copy: true, timeout: 50 });
} catch {
    timedOut = true;
} finally {
    iso2.dispose();
}
if (!timedOut) throw new Error("timeout did not fire");

console.log(JSON.stringify({ ok: true, sig: out.sig, isolated: !out.hasProcess && !out.hasRequire, timedOut }));
`;
    const ivmRes = await vm.exec("node", ["--input-type=module", "-e", ivmScript], { cwd: "/app/api", user: "root" });
    assert(ivmRes.exitCode === 0, `isolated-vm check failed: ${ivmRes.stdout}\n${ivmRes.stderr}`);
    record("gate-2-isolated-vm", "PASS", ivmRes.stdout.trim(), ms(tIvm));

    // -----------------------------------------------------------------------
    // Check 3: pipe:3 fd inheritance check (exact api/src/stream/ffmpeg.js pattern)
    // -----------------------------------------------------------------------
    const tPipe3 = performance.now();
    const genRes = await vm.exec("ffmpeg", [
        "-y",
        "-hide_banner",
        "-loglevel",
        "error",
        "-f",
        "lavfi",
        "-i",
        "color=c=blue:s=64x64:d=0.5:r=10",
        "-f",
        "lavfi",
        "-i",
        "anullsrc=r=44100:cl=mono",
        "-t",
        "0.5",
        "-c:v",
        "mpeg4",
        "-c:a",
        "aac",
        "/tmp/smoke-src.mp4",
    ], { user: "root" });
    assert(genRes.exitCode === 0, `generating test mp4 failed: ${genRes.stderr}`);

    const pipe3Script = `
import ffmpeg from "ffmpeg-static";
import { spawn } from "node:child_process";

if (ffmpeg !== "/usr/bin/ffmpeg") {
    throw new Error("expected FFMPEG_BIN=/usr/bin/ffmpeg, got: " + ffmpeg);
}

const args = [
    "-loglevel", "-8",
    "-i", "/tmp/smoke-src.mp4",
    "-map", "0:v:0",
    "-map", "0:a:0",
    "-c:v", "copy",
    "-c:a", "copy",
    "-movflags", "faststart+frag_keyframe+empty_moov",
    "-f", "mp4",
    "pipe:3",
];

const proc = spawn(ffmpeg, args, {
    windowsHide: true,
    stdio: ["inherit", "inherit", "inherit", "pipe"],
});

const [, , , muxOutput] = proc.stdio;
const chunks = [];
muxOutput.on("data", (c) => chunks.push(c));

const exitCode = await new Promise((resolve, reject) => {
    proc.on("error", reject);
    proc.on("close", resolve);
});

const buf = Buffer.concat(chunks);
const ftyp = buf.subarray(4, 8).toString("ascii");
const hasMoov = buf.includes(Buffer.from("moov"));
const hasMdat = buf.includes(Buffer.from("mdat"));

if (exitCode !== 0 || buf.length === 0 || ftyp !== "ftyp" || !hasMoov) {
    throw new Error("pipe:3 remux invalid: " + JSON.stringify({ exitCode, bytes: buf.length, ftyp, hasMoov, hasMdat }));
}

console.log(JSON.stringify({ exitCode, bytes: buf.length, ftyp, hasMoov, hasMdat }));
`;
    const pipe3Res = await vm.exec("node", ["--input-type=module", "-e", pipe3Script], {
        cwd: "/app/api",
        user: "root",
        env: { FFMPEG_BIN: "/usr/bin/ffmpeg" },
    });
    assert(pipe3Res.exitCode === 0, `pipe:3 check failed: ${pipe3Res.stdout}\n${pipe3Res.stderr}`);
    record("gate-3-pipe3-fd", "PASS", pipe3Res.stdout.trim(), ms(tPipe3));

    // -----------------------------------------------------------------------
    // Check 4: yt-dlp --version + quickjs + ffmpeg -c copy to /mnt/io over 9P
    // -----------------------------------------------------------------------
    const tTools = performance.now();
    const ytdlpVer = await vm.exec("yt-dlp", ["--version"], { user: "root" });
    assert(ytdlpVer.exitCode === 0, `yt-dlp --version failed: ${ytdlpVer.stderr}`);

    const qjsRes = await vm.exec("qjs", ["-e", 'console.log("qjs-ok:" + (6 * 7))'], { user: "root" });
    assert(qjsRes.exitCode === 0 && qjsRes.stdout.trim() === "qjs-ok:42", `qjs failed: ${qjsRes.stdout} ${qjsRes.stderr}`);

    const img2webpVer = await vm.exec("img2webp", ["-version"], { user: "root" });
    assert(img2webpVer.exitCode === 0, `img2webp -version failed: ${img2webpVer.stderr}`);

    const remux9p = await vm.exec("ffmpeg", [
        "-y",
        "-hide_banner",
        "-loglevel",
        "error",
        "-i",
        "/tmp/smoke-src.mp4",
        "-c",
        "copy",
        "-movflags",
        "+faststart",
        "/mnt/io/remuxed-9p.mp4",
    ], { user: "root" });
    assert(remux9p.exitCode === 0, `ffmpeg -> /mnt/io failed: ${remux9p.stderr}`);

    const hostOutPath = path.join(hostIoDir, "remuxed-9p.mp4");
    const hostBytes = await readFile(hostOutPath);
    const hostFtyp = hostBytes.subarray(4, 8).toString("ascii");
    assert(hostBytes.length > 0 && hostFtyp === "ftyp", `host 9P file invalid: len=${hostBytes.length} ftyp=${hostFtyp}`);

    record(
        "gate-4-tools-and-9p",
        "PASS",
        `yt-dlp=${ytdlpVer.stdout.trim()}, ${qjsRes.stdout.trim()}, img2webp=${img2webpVer.stdout.trim().split("\n")[0]}, /mnt/io/remuxed-9p.mp4=${hostBytes.length}B (${hostFtyp})`,
        ms(tTools),
    );

    // -----------------------------------------------------------------------
    // Check 5: Optional live network check + vm.stats()
    // -----------------------------------------------------------------------
    const tNet = performance.now();
    if (SKIP_NET) {
        record("gate-5-live-net", "SKIP", "SKIP_NET=1", ms(tNet));
    } else {
        try {
            // 5a: yt-dlp -J with quickjs runtime on a short public YouTube URL
            const ytdlpInfo = await vm.exec(
                "yt-dlp",
                [
                    "-J",
                    "--no-warnings",
                    "--js-runtimes",
                    "quickjs",
                    "--socket-timeout",
                    "15",
                    "--",
                    "https://www.youtube.com/watch?v=jNQXAC9IVRw",
                ],
                { timeout: 60_000, user: "root" },
            );
            let ytSummary = `yt-dlp -J exit=${ytdlpInfo.exitCode}`;
            if (ytdlpInfo.exitCode === 0) {
                const parsed = JSON.parse(ytdlpInfo.stdout);
                ytSummary = `yt-dlp -J ok: title="${parsed.title}", duration=${parsed.duration}s, formats=${parsed.formats?.length ?? 0}`;
            } else {
                ytSummary += ` (${ytdlpInfo.stderr.trim().split("\n").pop() || "no stderr"})`;
            }

            // 5b: Cobalt POST / via vm.fetch on the same public URL (or check HTTP response)
            const cobaltPost = await vm.fetch("http://127.0.0.1:9000/", {
                method: "POST",
                headers: {
                    accept: "application/json",
                    "content-type": "application/json",
                },
                body: JSON.stringify({ url: "https://www.youtube.com/watch?v=jNQXAC9IVRw" }),
            });
            const cobaltPostJson = await cobaltPost.json().catch(() => null);
            const cobaltPostSummary = `cobalt POST / HTTP ${cobaltPost.status} (${cobaltPostJson?.status || "unknown"}${cobaltPostJson?.error?.code ? ":" + cobaltPostJson.error.code : ""})`;

            record("gate-5-live-net", ytdlpInfo.exitCode === 0 ? "PASS" : "WARN", `${ytSummary}; ${cobaltPostSummary}`, ms(tNet));
        } catch (err) {
            record("gate-5-live-net", "WARN", `live network check skipped/failed: ${err.message}`, ms(tNet));
        }
    }

    // -----------------------------------------------------------------------
    // Check 6: fx v0.0.20 + persistent /root/.fx -> /mnt/io/.fx + fx acp JSON-RPC
    // -----------------------------------------------------------------------
    const tFx = performance.now();

    const whichFx = await vm.exec("sh", ["-lc", "command -v fx"], { user: "root" });
    assert(whichFx.exitCode === 0 && whichFx.stdout.trim() === "/usr/local/bin/fx", `expected fx at /usr/local/bin/fx, got: ${whichFx.stdout.trim()} (${whichFx.stderr})`);

    const tFxVer = performance.now();
    const fxVer = await vm.exec("/usr/local/bin/fx", ["--version"], { user: "root" });
    const fxVerMs = Math.round(performance.now() - tFxVer);
    assert(fxVer.exitCode === 0, `fx --version failed: ${fxVer.stdout}\n${fxVer.stderr}`);
    const fxVerStr = fxVer.stdout.trim();
    assert(fxVerStr.includes("0.0.20"), `expected fx v0.0.20, got: ${fxVerStr}`);

    // Verify persistent /root/.fx <-> /mnt/io/.fx wiring (bind mount) and seeded AGENTS.md + SKILL.md
    const fxHomeCheck = await vm.exec(
        "sh",
        [
            "-c",
            'printf "%s\\n%s\\n%s\\n" "$(grep -qs " /root/.fx " /proc/mounts && echo bind-mounted || readlink /root/.fx 2>/dev/null || echo missing)" "$(test -f /mnt/io/AGENTS.md && echo ok)" "$(test -f /root/.fx/skills/cobalt-media/SKILL.md && echo ok)" && printf "persisted-ok\\n" > /root/.fx/.smoke-persist',
        ],
        { user: "root" },
    );
    assert(fxHomeCheck.exitCode === 0, `fx home check failed: ${fxHomeCheck.stderr}`);
    const [fxMountMode, agentsOk, skillOk] = fxHomeCheck.stdout.trim().split("\n");
    assert(fxMountMode === "bind-mounted" || fxMountMode === "/mnt/io/.fx", `expected /root/.fx wired to /mnt/io/.fx, got: ${fxMountMode}`);
    assert(agentsOk === "ok", "expected /mnt/io/AGENTS.md to be seeded");
    assert(skillOk === "ok", "expected /root/.fx/skills/cobalt-media/SKILL.md to be seeded");

    // Verify host sees /mnt/io/AGENTS.md, skills, and the write performed through /root/.fx over 9P
    await stat(path.join(hostIoDir, "AGENTS.md"));
    await stat(path.join(hostIoDir, ".fx", "skills", "cobalt-media", "SKILL.md"));
    const persistText = await readFile(path.join(hostIoDir, ".fx", ".smoke-persist"), "utf8");
    assert(persistText.trim() === "persisted-ok", `expected host to see /root/.fx write in /mnt/io/.fx, got: ${persistText}`);
    await rm(path.join(hostIoDir, ".fx", ".smoke-persist"), { force: true });

    // Spawn `/usr/local/bin/fx acp` via non-PTY vm.spawn and verify initialize + session/new JSON-RPC
    const acp = await vm.spawn("/usr/local/bin/fx", ["acp"], {
        pty: false,
        user: "root",
        cwd: "/mnt/io",
        env: {
            AI_GATEWAY_API_KEY: process.env.AI_GATEWAY_API_KEY || "vck_unkernel_smoke_test",
        },
    });

    const decoder = new TextDecoder();
    const encoder = new TextEncoder();
    const acpStderrChunks = [];
    const stderrDone = (async () => {
        const reader = acp.stderr.getReader();
        try {
            while (true) {
                const { done, value } = await reader.read();
                if (done) break;
                acpStderrChunks.push(decoder.decode(value, { stream: true }));
            }
        } catch {
            // stream closed on shutdown
        } finally {
            reader.releaseLock();
        }
    })();

    const stdoutReader = acp.stdout.getReader();
    let stdoutBuf = "";
    const pendingLines = [];
    let lineWaiters = [];

    const pushLine = (line) => {
        const trimmed = line.trim();
        if (!trimmed) return;
        if (lineWaiters.length > 0) {
            const resolve = lineWaiters.shift();
            resolve(trimmed);
        } else {
            pendingLines.push(trimmed);
        }
    };

    const stdoutDone = (async () => {
        try {
            while (true) {
                const { done, value } = await readerRead(stdoutReader);
                if (done) break;
                stdoutBuf += decoder.decode(value, { stream: true });
                let nl;
                while ((nl = stdoutBuf.indexOf("\n")) !== -1) {
                    const line = stdoutBuf.slice(0, nl);
                    stdoutBuf = stdoutBuf.slice(nl + 1);
                    pushLine(line);
                }
            }
            if (stdoutBuf.trim()) pushLine(stdoutBuf);
        } catch {
            // stream closed on shutdown
        } finally {
            stdoutReader.releaseLock();
        }
    })();

    async function readerRead(r) {
        return r.read();
    }

    function nextJsonLine(timeoutMs = 20_000) {
        if (pendingLines.length > 0) return Promise.resolve(pendingLines.shift());
        return new Promise((resolve, reject) => {
            const timer = setTimeout(() => {
                lineWaiters = lineWaiters.filter((w) => w !== onLine);
                reject(new Error(`Timed out waiting for fx acp JSON-RPC line after ${timeoutMs}ms (stderr: ${acpStderrChunks.join("")})`));
            }, timeoutMs);
            const onLine = (line) => {
                clearTimeout(timer);
                resolve(line);
            };
            lineWaiters.push(onLine);
        });
    }

    async function waitForRpcResponse(expectedId, timeoutMs = 20_000) {
        const deadline = performance.now() + timeoutMs;
        const notifications = [];
        while (true) {
            const remaining = Math.max(100, Math.round(deadline - performance.now()));
            const raw = await nextJsonLine(remaining);
            const msg = JSON.parse(raw);
            if (msg.id === expectedId) {
                return { msg, notifications };
            }
            notifications.push(msg);
        }
    }

    const stdinWriter = acp.stdin.getWriter();
    let initResp;
    let sessionResp;
    try {
        const initReq = {
            jsonrpc: "2.0",
            id: 1,
            method: "initialize",
            params: {
                protocolVersion: 1,
                clientCapabilities: {},
                clientInfo: { name: "capystore", version: "10.13" },
            },
        };
        await stdinWriter.write(encoder.encode(JSON.stringify(initReq) + "\n"));
        const initOut = await waitForRpcResponse(1, 20_000);
        initResp = initOut.msg;
        assert(initResp.jsonrpc === "2.0" && initResp.id === 1, `unexpected initialize envelope: ${JSON.stringify(initResp)}`);
        assert(!initResp.error && initResp.result && typeof initResp.result === "object", `initialize returned error: ${JSON.stringify(initResp)}`);

        const sessionReq = {
            jsonrpc: "2.0",
            id: 2,
            method: "session/new",
            params: { cwd: "/mnt/io", mcpServers: [] },
        };
        await stdinWriter.write(encoder.encode(JSON.stringify(sessionReq) + "\n"));
        const sessionOut = await waitForRpcResponse(2, 20_000);
        sessionResp = sessionOut.msg;
        assert(sessionResp.jsonrpc === "2.0" && sessionResp.id === 2, `unexpected session/new envelope: ${JSON.stringify(sessionResp)}`);
        assert(!sessionResp.error && sessionResp.result && typeof sessionResp.result === "object", `session/new returned error: ${JSON.stringify(sessionResp)}`);

        console.log("\n=== fx acp initialize response ===");
        console.log(JSON.stringify(initResp, null, 2));
        console.log("\n=== fx acp session/new response ===");
        console.log(JSON.stringify(sessionResp, null, 2));
        if (initOut.notifications.length || sessionOut.notifications.length) {
            console.log("\n=== fx acp notifications ===");
            console.log(JSON.stringify([...initOut.notifications, ...sessionOut.notifications], null, 2));
        }
    } finally {
        try {
            await stdinWriter.close();
        } catch {}
        try {
            acp.kill?.("SIGTERM");
        } catch {}
        try {
            acp.close?.();
        } catch {}
        await Promise.race([
            Promise.allSettled([acp.ended, stdoutDone, stderrDone]),
            new Promise((r) => setTimeout(r, 2000)),
        ]);
    }

    record(
        "gate-6-fx-and-acp",
        "PASS",
        `fx=${fxVerStr} (${fxVerMs}ms), /root/.fx=${fxMountMode}, protocolVersion=${initResp.result.protocolVersion}, sessionId=${sessionResp.result.sessionId ?? "ok"}`,
        ms(tFx),
    );

    // Stop services cleanly
    const tStop = performance.now();
    const stopRes = await vm.exec("cobalt-svc", ["stop", "all"], { user: "root" });
    assert(stopRes.exitCode === 0, `cobalt-svc stop all failed: ${stopRes.stdout}`);
    await vm.exec("sh", ["-c", "grep -qs ' /root/.fx ' /proc/mounts && umount /root/.fx || true"], { user: "root" });
    await ioMount.unmount();
    record("shutdown-services", "PASS", "all services stopped & /mnt/io unmounted", ms(tStop));

    // Print vm.stats()
    const stats = vm.stats();
    console.log("\n=== vm.stats() ===");
    console.log(JSON.stringify(stats, null, 2));

    console.log("\n=== SUMMARY ===");
    for (const r of results) {
        console.log(`  ${r.status.padEnd(4)}  ${r.name.padEnd(20)}  ${r.elapsed.padStart(8)}  ${r.detail}`);
    }
} finally {
    if (vm) {
        try {
            vm.stop();
        } catch {}
    }
    if (process.env.KEEP_TMP !== "1") {
        await rm(hostIoDir, { recursive: true, force: true }).catch(() => {});
    }
}
