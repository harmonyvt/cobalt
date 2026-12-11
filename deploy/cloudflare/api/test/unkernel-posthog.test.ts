// Privacy-safe PostHog telemetry tests for Unkernel, DeviceKernelRelay, R2 rootfs hosting, and unified box.* routing.
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { createFakeD1, type FakeD1 } from "../../test-support/d1-sqlite";
import {
    KERNEL_CANCELLED_CODE,
    KERNEL_DISCONNECTED_CODE,
    KERNEL_OFFLINE_CODE,
    KERNEL_TIMEOUT_CODE,
    KernelRelayCore,
    type RelaySocket,
    type RelayStorage,
} from "../src/kernel-relay-core";
import { hashKey } from "../src/keys";
import { type McpCaller } from "../src/mcp";
import { serveMcpRequest } from "../src/mcp-app/server";
import {
    boxRouteEvent,
    kernelRelayEvent,
    unkernelAssetEvent,
    type KernelRelayStage,
} from "../src/posthog";
import { forCall } from "../src/registry/context";
import { opBase, REGISTRY, runOp } from "../src/registry/index";
import { boxRunOp } from "../src/registry/ops/box";
import type { BoxRun } from "../src/workbench-core";
import { handleRequest, type WorkerEnv } from "../src/worker";
import { withBatch } from "./d1-batch";
import { fixedLengthPair, MemoryMedia, MemoryOriginals } from "./studio-fakes";

const API = "https://api.capybaraharmony.com";
const MEDIA = "https://media.capybaraharmony.com/";
const SHARE = "https://share.capybaraharmony.com/";
const CLIENT_KEY = "0b5f2c3e-6c1a-4f5e-9a57-1d0e6c9f2a11";
const INTERNAL = "9d3a1c6e-2f4b-4c8d-8e7a-5b1f0a2c3d4e";
const SESSION_ID = "019a8ff2-7e99-7000-8000-e0457f33a638";
const INSTALL_ID = "11112222-3333-4444-8555-666677778888";
const NOW = 1_800_000_000_000;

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

// ---- 1. PostHog helper sanitization & secret redaction ----------------------------------------------------------------

describe("unkernel / kernel_relay / box_route PostHog event helpers", () => {
    it("sanitizes flat primitives, drops nested/null/undefined/non-string arrays, clips strings, and redacts Api-Key/Bearer", () => {
        const longStr = "x".repeat(400);
        const kr = kernelRelayEvent("connected", Date.UTC(2026, 11, 10), {
            stage: "hijacked",
            platform: "ios",
            memory_cap_mb: 384,
            allow_remote_box: true,
            nil: null,
            undef: undefined,
            nan: Number.NaN,
            inf: Number.POSITIVE_INFINITY,
            nested: { secret: "nope" },
            mixed_arr: ["ok", 42],
            num_arr: [1, 2, 3],
            str_arr: ["exec", "Bearer eyJsecret.jwt.token", "Api-Key 0b5f2c3e-6c1a-4f5e-9a57-1d0e6c9f2a11"],
            msg_key: "failed with Api-Key 0b5f2c3e-6c1a-4f5e-9a57-1d0e6c9f2a11 in header",
            msg_auth: "auth Bearer super_secret_token_999 rejected",
            msg_label: "missing api-key or bearer",
            long: longStr,
        });

        expect(kr.event).toBe("kernel_relay");
        expect(kr.distinct_id).toBe("owner");
        expect(kr.timestamp).toBe("2026-12-10T00:00:00.000Z");
        expect(kr.properties).toMatchObject({
            $lib: "capystore-worker",
            stage: "connected",
            platform: "ios",
            memory_cap_mb: 384,
            allow_remote_box: true,
        });
        expect(kr.properties).not.toHaveProperty("nil");
        expect(kr.properties).not.toHaveProperty("undef");
        expect(kr.properties).not.toHaveProperty("nan");
        expect(kr.properties).not.toHaveProperty("inf");
        expect(kr.properties).not.toHaveProperty("nested");
        expect(kr.properties).not.toHaveProperty("mixed_arr");
        expect(kr.properties).not.toHaveProperty("num_arr");
        expect(String(kr.properties.long)).toHaveLength(200);

        const serialized = JSON.stringify(kr);
        expect(serialized).not.toMatch(/api-key/i);
        expect(serialized).not.toMatch(/bearer/i);
        expect(serialized).not.toContain("0b5f2c3e-6c1a-4f5e-9a57-1d0e6c9f2a11");
        expect(serialized).not.toContain("super_secret_token_999");
        expect(serialized).not.toContain("eyJsecret.jwt.token");
    });

    it("builds box_route and unkernel_asset events with flat sanitized properties", () => {
        const br = boxRouteEvent(NOW, {
            op: "box.run",
            requested_target: "auto",
            actual_target: "device",
            transfer_mode: "none",
            ms: 25,
            ok: true,
            extra: { nested: true },
            leak: "Authorization: Bearer tok_12345",
        });
        expect(br.event).toBe("box_route");
        expect(br.distinct_id).toBe("owner");
        expect(br.properties).toMatchObject({
            op: "box.run",
            requested_target: "auto",
            actual_target: "device",
            transfer_mode: "none",
            ms: 25,
            ok: true,
        });
        expect(br.properties).not.toHaveProperty("extra");
        expect(JSON.stringify(br)).not.toContain("tok_12345");
        expect(JSON.stringify(br)).not.toMatch(/bearer/i);

        const ua = unkernelAssetEvent(NOW, {
            op: "asset",
            asset_name: "alpine-cobalt.erofs",
            method: "GET",
            status: 206,
            is_range: true,
            content_length_bytes: 100,
            ttfb_ms: 8,
            surface: "app",
            ok: true,
            $session_id: SESSION_ID,
            bad_arr: [{ a: 1 }],
            bad_str: "Api-Key: secret_abc",
        });
        expect(ua.event).toBe("unkernel_asset");
        expect(ua.distinct_id).toBe("owner");
        expect(ua.properties).toMatchObject({
            op: "asset",
            asset_name: "alpine-cobalt.erofs",
            method: "GET",
            status: 206,
            is_range: true,
            content_length_bytes: 100,
            ttfb_ms: 8,
            surface: "app",
            ok: true,
            $session_id: SESSION_ID,
        });
        expect(ua.properties).not.toHaveProperty("bad_arr");
        expect(JSON.stringify(ua)).not.toContain("secret_abc");
        expect(JSON.stringify(ua)).not.toMatch(/api-key/i);
    });
});

