// Phase 3A (cf-kernel-relay): DeviceKernelRelay core protocol/state/routing tests, HTTP bridge/status routes,
// all 12 kernel.* MCP tools (including kernel_exec terminal widget), and unified box.* device-first routing.
import { beforeEach, describe, expect, it } from "vitest";
import { createFakeD1, type FakeD1 } from "../../test-support/d1-sqlite";
import {
    CALL_MAX_TIMEOUT_MS,
    KERNEL_DISCONNECTED_CODE,
    KERNEL_OFFLINE_CODE,
    KERNEL_OFFLINE_MESSAGE,
    KERNEL_TIMEOUT_CODE,
    KernelRelayCore,
    type RelaySocket,
    type RelayStorage,
} from "../src/kernel-relay-core";
import { hashKey } from "../src/keys";
import { INSTRUCTIONS, type McpCaller } from "../src/mcp";
import { serveMcpRequest } from "../src/mcp-app/server";
import { TerminalOut } from "../src/mcp-app/shapes";
import { forCall } from "../src/registry/context";
import { opBase, REGISTRY } from "../src/registry/index";
import type { BoxRun } from "../src/workbench-core";
import { handleRequest, type WorkerEnv } from "../src/worker";
import { withBatch } from "./d1-batch";
import { fixedLengthPair, MemoryMedia, MemoryOriginals } from "./studio-fakes";

// ---- Fake RelaySocket & RelayStorage for pure-Node KernelRelayCore tests ----------------------------------------------

class FakeSocket implements RelaySocket {
    attachment: unknown = null;
    sent: unknown[] = [];
    closed: { code?: number; reason?: string } | null = null;
    throwOnSend = false;

    send(message: string): void {
        if (this.throwOnSend || this.closed) throw new Error("socket closed");
        this.sent.push(JSON.parse(message));
    }

    close(code?: number, reason?: string): void {
        this.closed = { code, reason };
    }

    serializeAttachment(value: unknown): void {
        this.attachment = structuredClone(value);
    }

    deserializeAttachment(): unknown {
        return this.attachment === null ? null : structuredClone(this.attachment);
    }
}

class MemoryRelayStorage implements RelayStorage {
    private map = new Map<string, unknown>();
    async get<T>(key: string): Promise<T | undefined> {
        const v = this.map.get(key);
        return v === undefined ? undefined : (structuredClone(v) as T);
    }
    async put(key: string, value: unknown): Promise<void> {
        this.map.set(key, structuredClone(value));
    }
}

function fakeRelayHarness(startNow = 1_800_000_000_000) {
    let now = startNow;
    let seq = 0;
    const sockets = new Set<FakeSocket>();
    const storage = new MemoryRelayStorage();
    const timers = new Map<number, { fn: () => void; at: number }>();
    let timerId = 0;

    const core = new KernelRelayCore({
        storage,
        getSockets: () => [...sockets].filter((s) => !s.closed),
        now: () => now,
        newId: () => `req-${++seq}`,
        setTimer: (fn, ms) => {
            const id = ++timerId;
            timers.set(id, { fn, at: now + ms });
            return id;
        },
        clearTimer: (id) => {
            timers.delete(id as number);
        },
    });

    const advance = (ms: number) => {
        now += ms;
        for (const [id, t] of [...timers.entries()]) {
            if (t.at <= now) {
                timers.delete(id);
                t.fn();
            }
        }
    };

    const connectDevice = async (
        overrides: Partial<{
            device_id: string;
            name: string;
            platform: string;
            vm_state: string;
            rootfs_profile: string;
            rootfs_ver: string;
            ram_mb: number;
            memory_cap_mb: number;
            capabilities: string[];
            allow_remote_box: boolean;
        }> = {},
    ) => {
        const ws = new FakeSocket();
        sockets.add(ws);
        const device_id = overrides.device_id ?? "iphone-16-pro";
        core.onAccept(ws, { keyId: "key-1", deviceId: device_id });
        await core.onMessage(
            ws,
            JSON.stringify({
                t: "hello",
                device_id,
                name: overrides.name ?? "Harmony's iPhone",
                platform: overrides.platform ?? "ios",
                vm_state: overrides.vm_state ?? "running",
                rootfs_profile: overrides.rootfs_profile ?? "workbench",
                rootfs_ver: overrides.rootfs_ver ?? "2026.12.1",
                ram_mb: overrides.ram_mb ?? 192,
                memory_cap_mb: overrides.memory_cap_mb ?? 384,
                capabilities: overrides.capabilities ?? ["exec", "pty", "fs", "media"],
                ...(overrides.allow_remote_box !== undefined ? { allow_remote_box: overrides.allow_remote_box } : {}),
            }),
        );
        return ws;
    };

    // Fake DurableObjectNamespace backed by this KernelRelayCore (plus bridge capture).
    const bridgeRequests: Request[] = [];
    const namespace = {
        idFromName: (name: string) => ({ name }),
        get: (id: { name: string }) => {
            expect(id.name).toBe("main");
            return {
                fetch: async (request: Request) => {
                    const u = new URL(request.url);
                    if (u.pathname === "/bridge" || u.pathname === "/ws") {
                        bridgeRequests.push(request);
                        if (request.headers.get("upgrade")?.toLowerCase() !== "websocket") {
                            return new Response("expected a websocket", { status: 426 });
                        }
                        return new Response(JSON.stringify({ upgraded: true, key_id: request.headers.get("x-cobalt-key-id"), query: u.search }), {
                            status: 200,
                            headers: { "content-type": "application/json" },
                        });
                    }
                    return core.handleHttp(request);
                },
            };
        },
    };

    return {
        core,
        sockets,
        storage,
        namespace,
        bridgeRequests,
        advance,
        setNow: (v: number) => {
            now = v;
        },
        connectDevice,
    };
}

// ---- 1. KernelRelayCore unit tests ------------------------------------------------------------------------------------

