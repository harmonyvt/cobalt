// Workbench ops (APP-API-CONTRACT.md 33.11): the chat AI's Linux box, for sites and files the normal tools cannot read.
// AI only (no route), tier free, offered while the cloud workbench or device kernel relay is on.
// Supports unified device-first routing (Phase 3A): `target: "auto" | "device" | "cloud"` (default `"auto"`).
// When an on-device Unkernel bridge is attached with `allow_remote_box !== false`, `target: "auto"` / `"device"` routes
// through DeviceKernelRelay (inline base64 for files ≤256 KiB, signed upload/download URLs for larger files); otherwise
// `"auto"` falls back to the Cloudflare Workbench Durable Object (src/workbench.ts).
import * as z from "zod";
import { MAX_SINGLE_UPLOAD_BYTES, studioUpload } from "../../app-routes";
import { ITEM_ID_REGEX } from "../../gate";
import {
    CALL_MAX_TIMEOUT_MS,
    KERNEL_OFFLINE_CODE,
    KERNEL_OFFLINE_MESSAGE,
    type DeviceKernelInfo,
    type KernelRelayPort,
} from "../../kernel-relay-core";
import { signUploadToken, UPLOAD_TOKEN_TTL_MS } from "../../mcp";
import { PREVIEW_TTL_MS, previewUrl, signPreviewToken } from "../../mcp-preview";
import {
    boxRouteEvent,
    capture,
    cleanClient,
    cleanId,
    CLIENT_HEADER,
    httpSurface,
    INSTALL_HEADER,
    SESSION_HEADER,
    type OpSurface,
} from "../../posthog";
import type { BoxError, BoxRun, BoxStat, BoxWrite } from "../../workbench-core";
import { BOX_NAME_REGEX, RUN_DEFAULT_S, RUN_MAX_S } from "../../workbench-core";
import { sniffSave } from "../../workbench-rules";
import { defineOp, ok, OpError, type OpContext, capThreadOf } from "../op";
import { kernelCallerOf, kernelRelayOf } from "./kernel";
import { FILE_SELECT, isSource, type FileRow } from "./make";

export const DEVICE_INLINE_MAX_BYTES = 256 * 1024;

export type BoxTarget = "auto" | "device" | "cloud";
const BoxTargetSchema = z
    .enum(["auto", "device", "cloud"])
    .optional()
    .describe('where to run: "auto" (attached device when online, else cloud), "device", or "cloud"');

// The Workbench object as the ops see it (its RPC methods).
export type WorkbenchPort = {
    run(thread: string, cmd: string, timeoutS?: number): Promise<BoxRun | BoxError>;
    stat(thread: string, path: string): Promise<BoxStat | BoxError>;
    read(thread: string, path: string): Promise<ReadableStream<Uint8Array> | BoxError>;
    write(thread: string, name: string, body: ReadableStream<Uint8Array>): Promise<BoxWrite | BoxError>;
};

export function workbenchPort(ctx: OpContext): WorkbenchPort {
    const ns = ctx.env.WORKBENCH;
    if (!ns) throw new OpError(404, "error.workbench.off", "the workbench is off on this server");
    return ns.get(ns.idFromName("main")) as unknown as WorkbenchPort;
}

const threadOf = (ctx: OpContext) => {
    if (!ctx.chat) throw new OpError(404, "error.chat.off", "only the chat can call this");
    // a sub-agent uses its parent's caps and box (section 43.7)
    return capThreadOf(ctx.chat);
};

const isError = (v: unknown): v is BoxError => !!v && typeof v === "object" && typeof (v as BoxError).error === "string";

function workbenchError(opName: string, err: BoxError): OpError {
    const msg = `${opName}: ${err.error}`;
    if (err.code === "not_found" || err.error.startsWith("no such file:")) {
        return new OpError(404, "error.workbench.not_found", msg);
    }
    if (err.code === "quota" || err.error.includes("used up for today")) {
        return new OpError(429, "error.workbench.quota", msg);
    }
    if (err.code === "invalid") {
        return new OpError(400, "error.workbench.invalid", msg);
    }
    if (err.code === "unavailable") {
        return new OpError(503, "error.workbench.unavailable", msg);
    }
    return new OpError(503, "error.workbench", msg);
}

