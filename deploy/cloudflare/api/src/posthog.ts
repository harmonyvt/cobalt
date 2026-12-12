// PostHog (US cloud) events from the Worker (APP-API-CONTRACT.md section 58). Every op call (HTTP, chat, MCP), the
// warn/error lines and crashes the apps upload to POST /telemetry, and the cron's runs go to PostHog's capture API as
// plain fetches (no PostHog package). Off unless POSTHOG_PROJECT_TOKEN is set. Free of Cloudflare imports.
//
// Rules, one for every caller:
//  - Never changes an answer: a send is fire-and-forget through background() with its own timeout, and a failure is
//    only a console line.
//  - Never sends keys, request bodies, saved links, file contents or chat text: an op event carries the op's name,
//    who called it, the status, the error code and the time it took.
//  - One person: everything is `distinct_id: "owner"` (one-owner deployment). The app's own SDK identifies as
//    "owner" too, so its replays and these events sit on one person. An app request's `x-capy-session` (the SDK's
//    session id) becomes `$session_id`, so the server's events show inside that replay.
import { background } from "./background";

export const DEFAULT_HOST = "https://us.i.posthog.com";
export const DISTINCT_ID = "owner";
export const SESSION_HEADER = "x-capy-session";
export const INSTALL_HEADER = "x-capy-install";
export const CLIENT_HEADER = "x-capy-client";
export const SEND_TIMEOUT_MS = 3000;
const MAX_PROP_CHARS = 300;

export type PostHogEnv = { POSTHOG_PROJECT_TOKEN?: string; POSTHOG_HOST?: string };
export type PostHogEvent = { event: string; distinct_id: string; timestamp: string; properties: Record<string, unknown> };
export type FetchLike = (input: string, init: RequestInit) => Promise<Response>;

export type PostHogConfig = { token: string; host: string };

// The token and host, or null when PostHog is off.
export function postHogConfig(env: PostHogEnv): PostHogConfig | null {
    const token = (env.POSTHOG_PROJECT_TOKEN ?? "").trim();
    if (!token) return null;
    const host = (env.POSTHOG_HOST ?? "").trim().replace(/\/+$/, "") || DEFAULT_HOST;
    return { token, host };
}

const clip = (v: unknown): unknown => (typeof v === "string" && v.length > MAX_PROP_CHARS ? v.slice(0, MAX_PROP_CHARS) : v);

export function makeEvent(event: string, ts: number, properties: Record<string, unknown>): PostHogEvent {
    const props: Record<string, unknown> = { $lib: "capystore-worker" };
    for (const [k, v] of Object.entries(properties)) if (v !== undefined && v !== null) props[k] = clip(v);
    return { event, distinct_id: DISTINCT_ID, timestamp: new Date(ts).toISOString(), properties: props };
}

// POSTs one batch. Resolves either way; returns whether PostHog took it (tests read it).
export async function sendBatch(cfg: PostHogConfig, events: PostHogEvent[], fetchFn: FetchLike = fetch): Promise<boolean> {
    if (events.length === 0) return true;
    let timer: ReturnType<typeof setTimeout> | undefined;
    // AbortSignal timeouts are not always honoured in the Workers runtime: race our own (CLAUDE.md runtime lessons)
    const timeout = new Promise<"timeout">((resolve) => (timer = setTimeout(() => resolve("timeout"), SEND_TIMEOUT_MS)));
    try {
        const res = await Promise.race([
            fetchFn(`${cfg.host}/batch/`, {
                method: "POST",
                headers: { "content-type": "application/json" },
                body: JSON.stringify({ api_key: cfg.token, batch: events }),
            }),
            timeout,
        ]);
        if (res === "timeout") {
            console.error("[posthog] send timed out");
            return false;
        }
        if (!res.ok) console.error(`[posthog] send answered ${res.status}`);
        void res.body?.cancel().catch(() => {});
        return res.ok;
    } catch (e) {
        console.error("[posthog] send failed", e instanceof Error ? e.name : "error");
        return false;
    } finally {
        if (timer) clearTimeout(timer);
    }
}

// Fire-and-forget: hands the send to waitUntil when there is one. Never rejects.
export function capture(
    env: PostHogEnv,
    waitUntil: ((p: Promise<unknown>) => void) | undefined,
    events: PostHogEvent[],
    fetchFn?: FetchLike,
): Promise<void> {
    const cfg = postHogConfig(env);
    if (!cfg || events.length === 0) return Promise.resolve();
    return background(waitUntil, () => sendBatch(cfg, events, fetchFn)).catch(() => {});
}

// ---- op events ----------------------------------------------------------------------------------

export type OpSurface = "app" | "web" | "tool" | "service" | "chat" | "mcp" | "agent" | "swarm" | "public";