describe("DeviceKernelRelay core", () => {
    it("starts offline, registers devices on hello, updates on status, and preserves last-seen after close", async () => {
        const h = fakeRelayHarness(1_000);
        expect(await h.core.devices()).toEqual({ connected: false, devices: [] });

        const ws = await h.connectDevice({ device_id: "dev-a", name: "iPhone 16 Pro", ram_mb: 180 });
        const online = await h.core.devices();
        expect(online.connected).toBe(true);
        expect(online.devices).toHaveLength(1);
        expect(online.devices[0]).toMatchObject({
            device_id: "dev-a",
            name: "iPhone 16 Pro",
            platform: "ios",
            vm_state: "running",
            ram_mb: 180,
            memory_cap_mb: 384,
            allow_remote_box: true,
            active_ptys: 0,
            services: [],
            connected: true,
            connected_at: 1_000,
            last_seen_at: 1_000,
        });

        h.setNow(2_500);
        await h.core.onMessage(
            ws,
            JSON.stringify({
                t: "status",
                vm_state: "running",
                ram_mb: 245,
                active_ptys: 2,
                services: ["wisp", "cobalt"],
            }),
        );
        const updated = await h.core.devices();
        expect(updated.devices[0]).toMatchObject({
            ram_mb: 245,
            active_ptys: 2,
            services: ["wisp", "cobalt"],
            last_seen_at: 2_500,
        });

        h.setNow(5_000);
        await h.core.onClose(ws, 1000);
        const offline = await h.core.devices();
        expect(offline.connected).toBe(false);
        expect(offline.devices).toHaveLength(1);
        expect(offline.devices[0]).toMatchObject({
            device_id: "dev-a",
            connected: false,
            connected_at: null,
            last_seen_at: 5_000,
            ram_mb: 245,
        });
    });

    it("routes POST /call to explicit or most recently active device and matches res frames", async () => {
        const h = fakeRelayHarness(1_000);
        const wsOld = await h.connectDevice({ device_id: "mac-studio", name: "Mac Studio", platform: "macos" });
        h.setNow(2_000);
        const wsNew = await h.connectDevice({ device_id: "iphone-16", name: "iPhone", platform: "ios" });

        // Default picks most recently active (iphone-16).
        const p1 = h.core.call({ op: "kernel.exec", args: { cmd: "uname -a" }, timeout_ms: 15_000, caller: "mcp" });
        expect(wsNew.sent).toEqual([{ t: "req", id: "req-1", op: "kernel.exec", args: { cmd: "uname -a" }, timeout_ms: 15_000, caller: "mcp" }]);
        expect(wsOld.sent).toEqual([]);
        await h.core.onMessage(wsNew, JSON.stringify({ t: "res", id: "req-1", ok: true, result: { code: 0, stdout: "Linux\n", stderr: "", timed_out: false, ms: 12, truncated: false, ram_mb: 190 } }));
        expect(await p1).toEqual({
            status: 200,
            body: { ok: true, device_id: "iphone-16", result: { code: 0, stdout: "Linux\n", stderr: "", timed_out: false, ms: 12, truncated: false, ram_mb: 190 } },
        });
        expect(h.core.pendingCount).toBe(0);

        // Explicit device_id picks mac-studio.
        const p2 = h.core.call({ device_id: "mac-studio", op: "kernel.boot", args: { profile: "full" }, timeout_ms: 500_000, caller: "chat" });
        expect(wsOld.sent[0]).toMatchObject({ t: "req", id: "req-2", op: "kernel.boot", timeout_ms: CALL_MAX_TIMEOUT_MS, caller: "chat" });
        await h.core.onMessage(wsOld, JSON.stringify({ t: "res", id: "req-2", ok: false, error: { code: "error.kernel.not_found", message: "profile missing" } }));
        expect(await p2).toEqual({
            status: 404,
            body: { ok: false, device_id: "mac-studio", error: "error.kernel.not_found", message: "profile missing" },
        });
    });

    it("returns 503 error.kernel.offline when no device is attached", async () => {
        const h = fakeRelayHarness();
        const res = await h.core.handleHttp(
            new Request("https://kernel-relay.internal/call", {
                method: "POST",
                headers: { "content-type": "application/json" },
                body: JSON.stringify({ op: "kernel.exec", args: { cmd: "id" } }),
            }),
        );
        expect(res.status).toBe(503);
        expect(await res.json()).toEqual({ ok: false, error: KERNEL_OFFLINE_CODE, message: KERNEL_OFFLINE_MESSAGE });
    });

    it("immediately rejects mid-flight calls with 503 error.kernel.disconnected when socket closes", async () => {
        const h = fakeRelayHarness();
        const ws = await h.connectDevice({ device_id: "iphone-16" });

        const p = h.core.call({ op: "kernel.exec", args: { cmd: "sleep 30" }, timeout_ms: 60_000 });
        expect(h.core.pendingCount).toBe(1);
        await h.core.onClose(ws, 1006);
        const out = await p;
        expect(out.status).toBe(503);
        expect(out.body).toMatchObject({ ok: false, device_id: "iphone-16", error: KERNEL_DISCONNECTED_CODE });
        expect(h.core.pendingCount).toBe(0);
    });

    it("sends cancel frame and returns 504 error.kernel.timeout on timeout and on abort", async () => {
        const h = fakeRelayHarness(10_000);
        const ws = await h.connectDevice({ device_id: "iphone-16" });

        // Timeout case
        const pTimeout = h.core.call({ op: "kernel.exec", args: { cmd: "yes" }, timeout_ms: 5_000 });
        expect(ws.sent[0]).toMatchObject({ t: "req", id: "req-1", timeout_ms: 5_000 });
        h.advance(5_000);
        const outTimeout = await pTimeout;
        expect(outTimeout.status).toBe(504);
        expect(outTimeout.body).toMatchObject({ ok: false, device_id: "iphone-16", error: KERNEL_TIMEOUT_CODE });
        expect(ws.sent[1]).toEqual({ t: "cancel", id: "req-1" });
        expect(h.core.pendingCount).toBe(0);

        // AbortSignal case
        const ac = new AbortController();
        const pAbort = h.core.call({ op: "kernel.exec", args: { cmd: "sleep 10" }, timeout_ms: 30_000 }, ac.signal);
        ac.abort();
        const outAbort = await pAbort;
        expect(outAbort.status).toBe(504);
        expect(ws.sent[3]).toEqual({ t: "cancel", id: "req-2" });
        expect(h.core.pendingCount).toBe(0);
    });

    it("replaces an older socket when the same device_id reconnects", async () => {
        const h = fakeRelayHarness(1_000);
        const ws1 = await h.connectDevice({ device_id: "iphone-16" });
        const pending = h.core.call({ op: "kernel.exec", args: { cmd: "sleep 10" }, timeout_ms: 30_000 });

        h.setNow(2_000);
        const ws2 = await h.connectDevice({ device_id: "iphone-16", ram_mb: 210 });
        expect(ws1.closed).toEqual({ code: 1000, reason: "replaced" });
        expect((await pending).body).toMatchObject({ error: KERNEL_DISCONNECTED_CODE });
        const list = await h.core.devices();
        expect(list.connected).toBe(true);
        expect(list.devices).toHaveLength(1);
        expect(list.devices[0]?.ram_mb).toBe(210);
        expect(ws2.closed).toBeNull();
    });
});