// In Unkernel guests, /workspace is mounted at /mnt/io for shell commands while kernel.fs.* maps /workspace itself.
function deviceExecPath(guestPath: string): string {
    if (guestPath === "/workspace") return "/mnt/io";
    if (guestPath.startsWith("/workspace/")) return `/mnt/io/${guestPath.slice("/workspace/".length)}`;
    return guestPath;
}

// A stream R2 can store: the Workers runtime needs a known length (FixedLengthStream); elsewhere (the tests) the stream
// goes as it is. Copied chunk by chunk: pipeTo between streams is not implemented in the Workers runtime.
function withLength(stream: ReadableStream<Uint8Array>, size: number): ReadableStream<Uint8Array> {
    const FLS = (globalThis as { FixedLengthStream?: new (n: number) => TransformStream<Uint8Array, Uint8Array> }).FixedLengthStream;
    if (!FLS) return stream;
    const fls = new FLS(size);
    void (async () => {
        const reader = stream.getReader();
        const writer = fls.writable.getWriter();
        try {
            for (;;) {
                const { done, value } = await reader.read();
                if (done) break;
                await writer.write(value);
            }
            await writer.close();
        } catch (e) {
            await writer.abort(e).catch(() => {});
            await reader.cancel(e).catch(() => {});
        }
    })();
    return fls.readable;
}

const baseName = (path: string) => path.split("/").filter(Boolean).pop() ?? "box";

function toBase64(bytes: Uint8Array): string {
    let s = "";
    for (let i = 0; i < bytes.length; i += 0x8000) s += String.fromCharCode(...bytes.subarray(i, i + 0x8000));
    return btoa(s);
}

function fromBase64(s: string): Uint8Array {
    const bin = atob(s);
    const out = new Uint8Array(bin.length);
    for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);
    return out;
}

async function readStreamBytes(stream: ReadableStream<Uint8Array>): Promise<Uint8Array> {
    const reader = stream.getReader();
    const chunks: Uint8Array[] = [];
    let total = 0;
    for (;;) {
        const { done, value } = await reader.read();
        if (done) break;
        if (value) {
            chunks.push(value);
            total += value.byteLength;
        }
    }
    const out = new Uint8Array(total);
    let offset = 0;
    for (const c of chunks) {
        out.set(c, offset);
        offset += c.byteLength;
    }
    return out;
}

function shQuote(s: string): string {
    return `'${s.replace(/'/g, "'\\''")}'`;
}

type BoxFallbackReason = "offline" | "remote_box_disabled" | "device_error" | "timeout" | "no_relay";
type BoxTransferMode = "inline" | "signed_url" | "none";
type BoxActualTarget = "device" | "cloud" | "none";

type BoxRouteTrace = {
    requestedTarget: BoxTarget;
    actualTarget: BoxActualTarget;
    fallbackReason?: BoxFallbackReason;
    transferMode: BoxTransferMode;
    bytes?: number;
};

function boxSurfaceOf(ctx: OpContext): OpSurface {
    if (ctx.chat) {
        if (ctx.chat.swarm) return "swarm";
        if (ctx.chat.agent) return "agent";
        if (ctx.chat.mcp) return "mcp";
        return "chat";
    }
    return httpSurface(ctx.caller, ctx.request);
}

function captureBoxRoute(
    ctx: OpContext,
    op: "box.run" | "box.pull" | "box.save",
    trace: BoxRouteTrace,
    startedAt: number,
    okFlag: boolean,
    errorCode?: string,
): void {
    try {
        const h = ctx.request?.headers;
        const thread = ctx.chat?.swarm ? `swarm:${ctx.chat.swarm}` : (ctx.chat?.threadId ?? undefined);
        void capture(ctx.env, ctx.edge.waitUntil, [
            boxRouteEvent(ctx.now(), {
                op,
                requested_target: trace.requestedTarget,
                actual_target: trace.actualTarget,
                ...(trace.fallbackReason ? { fallback_reason: trace.fallbackReason } : {}),
                transfer_mode: trace.transferMode,
                ...(typeof trace.bytes === "number" ? { bytes: trace.bytes } : {}),
                ms: Math.max(0, Math.round(Date.now() - startedAt)),
                ok: okFlag,
                ...(errorCode ? { error_code: errorCode } : {}),
                surface: boxSurfaceOf(ctx),
                ...(thread ? { thread } : {}),
                $session_id: cleanId(h?.get(SESSION_HEADER)) ?? undefined,
                install: cleanId(h?.get(INSTALL_HEADER)) ?? undefined,
                client: cleanClient(h?.get(CLIENT_HEADER)) ?? undefined,
            }),
        ]);
    } catch {
        // telemetry must never affect box responses
    }
}