export type OpCall = {
    op: string;
    surface: OpSurface;
    status: number;
    ms: number;
    error?: string | null;
    host?: string; // api | share | stage | studio
    method?: string;
    keyId?: string | null;
    session?: string | null; // the app's PostHog session id
    install?: string | null;
    client?: string | null; // ios | macos | web, as the client said
    thread?: string | null; // chat or MCP thread
};

// The PostHog session id the app sent: a UUID (the SDK's are UUIDv7). Anything else is dropped.
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
export const cleanId = (v: string | null | undefined): string | null => (v && UUID.test(v.trim()) ? v.trim().toLowerCase() : null);
export const cleanClient = (v: string | null | undefined): string | null => (v && /^(ios|ipados|macos|web)$/i.test(v.trim()) ? v.trim().toLowerCase() : null);

// Who an HTTP call came from, from its caller and the app's headers.
export function httpSurface(caller: "key" | "service" | "chat" | "open", request: Request | undefined): OpSurface {
    if (caller === "service") return "service";
    if (caller === "open") return "public";
    const client = cleanClient(request?.headers.get(CLIENT_HEADER));
    if (client === "web") return "web";
    if (client) return "app";
    return "tool";
}

// Unkernel asset hosting ops emit their own richer `unkernel_asset` event; suppress duplicate `op` events except on
// 5xx failures (which also emit `$exception` OpFailed), 401 auth rejections, and service-caller rejections.
const UNKERNEL_ASSET_OPS = new Set(["unkernel.manifest", "unkernel.asset", "unkernel.asset.head"]);

// Whether an op call is worth an event. Public hosts (share pages, the stage canvas, studio) answer crawlers and OBS
// all day: only their failures are sent. /telemetry is its own mirror (below).
export function worthSending(c: OpCall): boolean {
    if (c.op === "telemetry") return false;
    if (UNKERNEL_ASSET_OPS.has(c.op)) return c.status >= 500 || c.status === 401 || c.surface === "service";
    if (c.surface === "public") return c.status >= 500;
    return true;
}

export function opEvent(c: OpCall, ts: number): PostHogEvent[] {
    const failed = c.status >= 500 || (c.status === 0 && !!c.error);
    const props: Record<string, unknown> = {
        op: c.op,
        surface: c.surface,
        status: c.status,
        ms: Math.round(c.ms),
        // HTTP 101 Switching Protocols is a successful WebSocket upgrade (e.g. `kernel.bridge`).
        ok: c.status === 101 || (c.status >= 200 && c.status < 400),
        error_code: c.error ?? undefined,
        route_host: c.host,
        method: c.method,
        // a key's id, never the key; chat:<thread> ids say which thread
        key_id: c.keyId ?? undefined,
        $session_id: cleanId(c.session) ?? undefined,
        install: cleanId(c.install) ?? undefined,
        client: cleanClient(c.client) ?? undefined,
        thread: c.thread ?? undefined,
    };
    const out = [makeEvent("op", ts, props)];
    if (failed) {
        out.push(
            makeEvent("$exception", ts, {
                ...props,
                $exception_list: [{ type: "OpFailed", value: `${c.op} answered ${c.status}${c.error ? ` ${c.error}` : ""}`, mechanism: { handled: true, synthetic: true } }],
                $exception_level: "error",
                source: "worker",
            }),
        );
    }
    return out;
}

// ---- the apps' telemetry batches (POST /telemetry) ------------------------------------------------

export type MirrorApp = { version: string; build: string; platform: string; os?: string | null; device?: string | null; process: string };
export type MirrorBatch = {
    app: MirrorApp;
    install: string;
    session?: string | null;
    events: { ts: number; level: string; cat: string; msg: string; data: Record<string, string | number | boolean> | null; session?: string | null }[];
    crashes: { ts: number; kind: string; summary: string; payload?: Record<string, unknown> | null; session?: string | null }[];
};

export type MetricKitStackFrame = {
    function: string;
    module?: string;
    instruction_addr?: string;
    in_app: boolean;
    resolved: boolean;
};

const IN_APP_BINARIES = new Set(["Cobalt", "CobaltKit", "CobaltShare", "CobaltWidgets", "CobaltKeyboard"]);