// ---- 2. HTTP routes + MCP 12 kernel.* ops + Unified box.* routing -----------------------------------------------------

const API = "https://api.capybaraharmony.com";
const MEDIA = "https://media.capybaraharmony.com/";
const SHARE = "https://share.capybaraharmony.com/";
const CLIENT_KEY = "0b5f2c3e-6c1a-4f5e-9a57-1d0e6c9f2a11";
const SESSION_KEY = "2a4c6e80-1111-4222-8333-444455556666";
const INTERNAL = "9d3a1c6e-2f4b-4c8d-8e7a-5b1f0a2c3d4e";
const NOW = 1_800_000_000_000;

// Minimal valid 1x1 PNG header + body for box.save sniffing tests.
const TINY_PNG = new Uint8Array([
    0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 0x00, 0x00, 0x00, 0x0d, 0x49, 0x48, 0x44, 0x52,
    0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x08, 0x02, 0x00, 0x00, 0x00, 0x90, 0x77, 0x53,
    0xde, 0x00, 0x00, 0x00, 0x00, 0x49, 0x45, 0x4e, 0x44, 0xae, 0x42, 0x60, 0x82,
]);

const b64 = (bytes: Uint8Array) => Buffer.from(bytes).toString("base64");
const toStream = (bytes: Uint8Array) =>
    new ReadableStream<Uint8Array>({
        start(c) {
            c.enqueue(bytes);
            c.close();
        },
    });

function makeMcpWorld() {
    const db: FakeD1 = withBatch(createFakeD1());
    const originals = new MemoryOriginals();
    const media = new MemoryMedia();
    const relay = fakeRelayHarness(NOW);
    const cloudRuns: { thread: string; cmd: string; timeoutS?: number }[] = [];
    let cloudAnswer: BoxRun | { error: string } = { code: 0, stdout: "from-cloud\n", stderr: "", timed_out: false, ms: 42 };

    const workbench = {
        idFromName: () => "main",
        get: () => ({
            async run(thread: string, cmd: string, timeoutS?: number) {
                cloudRuns.push({ thread, cmd, ...(timeoutS === undefined ? {} : { timeoutS }) });
                return cloudAnswer;
            },
            async stat() {
                return { error: "not mocked" };
            },
            async read() {
                return { error: "not mocked" };
            },
            async write() {
                return { error: "not mocked" };
            },
        }),
    };

    const env: WorkerEnv = {
        API_URL: `${API}/`,
        CORS_URL: "https://cobalt.capybaraharmony.com",
        COBALT_API_KEY: INTERNAL,
        DB: db as unknown as D1Database,
        ORIGINALS: originals,
        MEDIA: media,
        MEDIA_BASE_URL: MEDIA,
        SHARE_BASE_URL: SHARE,
        WORKBENCH: workbench as unknown as DurableObjectNamespace,
        KERNEL_RELAY: relay.namespace as unknown as DurableObjectNamespace,
    };

    const container = {
        fetch: async (req: Request) => {
            const u = new URL(req.url);
            if (u.pathname === "/studio/upload/adopt") {
                return Response.json({ status: "success", id: "Sess000000000000000001", url: "https://cobalt.capybaraharmony.com/studio/Sess000000000000000001" }, { status: 201 });
            }
            return Response.json({ status: "error" }, { status: 503 });
        },
    };

    const seedKeys = async () => {
        db.raw
            .prepare("INSERT INTO api_keys (id, name, key_hash, prefix, created_at, kind) VALUES (?, ?, ?, ?, ?, ?)")
            .run("key-1", "owner", await hashKey(CLIENT_KEY), "0b5f2c3e", 1, "key");
        db.raw
            .prepare("INSERT INTO api_keys (id, name, key_hash, prefix, created_at, kind, expires_at) VALUES (?, ?, ?, ?, ?, ?, ?)")
            .run("sess-1", "iPhone", await hashKey(SESSION_KEY), "2a4c6e80", 1, "session", NOW + 86_400_000);
    };

    const callerFor = (): McpCaller => {
        const base = opBase(env, container, { now: () => NOW, sleep: async () => {}, fixedLength: fixedLengthPair } as never, REGISTRY);
        return { ctx: forCall(base, { keyId: "key-1", caller: "key" }), clientKeyId: "key-1", origin: API };
    };

    let rpcId = 1;
    const rpc = async (method: string, params?: unknown) => {
        const body = { jsonrpc: "2.0", id: rpcId++, method, ...(params === undefined ? {} : { params }) };
        const res = await serveMcpRequest(
            REGISTRY,
            callerFor(),
            new Request(`${API}/mcp`, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(body) }),
            body,
        );
        return res.json() as Promise<any>;
    };
    const callTool = async (name: string, args: Record<string, unknown> = {}) => (await rpc("tools/call", { name, arguments: args })).result;

    // Helper: attach a fake device that auto-responds to every `req` frame using `responder`.
    const attachAutoResponder = async (
        responder: (req: { id: string; op: string; args: Record<string, unknown>; timeout_ms: number; caller: string }) => { ok: true; result: unknown } | { ok: false; error: { code: string; message: string } },
        opts: Parameters<typeof relay.connectDevice>[0] = {},
    ) => {
        const ws = await relay.connectDevice(opts);
        const origSend = ws.send.bind(ws);
        ws.send = (message: string) => {
            origSend(message);
            const frame = JSON.parse(message);
            if (frame.t === "req") {
                const reply = responder(frame);
                queueMicrotask(() => {
                    void relay.core.onMessage(ws, JSON.stringify({ t: "res", id: frame.id, ...reply }));
                });
            }
        };
        return ws;
    };

    return {
        db,
        originals,
        media,
        relay,
        env,
        container,
        cloudRuns,
        setCloudAnswer: (v: BoxRun | { error: string }) => {
            cloudAnswer = v;
        },
        seedKeys,
        rpc,
        callTool,
        attachAutoResponder,
    };
}