// ---- 2. KernelRelayCore telemetry events ------------------------------------------------------------------------------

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

function makeRelayWithTelemetry(startNow = 10_000, onTelemetryOverride?: (stage: KernelRelayStage, detail: Record<string, unknown>) => void) {
    let now = startNow;
    let seq = 0;
    const sockets = new Set<FakeSocket>();
    const storage = new MemoryRelayStorage();
    const timers = new Map<number, { fn: () => void; at: number }>();
    let timerId = 0;
    const telemetry: { stage: KernelRelayStage; detail: Record<string, unknown> }[] = [];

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
        onTelemetry: onTelemetryOverride ?? ((stage, detail) => telemetry.push({ stage, detail })),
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
            rootfs_profile: string;
            memory_cap_mb: number;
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
                name: overrides.name ?? "Harmony's Secret Personal iPhone",
                platform: overrides.platform ?? "ios",
                vm_state: "running",
                rootfs_profile: overrides.rootfs_profile ?? "workbench",
                rootfs_ver: "2026.12.1",
                ram_mb: 192,
                memory_cap_mb: overrides.memory_cap_mb ?? 384,
                capabilities: ["exec", "pty", "fs", "media"],
                ...(overrides.allow_remote_box !== undefined ? { allow_remote_box: overrides.allow_remote_box } : {}),
            }),
        );
        return ws;
    };

    return {
        core,
        telemetry,
        advance,
        setNow: (v: number) => {
            now = v;
        },
        connectDevice,
    };
}