// Extracts up to 25 attributed call-stack frames from a MetricKit `callStackTree` payload so PostHog's
// `$exception_list` and `$exception_functions` pinpoint the crashing frames instead of `[]`.
export function extractMetricKitStack(
    payload: Record<string, unknown> | null | undefined,
): { frames: MetricKitStackFrame[]; topSummary: string } | null {
    if (!payload || typeof payload !== "object") return null;
    const tree = payload.callStackTree;
    if (!tree || typeof tree !== "object" || Array.isArray(tree)) return null;
    const callStacks = (tree as Record<string, unknown>).callStacks;
    if (!Array.isArray(callStacks) || callStacks.length === 0) return null;

    const stacks = callStacks.filter((s): s is Record<string, unknown> => !!s && typeof s === "object" && !Array.isArray(s));
    if (stacks.length === 0) return null;
    const chosen = stacks.find((s) => s.threadAttributed === true) ?? stacks[0];
    const rootFrames = chosen.callStackRootFrames;
    if (!Array.isArray(rootFrames) || rootFrames.length === 0) return null;

    const firstRoot = rootFrames[0];
    if (!firstRoot || typeof firstRoot !== "object" || Array.isArray(firstRoot)) return null;

    const chain: MetricKitStackFrame[] = [];
    let current: Record<string, unknown> | null = firstRoot as Record<string, unknown>;
    let depth = 0;
    while (current && depth < 128) {
        depth += 1;
        const binary = typeof current.binaryName === "string" ? current.binaryName.trim() : "";
        const symbol = typeof current.symbolName === "string" ? current.symbolName.trim() : "";
        const offset = typeof current.offsetIntoBinaryTextSegment === "number" && Number.isFinite(current.offsetIntoBinaryTextSegment)
            ? Math.max(0, Math.floor(current.offsetIntoBinaryTextSegment))
            : null;
        const address = typeof current.address === "number" && Number.isFinite(current.address)
            ? Math.max(0, Math.floor(current.address))
            : null;

        let fnName = "";
        if (symbol) {
            fnName = binary && offset !== null ? `${symbol} (${binary}+0x${offset.toString(16)})` : symbol;
        } else if (binary && offset !== null) {
            fnName = `${binary}+0x${offset.toString(16)}`;
        } else if (binary && address !== null) {
            fnName = `${binary}@0x${address.toString(16)}`;
        } else if (binary) {
            fnName = binary;
        } else if (address !== null) {
            fnName = `0x${address.toString(16)}`;
        }

        if (fnName) {
            const frame: MetricKitStackFrame = {
                function: fnName.slice(0, 160),
                in_app: binary ? IN_APP_BINARIES.has(binary) : false,
                resolved: symbol.length > 0,
            };
            if (binary) frame.module = binary.slice(0, 80);
            if (address !== null) frame.instruction_addr = `0x${address.toString(16)}`;
            chain.push(frame);
        }

        const sub = current.subFrames;
        if (Array.isArray(sub) && sub.length > 0 && sub[0] && typeof sub[0] === "object" && !Array.isArray(sub[0])) {
            current = sub[0] as Record<string, unknown>;
        } else {
            current = null;
        }
    }

    if (chain.length === 0) return null;
    // Keep the innermost 25 frames in PostHog/Sentry order (root -> leaf / crashing instruction last).
    const frames = chain.slice(-25);
    const topLabels: string[] = [];
    for (let i = frames.length - 1; i >= 0 && topLabels.length < 6; i--) {
        const label = frames[i].function;
        if (topLabels[topLabels.length - 1] !== label) topLabels.push(label);
    }
    return { frames, topSummary: topLabels.join(" <- ").slice(0, MAX_PROP_CHARS) };
}

// Warn and error lines become `app_log`, crashes `$exception`. Debug and info lines stay in D1 only (volume).
export function telemetryEvents(b: MirrorBatch, headerSession: string | null): PostHogEvent[] {
    const batchFallback = b.session === null ? undefined : (cleanId(b.session) ?? cleanId(headerSession) ?? undefined);
    const resolveSession = (itemSession: string | null | undefined): string | undefined =>
        itemSession === null ? undefined : (cleanId(itemSession) ?? batchFallback);
    const base = {
        install: cleanId(b.install) ?? undefined,
        platform: b.app.platform,
        app_version: b.app.version,
        app_build: b.app.build,
        os_version: b.app.os ?? undefined,
        device: b.app.device ?? undefined,
        process: b.app.process,
    };
    const out: PostHogEvent[] = [];
    for (const e of b.events) {
        if (e.level !== "warn" && e.level !== "error") continue;
        const data: Record<string, unknown> = {};
        for (const [k, v] of Object.entries(e.data ?? {})) data[`data_${k}`] = v;
        out.push(makeEvent("app_log", e.ts, { ...base, $session_id: resolveSession(e.session), ...data, level: e.level, cat: e.cat, msg: e.msg }));
    }
    for (const c of b.crashes) {
        const stack = extractMetricKitStack(c.payload);
        const exceptionItem: Record<string, unknown> = {
            type: c.kind,
            value: c.summary,
            mechanism: { handled: false, synthetic: true },
        };
        if (stack && stack.frames.length > 0) {
            exceptionItem.stacktrace = { type: "raw", frames: stack.frames };
        }
        out.push(
            makeEvent("$exception", c.ts, {
                ...base,
                $session_id: resolveSession(c.session),
                source: "app",
                crash_kind: c.kind,
                crash_top_frames: stack?.topSummary,
                $exception_list: [exceptionItem],
                $exception_level: c.kind === "crash" ? "fatal" : "error",
            }),
        );
    }
    return out;
}

