// On-device Unkernel Linux VM ops (Phase 3A): WebSocket bridge upgrade route (GET /kernel/bridge), status route
// (GET /kernel/status), and 12 kernel.* MCP/chat tools backed by the DeviceKernelRelay Durable Object.
// Offered only while KERNEL_RELAY is bound (`when: (f) => f.kernel === true`).
import * as z from "zod";
import {
    CALL_DEFAULT_TIMEOUT_MS,
    CALL_MAX_TIMEOUT_MS,
    KERNEL_OFFLINE_CODE,
    KERNEL_OFFLINE_MESSAGE,
    kernelRelayPort,
    type KernelRelayNamespace,
    type KernelRelayPort,
} from "../../kernel-relay-core";
import {
    capture,
    cleanClient,
    cleanId,
    CLIENT_HEADER,
    httpSurface,
    INSTALL_HEADER,
    SESSION_HEADER,
    unkernelAssetEvent,
} from "../../posthog";
import { parseRange } from "../../studio";
import { defineOp, ok, OpError, type HttpMethod, type OpContext } from "../op";

const NoInput = z.object({});
const none = () => ({});

export function kernelRelayOf(ctx: OpContext): KernelRelayPort | null {
    const ns = ctx.env.KERNEL_RELAY;
    if (!ns) return null;
    return kernelRelayPort(ns as unknown as KernelRelayNamespace);
}

export function kernelCallerOf(ctx: OpContext): string {
    if (ctx.chat?.mcp) return "mcp";
    if (ctx.chat) return "chat";
    return "http";
}

async function callKernel<T = unknown>(
    ctx: OpContext,
    op: string,
    input: Record<string, unknown>,
    timeoutMs: number = CALL_DEFAULT_TIMEOUT_MS,
): Promise<T> {
    const relay = kernelRelayOf(ctx);
    if (!relay) {
        throw new OpError(503, KERNEL_OFFLINE_CODE, KERNEL_OFFLINE_MESSAGE);
    }
    const { device_id, ...args } = input;
    const res = await relay.call({
        ...(typeof device_id === "string" && device_id.trim() !== "" ? { device_id: device_id.trim() } : {}),
        op,
        args,
        timeout_ms: Math.min(Math.max(1, Math.floor(timeoutMs)), CALL_MAX_TIMEOUT_MS),
        caller: kernelCallerOf(ctx),
    });
    if (!res.ok) {
        throw new OpError(res.status, res.code, res.message);
    }
    return res.result as T;
}

const DeviceIdOpt = z.string().min(1).max(128).optional().describe("target device id (defaults to most recently active attached device)");

const KernelStatusSchema = z.object({
    connected: z.boolean().describe("true when at least one device kernel bridge socket is online"),
    devices: z.array(
        z.object({
            device_id: z.string(),
            name: z.string(),
            platform: z.string(),
            vm_state: z.string(),
            rootfs_profile: z.string(),
            rootfs_ver: z.string(),
            ram_mb: z.number(),
            memory_cap_mb: z.number(),
            capabilities: z.array(z.string()),
            allow_remote_box: z.boolean(),
            active_ptys: z.number().int(),
            services: z.array(z.string()),
            connected: z.boolean(),
            connected_at: z.number().nullable(),
            last_seen_at: z.number(),
        }),
    ),
});

// ---- HTTP-only bridge upgrade route (GET /kernel/bridge) --------------------------------------------------------------

export const kernelBridgeOp = defineOp({
    name: "kernel.bridge",
    route: { method: "GET", path: "/kernel/bridge" },
    auth: "key",
    runs: "worker",
    cors: false,
    noStore: true,
    raw: true,
    input: NoInput,
    http: none,
    ai: { tier: "hidden", summary: "Device kernel bridge WebSocket upgrade (GET /kernel/bridge)." },
    handler: async (ctx) => {
        const request = ctx.request!;
        if ((request.headers.get("upgrade") ?? "").toLowerCase() !== "websocket") {
            return new Response("expected a websocket\n", { status: 426, headers: { "content-type": "text/plain" } });
        }
        const relay = kernelRelayOf(ctx);
        if (!relay) {
            return new Response(JSON.stringify({ status: "error", error: { code: "error.kernel.off" } }), {
                status: 503,
                headers: { "content-type": "application/json" },
            });
        }
        return relay.bridge(request, ctx.keyId ?? "");
    },
});