describe("KernelRelayCore telemetry", () => {
    it("emits offline, connected, rpc (ok + device error), rpc_timeout, rpc_cancelled, and disconnected without PII", async () => {
        const h = makeRelayWithTelemetry(10_000);

        // 1. Offline RPC dispatch
        const off = await h.core.call({ op: "kernel.exec", args: { cmd: "cat /etc/shadow" } });
        expect(off.status).toBe(503);
        expect(h.telemetry.at(-1)).toEqual({
            stage: "offline",
            detail: { op: "kernel.exec" },
        });

        // 2. Connect device (fresh)
        const ws1 = await h.connectDevice({
            device_id: "iphone-16-pro",
            name: "Harmony's Secret Personal iPhone",
            platform: "ios",
            rootfs_profile: "workbench",
            memory_cap_mb: 384,
            allow_remote_box: true,
        });
        expect(h.telemetry.at(-1)).toEqual({
            stage: "connected",
            detail: {
                platform: "ios",
                rootfs_profile: "workbench",
                memory_cap_mb: 384,
                allow_remote_box: true,
                replaced_stale: false,
            },
        });
        expect(JSON.stringify(h.telemetry)).not.toContain("Harmony's Secret Personal iPhone");
        expect(JSON.stringify(h.telemetry)).not.toContain("cat /etc/shadow");

        // 3. Successful RPC
        const pOk = h.core.call({ op: "kernel.exec", args: { cmd: "echo top_secret_cmd" } });
        h.advance(45);
        await h.core.onMessage(ws1, JSON.stringify({ t: "res", id: "req-1", ok: true, result: { code: 0, stdout: "top_secret_out" } }));
        expect((await pOk).status).toBe(200);
        expect(h.telemetry.at(-1)).toEqual({
            stage: "rpc",
            detail: { op: "kernel.exec", ok: true, ms: 45 },
        });

        // 4. Device error RPC
        const pErr = h.core.call({ op: "kernel.fs.read", args: { path: "/secret/file.txt" } });
        h.advance(12);
        await h.core.onMessage(
            ws1,
            JSON.stringify({ t: "res", id: "req-2", ok: false, error: { code: "error.kernel.not_found", message: "missing" } }),
        );
        expect((await pErr).status).toBe(404);
        expect(h.telemetry.at(-1)).toEqual({
            stage: "rpc",
            detail: { op: "kernel.fs.read", ok: false, ms: 12, error_code: "error.kernel.not_found" },
        });

        // 5. RPC timeout
        const pTimeout = h.core.call({ op: "kernel.exec", args: { cmd: "sleep 99" }, timeout_ms: 5_000 });
        h.advance(5_000);
        expect((await pTimeout).status).toBe(504);
        expect(h.telemetry.at(-1)).toEqual({
            stage: "rpc_timeout",
            detail: { op: "kernel.exec", ok: false, ms: 5_000, error_code: KERNEL_TIMEOUT_CODE },
        });

        // 6. RPC cancelled via AbortSignal
        const ac = new AbortController();
        const pCancel = h.core.call({ op: "kernel.pty.read", args: { session_id: "p1" }, timeout_ms: 30_000 }, ac.signal);
        h.advance(120);
        ac.abort();
        expect((await pCancel).status).toBe(504);
        expect(h.telemetry.at(-1)).toEqual({
            stage: "rpc_cancelled",
            detail: { op: "kernel.pty.read", ok: false, ms: 120, error_code: KERNEL_CANCELLED_CODE },
        });

        // 7. Reconnect same device_id replaces stale socket
        h.advance(1_000);
        const ws2 = await h.connectDevice({ device_id: "iphone-16-pro", platform: "ios", rootfs_profile: "full", memory_cap_mb: 512, allow_remote_box: false });
        expect(h.telemetry.at(-1)).toEqual({
            stage: "connected",
            detail: {
                platform: "ios",
                rootfs_profile: "full",
                memory_cap_mb: 512,
                allow_remote_box: false,
                replaced_stale: true,
            },
        });

        // 8. Unclean disconnect with 2 in-flight calls + session_ms
        const pInFlight1 = h.core.call({ op: "kernel.exec", args: { cmd: "sleep 1" } });
        const pInFlight2 = h.core.call({ op: "kernel.smokeTest", args: {} });
        h.advance(3_500);
        await h.core.onClose(ws2, 1006, false);
        expect((await pInFlight1).body).toMatchObject({ error: KERNEL_DISCONNECTED_CODE });
        expect((await pInFlight2).body).toMatchObject({ error: KERNEL_DISCONNECTED_CODE });
        expect(h.telemetry.at(-1)).toEqual({
            stage: "disconnected",
            detail: {
                code: 1006,
                was_clean: false,
                in_flight_cancelled: 2,
                session_ms: 3_500,
            },
        });

        // 9. Clean close & onError
        const ws3 = await h.connectDevice({ device_id: "mac-studio", platform: "macos" });
        h.advance(750);
        await h.core.onClose(ws3, 1000, true);
        expect(h.telemetry.at(-1)).toEqual({
            stage: "disconnected",
            detail: { code: 1000, was_clean: true, in_flight_cancelled: 0, session_ms: 750 },
        });

        const ws4 = await h.connectDevice({ device_id: "mac-mini", platform: "macos" });
        h.advance(200);
        await h.core.onError(ws4);
        expect(h.telemetry.at(-1)).toEqual({
            stage: "disconnected",
            detail: { code: 1011, was_clean: false, in_flight_cancelled: 0, session_ms: 200 },
        });

        // Zero leak check across all emitted relay telemetry
        const all = JSON.stringify(h.telemetry);
        expect(all).not.toContain("top_secret_cmd");
        expect(all).not.toContain("top_secret_out");
        expect(all).not.toContain("/secret/file.txt");
        expect(all).not.toContain("Harmony's Secret Personal iPhone");
    });

    it("never breaks relay behavior when onTelemetry throws", async () => {
        const h = makeRelayWithTelemetry(1_000, () => {
            throw new Error("boom");
        });
        const ws = await h.connectDevice({ device_id: "dev-1" });
        const p = h.core.call({ op: "kernel.exec", args: { cmd: "id" } });
        await h.core.onMessage(ws, JSON.stringify({ t: "res", id: "req-1", ok: true, result: { code: 0 } }));
        expect((await p).status).toBe(200);
        await h.core.onClose(ws, 1000);
    });
});

// ---- 3 & 4. Integration harness for box.* and /unkernel/* PostHog events ----------------------------------------------

type CapturedEvent = { event: string; distinct_id: string; timestamp: string; properties: Record<string, unknown> };