// Resolve whether this box call should run on an attached device kernel or fall back to Cloudflare Workbench.
async function resolveDeviceBox(
    ctx: OpContext,
    target: BoxTarget | undefined,
    trace: BoxRouteTrace,
): Promise<{ relay: KernelRelayPort; device: DeviceKernelInfo } | null> {
    const mode: BoxTarget = target ?? "auto";
    if (mode === "cloud") return null;
    const relay = kernelRelayOf(ctx);
    if (!relay) {
        trace.fallbackReason = "no_relay";
        if (mode === "device") throw new OpError(503, KERNEL_OFFLINE_CODE, KERNEL_OFFLINE_MESSAGE);
        return null;
    }
    let status: Awaited<ReturnType<KernelRelayPort["devices"]>>;
    try {
        status = await relay.devices();
    } catch (e) {
        trace.fallbackReason = e instanceof Error && (e.name === "TimeoutError" || e.name === "AbortError") ? "timeout" : "device_error";
        if (mode === "device") throw new OpError(503, KERNEL_OFFLINE_CODE, KERNEL_OFFLINE_MESSAGE);
        return null;
    }
    const connected = status.devices.filter((d) => d.connected);
    const device = connected.find((d) => d.allow_remote_box !== false) ?? null;
    if (!device) {
        trace.fallbackReason = connected.length > 0 ? "remote_box_disabled" : "offline";
        if (mode === "device") throw new OpError(503, KERNEL_OFFLINE_CODE, KERNEL_OFFLINE_MESSAGE);
        return null;
    }
    return { relay, device };
}

export const boxRunOp = defineOp({
    name: "box.run",
    auth: "key",
    runs: "worker",
    cors: false,
    input: z.object({
        cmd: z.string().min(1).max(8000),
        timeoutS: z.number().int().min(1).max(RUN_MAX_S).optional().describe(`default ${RUN_DEFAULT_S}, max ${RUN_MAX_S}`),
        target: BoxTargetSchema,
    }),
    output: z.object({ code: z.number(), stdout: z.string(), stderr: z.string(), timed_out: z.boolean(), ms: z.number() }),
    ai: {
        tier: "free",
        only: true,
        summary:
            "A bash command in a Linux box with ffmpeg, ffprobe, yt-dlp, curl and python3 (cwd /workspace, public internet over\nhttp/https only). Two uses: full ffmpeg editing of library files (box.pull them in, run any ffmpeg command, box.save the\nresult) when the make/edits ops can't do it, and as the LAST RESORT for a site or file the normal tools can't save. It\nwakes in ~10 s, keeps this thread's files while awake, and is wiped when it sleeps (2 min idle). stdout and stderr come\nback cut to 8 KB each (use ffmpeg -hide_banner -loglevel error -y).",
        params: ["cmd"],
        options: true,
        when: (f) => f.box === true || f.kernel === true,
    },
    handler: async (ctx, input) => {
        const started = Date.now();
        const trace: BoxRouteTrace = {
            requestedTarget: input.target ?? "auto",
            actualTarget: "none",
            transferMode: "none",
        };
        let okFlag = false;
        let errorCode: string | undefined;
        try {
            const thread = threadOf(ctx);
            const dev = await resolveDeviceBox(ctx, input.target, trace);
            if (dev) {
                trace.actualTarget = "device";
                const timeoutS = input.timeoutS ?? RUN_DEFAULT_S;
                const res = await dev.relay.call({
                    device_id: dev.device.device_id,
                    op: "kernel.exec",
                    args: { cmd: input.cmd, ...(input.timeoutS !== undefined ? { timeout_s: input.timeoutS } : {}) },
                    timeout_ms: Math.min((timeoutS + 5) * 1000, CALL_MAX_TIMEOUT_MS),
                    caller: kernelCallerOf(ctx),
                });
                if (!res.ok) throw new OpError(res.status, res.code, res.message);
                const r = (res.result ?? {}) as Record<string, unknown>;
                okFlag = true;
                return ok({
                    code: typeof r.code === "number" ? r.code : 0,
                    stdout: typeof r.stdout === "string" ? r.stdout : "",
                    stderr: typeof r.stderr === "string" ? r.stderr : "",
                    timed_out: r.timed_out === true,
                    ms: typeof r.ms === "number" ? r.ms : 0,
                });
            }
            const box = workbenchPort(ctx);
            trace.actualTarget = "cloud";
            const r = await box.run(thread, input.cmd, input.timeoutS);
            if (isError(r)) throw workbenchError("cobalt.box.run", r);
            okFlag = true;
            // ms: how long the command itself ran (the MCP terminal widget shows it)
            return ok({ code: r.code, stdout: r.stdout, stderr: r.stderr, timed_out: r.timed_out, ms: r.ms });
        } catch (e) {
            errorCode = e instanceof OpError ? e.code : e instanceof Error ? e.name : "error";
            throw e;
        } finally {
            captureBoxRoute(ctx, "box.run", trace, started, okFlag, errorCode);
        }
    },
});