describe("HTTP /kernel/bridge and /kernel/status routes", () => {
    let w: ReturnType<typeof makeMcpWorld>;
    beforeEach(async () => {
        w = makeMcpWorld();
        await w.seedKeys();
    });

    it("authenticates GET /kernel/bridge with owner key or device session key and requires Upgrade: websocket", async () => {
        // Missing auth -> 401
        const anon = await handleRequest(new Request(`${API}/kernel/bridge`), w.env, w.container, { now: () => NOW });
        expect(anon.status).toBe(401);

        // Keyed without Upgrade header -> 426
        const noUpgrade = await handleRequest(
            new Request(`${API}/kernel/bridge`, { headers: { authorization: `Api-Key ${CLIENT_KEY}` } }),
            w.env,
            w.container,
            { now: () => NOW },
        );
        expect(noUpgrade.status).toBe(426);

        // Device session key with Upgrade: websocket -> forwards to DeviceKernelRelay DO with x-cobalt-key-id
        const upgraded = await handleRequest(
            new Request(`${API}/kernel/bridge?device_id=iphone-16`, {
                headers: { authorization: `Api-Key ${SESSION_KEY}`, upgrade: "websocket" },
            }),
            w.env,
            w.container,
            { now: () => NOW },
        );
        expect(upgraded.status).toBe(200);
        expect(await upgraded.json()).toEqual({ upgraded: true, key_id: "sess-1", query: "?device_id=iphone-16" });
        expect(w.relay.bridgeRequests).toHaveLength(1);
    });

    it("GET /kernel/status reports offline cleanly without error and lists connected devices when online", async () => {
        const offline = await handleRequest(
            new Request(`${API}/kernel/status`, { headers: { authorization: `Api-Key ${CLIENT_KEY}` } }),
            w.env,
            w.container,
            { now: () => NOW },
        );
        expect(offline.status).toBe(200);
        expect(await offline.json()).toEqual({ connected: false, devices: [] });

        await w.relay.connectDevice({ device_id: "mac-mini", name: "Harmony's Mac", platform: "macos" });
        const online = await handleRequest(
            new Request(`${API}/kernel/status`, { headers: { authorization: `Api-Key ${SESSION_KEY}` } }),
            w.env,
            w.container,
            { now: () => NOW },
        );
        expect(online.status).toBe(200);
        expect(await online.json()).toMatchObject({
            connected: true,
            devices: [{ device_id: "mac-mini", name: "Harmony's Mac", platform: "macos", connected: true }],
        });
    });
});