function makeTelemetryWorld(posthogToken: string | null = "phc_test_token") {
    const db: FakeD1 = withBatch(createFakeD1());
    const originals = new MemoryOriginals();
    const media = new MemoryMedia();
    const relay = makeRelayWithTelemetry(NOW);
    const kept: Promise<unknown>[] = [];
    const posthogBatches: CapturedEvent[][] = [];

    vi.stubGlobal("fetch", async (url: string, init?: RequestInit) => {
        if (String(url).includes("/batch/")) {
            const parsed = JSON.parse(String(init?.body ?? "{}")) as { batch?: CapturedEvent[] };
            posthogBatches.push(parsed.batch ?? []);
            return new Response("{}", { status: 200 });
        }
        return new Response("unexpected fetch", { status: 500 });
    });

    const cloudRuns: string[] = [];
    const cloudWrites: { name: string; size: number }[] = [];
    const workbench = {
        idFromName: () => "main",
        get: () => ({
            async run(_thread: string, cmd: string): Promise<BoxRun> {
                cloudRuns.push(cmd);
                return { code: 0, stdout: "cloud-secret-stdout\n", stderr: "", timed_out: false, ms: 30 };
            },
            async stat() {
                return { size: TINY_PNG.byteLength, head: [...TINY_PNG] };
            },
            async read() {
                return toStream(TINY_PNG);
            },
            async write(_thread: string, name: string, body: ReadableStream<Uint8Array>) {
                const reader = body.getReader();
                let size = 0;
                for (;;) {
                    const { done, value } = await reader.read();
                    if (done) break;
                    if (value) size += value.byteLength;
                }
                cloudWrites.push({ name, size });
                return { size };
            },
        }),
    };

    const relayNamespace = {
        idFromName: () => ({ name: "main" }),
        get: () => ({
            fetch: (request: Request) => relay.core.handleHttp(request),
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
        KERNEL_RELAY: relayNamespace as unknown as DurableObjectNamespace,
        ...(posthogToken !== null ? { POSTHOG_PROJECT_TOKEN: posthogToken } : {}),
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
    };

    const callerFor = (headers?: Record<string, string>): McpCaller => {
        const base = opBase(
            env,
            container,
            {
                now: () => NOW,
                sleep: async () => {},
                fixedLength: fixedLengthPair,
                waitUntil: (p: Promise<unknown>) => void kept.push(p),
            } as never,
            REGISTRY,
        );
        const req = headers ? new Request(`${API}/mcp`, { method: "POST", headers }) : undefined;
        return { ctx: forCall(base, { keyId: "key-1", caller: "key", ...(req ? { request: req } : {}) }), clientKeyId: "key-1", origin: API };
    };

    let rpcId = 1;
    const callTool = async (name: string, args: Record<string, unknown> = {}, headers?: Record<string, string>) => {
        const body = { jsonrpc: "2.0", id: rpcId++, method: "tools/call", params: { name, arguments: args } };
        const res = await serveMcpRequest(
            REGISTRY,
            callerFor(headers),
            new Request(`${API}/mcp`, { method: "POST", headers: { "content-type": "application/json", ...headers }, body: JSON.stringify(body) }),
            body,
        );
        return ((await res.json()) as any).result;
    };

    const attachAutoResponder = async (
        responder: (req: { id: string; op: string; args: Record<string, unknown> }) =>
            | { ok: true; result: unknown }
            | { ok: false; error: { code: string; message: string } },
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

    const flush = async () => {
        await Promise.all(kept.splice(0));
    };

    const eventsOf = (eventName: string): CapturedEvent[] => posthogBatches.flat().filter((e) => e.event === eventName);

    const httpGet = (path: string, headers: Record<string, string> = {}, method: "GET" | "HEAD" = "GET") =>
        handleRequest(
            new Request(`${API}${path}`, { method, headers: { authorization: `Api-Key ${CLIENT_KEY}`, ...headers } }),
            env,
            container,
            { now: () => NOW, waitUntil: (p) => void kept.push(p) },
        );

    return {
        db,
        originals,
        relay,
        env,
        container,
        kept,
        posthogBatches,
        cloudRuns,
        cloudWrites,
        seedKeys,
        callTool,
        attachAutoResponder,
        flush,
        eventsOf,
        httpGet,
    };
}

describe("box.run / box.pull / box.save PostHog box_route telemetry", () => {
    afterEach(() => vi.unstubAllGlobals());

    let w: ReturnType<typeof makeTelemetryWorld>;
    beforeEach(async () => {
        w = makeTelemetryWorld("phc_test_token");
        await w.seedKeys();
    });

    it("emits box_route across auto->cloud fallback, remote_box_disabled, no_relay, explicit device offline, device success, and cloud forced without leaking commands", async () => {
        // 1. Offline: target=auto -> falls back to cloud (fallback_reason: offline)
        const r1 = await w.callTool("box_run", { cmd: "echo super_secret_cmd_1" });
        expect(r1.isError).toBeUndefined();

        // 2. Offline: target=device -> 503 error (actual_target: none, fallback_reason: offline)
        const r2 = await w.callTool("box_run", { cmd: "echo super_secret_cmd_2", target: "device" });
        expect(r2.isError).toBe(true);

        // 3. Online with allow_remote_box=false: target=auto -> cloud (fallback_reason: remote_box_disabled)
        const wsLocked = await w.attachAutoResponder(
            () => ({ ok: true, result: { code: 0, stdout: "nope", stderr: "", timed_out: false, ms: 1 } }),
            { device_id: "locked-phone", allow_remote_box: false },
        );
        const r3 = await w.callTool("box_run", { cmd: "echo super_secret_cmd_3", target: "auto" });
        expect(r3.isError).toBeUndefined();
        await w.relay.core.onClose(wsLocked, 1000, true);

        // 4. Online with allow_remote_box=true: target=auto -> device success
        await w.attachAutoResponder(() => ({
            ok: true,
            result: { code: 0, stdout: "device-secret-stdout\n", stderr: "device-secret-stderr", timed_out: false, ms: 15 },
        }));
        const r4 = await w.callTool(
            "box_run",
            { cmd: "echo super_secret_cmd_4" },
            { "x-capy-session": SESSION_ID, "x-capy-install": INSTALL_ID, "x-capy-client": "ios" },
        );
        expect(r4.isError).toBeUndefined();

        // 5. Explicit target=cloud while device online -> cloud, no fallback_reason
        const r5 = await w.callTool("box_run", { cmd: "echo super_secret_cmd_5", target: "cloud" });
        expect(r5.isError).toBeUndefined();

        // 6. Unbound KERNEL_RELAY -> cloud (fallback_reason: no_relay)
        delete w.env.KERNEL_RELAY;
        const r6 = await w.callTool("box_run", { cmd: "echo super_secret_cmd_6", target: "auto" });
        expect(r6.isError).toBeUndefined();

        await w.flush();
        const evs = w.eventsOf("box_route");
        expect(evs).toHaveLength(6);

        expect(evs[0]!.properties).toMatchObject({
            op: "box.run",
            requested_target: "auto",
            actual_target: "cloud",
            fallback_reason: "offline",
            transfer_mode: "none",
            ok: true,
            surface: "mcp",
        });
        expect(evs[0]!.properties.thread).toEqual(expect.any(String));

        expect(evs[1]!.properties).toMatchObject({
            op: "box.run",
            requested_target: "device",
            actual_target: "none",
            fallback_reason: "offline",
            transfer_mode: "none",
            ok: false,
            error_code: KERNEL_OFFLINE_CODE,
            surface: "mcp",
        });

        expect(evs[2]!.properties).toMatchObject({
            op: "box.run",
            requested_target: "auto",
            actual_target: "cloud",
            fallback_reason: "remote_box_disabled",
            transfer_mode: "none",
            ok: true,
        });

        expect(evs[3]!.properties).toMatchObject({
            op: "box.run",
            requested_target: "auto",
            actual_target: "device",
            transfer_mode: "none",
            ok: true,
            surface: "mcp",
        });
        expect(evs[3]!.properties).not.toHaveProperty("fallback_reason");

        expect(evs[4]!.properties).toMatchObject({
            op: "box.run",
            requested_target: "cloud",
            actual_target: "cloud",
            transfer_mode: "none",
            ok: true,
        });
        expect(evs[4]!.properties).not.toHaveProperty("fallback_reason");

        expect(evs[5]!.properties).toMatchObject({
            op: "box.run",
            requested_target: "auto",
            actual_target: "cloud",
            fallback_reason: "no_relay",
            transfer_mode: "none",
            ok: true,
        });

        // Assert zero command / stdout / stderr / device name leaks
        const raw = JSON.stringify(evs);
        expect(raw).not.toContain("super_secret_cmd");
        expect(raw).not.toContain("cloud-secret-stdout");
        expect(raw).not.toContain("device-secret-stdout");
        expect(raw).not.toContain("device-secret-stderr");
        expect(raw).not.toContain("Harmony's Secret Personal iPhone");
    });

    it("emits box_route for box.pull and box.save distinguishing inline vs signed_url transfers without leaking paths or bodies", async () => {
        await w.originals.put("originals/SmallPng00000001.png", toStream(TINY_PNG), { httpMetadata: { contentType: "image/png" }, customMetadata: {} });
        w.db.raw
            .prepare(
                `INSERT INTO media_items (id, kind, source, bucket, r2_key, url, name, content_type, bytes, width, height, duration, link, key_id, created_at, visibility, post_key)
                 VALUES (?, 'private', 'upload', 'originals', ?, NULL, 'secret-tiny.png', 'image/png', ?, 1, 1, NULL, NULL, 'key-1', ?, 'private', ?)`,
            )
            .run("SmallPng00000001", "originals/SmallPng00000001.png", TINY_PNG.byteLength, NOW, "SmallPng00000001");

        const bigBytes = new Uint8Array(300_000).fill(7);
        await w.originals.put("originals/BigVideo00000002.mp4", toStream(bigBytes), { httpMetadata: { contentType: "video/mp4" }, customMetadata: {} });
        w.db.raw
            .prepare(
                `INSERT INTO media_items (id, kind, source, bucket, r2_key, url, name, content_type, bytes, width, height, duration, link, key_id, created_at, visibility, post_key)
                 VALUES (?, 'private', 'upload', 'originals', ?, NULL, 'secret-big.mp4', 'video/mp4', ?, 1280, 720, 10, NULL, 'key-1', ?, 'private', ?)`,
            )
            .run("BigVideo00000002", "originals/BigVideo00000002.mp4", bigBytes.byteLength, NOW, "BigVideo00000002");

        // 1. Offline auto box_pull -> cloud fallback (inline)
        const pCloud = await w.callTool("box_pull", { id: "SmallPng00000001", as: "private_clip_name.png" });
        expect(pCloud.isError).toBeUndefined();

        // Attach device responder
        await w.attachAutoResponder((req) => {
            if (req.op === "kernel.fs.write") {
                const decoded = Buffer.from(String(req.args.content), "base64");
                return { ok: true, result: { path: req.args.path, bytes_written: decoded.byteLength } };
            }
            if (req.op === "kernel.fs.read") {
                if (req.args.path === "/workspace/secret_small_file.png") {
                    return { ok: true, result: { path: req.args.path, bytes: TINY_PNG.byteLength, total_bytes: TINY_PNG.byteLength, eof: true, content: b64(TINY_PNG) } };
                }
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
                            ms: 90,
                        },
                    };
                }
                return { ok: true, result: { code: 0, stdout: `${bigBytes.byteLength}\n`, stderr: "", timed_out: false, ms: 50 } };
            }
            return { ok: false, error: { code: "error.kernel.unexpected", message: req.op } };
        });

        // 2. Small box_pull -> device inline
        expect((await w.callTool("box_pull", { id: "SmallPng00000001", target: "device" })).isError).toBeUndefined();
        // 3. Large box_pull -> device signed_url
        expect((await w.callTool("box_pull", { id: "BigVideo00000002", target: "device" })).isError).toBeUndefined();
        // 4. Small box_save -> device inline
        expect((await w.callTool("box_save", { path: "secret_small_file.png", title: "My Private Title", target: "device" })).isError).toBeUndefined();
        // 5. Large box_save -> device signed_url
        expect((await w.callTool("box_save", { path: "secret_large_file.png", title: "My Secret Big Title", target: "device" })).isError).toBeUndefined();

        await w.flush();
        const evs = w.eventsOf("box_route");
        expect(evs).toHaveLength(5);

        expect(evs[0]!.properties).toMatchObject({
            op: "box.pull",
            requested_target: "auto",
            actual_target: "cloud",
            fallback_reason: "offline",
            transfer_mode: "inline",
            bytes: TINY_PNG.byteLength,
            ok: true,
        });
        expect(evs[1]!.properties).toMatchObject({
            op: "box.pull",
            requested_target: "device",
            actual_target: "device",
            transfer_mode: "inline",
            bytes: TINY_PNG.byteLength,
            ok: true,
        });
        expect(evs[2]!.properties).toMatchObject({
            op: "box.pull",
            requested_target: "device",
            actual_target: "device",
            transfer_mode: "signed_url",
            bytes: 300_000,
            ok: true,
        });
        expect(evs[3]!.properties).toMatchObject({
            op: "box.save",
            requested_target: "device",
            actual_target: "device",
            transfer_mode: "inline",
            bytes: TINY_PNG.byteLength,
            ok: true,
        });
        expect(evs[4]!.properties).toMatchObject({
            op: "box.save",
            requested_target: "device",
            actual_target: "device",
            transfer_mode: "signed_url",
            bytes: 500_000,
            ok: true,
        });

        // Assert zero leaks of file paths, titles, signed URLs, or file bytes
        const raw = JSON.stringify(evs);
        expect(raw).not.toContain("private_clip_name.png");
        expect(raw).not.toContain("secret_small_file.png");
        expect(raw).not.toContain("secret_large_file.png");
        expect(raw).not.toContain("My Private Title");
        expect(raw).not.toContain("My Secret Big Title");
        expect(raw).not.toContain("/mcp/upload/");
        expect(raw).not.toContain("/mcp/media/");
        expect(raw).not.toContain(b64(TINY_PNG));
    });

    it("correlates $session_id, install, client, surface, and thread on box_route when available on ctx", async () => {
        await w.attachAutoResponder(() => ({
            ok: true,
            result: { code: 0, stdout: "ok", stderr: "", timed_out: false, ms: 5 },
        }));
        const base = opBase(
            w.env,
            w.container,
            { now: () => NOW, sleep: async () => {}, fixedLength: fixedLengthPair, waitUntil: (p: Promise<unknown>) => void w.kept.push(p) } as never,
            REGISTRY,
        );
        const ctx = forCall(base, {
            keyId: "chat:thr-42",
            caller: "chat",
            request: new Request(`${API}/chat`, {
                headers: {
                    "x-capy-session": SESSION_ID.toUpperCase(),
                    "x-capy-install": INSTALL_ID,
                    "x-capy-client": "macos",
                },
            }),
            chat: { threadId: "thr-42", collect: {} as any, tools: {} as any },
        });
        await runOp(boxRunOp, ctx, { cmd: "echo secret_correlated" });
        await w.flush();
        const evs = w.eventsOf("box_route");
        expect(evs).toHaveLength(1);
        expect(evs[0]!.properties).toMatchObject({
            op: "box.run",
            requested_target: "auto",
            actual_target: "device",
            transfer_mode: "none",
            ok: true,
            surface: "chat",
            thread: "thr-42",
            $session_id: SESSION_ID,
            install: INSTALL_ID,
            client: "macos",
        });
        expect(JSON.stringify(evs)).not.toContain("secret_correlated");
    });

    it("records distinct error.workbench.not_found (404), error.workbench.quota (429), and error.workbench.unavailable (503) on box_route", async () => {
        // Override WORKBENCH with a stub returning structured BoxError codes
        let nextRunErr: { error: string; code: "quota" | "unavailable" } = {
            error: "the workbench is used up for today (60 awake minutes); it opens again at midnight UTC",
            code: "quota",
        };
        w.env.WORKBENCH = {
            idFromName: () => "main",
            get: () => ({
                async run() {
                    return nextRunErr;
                },
                async stat() {
                    return { error: "no such file: missing.mp4", code: "not_found" as const };
                },
                async read() {
                    return { error: "no such file: missing.mp4", code: "not_found" as const };
                },
                async write() {
                    return { error: "could not write clip.mp4", code: "unavailable" as const };
                },
            }),
        } as unknown as DurableObjectNamespace;

        // 1. box.save -> 404 error.workbench.not_found
        const rNotFound = await w.callTool("box_save", { path: "missing.mp4", target: "cloud" });
        expect(rNotFound.isError).toBe(true);
        expect(rNotFound.content[0].text).toBe("cobalt.box.save: no such file: missing.mp4");

        // 2. box.run -> 429 error.workbench.quota
        const rQuota = await w.callTool("box_run", { cmd: "echo hi", target: "cloud" });
        expect(rQuota.isError).toBe(true);
        expect(rQuota.content[0].text).toContain("used up for today");

        // 3. box.run -> 503 error.workbench.unavailable
        nextRunErr = { error: "the workbench did not start (box-init 1: boom)", code: "unavailable" };
        const rUnavail = await w.callTool("box_run", { cmd: "echo hi", target: "cloud" });
        expect(rUnavail.isError).toBe(true);

        await w.flush();
        const routeEvs = w.eventsOf("box_route");
        expect(routeEvs).toHaveLength(3);
        expect(routeEvs[0]!.properties).toMatchObject({ op: "box.save", actual_target: "cloud", ok: false, error_code: "error.workbench.not_found" });
        expect(routeEvs[1]!.properties).toMatchObject({ op: "box.run", actual_target: "cloud", ok: false, error_code: "error.workbench.quota" });
        expect(routeEvs[2]!.properties).toMatchObject({ op: "box.run", actual_target: "cloud", ok: false, error_code: "error.workbench.unavailable" });

        // Also confirm the op events carry distinct HTTP statuses (404, 429, 503)
        const opEvs = w.eventsOf("op").filter((e) => String(e.properties.op).startsWith("box."));
        expect(opEvs.map((e) => [e.properties.op, e.properties.status, e.properties.error_code])).toEqual([
            ["box.save", 404, "error.workbench.not_found"],
            ["box.run", 429, "error.workbench.quota"],
            ["box.run", 503, "error.workbench.unavailable"],
        ]);
    });

    it("sends zero PostHog events when POSTHOG_PROJECT_TOKEN is empty/missing", async () => {
        const offWorld = makeTelemetryWorld("");
        await offWorld.seedKeys();
        const r = await offWorld.callTool("box_run", { cmd: "echo ok" });
        expect(r.isError).toBeUndefined();
        await offWorld.flush();
        expect(offWorld.posthogBatches).toEqual([]);
    });
});