async function uploadBufferAsBoxSave(
    ctx: OpContext,
    input: { path: string; title?: string; public?: boolean },
    bytes: Uint8Array,
    type: { contentType: string; ext: string },
) {
    const name = baseName(input.path).replace(/\.[^.]*$/, "") + `.${type.ext}`;
    const q = new URLSearchParams({ name, queue: "1" });
    if (input.title) q.set("title", input.title);
    if (input.public) q.set("public", "1");
    const stream = new ReadableStream<Uint8Array>({
        start(c) {
            c.enqueue(bytes);
            c.close();
        },
    });
    const request = new Request("https://do.internal/studio/upload", {
        method: "PUT",
        headers: { "content-type": type.contentType, "content-length": String(bytes.byteLength) },
        body: withLength(stream, bytes.byteLength),
        duplex: "half",
    } as RequestInit);
    const r = await studioUpload(ctx.app(), request, ctx.keyId!, q);
    const b = r.body as {
        item?: { id: string; bytes: number | null } | null;
        id?: string | null;
        public_url?: string | null;
        error?: { code?: string };
    };
    if (r.status !== 201 || !b.item) {
        const code = b.error?.code ?? "error.api.generic";
        throw new OpError(r.status, code, `cobalt.box.save failed: ${code}`);
    }
    return ok({
        post_id: b.item.id,
        kind: type.contentType.startsWith("video/") ? "video" : "image",
        bytes: b.item.bytes ?? bytes.byteLength,
        processing: typeof b.id === "string",
        public_url: b.public_url ?? null,
    });
}