describe("MCP 12 kernel.* tools and terminal widget", () => {
    const ALL_KERNEL_TOOLS = [
        "kernel_status",
        "kernel_boot",
        "kernel_exec",
        "kernel_pty_open",
        "kernel_pty_write",
        "kernel_pty_read",
        "kernel_pty_close",
        "kernel_fs_list",
        "kernel_fs_read",
        "kernel_fs_write",
        "kernel_media_fetch",
        "kernel_smokeTest",
    ];

    let w: ReturnType<typeof makeMcpWorld>;
    beforeEach(async () => {
        w = makeMcpWorld();
        await w.seedKeys();
    });

    it("lists all 12 kernel_* tools only when KERNEL_RELAY is bound, with terminal widget on kernel_exec", async () => {
        const listed = (await w.rpc("tools/list")).result.tools as any[];
        const names = listed.map((t) => t.name);
        for (const name of ALL_KERNEL_TOOLS) expect(names, name).toContain(name);
        expect(listed.find((t) => t.name === "kernel_exec")._meta).toEqual({
            ui: { resourceUri: "ui://capystore/terminal.html" },
            "ui/resourceUri": "ui://capystore/terminal.html",
        });
        expect(INSTRUCTIONS).toContain("kernel_*");
        expect(INSTRUCTIONS).toContain('target: "auto" | "device" | "cloud"');

        // Unbound -> none listed
        delete w.env.KERNEL_RELAY;
        const off = ((await w.rpc("tools/list")).result.tools as any[]).map((t) => t.name);
        for (const name of ALL_KERNEL_TOOLS) expect(off, name).not.toContain(name);
    });

    it("calls all 12 kernel_* tools end-to-end through DeviceKernelRelay, including kernel_exec terminal follow", async () => {
        // Offline kernel_status succeeds cleanly
        const stOff = await w.callTool("kernel_status", {});
        expect(stOff.isError).toBeUndefined();
        expect(JSON.parse(stOff.content[0].text)).toEqual({ connected: false, devices: [] });

        // Offline kernel_exec returns clean offline error
        const execOff = await w.callTool("kernel_exec", { cmd: "uname -a" });
        expect(execOff.isError).toBe(true);
        expect(execOff.content[0].text).toBe(KERNEL_OFFLINE_MESSAGE);

        const seenOps: { op: string; args: Record<string, unknown>; caller: string }[] = [];
        await w.attachAutoResponder((req) => {
            seenOps.push({ op: req.op, args: req.args, caller: req.caller });
            switch (req.op) {
                case "kernel.boot":
                    return { ok: true, result: { ok: true, vm_state: "running", rootfs_profile: "workbench", rootfs_ver: "2026.12.1", ram_mb: 180, memory_cap_mb: 384, boot_ms: 820 } };
                case "kernel.exec":
                    return { ok: true, result: { code: 0, stdout: "Linux unkernel 6.6\n", stderr: "", timed_out: false, ms: 33, truncated: true, ram_mb: 195 } };
                case "kernel.pty.open":
                    return { ok: true, result: { session_id: "pty-1", name: "dev", cols: 120, rows: 36 } };
                case "kernel.pty.write":
                    return { ok: true, result: { ok: true, seq: 1 } };
                case "kernel.pty.read":
                    return { ok: true, result: { seq: 2, text: "hello\n", exited: false, exit_code: null } };
                case "kernel.pty.close":
                    return { ok: true, result: { closed: true, exit_code: 0 } };
                case "kernel.fs.list":
                    return { ok: true, result: { path: "/workspace", entries: [{ name: "a.txt", kind: "file", bytes: 5, mtime: 1000 }] } };
                case "kernel.fs.read":
                    return { ok: true, result: { path: "/workspace/a.txt", bytes: 5, total_bytes: 5, eof: true, content: "hello" } };
                case "kernel.fs.write":
                    return { ok: true, result: { path: "/workspace/b.txt", bytes_written: 3 } };
                case "kernel.media.fetch":
                    return { ok: true, result: { engine_used: "ytdlp", ip_kind: "residential", path: "/workspace/clip.mp4", bytes: 12345, duration_s: 12.5, width: 1280, height: 720, post_id: null, public_url: null } };
                case "kernel.smokeTest":
                    return { ok: true, result: { pass: true, jspi_ok: true, secure_context: true, cross_origin_isolated: true, jit_mips: 420, wisp_tls_ok: true, pipe3_ok: true, jit_gc: true, peak_ram_mb: 220, jetsam_margin_mb: 164 } };
                default:
                    return { ok: false, error: { code: "error.kernel.unknown_op", message: req.op } };
            }
        });

        const stOn = await w.callTool("kernel_status", {});
        expect(JSON.parse(stOn.content[0].text)).toMatchObject({ connected: true });

        expect(JSON.parse((await w.callTool("kernel_boot", { profile: "workbench", memory_mb: 384 })).content[0].text)).toMatchObject({ ok: true, vm_state: "running" });

        const execRes = await w.callTool("kernel_exec", { cmd: "uname -sr", timeout_s: 15 });
        expect(execRes.isError).toBeUndefined();
        expect(JSON.parse(execRes.content[0].text)).toMatchObject({ code: 0, stdout: "Linux unkernel 6.6\n", truncated: true, ram_mb: 195 });
        expect(execRes.structuredContent).toMatchObject({
            view: "terminal",
            tool: "run",
            cmd: "uname -sr",
            code: 0,
            stdout: "Linux unkernel 6.6\n",
            stdout_cut: true,
            sleeps_at: null,
        });
        expect(TerminalOut.parse(execRes.structuredContent)).toBeTruthy();

        expect(JSON.parse((await w.callTool("kernel_pty_open", { name: "dev", cols: 120, rows: 36 })).content[0].text)).toMatchObject({ session_id: "pty-1" });
        expect(JSON.parse((await w.callTool("kernel_pty_write", { session_id: "pty-1", data: "echo hi", enter: true })).content[0].text)).toMatchObject({ ok: true, seq: 1 });
        expect(JSON.parse((await w.callTool("kernel_pty_read", { session_id: "pty-1", since_seq: 0, wait_ms: 500, strip_ansi: true })).content[0].text)).toMatchObject({ seq: 2, text: "hello\n" });
        expect(JSON.parse((await w.callTool("kernel_pty_close", { session_id: "pty-1" })).content[0].text)).toMatchObject({ closed: true, exit_code: 0 });
        expect(JSON.parse((await w.callTool("kernel_fs_list", { path: "/workspace" })).content[0].text)).toMatchObject({ path: "/workspace", entries: [{ name: "a.txt" }] });
        expect(JSON.parse((await w.callTool("kernel_fs_read", { path: "/workspace/a.txt", encoding: "utf8" })).content[0].text)).toMatchObject({ content: "hello", eof: true });
        expect(JSON.parse((await w.callTool("kernel_fs_write", { path: "/workspace/b.txt", content: "hey", mode: "0644" })).content[0].text)).toMatchObject({ bytes_written: 3 });
        expect(JSON.parse((await w.callTool("kernel_media_fetch", { url: "https://example.com/v", engine: "ytdlp" })).content[0].text)).toMatchObject({ engine_used: "ytdlp", ip_kind: "residential" });
        expect(JSON.parse((await w.callTool("kernel_smokeTest", { iterations: 2 })).content[0].text)).toMatchObject({ pass: true, jspi_ok: true, jit_mips: 420 });

        expect(seenOps.map((s) => s.op)).toEqual([
            "kernel.boot",
            "kernel.exec",
            "kernel.pty.open",
            "kernel.pty.write",
            "kernel.pty.read",
            "kernel.pty.close",
            "kernel.fs.list",
            "kernel.fs.read",
            "kernel.fs.write",
            "kernel.media.fetch",
            "kernel.smokeTest",
        ]);
        expect(seenOps.every((s) => s.caller === "mcp")).toBe(true);
    });
});