// ---- 1. kernel.status (GET /kernel/status + AI/MCP tool) --------------------------------------------------------------

export const kernelStatusOp = defineOp({
    name: "kernel.status",
    route: { method: "GET", path: "/kernel/status" },
    auth: "key",
    runs: "worker",
    cors: false,
    noStore: true,
    input: NoInput,
    http: none,
    output: KernelStatusSchema,
    ai: {
        tier: "free",
        summary: "Check whether Harmony's on-device Unkernel Linux VM (iPhone/Mac) is attached and list connected or recently seen devices.",
        when: (f) => f.kernel === true,
    },
    handler: async (ctx) => {
        const relay = kernelRelayOf(ctx);
        if (!relay) return ok({ connected: false, devices: [] });
        try {
            return ok(await relay.devices());
        } catch {
            return ok({ connected: false, devices: [] });
        }
    },
});

// ---- 2. kernel.boot ---------------------------------------------------------------------------------------------------

export const kernelBootOp = defineOp({
    name: "kernel.boot",
    auth: "key",
    runs: "worker",
    cors: false,
    input: z.object({
        device_id: DeviceIdOpt,
        profile: z.enum(["full", "workbench"]).optional().describe("rootfs profile to boot"),
        memory_mb: z.number().int().min(256).max(512).optional().describe("guest VM RAM cap in MiB (256..512)"),
        restart: z.boolean().optional().describe("force a clean VM reboot if already running"),
    }),
    output: z.object({
        ok: z.boolean(),
        vm_state: z.string(),
        rootfs_profile: z.string(),
        rootfs_ver: z.string(),
        ram_mb: z.number(),
        memory_cap_mb: z.number(),
        boot_ms: z.number().optional(),
    }),
    ai: {
        tier: "free",
        only: true,
        summary: "Boot or restart the attached device's Unkernel Linux VM with the chosen rootfs profile and memory cap.",
        options: true,
        when: (f) => f.kernel === true,
    },
    handler: async (ctx, input) => ok(await callKernel(ctx, "kernel.boot", input, CALL_MAX_TIMEOUT_MS)),
});

// ---- 3. kernel.exec ---------------------------------------------------------------------------------------------------

export const kernelExecOp = defineOp({
    name: "kernel.exec",
    auth: "key",
    runs: "worker",
    cors: false,
    input: z.object({
        cmd: z.string().min(1).max(8000).describe("shell command to run inside the device's Unkernel Linux VM"),
        cwd: z.string().min(1).max(1024).optional().describe("working directory inside the guest"),
        env: z.record(z.string(), z.string()).optional().describe("extra environment variables"),
        timeout_s: z.number().int().min(1).max(120).optional().describe("command timeout in seconds (1..120)"),
        max_bytes: z.number().int().min(1024).max(262144).optional().describe("max stdout/stderr bytes returned (1024..262144)"),
        device_id: DeviceIdOpt,
    }),
    output: z.object({
        code: z.number(),
        stdout: z.string(),
        stderr: z.string(),
        timed_out: z.boolean(),
        ms: z.number(),
        truncated: z.boolean(),
        ram_mb: z.number().nullable(),
    }),
    ai: {
        tier: "free",
        only: true,
        summary: "Run a shell command on the attached iPhone/Mac Unkernel Linux VM and return exit code, stdout, stderr, timing and RAM.",
        params: ["cmd"],
        options: true,
        when: (f) => f.kernel === true,
    },
    handler: async (ctx, input) => {
        const timeoutMs = Math.min(((input.timeout_s ?? 60) + 5) * 1000, CALL_MAX_TIMEOUT_MS);
        return ok(await callKernel(ctx, "kernel.exec", input, timeoutMs));
    },
});

// ---- 4. kernel.pty.open -----------------------------------------------------------------------------------------------