async function saveFromDevice(
    ctx: OpContext,
    dev: { relay: KernelRelayPort; device: DeviceKernelInfo },
    input: { path: string; title?: string; public?: boolean },
    trace: BoxRouteTrace,
) {
    const guestPath = input.path.startsWith("/") ? input.path : `/workspace/${input.path}`;
    const caller = kernelCallerOf(ctx);
    const rd = await dev.relay.call({
        device_id: dev.device.device_id,
        op: "kernel.fs.read",
        args: { path: guestPath, offset: 0, max_bytes: DEVICE_INLINE_MAX_BYTES, encoding: "base64" },
        timeout_ms: 60_000,
        caller,
    });
    if (!rd.ok) throw new OpError(rd.status, rd.code, `cobalt.box.save: ${rd.message}`);
    const info = (rd.result ?? {}) as { total_bytes?: number; eof?: boolean; content?: string };
    const totalBytes = typeof info.total_bytes === "number" ? info.total_bytes : 0;
    if (totalBytes > 0) trace.bytes = totalBytes;
    if (totalBytes === 0) throw new OpError(400, "error.library.empty", "cobalt.box.save: the file is empty");
    if (totalBytes > MAX_SINGLE_UPLOAD_BYTES) {
        throw new OpError(
            413,
            "error.library.too_large",
            `cobalt.box.save: ${Math.ceil(totalBytes / 1_000_000)} MB is over the ${MAX_SINGLE_UPLOAD_BYTES / 1_000_000} MB cap; make it smaller with ffmpeg`,
        );
    }
    const bytes = fromBase64(typeof info.content === "string" ? info.content : "");
    const type = sniffSave(bytes.subarray(0, 64));
    if (!type) {
        throw new OpError(
            415,
            "error.library.unsupported",
            "cobalt.box.save: not a jpg, png, webp, gif, heic, mp4 or mov by its bytes; convert it with ffmpeg (e.g. ffmpeg -i in.webm -c:v libx264 -c:a aac out.mp4)",
        );
    }
    // Small files (≤256 KiB): upload inline directly from the base64 chunk we already read.
    if (info.eof === true || totalBytes <= DEVICE_INLINE_MAX_BYTES) {
        trace.transferMode = "inline";
        const reply = await uploadBufferAsBoxSave(ctx, input, bytes, type);
        const body = reply.body as { bytes?: number };
        if (typeof body.bytes === "number") trace.bytes = body.bytes;
        return reply;
    }
    // Large files (>256 KiB): mint a signed PUT /mcp/upload/<token> URL so big videos upload directly over HTTPS instead of WS frames.
    trace.transferMode = "signed_url";
    const mcp = ctx.chat?.mcp;
    if (!ctx.chat || !mcp) {
        throw new OpError(
            413,
            "error.kernel.file_too_large",
            "cobalt.box.save: files over 256 KiB on device require MCP signed upload links or target: \"cloud\"",
        );
    }
    const name = baseName(input.path).replace(/\.[^.]*$/, "") + `.${type.ext}`;
    const expires = ctx.now() + UPLOAD_TOKEN_TTL_MS;
    const token = await signUploadToken(ctx.env.COBALT_API_KEY, { k: mcp.clientKeyId, t: ctx.chat.threadId, e: expires });
    const q = new URLSearchParams({ name, queue: "1" });
    if (input.title) q.set("title", input.title);
    if (input.public) q.set("public", "1");
    const uploadUrl = `${mcp.origin}/mcp/upload/${token}?${q.toString()}`;
    const execPath = deviceExecPath(guestPath);
    const up = await dev.relay.call({
        device_id: dev.device.device_id,
        op: "kernel.exec",
        args: {
            cmd: `curl -fsS -X PUT -H ${shQuote(`content-type: ${type.contentType}`)} --data-binary @${shQuote(execPath)} ${shQuote(uploadUrl)}`,
            timeout_s: 120,
        },
        timeout_ms: CALL_MAX_TIMEOUT_MS,
        caller,
    });
    if (!up.ok) throw new OpError(up.status, up.code, `cobalt.box.save: ${up.message}`);
    const execOut = (up.result ?? {}) as { code?: number; stdout?: string; stderr?: string };
    if (execOut.code !== 0) {
        throw new OpError(502, "error.kernel.upload_failed", `cobalt.box.save: device upload failed (${execOut.stderr?.trim() || `exit ${execOut.code}`})`);
    }
    let b: { item?: { id: string; bytes: number | null } | null; id?: string | null; public_url?: string | null; error?: { code?: string } } | null = null;
    try {
        b = JSON.parse(execOut.stdout ?? "");
    } catch {
        b = null;
    }
    if (!b?.item) {
        const code = b?.error?.code ?? "error.api.generic";
        throw new OpError(502, code, `cobalt.box.save failed: ${code}`);
    }
    const finalBytes = b.item.bytes ?? totalBytes;
    trace.bytes = finalBytes;
    return ok({
        post_id: b.item.id,
        kind: type.contentType.startsWith("video/") ? "video" : "image",
        bytes: finalBytes,
        processing: typeof b.id === "string",
        public_url: b.public_url ?? null,
    });
}