// ---- cron ---------------------------------------------------------------------------------------

export function cronEvent(job: string, ts: number, ms: number, ok: boolean, detail: Record<string, unknown> = {}): PostHogEvent {
    const flat: Record<string, unknown> = {};
    for (const [k, v] of Object.entries(detail)) if (["string", "number", "boolean"].includes(typeof v)) flat[k] = v;
    return makeEvent("cron_run", ts, { ...flat, job, ms: Math.round(ms), ok });
}

// ---- swarms (section 59.10) -----------------------------------------------------------------------------------------

export type SwarmStage =
    | "planned"
    | "approved"
    | "declined"
    | "stop_asked"
    | "retry_planned"
    | "task_ended"
    | "finished"
    | "apply_started"
    | "applied"
    // section 61: messages between agents and their owner (counts only, never the text)
    | "asked"
    | "told"
    | "answered"
    | "ask_timeout";

// One step of a swarm's life as a `swarm` event. Only numbers, booleans and short strings (ids, modes, op names, error
// codes): never a prompt, an item, a proposal or a task's answer.
export function swarmEvent(stage: SwarmStage, swarm: string, ts: number, detail: Record<string, unknown> = {}): PostHogEvent {
    const flat: Record<string, unknown> = {};
    for (const [k, v] of Object.entries(detail)) {
        if (typeof v === "number" || typeof v === "boolean") flat[k] = v;
        else if (typeof v === "string") flat[k] = v.slice(0, 200);
        else if (Array.isArray(v) && v.every((x) => typeof x === "string")) flat[k] = v.slice(0, 30);
    }
    return makeEvent("swarm", ts, { ...flat, stage, swarm, thread: `swarm:${swarm}` });
}

// ---- unkernel / device kernel relay / box routing -------------------------------------------------------------------

export type KernelRelayStage = "connected" | "disconnected" | "rpc" | "rpc_timeout" | "rpc_cancelled" | "offline";

// Strip accidental credential substrings (`Api-Key ...`, `Bearer ...`) before clipping.
const SECRET_VALUE_RE = /(?:api[-_]?key|bearer)(?:\s*[:=]\s*|\s+)\S+/gi;
const SECRET_LABEL_RE = /(?:api[-_]?key|bearer)/gi;
const MAX_DETAIL_CHARS = 200;

function sanitizeDetailString(s: string): string {
    return s.replace(SECRET_VALUE_RE, "[redacted]").replace(SECRET_LABEL_RE, "[redacted]").slice(0, MAX_DETAIL_CHARS);
}

function sanitizeDetail(detail: Record<string, unknown>): Record<string, unknown> {
    const flat: Record<string, unknown> = {};
    for (const [k, v] of Object.entries(detail)) {
        if (v === null || v === undefined) continue;
        if (typeof v === "boolean") flat[k] = v;
        else if (typeof v === "number" && Number.isFinite(v)) flat[k] = v;
        else if (typeof v === "string") flat[k] = sanitizeDetailString(v);
        else if (Array.isArray(v) && v.every((x) => typeof x === "string")) {
            flat[k] = v.slice(0, 30).map((x) => sanitizeDetailString(x));
        }
    }
    return flat;
}

// DeviceKernelRelay lifecycle & RPC telemetry. Flat primitives only; never raw device names, commands, or secrets.
export function kernelRelayEvent(stage: KernelRelayStage, ts: number, detail: Record<string, unknown> = {}): PostHogEvent {
    return makeEvent("kernel_relay", ts, { ...sanitizeDetail(detail), stage });
}

// Unified box.* routing telemetry (device vs cloud, transfer mode, latency). Never commands, paths, or file bytes.
export function boxRouteEvent(ts: number, detail: Record<string, unknown> = {}): PostHogEvent {
    return makeEvent("box_route", ts, sanitizeDetail(detail));
}

// Unkernel R2 manifest / rootfs asset hosting telemetry. Never arbitrary user-supplied paths or secrets.
export function unkernelAssetEvent(ts: number, detail: Record<string, unknown> = {}): PostHogEvent {
    return makeEvent("unkernel_asset", ts, sanitizeDetail(detail));
}