export const kernelPtyOpenOp = defineOp({
    name: "kernel.pty.open",
    auth: "key",
    runs: "worker",
    cors: false,
    input: z.object({
        name: z.string().min(1).max(128).optional().describe("optional label for the PTY session"),
        shell: z.string().min(1).max(256).optional().describe("shell binary (default /bin/sh or /bin/bash)"),
        cwd: z.string().min(1).max(1024).optional().describe("initial working directory"),
        cols: z.number().int().min(20).max(300).optional().describe("terminal width in columns (20..300)"),
        rows: z.number().int().min(5).max(120).optional().describe("terminal height in rows (5..120)"),
        device_id: DeviceIdOpt,
    }),
    output: z.object({
        session_id: z.string(),
        name: z.string(),
        cols: z.number().int(),
        rows: z.number().int(),
    }),
    ai: {
        tier: "free",
        only: true,
        summary: "Open an interactive PTY shell session inside the attached device's Unkernel Linux VM.",
        options: true,
        when: (f) => f.kernel === true,
    },
    handler: async (ctx, input) => ok(await callKernel(ctx, "kernel.pty.open", input, 30_000)),
});

// ---- 5. kernel.pty.write ----------------------------------------------------------------------------------------------

export const kernelPtyWriteOp = defineOp({
    name: "kernel.pty.write",
    auth: "key",
    runs: "worker",
    cors: false,
    input: z.object({
        session_id: z.string().min(1).max(128).describe("PTY session id from kernel.pty.open"),
        data: z.string().optional().describe("input bytes/text to write to the PTY"),
        enter: z.boolean().optional().describe("append a newline after data"),
        signal: z.enum(["SIGINT", "SIGTERM", "EOF"]).optional().describe("control signal to send to the PTY"),
        device_id: DeviceIdOpt,
    }),
    output: z.object({
        ok: z.boolean(),
        seq: z.number().int(),
    }),
    ai: {
        tier: "free",
        only: true,
        summary: "Write text or send a control signal (SIGINT, SIGTERM, EOF) to an open device kernel PTY session.",
        params: ["session_id"],
        options: true,
        when: (f) => f.kernel === true,
    },
    handler: async (ctx, input) => ok(await callKernel(ctx, "kernel.pty.write", input, 30_000)),
});

// ---- 6. kernel.pty.read -----------------------------------------------------------------------------------------------

export const kernelPtyReadOp = defineOp({
    name: "kernel.pty.read",
    auth: "key",
    runs: "worker",
    cors: false,
    input: z.object({
        session_id: z.string().min(1).max(128).describe("PTY session id from kernel.pty.open"),
        since_seq: z.number().int().min(0).optional().describe("read output strictly after this sequence number"),
        wait_ms: z.number().int().min(0).max(5000).optional().describe("long-poll up to this many ms for new output (0..5000)"),
        strip_ansi: z.boolean().optional().describe("strip ANSI escape sequences from returned text"),
        device_id: DeviceIdOpt,
    }),
    output: z.object({
        seq: z.number().int(),
        text: z.string(),
        exited: z.boolean(),
        exit_code: z.number().int().nullable(),
    }),
    ai: {
        tier: "free",
        only: true,
        summary: "Read buffered output from an open device kernel PTY session, optionally waiting up to 5 s for new bytes.",
        params: ["session_id"],
        options: true,
        when: (f) => f.kernel === true,
    },
    handler: async (ctx, input) => {
        const timeoutMs = Math.min((input.wait_ms ?? 0) + 15_000, CALL_MAX_TIMEOUT_MS);
        return ok(await callKernel(ctx, "kernel.pty.read", input, timeoutMs));
    },
});

// ---- 7. kernel.pty.close ----------------------------------------------------------------------------------------------