export const boxSaveOp = defineOp({
    name: "box.save",
    auth: "key",
    runs: "worker",
    cors: false,
    input: z.object({
        path: z.string().min(1).max(1024).describe("relative to /workspace, or absolute"),
        title: z.string().max(200).optional(),
        public: z.boolean().optional().describe("host it publicly too (default false)"),
        target: BoxTargetSchema,
    }),
    output: z.object({
        post_id: z.string().describe("the new post (use it with library.post, show, look)"),
        kind: z.enum(["video", "image"]),
        bytes: z.number(),
        processing: z.boolean().describe("a video gets its posters and copies made over the next minute"),
        public_url: z.string().nullable(),
    }),
    ai: {
        tier: "free",
        only: true,
        summary: `Put a file from the box into Harmony's library like an upload (jpg png webp gif heic mp4 mov, typed by its bytes, max ${MAX_SINGLE_UPLOAD_BYTES / 1_000_000} MB). Convert anything else with ffmpeg first.`,
        params: ["path"],
        options: true,
        when: (f) => f.box === true || f.kernel === true,
    },
    handler: async (ctx, input) => {
        const started = Date.now();
        const trace: BoxRouteTrace = {
            requestedTarget: input.target ?? "auto",
            actualTarget: "none",
            transferMode: "none",
        };
        let okFlag = false;
        let errorCode: string | undefined;
        try {
            const thread = threadOf(ctx);
            const dev = await resolveDeviceBox(ctx, input.target, trace);
            if (dev) {
                trace.actualTarget = "device";
                const reply = await saveFromDevice(ctx, dev, input, trace);
                okFlag = true;
                return reply;
            }
            const box = workbenchPort(ctx);
            trace.actualTarget = "cloud";
            const st = await box.stat(thread, input.path);
            if (isError(st)) throw workbenchError("cobalt.box.save", st);
            if (st.size > 0) trace.bytes = st.size;
            if (st.size === 0) throw new OpError(400, "error.library.empty", "cobalt.box.save: the file is empty");
            if (st.size > MAX_SINGLE_UPLOAD_BYTES) {
                throw new OpError(413, "error.library.too_large", `cobalt.box.save: ${Math.ceil(st.size / 1_000_000)} MB is over the ${MAX_SINGLE_UPLOAD_BYTES / 1_000_000} MB cap; make it smaller with ffmpeg`);
            }
            const type = sniffSave(new Uint8Array(st.head));
            if (!type) {
                throw new OpError(415, "error.library.unsupported", "cobalt.box.save: not a jpg, png, webp, gif, heic, mp4 or mov by its bytes; convert it with ffmpeg (e.g. ffmpeg -i in.webm -c:v libx264 -c:a aac out.mp4)");
            }
            trace.transferMode = "inline";
            const body = await box.read(thread, input.path);
            if (isError(body)) throw workbenchError("cobalt.box.save", body);
            const name = baseName(input.path).replace(/\.[^.]*$/, "") + `.${type.ext}`;
            const q = new URLSearchParams({ name, queue: "1" });
            if (input.title) q.set("title", input.title);
            if (input.public) q.set("public", "1");
            const request = new Request("https://do.internal/studio/upload", {
                method: "PUT",
                headers: { "content-type": type.contentType, "content-length": String(st.size) },
                body: withLength(body, st.size),
                duplex: "half",
            } as RequestInit);
            const r = await studioUpload(ctx.app(), request, ctx.keyId!, q);
            const b = r.body as {
                item?: { id: string; bytes: number | null } | null;
                id?: string | null;
                public_url?: string | null;
                error?: { code?: string };
            };
            if (r.status !== 201 || !b.item) {
                const code = b.error?.code ?? "error.api.generic";
                throw new OpError(r.status, code, `cobalt.box.save failed: ${code}`);
            }
            const finalBytes = b.item.bytes ?? st.size;
            trace.bytes = finalBytes;
            okFlag = true;
            return ok({
                post_id: b.item.id,
                kind: type.contentType.startsWith("video/") ? "video" : "image",
                bytes: finalBytes,
                processing: typeof b.id === "string",
                public_url: b.public_url ?? null,
            });
        } catch (e) {
            errorCode = e instanceof OpError ? e.code : e instanceof Error ? e.name : "error";
            throw e;
        } finally {
            captureBoxRoute(ctx, "box.save", trace, started, okFlag, errorCode);
        }
    },
});

// ---- box.pull: library files into the box (33.11.1) ------------------------------------------------------------------

// What one pull may copy in (the box has 4 GB of disk, and it is wiped on sleep anyway).
export const PULL_MAX_BYTES = 1_000_000_000;
export const PULL_MAX_FILES = 10;

const EXT_BY_TYPE: Record<string, string> = {
    "video/mp4": "mp4",
    "video/quicktime": "mov",
    "video/webm": "webm",
    "image/jpeg": "jpg",
    "image/png": "png",
    "image/webp": "webp",
    "image/gif": "gif",
    "image/heic": "heic",
    "audio/mpeg": "mp3",
    "audio/mp4": "m4a",
};

function extOf(f: Pick<FileRow, "content_type" | "r2_key">): string {
    const t = (f.content_type ?? "").split(";")[0]!.trim().toLowerCase();
    if (EXT_BY_TYPE[t]) return EXT_BY_TYPE[t]!;
    const m = /\.([A-Za-z0-9]{1,5})$/.exec(f.r2_key);
    return m ? m[1]!.toLowerCase() : "bin";
}

type ReadBucket = { get(key: string): Promise<{ body: ReadableStream<Uint8Array>; size: number } | null> };