describe("Unified box.* device-first routing", () => {
    let w: ReturnType<typeof makeMcpWorld>;
    beforeEach(async () => {
        w = makeMcpWorld();
        await w.seedKeys();
    });

    it("box_run routes target=auto to device when attached, falls back to cloud when offline or allow_remote_box=false, and respects target=cloud / target=device", async () => {
        // 1. Offline: target=auto falls back to cloud Workbench
        const autoOff = await w.callTool("box_run", { cmd: "echo hi" });
        expect(autoOff.isError).toBeUndefined();
        expect(JSON.parse(autoOff.content[0].text)).toMatchObject({ code: 0, stdout: "from-cloud\n" });
        expect(w.cloudRuns).toHaveLength(1);

        // 2. Offline: target=device fails with 503 offline error (never falls back to cloud)
        const devOff = await w.callTool("box_run", { cmd: "echo hi", target: "device" });
        expect(devOff.isError).toBe(true);
        expect(devOff.content[0].text).toBe(KERNEL_OFFLINE_MESSAGE);
        expect(w.cloudRuns).toHaveLength(1);

        // 3. Online with allow_remote_box=false: target=auto still falls back to cloud
        const wsNoBox = await w.attachAutoResponder(
            () => ({ ok: true, result: { code: 0, stdout: "should-not-run\n", stderr: "", timed_out: false, ms: 1 } }),
            { device_id: "iphone-locked", allow_remote_box: false },
        );
        const autoLocked = await w.callTool("box_run", { cmd: "echo locked", target: "auto" });
        expect(JSON.parse(autoLocked.content[0].text)).toMatchObject({ stdout: "from-cloud\n" });
        expect(w.cloudRuns).toHaveLength(2);
        await w.relay.core.onClose(wsNoBox, 1000);

        // 4. Online with allow_remote_box=true: target=auto routes to device & renders terminal widget!
        const deviceCalls: string[] = [];
        await w.attachAutoResponder((req) => {
            deviceCalls.push(`${req.op}:${String(req.args.cmd)}`);
            return { ok: true, result: { code: 0, stdout: "from-iphone\n", stderr: "", timed_out: false, ms: 17, truncated: false, ram_mb: 199 } };
        });

        const autoOn = await w.callTool("box_run", { cmd: "echo auto" });
        expect(autoOn.isError).toBeUndefined();
        expect(JSON.parse(autoOn.content[0].text)).toEqual({ code: 0, stdout: "from-iphone\n", stderr: "", timed_out: false, ms: 17 });
        expect(TerminalOut.parse(autoOn.structuredContent)).toBeTruthy();
        expect(autoOn.structuredContent).toMatchObject({ view: "terminal", tool: "run", cmd: "echo auto", stdout: "from-iphone\n" });
        expect(w.cloudRuns).toHaveLength(2);

        // 5. Explicit target=device routes to device
        const devOn = await w.callTool("box_run", { cmd: "echo dev", target: "device" });
        expect(JSON.parse(devOn.content[0].text)).toMatchObject({ stdout: "from-iphone\n" });
        expect(deviceCalls).toEqual(["kernel.exec:echo auto", "kernel.exec:echo dev"]);

        // 6. Explicit target=cloud bypasses device and uses Cloudflare Workbench
        const cloudForced = await w.callTool("box_run", { cmd: "echo cloud", target: "cloud" });
        expect(JSON.parse(cloudForced.content[0].text)).toMatchObject({ stdout: "from-cloud\n" });
        expect(w.cloudRuns).toHaveLength(3);
    });

    it("box_pull and box_save stream small files inline (<=256 KiB) and use signed URLs for large files (>256 KiB)", async () => {
        // Seed one small private PNG and one large (>256 KiB) private MP4 in R2 + D1.
        await w.originals.put("originals/SmallPng00000001.png", toStream(TINY_PNG), { httpMetadata: { contentType: "image/png" }, customMetadata: {} });
        w.db.raw
            .prepare(
                `INSERT INTO media_items (id, kind, source, bucket, r2_key, url, name, content_type, bytes, width, height, duration, link, key_id, created_at, visibility, post_key)
                 VALUES (?, 'private', 'upload', 'originals', ?, NULL, 'tiny.png', 'image/png', ?, 1, 1, NULL, NULL, 'key-1', ?, 'private', ?)`,
            )
            .run("SmallPng00000001", "originals/SmallPng00000001.png", TINY_PNG.byteLength, NOW, "SmallPng00000001");

        const bigBytes = new Uint8Array(300_000).fill(9);
        await w.originals.put("originals/BigVideo00000002.mp4", toStream(bigBytes), { httpMetadata: { contentType: "video/mp4" }, customMetadata: {} });
        w.db.raw
            .prepare(
                `INSERT INTO media_items (id, kind, source, bucket, r2_key, url, name, content_type, bytes, width, height, duration, link, key_id, created_at, visibility, post_key)
                 VALUES (?, 'private', 'upload', 'originals', ?, NULL, 'big.mp4', 'video/mp4', ?, 1280, 720, 10, NULL, 'key-1', ?, 'private', ?)`,
            )
            .run("BigVideo00000002", "originals/BigVideo00000002.mp4", bigBytes.byteLength, NOW, "BigVideo00000002");

        const seen: { op: string; args: Record<string, unknown> }[] = [];
        await w.attachAutoResponder((req) => {
            seen.push({ op: req.op, args: req.args });
            if (req.op === "kernel.fs.write") {
                const decoded = Buffer.from(String(req.args.content), "base64");
                return { ok: true, result: { path: req.args.path, bytes_written: decoded.byteLength } };
            }
            if (req.op === "kernel.fs.read") {
                if (req.args.path === "/workspace/small.png") {
                    return { ok: true, result: { path: "/workspace/small.png", bytes: TINY_PNG.byteLength, total_bytes: TINY_PNG.byteLength, eof: true, content: b64(TINY_PNG) } };
                }
                // Large file (>256 KiB): eof=false, head is valid PNG
                return { ok: true, result: { path: req.args.path, bytes: TINY_PNG.byteLength, total_bytes: 500_000, eof: false, content: b64(TINY_PNG) } };
            }
            if (req.op === "kernel.exec") {
                const cmd = String(req.args.cmd);
                if (cmd.includes("/mcp/upload/")) {
                    return {
                        ok: true,
                        result: {
                            code: 0,
                            stdout: JSON.stringify({ item: { id: "UploadedBig00001", bytes: 500_000 }, id: null, public_url: null }),
                            stderr: "",
                            timed_out: false,
                            ms: 210,
                        },
                    };
                }
                return { ok: true, result: { code: 0, stdout: `${bigBytes.byteLength}\n`, stderr: "", timed_out: false, ms: 95 } };
            }
            return { ok: false, error: { code: "error.kernel.unexpected", message: req.op } };
        });

        // 1. Small box_pull -> inline kernel.fs.write (base64)
        const pulledSmall = await w.callTool("box_pull", { id: "SmallPng00000001", target: "device" });
        expect(pulledSmall.isError).toBeUndefined();
        expect(JSON.parse(pulledSmall.content[0].text)).toMatchObject({ files: [{ path: "SmallPng00000001.png", bytes: TINY_PNG.byteLength }] });
        expect(seen[0]).toMatchObject({ op: "kernel.fs.write", args: { path: "/workspace/SmallPng00000001.png", encoding: "base64", content: b64(TINY_PNG) } });

        // 2. Large box_pull -> signed /mcp/media/<token> curl via kernel.exec targeting /mnt/io/... (no huge WS frame)
        const pulledBig = await w.callTool("box_pull", { id: "BigVideo00000002", target: "device" });
        expect(pulledBig.isError).toBeUndefined();
        expect(JSON.parse(pulledBig.content[0].text)).toMatchObject({ files: [{ path: "BigVideo00000002.mp4", bytes: bigBytes.byteLength }] });
        expect(seen[1]?.op).toBe("kernel.exec");
        expect(String(seen[1]?.args.cmd)).toContain(`${API}/mcp/media/`);
        expect(String(seen[1]?.args.cmd)).toContain("'/mnt/io/BigVideo00000002.mp4'");
        expect(String(seen[1]?.args.cmd)).not.toContain("/workspace/");

        // 3. Small box_save -> kernel.fs.read (/workspace/...) + inline studioUpload
        const savedSmall = await w.callTool("box_save", { path: "small.png", title: "tiny pic", target: "device" });
        expect(savedSmall.isError).toBeUndefined();
        expect(JSON.parse(savedSmall.content[0].text)).toMatchObject({ post_id: expect.any(String), kind: "image", bytes: TINY_PNG.byteLength });
        expect(seen[2]).toMatchObject({ op: "kernel.fs.read", args: { path: "/workspace/small.png" } });

        // 4. Large box_save -> kernel.fs.read (/workspace/..., eof: false) + signed /mcp/upload/<token> curl targeting /mnt/io/...
        const savedBig = await w.callTool("box_save", { path: "big.png", title: "big pic", target: "device" });
        expect(savedBig.isError).toBeUndefined();
        expect(JSON.parse(savedBig.content[0].text)).toEqual({
            post_id: "UploadedBig00001",
            kind: "image",
            bytes: 500_000,
            processing: false,
            public_url: null,
        });
        expect(seen[3]).toMatchObject({ op: "kernel.fs.read", args: { path: "/workspace/big.png" } });
        expect(String(seen[seen.length - 1]?.args.cmd)).toContain(`${API}/mcp/upload/`);
        expect(String(seen[seen.length - 1]?.args.cmd)).toContain("--data-binary @'/mnt/io/big.png'");
        expect(String(seen[seen.length - 1]?.args.cmd)).not.toContain("/workspace/");

        // 5. Large box_save with non-/workspace absolute path leaves /mnt/library/... untouched in curl
        const savedLib = await w.callTool("box_save", { path: "/mnt/library/clip.png", title: "lib pic", target: "device" });
        expect(savedLib.isError).toBeUndefined();
        expect(String(seen[seen.length - 1]?.args.cmd)).toContain("--data-binary @'/mnt/library/clip.png'");
    });
});