export const kernelPtyCloseOp = defineOp({
    name: "kernel.pty.close",
    auth: "key",
    runs: "worker",
    cors: false,
    input: z.object({
        session_id: z.string().min(1).max(128).describe("PTY session id to close"),
        device_id: DeviceIdOpt,
    }),
    output: z.object({
        closed: z.boolean(),
        exit_code: z.number().int().nullable(),
    }),
    ai: {
        tier: "free",
        only: true,
        summary: "Close an open device kernel PTY session and terminate its shell.",
        params: ["session_id"],
        options: true,
        when: (f) => f.kernel === true,
    },
    handler: async (ctx, input) => ok(await callKernel(ctx, "kernel.pty.close", input, 30_000)),
});

// ---- 8. kernel.fs.list ------------------------------------------------------------------------------------------------

export const kernelFsListOp = defineOp({
    name: "kernel.fs.list",
    auth: "key",
    runs: "worker",
    cors: false,
    input: z.object({
        path: z.string().min(1).max(1024).optional().describe("directory path in the guest (default /workspace)"),
        max_entries: z.number().int().min(1).max(500).optional().describe("max directory entries to return (1..500)"),
        device_id: DeviceIdOpt,
    }),
    output: z.object({
        path: z.string(),
        entries: z.array(
            z.object({
                name: z.string(),
                kind: z.string(),
                bytes: z.number(),
                mtime: z.number().nullable(),
                mode: z.string().optional(),
            }),
        ),
    }),
    ai: {
        tier: "free",
        only: true,
        summary: "List files and directories inside the attached device's Unkernel Linux VM.",
        options: true,
        when: (f) => f.kernel === true,
    },
    handler: async (ctx, input) => ok(await callKernel(ctx, "kernel.fs.list", input, 30_000)),
});

// ---- 9. kernel.fs.read ------------------------------------------------------------------------------------------------

export const kernelFsReadOp = defineOp({
    name: "kernel.fs.read",
    auth: "key",
    runs: "worker",
    cors: false,
    input: z.object({
        path: z.string().min(1).max(1024).describe("file path inside the guest"),
        offset: z.number().int().min(0).optional().describe("byte offset to start reading from"),
        max_bytes: z.number().int().min(1).max(262144).optional().describe("maximum bytes to read (1..262144)"),
        encoding: z.enum(["utf8", "base64"]).optional().describe("content encoding (default utf8)"),
        device_id: DeviceIdOpt,
    }),
    output: z.object({
        path: z.string(),
        bytes: z.number(),
        total_bytes: z.number(),
        eof: z.boolean(),
        content: z.string(),
    }),
    ai: {
        tier: "free",
        only: true,
        summary: "Read a slice of a file (utf8 or base64, up to 256 KiB per call) from the attached device's Unkernel Linux VM.",
        params: ["path"],
        options: true,
        when: (f) => f.kernel === true,
    },
    handler: async (ctx, input) => ok(await callKernel(ctx, "kernel.fs.read", input, 30_000)),
});

// ---- 10. kernel.fs.write ----------------------------------------------------------------------------------------------

export const kernelFsWriteOp = defineOp({
    name: "kernel.fs.write",
    auth: "key",
    runs: "worker",
    cors: false,
    input: z.object({
        path: z.string().min(1).max(1024).describe("destination file path inside the guest"),
        content: z.string().describe("file content (utf8 text or base64 bytes)"),
        encoding: z.enum(["utf8", "base64"]).optional().describe("content encoding (default utf8)"),
        append: z.boolean().optional().describe("append instead of truncating"),
        mode: z.enum(["0644", "0755"]).optional().describe("POSIX file mode (0644 or 0755)"),
        device_id: DeviceIdOpt,
    }),
    output: z.object({
        path: z.string(),
        bytes_written: z.number(),
    }),
    ai: {
        tier: "free",
        only: true,
        summary: "Write or append text or base64 bytes to a file inside the attached device's Unkernel Linux VM.",
        params: ["path", "content"],
        options: true,
        when: (f) => f.kernel === true,
    },
    handler: async (ctx, input) => ok(await callKernel(ctx, "kernel.fs.write", input, 30_000)),
});

// ---- 11. kernel.media.fetch -------------------------------------------------------------------------------------------