function bucketOf(ctx: OpContext, f: FileRow): ReadBucket {
    if (f.bucket === "originals") return ctx.env.ORIGINALS as unknown as ReadBucket;
    if (f.bucket === "media") return ctx.env.MEDIA as unknown as ReadBucket;
    throw new OpError(404, "error.library.not_found", `cobalt.box.pull: file ${f.id} has no stored bytes`);
}

// A post id -> the files it was saved as (every item of a gallery), else every file of the post; a file id -> that file.
async function pullFiles(ctx: OpContext, id: string): Promise<FileRow[]> {
    if (ITEM_ID_REGEX.test(id)) {
        const f = await ctx.db.prepare(`${FILE_SELECT} WHERE id = ?1`).bind(id).first<FileRow>();
        if (f && f.post_key !== id) return [f];
    }
    const { results } = await ctx.db.prepare(`${FILE_SELECT} WHERE post_key = ?1 ORDER BY item_index, created_at, id`).bind(id).all<FileRow>();
    if (results.length === 0) throw new OpError(404, "error.library.not_found", `cobalt.box.pull: no post or file with id ${id}`);
    const sources = results.filter(isSource);
    return (sources.length > 0 ? sources : results).slice(0, PULL_MAX_FILES);
}

const PulledSchema = z.object({
    path: z.string().describe("its name in /workspace"),
    file_id: z.string(),
    content_type: z.string().nullable(),
    bytes: z.number(),
    seconds: z.number().nullable(),
    width: z.number().nullable(),
    height: z.number().nullable(),
});

async function pullToDevice(
    ctx: OpContext,
    dev: { relay: KernelRelayPort; device: DeviceKernelInfo },
    files: FileRow[],
    asName: string | undefined,
    trace: BoxRouteTrace,
) {
    const caller = kernelCallerOf(ctx);
    const out: z.infer<typeof PulledSchema>[] = [];
    let total = 0;
    for (const f of files) {
        const obj = await bucketOf(ctx, f).get(f.r2_key);
        if (!obj) throw new OpError(404, "error.library.not_found", `cobalt.box.pull: the bytes of file ${f.id} are missing`);
        total += obj.size;
        if (total > PULL_MAX_BYTES) {
            await obj.body.cancel().catch(() => {});
            throw new OpError(413, "error.library.too_large", `cobalt.box.pull: over ${PULL_MAX_BYTES / 1_000_000_000} GB in one call; pull fewer files`);
        }
        const name = asName ?? `${f.id}.${extOf(f)}`;
        const guestPath = `/workspace/${name}`;
        if (obj.size <= DEVICE_INLINE_MAX_BYTES) {
            if (trace.transferMode === "none") trace.transferMode = "inline";
            // Small files (≤256 KiB): write inline over WebSocket via kernel.fs.write.
            const bytes = await readStreamBytes(obj.body);
            const w = await dev.relay.call({
                device_id: dev.device.device_id,
                op: "kernel.fs.write",
                args: { path: guestPath, content: toBase64(bytes), encoding: "base64" },
                timeout_ms: 60_000,
                caller,
            });
            if (!w.ok) throw new OpError(w.status, w.code, `cobalt.box.pull: ${w.message}`);
            const written = (w.result as { bytes_written?: number } | null)?.bytes_written;
            if (typeof written === "number" && written !== obj.size) {
                throw new OpError(503, "error.kernel.write_short", `cobalt.box.pull: ${name} arrived cut (${written} of ${obj.size} bytes); try again`);
            }
        } else {
            trace.transferMode = "signed_url";
            // Large files (>256 KiB): cancel R2 stream and download directly from public URL or signed preview URL.
            await obj.body.cancel().catch(() => {});
            let downloadUrl: string | null = f.url ?? null;
            if (!downloadUrl && ctx.chat?.mcp) {
                const token = await signPreviewToken(ctx.env.COBALT_API_KEY, {
                    k: ctx.chat.mcp.clientKeyId,
                    i: f.id,
                    e: ctx.now() + PREVIEW_TTL_MS,
                    p: 0,
                });
                downloadUrl = previewUrl(ctx.chat.mcp.origin, token, false);
            }
            if (!downloadUrl) {
                throw new OpError(
                    413,
                    "error.kernel.file_too_large",
                    `cobalt.box.pull: ${name} is over 256 KiB and private without MCP signed download links; use target: "cloud"`,
                );
            }
            const execPath = deviceExecPath(guestPath);
            const dl = await dev.relay.call({
                device_id: dev.device.device_id,
                op: "kernel.exec",
                args: {
                    cmd: `curl -fsSL -o ${shQuote(execPath)} ${shQuote(downloadUrl)} && stat -c %s ${shQuote(execPath)}`,
                    timeout_s: 120,
                },
                timeout_ms: CALL_MAX_TIMEOUT_MS,
                caller,
            });
            if (!dl.ok) throw new OpError(dl.status, dl.code, `cobalt.box.pull: ${dl.message}`);
            const execOut = (dl.result ?? {}) as { code?: number; stdout?: string; stderr?: string };
            if (execOut.code !== 0) {
                throw new OpError(502, "error.kernel.download_failed", `cobalt.box.pull: device download failed (${execOut.stderr?.trim() || `exit ${execOut.code}`})`);
            }
        }
        trace.bytes = total;
        out.push({ path: name, file_id: f.id, content_type: f.content_type, bytes: obj.size, seconds: f.duration, width: f.width, height: f.height });
    }
    return ok({ files: out });
}