describe("HTTP /unkernel/manifest and /unkernel/assets/:name R2 hosting routes", () => {
    let w: ReturnType<typeof makeMcpWorld>;
    beforeEach(async () => {
        w = makeMcpWorld();
        await w.seedKeys();
    });

    const authHeaders = { authorization: `Api-Key ${CLIENT_KEY}` };
    const sessionHeaders = { authorization: `Api-Key ${SESSION_KEY}` };

    it("GET /unkernel/manifest requires Api-Key auth, returns 404 when unpublished, 200 with ETag + Cache-Control when published, and 304 on matching If-None-Match", async () => {
        // Missing auth -> 401
        const anon = await handleRequest(new Request(`${API}/unkernel/manifest`), w.env, w.container, { now: () => NOW });
        expect(anon.status).toBe(401);

        // Service credential rejected (auth: "key" returns 404 for library service)
        const svc = await handleRequest(
            new Request(`${API}/unkernel/manifest`, { headers: { "x-cobalt-service": INTERNAL } }),
            w.env,
            w.container,
            { now: () => NOW },
        );
        expect(svc.status).toBe(404);

        // Unpublished -> 404 error.unkernel.no_manifest
        const missing = await handleRequest(
            new Request(`${API}/unkernel/manifest`, { headers: authHeaders }),
            w.env,
            w.container,
            { now: () => NOW },
        );
        expect(missing.status).toBe(404);
        expect(await missing.json()).toEqual({ status: "error", error: { code: "error.unkernel.no_manifest" } });

        // Publish manifest into ORIGINALS
        const manifestObj = {
            version: "2026.12.10-abcdef1",
            updated_at: "2026-12-10T10:00:00Z",
            images: [
                {
                    name: "alpine-cobalt.erofs",
                    profile: "full",
                    bytes: 170_000_000,
                    sha256: "a".repeat(64),
                    url: "/unkernel/assets/alpine-cobalt.erofs",
                    includes_agent: true,
                    agent_cli: "fx",
                },
            ],
        };
        const manifestBytes = new TextEncoder().encode(JSON.stringify(manifestObj));
        await w.originals.put("unkernel/manifest.json", toStream(manifestBytes), {
            httpMetadata: { contentType: "application/json" },
            customMetadata: {},
        });

        const res = await handleRequest(
            new Request(`${API}/unkernel/manifest`, { headers: sessionHeaders }),
            w.env,
            w.container,
            { now: () => NOW },
        );
        expect(res.status).toBe(200);
        expect(res.headers.get("content-type")).toBe("application/json");
        expect(res.headers.get("cache-control")).toBe("private, no-cache");
        const etag = res.headers.get("etag");
        expect(etag).toBeTruthy();
        expect(await res.json()).toEqual(manifestObj);

        // Conditional If-None-Match -> 304 Not Modified
        const notMod = await handleRequest(
            new Request(`${API}/unkernel/manifest`, { headers: { ...authHeaders, "if-none-match": etag! } }),
            w.env,
            w.container,
            { now: () => NOW },
        );
        expect(notMod.status).toBe(304);
        expect(notMod.headers.get("etag")).toBe(etag);
        expect(notMod.headers.get("cache-control")).toBe("private, no-cache");
    });

    it("GET and HEAD /unkernel/assets/:name validate filenames, return 404 when missing, stream 200/206 Range + ETag/304 + 416 unsatisfiable range", async () => {
        // Missing auth -> 401
        const anon = await handleRequest(new Request(`${API}/unkernel/assets/alpine-cobalt.erofs`), w.env, w.container, { now: () => NOW });
        expect(anon.status).toBe(401);

        // Invalid asset names -> 400 error.unkernel.invalid_asset
        for (const bad of ["bad.txt", "UPPER.erofs", ".hidden.erofs", "foo..bar.erofs", "noext", "a%2Fb.erofs"]) {
            const badGet = await handleRequest(
                new Request(`${API}/unkernel/assets/${bad}`, { headers: authHeaders }),
                w.env,
                w.container,
                { now: () => NOW },
            );
            expect(badGet.status, bad).toBe(400);
            expect(await badGet.json(), bad).toEqual({ status: "error", error: { code: "error.unkernel.invalid_asset" } });

            const badHead = await handleRequest(
                new Request(`${API}/unkernel/assets/${bad}`, { method: "HEAD", headers: authHeaders }),
                w.env,
                w.container,
                { now: () => NOW },
            );
            expect(badHead.status, `HEAD ${bad}`).toBe(400);
            expect(await badHead.text()).toBe("");
        }

        // Valid asset name not yet uploaded -> 404 error.unkernel.asset_not_found
        const notFound = await handleRequest(
            new Request(`${API}/unkernel/assets/alpine-cobalt.erofs`, { headers: authHeaders }),
            w.env,
            w.container,
            { now: () => NOW },
        );
        expect(notFound.status).toBe(404);
        expect(await notFound.json()).toEqual({ status: "error", error: { code: "error.unkernel.asset_not_found" } });

        // Seed binary payload for both .erofs and .wasm assets
        const payload = new Uint8Array(1024);
        for (let i = 0; i < payload.length; i++) payload[i] = i & 0xff;
        await w.originals.put("unkernel/alpine-cobalt.erofs", toStream(payload), {
            httpMetadata: { contentType: "application/octet-stream" },
            customMetadata: {},
        });
        const wasmBytes = new Uint8Array([0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00]);
        await w.originals.put("unkernel/kernel.wasm", toStream(wasmBytes), {
            httpMetadata: { contentType: "application/wasm" },
            customMetadata: {},
        });

        // HEAD -> 200 with metadata and empty body (1 R2 head, 0 R2 gets)
        const headsBeforeHead = w.originals.heads.length;
        const getsBeforeHead = w.originals.gets.length;
        const headRes = await handleRequest(
            new Request(`${API}/unkernel/assets/alpine-cobalt.erofs`, { method: "HEAD", headers: authHeaders }),
            w.env,
            w.container,
            { now: () => NOW },
        );
        expect(headRes.status).toBe(200);
        expect(headRes.headers.get("content-type")).toBe("application/octet-stream");
        expect(headRes.headers.get("content-length")).toBe("1024");
        expect(headRes.headers.get("accept-ranges")).toBe("bytes");
        const etag = headRes.headers.get("etag");
        expect(etag).toBeTruthy();
        expect(await headRes.arrayBuffer()).toEqual(new ArrayBuffer(0));
        expect(w.originals.heads.length - headsBeforeHead).toBe(1);
        expect(w.originals.gets.length).toBe(getsBeforeHead);

        // Full unconditional GET -> 200 with exact bytes in 1 R2 get (0 R2 heads)
        const headsBeforeFull = w.originals.heads.length;
        const getsBeforeFull = w.originals.gets.length;
        const fullRes = await handleRequest(
            new Request(`${API}/unkernel/assets/alpine-cobalt.erofs`, { headers: sessionHeaders }),
            w.env,
            w.container,
            { now: () => NOW },
        );
        expect(fullRes.status).toBe(200);
        expect(fullRes.headers.get("content-type")).toBe("application/octet-stream");
        expect(fullRes.headers.get("content-length")).toBe("1024");
        expect(fullRes.headers.get("accept-ranges")).toBe("bytes");
        expect(fullRes.headers.get("etag")).toBe(etag);
        expect(new Uint8Array(await fullRes.arrayBuffer())).toEqual(payload);
        expect(w.originals.heads.length - headsBeforeFull).toBe(0);
        expect(w.originals.gets.length - getsBeforeFull).toBe(1);

        // .wasm asset also streams as application/octet-stream
        const wasmRes = await handleRequest(
            new Request(`${API}/unkernel/assets/kernel.wasm`, { headers: authHeaders }),
            w.env,
            w.container,
            { now: () => NOW },
        );
        expect(wasmRes.status).toBe(200);
        expect(wasmRes.headers.get("content-type")).toBe("application/octet-stream");
        expect(new Uint8Array(await wasmRes.arrayBuffer())).toEqual(wasmBytes);

        // Range GET (closed start-end) -> 206 Partial Content (uses head + ranged get)
        const headsBeforeRange = w.originals.heads.length;
        const getsBeforeRange = w.originals.gets.length;
        const rangeRes = await handleRequest(
            new Request(`${API}/unkernel/assets/alpine-cobalt.erofs`, {
                headers: { ...authHeaders, range: "bytes=100-199" },
            }),
            w.env,
            w.container,
            { now: () => NOW },
        );
        expect(rangeRes.status).toBe(206);
        expect(rangeRes.headers.get("content-range")).toBe("bytes 100-199/1024");
        expect(rangeRes.headers.get("content-length")).toBe("100");
        expect(rangeRes.headers.get("accept-ranges")).toBe("bytes");
        expect(rangeRes.headers.get("etag")).toBe(etag);
        expect(new Uint8Array(await rangeRes.arrayBuffer())).toEqual(payload.slice(100, 200));
        expect(w.originals.heads.length - headsBeforeRange).toBe(1);
        expect(w.originals.gets.length - getsBeforeRange).toBe(1);

        // Open-ended resume Range GET (bytes=512-) -> 206 Partial Content
        const resumeRes = await handleRequest(
            new Request(`${API}/unkernel/assets/alpine-cobalt.erofs`, {
                headers: { ...authHeaders, range: "bytes=512-" },
            }),
            w.env,
            w.container,
            { now: () => NOW },
        );
        expect(resumeRes.status).toBe(206);
        expect(resumeRes.headers.get("content-range")).toBe("bytes 512-1023/1024");
        expect(resumeRes.headers.get("content-length")).toBe("512");
        expect(new Uint8Array(await resumeRes.arrayBuffer())).toEqual(payload.slice(512));

        // Unsatisfiable Range -> 416 with Content-Range bytes */1024
        const badRange = await handleRequest(
            new Request(`${API}/unkernel/assets/alpine-cobalt.erofs`, {
                headers: { ...authHeaders, range: "bytes=2000-3000" },
            }),
            w.env,
            w.container,
            { now: () => NOW },
        );
        expect(badRange.status).toBe(416);
        expect(badRange.headers.get("content-range")).toBe("bytes */1024");
        expect(badRange.headers.get("accept-ranges")).toBe("bytes");
        expect(await badRange.json()).toEqual({ status: "error", error: { code: "error.unkernel.bad_range" } });

        // If-None-Match (exact and weak ETag) -> 304 Not Modified without calling R2 get
        const getsBefore304 = w.originals.gets.length;
        const notMod = await handleRequest(
            new Request(`${API}/unkernel/assets/alpine-cobalt.erofs`, {
                headers: { ...authHeaders, "if-none-match": `W/${etag}` },
            }),
            w.env,
            w.container,
            { now: () => NOW },
        );
        expect(notMod.status).toBe(304);
        expect(notMod.headers.get("etag")).toBe(etag);
        expect(w.originals.gets.length).toBe(getsBefore304);
    });
});