export const kernelMediaFetchOp = defineOp({
    name: "kernel.media.fetch",
    auth: "key",
    runs: "worker",
    cors: false,
    input: z.object({
        url: z.string().min(1).max(2048).describe("media URL to fetch from the device's residential/mobile network"),
        engine: z.enum(["auto", "cobalt", "ytdlp"]).optional().describe("downloader engine (default auto)"),
        output_name: z.string().min(1).max(200).optional().describe("filename inside /workspace"),
        save_to_library: z.boolean().optional().describe("upload the fetched file to Harmony's library"),
        public: z.boolean().optional().describe("when saving to library, also create a public share link"),
        title: z.string().max(200).optional().describe("optional title when saving to library"),
        device_id: DeviceIdOpt,
    }),
    output: z.object({
        engine_used: z.string(),
        ip_kind: z.string().nullable(),
        path: z.string(),
        bytes: z.number(),
        duration_s: z.number().nullable(),
        width: z.number().nullable(),
        height: z.number().nullable(),
        post_id: z.string().nullable(),
        public_url: z.string().nullable(),
    }),
    ai: {
        tier: "free",
        only: true,
        summary: "Fetch media from the attached device's network using Unkernel's cobalt/yt-dlp tools, optionally saving directly to the library.",
        params: ["url"],
        options: true,
        when: (f) => f.kernel === true,
    },
    handler: async (ctx, input) => ok(await callKernel(ctx, "kernel.media.fetch", input, CALL_MAX_TIMEOUT_MS)),
});

// ---- 12. kernel.smokeTest ---------------------------------------------------------------------------------------------

export const kernelSmokeTestOp = defineOp({
    name: "kernel.smokeTest",
    auth: "key",
    runs: "worker",
    cors: false,
    input: z.object({
        device_id: DeviceIdOpt,
        iterations: z.number().int().min(1).max(5).optional().describe("number of smoke-test iterations (1..5)"),
    }),
    output: z.object({
        pass: z.boolean(),
        jspi_ok: z.boolean(),
        secure_context: z.boolean(),
        cross_origin_isolated: z.boolean(),
        jit_mips: z.number(),
        wisp_tls_ok: z.boolean(),
        pipe3_ok: z.boolean(),
        jit_gc: z.boolean(),
        peak_ram_mb: z.number(),
        jetsam_margin_mb: z.number(),
    }),
    ai: {
        tier: "free",
        only: true,
        summary: "Run the on-device Unkernel health and performance smoke test (JSPI, JIT MIPS, Wisp TLS, pipe3, RAM and Jetsam margin).",
        options: true,
        when: (f) => f.kernel === true,
    },
    handler: async (ctx, input) => ok(await callKernel(ctx, "kernel.smokeTest", input, CALL_MAX_TIMEOUT_MS)),
});

// ---- Unkernel rootfs hosting routes (GET /unkernel/manifest, GET|HEAD /unkernel/assets/:name) ------------------------

const UNKERNEL_ASSET_NAME_RE = /^[a-z0-9._-]+\.(erofs|wasm)$/;
const UNKERNEL_MANIFEST_KEY = "unkernel/manifest.json";
const UNKERNEL_ASSET_PREFIX = "unkernel/";

const unkernelJsonErr = (status: number, code: string, headOnly = false, extra: Record<string, string> = {}) =>
    new Response(headOnly ? null : JSON.stringify({ status: "error", error: { code } }), {
        status,
        headers: { "content-type": "application/json", ...extra },
    });