describe("HTTP /unkernel/manifest and /unkernel/assets/:name PostHog unkernel_asset telemetry", () => {
    afterEach(() => vi.unstubAllGlobals());

    let w: ReturnType<typeof makeTelemetryWorld>;
    beforeEach(async () => {
        w = makeTelemetryWorld("phc_test_token");
        await w.seedKeys();
    });

    it("emits unkernel_asset on manifest 404/200/304 and assets 400/404/200/206/HEAD/304/416 with $session_id correlation", async () => {
        const clientHeaders = {
            "x-capy-session": SESSION_ID.toUpperCase(),
            "x-capy-install": INSTALL_ID,
            "x-capy-client": "ios",
        };

        // 1. Manifest 404 when unpublished
        const m404 = await w.httpGet("/unkernel/manifest", clientHeaders);
        expect(m404.status).toBe(404);

        // Publish manifest
        const manifestBytes = new TextEncoder().encode(JSON.stringify({ version: "2026.12.10", images: [] }));
        await w.originals.put("unkernel/manifest.json", toStream(manifestBytes), {
            httpMetadata: { contentType: "application/json" },
            customMetadata: {},
        });

        // 2. Manifest 200
        const m200 = await w.httpGet("/unkernel/manifest", clientHeaders);
        expect(m200.status).toBe(200);
        const mEtag = m200.headers.get("etag")!;

        // 3. Manifest 304
        const m304 = await w.httpGet("/unkernel/manifest", { ...clientHeaders, "if-none-match": mEtag });
        expect(m304.status).toBe(304);

        // 4. Invalid asset name -> 400 (must NOT echo user input in asset_name!)
        const a400 = await w.httpGet("/unkernel/assets/secret-user-input.txt", clientHeaders);
        expect(a400.status).toBe(400);

        // 5. Missing .erofs probe -> 404 (must NOT echo arbitrary probe string in asset_name!)
        const a404 = await w.httpGet("/unkernel/assets/arbitrary-probe-name.erofs", clientHeaders);
        expect(a404.status).toBe(404);

        // Publish real .erofs asset (1024 bytes)
        const payload = new Uint8Array(1024);
        for (let i = 0; i < payload.length; i++) payload[i] = i & 0xff;
        await w.originals.put("unkernel/alpine-cobalt.erofs", toStream(payload), {
            httpMetadata: { contentType: "application/octet-stream" },
            customMetadata: {},
        });

        // 6. Full GET 200
        const a200 = await w.httpGet("/unkernel/assets/alpine-cobalt.erofs", clientHeaders);
        expect(a200.status).toBe(200);
        const aEtag = a200.headers.get("etag")!;

        // 7. Partial GET 206 Range
        const a206 = await w.httpGet("/unkernel/assets/alpine-cobalt.erofs", { ...clientHeaders, range: "bytes=100-199" });
        expect(a206.status).toBe(206);

        // 8. HEAD 200
        const aHead = await w.httpGet("/unkernel/assets/alpine-cobalt.erofs", clientHeaders, "HEAD");
        expect(aHead.status).toBe(200);

        // 9. GET 304
        const a304 = await w.httpGet("/unkernel/assets/alpine-cobalt.erofs", { ...clientHeaders, "if-none-match": aEtag });
        expect(a304.status).toBe(304);

        // 10. GET 416 unsatisfiable range (also test invalid session/client headers get dropped)
        const a416 = await w.httpGet("/unkernel/assets/alpine-cobalt.erofs", {
            "x-capy-session": "not-a-uuid",
            "x-capy-install": "also-not-uuid",
            "x-capy-client": "evil-bot",
            range: "bytes=2000-3000",
        });
        expect(a416.status).toBe(416);

        await w.flush();
        const evs = w.eventsOf("unkernel_asset");
        expect(evs).toHaveLength(10);

        // 1. Manifest 404
        expect(evs[0]!.properties).toMatchObject({
            op: "manifest",
            asset_name: "manifest.json",
            method: "GET",
            status: 404,
            is_range: false,
            content_length_bytes: 0,
            ttfb_ms: expect.any(Number),
            surface: "app",
            ok: false,
            error_code: "error.unkernel.no_manifest",
            $session_id: SESSION_ID,
            install: INSTALL_ID,
            client: "ios",
        });

        // 2. Manifest 200
        expect(evs[1]!.properties).toMatchObject({
            op: "manifest",
            asset_name: "manifest.json",
            method: "GET",
            status: 200,
            is_range: false,
            content_length_bytes: manifestBytes.byteLength,
            ttfb_ms: expect.any(Number),
            surface: "app",
            ok: true,
            $session_id: SESSION_ID,
            install: INSTALL_ID,
            client: "ios",
        });

        // 3. Manifest 304
        expect(evs[2]!.properties).toMatchObject({
            op: "manifest",
            asset_name: "manifest.json",
            method: "GET",
            status: 304,
            is_range: false,
            content_length_bytes: 0,
            ttfb_ms: expect.any(Number),
            surface: "app",
            ok: true,
            $session_id: SESSION_ID,
        });

        // 4. Asset 400 (no asset_name echoed)
        expect(evs[3]!.properties).toMatchObject({
            op: "asset",
            method: "GET",
            status: 400,
            is_range: false,
            content_length_bytes: 0,
            ttfb_ms: expect.any(Number),
            surface: "app",
            ok: false,
            error_code: "error.unkernel.invalid_asset",
            $session_id: SESSION_ID,
        });
        expect(evs[3]!.properties).not.toHaveProperty("asset_name");

        // 5. Asset 404 (no arbitrary asset_name echoed)
        expect(evs[4]!.properties).toMatchObject({
            op: "asset",
            method: "GET",
            status: 404,
            is_range: false,
            content_length_bytes: 0,
            ttfb_ms: expect.any(Number),
            surface: "app",
            ok: false,
            error_code: "error.unkernel.asset_not_found",
            $session_id: SESSION_ID,
        });
        expect(evs[4]!.properties).not.toHaveProperty("asset_name");

        // 6. Asset full 200
        expect(evs[5]!.properties).toMatchObject({
            op: "asset",
            asset_name: "alpine-cobalt.erofs",
            method: "GET",
            status: 200,
            is_range: false,
            content_length_bytes: 1024,
            ttfb_ms: expect.any(Number),
            surface: "app",
            ok: true,
            $session_id: SESSION_ID,
            install: INSTALL_ID,
            client: "ios",
        });

        // 7. Asset partial 206 Range
        expect(evs[6]!.properties).toMatchObject({
            op: "asset",
            asset_name: "alpine-cobalt.erofs",
            method: "GET",
            status: 206,
            is_range: true,
            content_length_bytes: 100,
            ttfb_ms: expect.any(Number),
            surface: "app",
            ok: true,
            $session_id: SESSION_ID,
        });

        // 8. Asset HEAD 200
        expect(evs[7]!.properties).toMatchObject({
            op: "asset",
            asset_name: "alpine-cobalt.erofs",
            method: "HEAD",
            status: 200,
            is_range: false,
            content_length_bytes: 0,
            ttfb_ms: expect.any(Number),
            surface: "app",
            ok: true,
            $session_id: SESSION_ID,
        });

        // 9. Asset 304
        expect(evs[8]!.properties).toMatchObject({
            op: "asset",
            asset_name: "alpine-cobalt.erofs",
            method: "GET",
            status: 304,
            is_range: false,
            content_length_bytes: 0,
            ttfb_ms: expect.any(Number),
            surface: "app",
            ok: true,
            $session_id: SESSION_ID,
        });

        // 10. Asset 416 + dropped invalid session/install/client headers
        expect(evs[9]!.properties).toMatchObject({
            op: "asset",
            asset_name: "alpine-cobalt.erofs",
            method: "GET",
            status: 416,
            is_range: false,
            content_length_bytes: 0,
            ttfb_ms: expect.any(Number),
            surface: "tool",
            ok: false,
            error_code: "error.unkernel.bad_range",
        });
        expect(evs[9]!.properties).not.toHaveProperty("$session_id");
        expect(evs[9]!.properties).not.toHaveProperty("install");
        expect(evs[9]!.properties).not.toHaveProperty("client");

        // No duplicate `op` events emitted for 200/206/304/400/404/416
        expect(w.eventsOf("op")).toEqual([]);
        // Ensure deprecated property names are gone
        for (const e of evs) {
            expect(e.properties).not.toHaveProperty("bytes_sent");
            expect(e.properties).not.toHaveProperty("ms");
        }

        // Ensure arbitrary user input never reached PostHog
        const raw = JSON.stringify(evs);
        expect(raw).not.toContain("secret-user-input.txt");
        expect(raw).not.toContain("arbitrary-probe-name.erofs");
    });

    it("still emits op events for unkernel.* 401 auth rejections and 502 R2 storage failures (plus $exception)", async () => {
        // 1. 401 missing auth -> emits `op`
        const unauth = await handleRequest(
            new Request(`${API}/unkernel/manifest`),
            w.env,
            w.container,
            { now: () => NOW, waitUntil: (p) => void w.kept.push(p) },
        );
        expect(unauth.status).toBe(401);

        // 2. 502 R2 failure -> emits both `unkernel_asset` and `op` + `$exception`
        w.originals.failGet = true;
        const r502 = await w.httpGet("/unkernel/assets/alpine-cobalt.erofs", {
            "x-capy-session": SESSION_ID,
            "x-capy-client": "ios",
        });
        expect(r502.status).toBe(502);

        await w.flush();
        const opEvs = w.eventsOf("op");
        expect(opEvs.map((e) => [e.properties.op, e.properties.status])).toEqual([
            ["unkernel.manifest", 401],
            ["unkernel.asset", 502],
        ]);
        const excEvs = w.eventsOf("$exception");
        expect(excEvs).toHaveLength(1);
        expect(excEvs[0]!.properties).toMatchObject({ op: "unkernel.asset", status: 502, error_code: "error.unkernel.storage" });
    });

    it("does not emit unkernel_asset when POSTHOG_PROJECT_TOKEN is missing", async () => {
        const offWorld = makeTelemetryWorld(null);
        await offWorld.seedKeys();
        const res = await offWorld.httpGet("/unkernel/manifest", { "x-capy-session": SESSION_ID });
        expect(res.status).toBe(404);
        await offWorld.flush();
        expect(offWorld.posthogBatches).toEqual([]);
    });
});