export const boxPullOp = defineOp({
    name: "box.pull",
    auth: "key",
    runs: "worker",
    cors: false,
    input: z.object({
        id: z.string().min(1).max(64).describe("a post id (every file it was saved as, up to 10) or one file id"),
        as: z.string().regex(BOX_NAME_REGEX).optional().describe("a file name for a single file (default <file id>.<ext>)"),
        target: BoxTargetSchema,
    }),
    output: z.object({ files: z.array(PulledSchema) }),
    ai: {
        refs: { id: "file" },
        tier: "free",
        only: true,
        summary: `Copy a library post's files (or one file) into the box's /workspace, to edit with ffmpeg/ffprobe there and put the result back with box.save. Private files too: the box can't send a request body over 64 KB, so they leave it only through box.save. Up to ${PULL_MAX_BYTES / 1_000_000_000} GB a call.`,
        params: ["id"],
        options: true,
        when: (f) => f.box === true || f.kernel === true,
    },
    handler: async (ctx, input) => {
        const started = Date.now();
        const trace: BoxRouteTrace = {
            requestedTarget: input.target ?? "auto",
            actualTarget: "none",
            transferMode: "none",
        };
        let okFlag = false;
        let errorCode: string | undefined;
        try {
            const thread = threadOf(ctx);
            const files = await pullFiles(ctx, input.id);
            if (input.as && files.length > 1) throw new OpError(400, "error.make.refused", `cobalt.box.pull: "as" names one file, and post ${input.id} has ${files.length}; pull a file id`);
            const dev = await resolveDeviceBox(ctx, input.target, trace);
            if (dev) {
                trace.actualTarget = "device";
                const reply = await pullToDevice(ctx, dev, files, input.as, trace);
                okFlag = true;
                return reply;
            }
            const box = workbenchPort(ctx);
            trace.actualTarget = "cloud";
            const out: z.infer<typeof PulledSchema>[] = [];
            let total = 0;
            for (const f of files) {
                const obj = await bucketOf(ctx, f).get(f.r2_key);
                if (!obj) throw new OpError(404, "error.library.not_found", `cobalt.box.pull: the bytes of file ${f.id} are missing`);
                total += obj.size;
                if (total > PULL_MAX_BYTES) {
                    await obj.body.cancel().catch(() => {});
                    throw new OpError(413, "error.library.too_large", `cobalt.box.pull: over ${PULL_MAX_BYTES / 1_000_000_000} GB in one call; pull fewer files`);
                }
                trace.transferMode = "inline";
                const name = input.as ?? `${f.id}.${extOf(f)}`;
                const w = await box.write(thread, name, obj.body);
                if (isError(w)) throw workbenchError("cobalt.box.pull", w);
                if (w.size !== obj.size) throw new OpError(503, "error.workbench", `cobalt.box.pull: ${name} arrived cut (${w.size} of ${obj.size} bytes); try again`);
                trace.bytes = total;
                out.push({ path: name, file_id: f.id, content_type: f.content_type, bytes: w.size, seconds: f.duration, width: f.width, height: f.height });
            }
            okFlag = true;
            return ok({ files: out });
        } catch (e) {
            errorCode = e instanceof OpError ? e.code : e instanceof Error ? e.name : "error";
            throw e;
        } finally {
            captureBoxRoute(ctx, "box.pull", trace, started, okFlag, errorCode);
        }
    },
});

export const BOX_OPS = [boxRunOp, boxPullOp, boxSaveOp];