function etagMatches(ifNoneMatch: string | null, etag: string | undefined): boolean {
    if (!ifNoneMatch || !etag) return false;
    const trimmed = ifNoneMatch.trim();
    if (trimmed === "*") return true;
    const normalize = (tag: string) => tag.trim().replace(/^W\//i, "");
    const target = normalize(etag);
    return trimmed.split(",").some((part) => normalize(part) === target);
}

function captureUnkernelAsset(
    ctx: OpContext,
    request: Request,
    startedAt: number,
    fields: {
        op: "manifest" | "asset";
        assetName?: string;
        method: "GET" | "HEAD";
        status: number;
        isRange: boolean;
        contentLengthBytes: number;
        ok: boolean;
        errorCode?: string;
    },
): void {
    try {
        const h = request.headers;
        void capture(ctx.env, ctx.edge.waitUntil, [
            unkernelAssetEvent(ctx.now(), {
                op: fields.op,
                ...(fields.assetName ? { asset_name: fields.assetName } : {}),
                method: fields.method,
                status: fields.status,
                is_range: fields.isRange,
                content_length_bytes: fields.contentLengthBytes,
                ttfb_ms: Math.max(0, Math.round(Date.now() - startedAt)),
                surface: httpSurface(ctx.caller, request),
                ok: fields.ok,
                ...(fields.errorCode ? { error_code: fields.errorCode } : {}),
                $session_id: cleanId(h.get(SESSION_HEADER)) ?? undefined,
                install: cleanId(h.get(INSTALL_HEADER)) ?? undefined,
                client: cleanClient(h.get(CLIENT_HEADER)) ?? undefined,
            }),
        ]);
    } catch {
        // telemetry must never affect asset serving
    }
}

export const unkernelManifestOp = defineOp({
    name: "unkernel.manifest",
    route: { method: "GET", path: "/unkernel/manifest" },
    auth: "key",
    runs: "worker",
    cors: false,
    raw: true,
    input: NoInput,
    http: none,
    ai: { tier: "hidden", summary: "Fetch the published Unkernel rootfs manifest (GET /unkernel/manifest)." },
    handler: async (ctx) => {
        const started = Date.now();
        const request = ctx.request!;
        let obj: Awaited<ReturnType<typeof ctx.env.ORIGINALS.get>>;
        try {
            obj = await ctx.env.ORIGINALS.get(UNKERNEL_MANIFEST_KEY);
        } catch {
            captureUnkernelAsset(ctx, request, started, {
                op: "manifest",
                assetName: "manifest.json",
                method: "GET",
                status: 502,
                isRange: false,
                contentLengthBytes: 0,
                ok: false,
                errorCode: "error.unkernel.storage",
            });
            return unkernelJsonErr(502, "error.unkernel.storage");
        }
        if (!obj) {
            captureUnkernelAsset(ctx, request, started, {
                op: "manifest",
                assetName: "manifest.json",
                method: "GET",
                status: 404,
                isRange: false,
                contentLengthBytes: 0,
                ok: false,
                errorCode: "error.unkernel.no_manifest",
            });
            return unkernelJsonErr(404, "error.unkernel.no_manifest");
        }

        const headers = new Headers({
            "content-type": "application/json",
            "cache-control": "private, no-cache",
        });
        if (obj.httpEtag) headers.set("etag", obj.httpEtag);
        if (obj.uploaded) headers.set("last-modified", obj.uploaded.toUTCString());

        if (etagMatches(request.headers.get("if-none-match"), obj.httpEtag)) {
            await obj.body?.cancel?.().catch(() => {});
            captureUnkernelAsset(ctx, request, started, {
                op: "manifest",
                assetName: "manifest.json",
                method: "GET",
                status: 304,
                isRange: false,
                contentLengthBytes: 0,
                ok: true,
            });
            return new Response(null, { status: 304, headers });
        }

        const contentLengthBytes = typeof obj.size === "number" ? obj.size : 0;
        if (typeof obj.size === "number") headers.set("content-length", String(obj.size));
        captureUnkernelAsset(ctx, request, started, {
            op: "manifest",
            assetName: "manifest.json",
            method: "GET",
            status: 200,
            isRange: false,
            contentLengthBytes,
            ok: true,
        });
        return new Response(obj.body, { status: 200, headers });
    },
});

const unkernelAssetOp = (method: HttpMethod) =>
    defineOp({
        name: method === "GET" ? "unkernel.asset" : "unkernel.asset.head",
        route: { method, path: "/unkernel/assets/:name" },
        auth: "key",
        runs: "worker",
        cors: false,
        raw: true,
        input: NoInput,
        http: none,
        ai: {
            tier: "hidden",
            summary:
                method === "GET"
                    ? "Stream a published Unkernel rootfs asset from R2 with Range and ETag support (GET /unkernel/assets/:name)."
                    : "Probe metadata for a published Unkernel rootfs asset in R2 (HEAD /unkernel/assets/:name).",
        },
        handler: async (ctx) => {
            const started = Date.now();
            const request = ctx.request!;
            const isHead = request.method === "HEAD";
            const reqMethod: "GET" | "HEAD" = isHead ? "HEAD" : "GET";
            const name = ctx.params.name ?? "";
            if (!name || name.startsWith(".") || name.includes("..") || !UNKERNEL_ASSET_NAME_RE.test(name)) {
                captureUnkernelAsset(ctx, request, started, {
                    op: "asset",
                    method: reqMethod,
                    status: 400,
                    isRange: false,
                    contentLengthBytes: 0,
                    ok: false,
                    errorCode: "error.unkernel.invalid_asset",
                });
                return unkernelJsonErr(400, "error.unkernel.invalid_asset", isHead);
            }

            const r2Key = `${UNKERNEL_ASSET_PREFIX}${name}`;

            // Narrow fast-path: unconditional full GET fetches from R2 in 1 op (skipping head).
            if (!isHead && !request.headers.get("range")?.trim() && !request.headers.get("if-none-match")?.trim()) {
                let obj: Awaited<ReturnType<typeof ctx.env.ORIGINALS.get>>;
                try {
                    obj = await ctx.env.ORIGINALS.get(r2Key);
                } catch {
                    captureUnkernelAsset(ctx, request, started, {
                        op: "asset",
                        method: "GET",
                        status: 502,
                        isRange: false,
                        contentLengthBytes: 0,
                        ok: false,
                        errorCode: "error.unkernel.storage",
                    });
                    return unkernelJsonErr(502, "error.unkernel.storage");
                }
                if (!obj) {
                    captureUnkernelAsset(ctx, request, started, {
                        op: "asset",
                        method: "GET",
                        status: 404,
                        isRange: false,
                        contentLengthBytes: 0,
                        ok: false,
                        errorCode: "error.unkernel.asset_not_found",
                    });
                    return unkernelJsonErr(404, "error.unkernel.asset_not_found");
                }
                const headers = new Headers({
                    "content-type": "application/octet-stream",
                    "accept-ranges": "bytes",
                    "cache-control": "private, no-cache",
                    "content-length": String(obj.size),
                });
                if (obj.httpEtag) headers.set("etag", obj.httpEtag);
                if (obj.uploaded) headers.set("last-modified", obj.uploaded.toUTCString());
                const contentLengthBytes = typeof obj.size === "number" ? obj.size : 0;
                captureUnkernelAsset(ctx, request, started, {
                    op: "asset",
                    assetName: name,
                    method: "GET",
                    status: 200,
                    isRange: false,
                    contentLengthBytes,
                    ok: true,
                });
                return new Response(obj.body, { status: 200, headers });
            }

            let known: Awaited<ReturnType<typeof ctx.env.ORIGINALS.head>>;
            try {
                known = await ctx.env.ORIGINALS.head(r2Key);
            } catch {
                captureUnkernelAsset(ctx, request, started, {
                    op: "asset",
                    method: reqMethod,
                    status: 502,
                    isRange: false,
                    contentLengthBytes: 0,
                    ok: false,
                    errorCode: "error.unkernel.storage",
                });
                return unkernelJsonErr(502, "error.unkernel.storage", isHead);
            }
            if (!known) {
                captureUnkernelAsset(ctx, request, started, {
                    op: "asset",
                    method: reqMethod,
                    status: 404,
                    isRange: false,
                    contentLengthBytes: 0,
                    ok: false,
                    errorCode: "error.unkernel.asset_not_found",
                });
                return unkernelJsonErr(404, "error.unkernel.asset_not_found", isHead);
            }

            const total = known.size;
            const lastModified = known.uploaded ? known.uploaded.toUTCString() : null;

            if (etagMatches(request.headers.get("if-none-match"), known.httpEtag)) {
                const headers = new Headers({
                    "accept-ranges": "bytes",
                    "cache-control": "private, no-cache",
                });
                if (known.httpEtag) headers.set("etag", known.httpEtag);
                if (lastModified) headers.set("last-modified", lastModified);
                captureUnkernelAsset(ctx, request, started, {
                    op: "asset",
                    assetName: name,
                    method: reqMethod,
                    status: 304,
                    isRange: false,
                    contentLengthBytes: 0,
                    ok: true,
                });
                return new Response(null, { status: 304, headers });
            }

            const ifRange = request.headers.get("if-range");
            const stale = ifRange !== null && ifRange !== known.httpEtag && ifRange !== lastModified;
            const range = parseRange(stale ? null : request.headers.get("range"), total);
            if (range.kind === "unsatisfiable") {
                captureUnkernelAsset(ctx, request, started, {
                    op: "asset",
                    assetName: name,
                    method: reqMethod,
                    status: 416,
                    isRange: false,
                    contentLengthBytes: 0,
                    ok: false,
                    errorCode: "error.unkernel.bad_range",
                });
                return unkernelJsonErr(416, "error.unkernel.bad_range", isHead, {
                    "content-range": `bytes */${total}`,
                    "accept-ranges": "bytes",
                });
            }

            const partial = range.kind === "partial";
            const length = partial ? range.length : total;
            const headers = new Headers({
                "content-type": "application/octet-stream",
                "accept-ranges": "bytes",
                "cache-control": "private, no-cache",
                "content-length": String(length),
            });
            if (known.httpEtag) headers.set("etag", known.httpEtag);
            if (lastModified) headers.set("last-modified", lastModified);
            if (partial) {
                headers.set("content-range", `bytes ${range.offset}-${range.offset + range.length - 1}/${total}`);
            }
            const status = partial ? 206 : 200;

            if (isHead) {
                captureUnkernelAsset(ctx, request, started, {
                    op: "asset",
                    assetName: name,
                    method: "HEAD",
                    status,
                    isRange: partial,
                    contentLengthBytes: 0,
                    ok: true,
                });
                return new Response(null, { status, headers });
            }

            let obj: Awaited<ReturnType<typeof ctx.env.ORIGINALS.get>>;
            try {
                obj = await ctx.env.ORIGINALS.get(
                    r2Key,
                    partial ? { range: { offset: range.offset, length: range.length } } : undefined,
                );
            } catch {
                captureUnkernelAsset(ctx, request, started, {
                    op: "asset",
                    assetName: name,
                    method: "GET",
                    status: 502,
                    isRange: partial,
                    contentLengthBytes: 0,
                    ok: false,
                    errorCode: "error.unkernel.storage",
                });
                return unkernelJsonErr(502, "error.unkernel.storage");
            }
            if (!obj) {
                captureUnkernelAsset(ctx, request, started, {
                    op: "asset",
                    assetName: name,
                    method: "GET",
                    status: 404,
                    isRange: partial,
                    contentLengthBytes: 0,
                    ok: false,
                    errorCode: "error.unkernel.asset_not_found",
                });
                return unkernelJsonErr(404, "error.unkernel.asset_not_found");
            }
            if (!partial && obj.size !== total) headers.set("content-length", String(obj.size));
            const contentLengthBytes = partial ? range.length : typeof obj.size === "number" ? obj.size : total;
            captureUnkernelAsset(ctx, request, started, {
                op: "asset",
                assetName: name,
                method: "GET",
                status,
                isRange: partial,
                contentLengthBytes,
                ok: true,
            });
            return new Response(obj.body, { status, headers });
        },
    });

export const KERNEL_OPS = [
    kernelBridgeOp,
    kernelStatusOp,
    unkernelManifestOp,
    unkernelAssetOp("GET"),
    unkernelAssetOp("HEAD"),
    kernelBootOp,
    kernelExecOp,
    kernelPtyOpenOp,
    kernelPtyWriteOp,
    kernelPtyReadOp,
    kernelPtyCloseOp,
    kernelFsListOp,
    kernelFsReadOp,
    kernelFsWriteOp,
    kernelMediaFetchOp,
    kernelSmokeTestOp,
];
