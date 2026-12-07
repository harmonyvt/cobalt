// Live Activity push (APP-API-CONTRACT.md section 8, apple/CONTRACT-LIVE.md): the
// token and run store (Durable Object storage), the content-state builder and its
// merge / coalesce rule, the payloads, and the /live routes inside the Durable
// Object. Free of Cloudflare imports so it runs under plain node in the tests; the
// APNs wire work is apns.ts.
//
// Storage keys (all in the one `main` Durable Object, next to job:/save:/sweep:at):
//   live:start:<key id>   {token, env, updatedAt}   one per API key (one key per device)
//   live:jobstart:<key id> the same, for the job island (8.13); preferred for push-to-start when present
//   live:run:<run>        the run record (RunRecord)
//   live:sid:<sid>        run ids registered for a studio session
//   live:health:<key id>  {badAt, reason}           the last non-token APNs failure
//   live:idx:<key id>:<run>  RunIndexEntry          small index of every run: the caps, the
//                         cleanup, hasActiveRuns and the end retries read this, never
//                         the run records
//   live:startat:<key id> unix ms of the last push-to-start (one per key per 10 s)
//   live:jwt              the APNs provider token (apns.ts), kept across DO evictions
//
// Nothing here runs after a response: the studio hooks are awaited by the poll or
// the sweep that caused them (a trailing flush would not survive the response), and
// the latest counter value is re-sent by the next poll or sweep.

import type { ApnsClient, ApnsPush, Delivery, Environment } from "./apns";
import { STUDIO_SID_REGEX } from "./gate";
import { KEY_ID_HEADER } from "./headers";
import type { SaveProgress } from "./studio";
import type { KV } from "./webp";
import { asJobPayload, jobOfSave } from "./job-live";

// ---- constants --------------------------------------------------------------------

export const LIVE_PUSH_MS = 3000;
export const LIVE_SWEEP_DELAY_S = 2;
export const LIVE_RUN_TTL_MS = 8 * 60 * 60 * 1000;
export const LIVE_ENDED_TTL_MS = 60 * 60 * 1000;
export const LIVE_START_TOKEN_TTL_MS = 60 * 24 * 60 * 60 * 1000;
export const LIVE_HEALTH_MS = 10 * 60 * 1000;
export const LIVE_COALESCE_MS = 1000;
// A run waiting on a server step whose content has not changed (a slow fetch, a long decode) is pushed again after
// this long with a fresh stale-date, so the island never says "waiting for cobalt…" while the work is fine.
// Well inside STALE_S (120 s): a lost refresh still leaves room for the next one.
export const LIVE_REFRESH_MS = 45_000;
// A run whose state has not changed for this long is over, whatever it last said: an app killed mid-upload, a step
// that never reported back. The watchdog (`watchQuiet`, from the sweep) ends it, so no island sits on an old state.
export const LIVE_QUIET_END_MS = 10 * 60 * 1000;
export const LIVE_LOST_CODE = "error.live.lost";
export const LIVE_MAX_BODY_BYTES = 4096;
// Caps (error.live.too_many_runs, 429): runs a key may hold that have not ended, runs a
// key may hold at all (ended ones stay for LIVE_ENDED_TTL_MS), runs per studio session.
export const LIVE_MAX_OPEN_RUNS_PER_KEY = 16;
export const LIVE_MAX_RUNS_PER_KEY = 64;
export const LIVE_MAX_RUNS_PER_SID = 16;
// At most one push-to-start per key in this window.
export const LIVE_START_MIN_GAP_MS = 10_000;
// A failed `end` push is retried by the sweep after each of these (after the first failure,
// then after each further one): 3 retries over about a minute, then only a poll retries.
export const LIVE_END_RETRY_DELAYS_MS: readonly number[] = [5_000, 15_000, 40_000];
const START_WINDOW_PREFIX = "live:startat:";
// The job island's push-to-start tokens (8.13): one per key, beside `live:start:<key id>`.
export const JOB_START_PREFIX = "live:jobstart:";
// Agent and MCP jobs (`startAgent`): the devices whose start tokens were refreshed most recently, at most this many.
// One: a phone can hold start tokens under several keys (an old key and its current session), and each of them
// starts its own activity on the same screen (seen live 2026-11-13: two islands for one save). The newest token is
// the one the app refreshed last, so it is the phone in use.
export const LIVE_AGENT_MAX_DEVICES = 1;

// The island's device among the start tokens (newest first): the iPhone. "Newest" alone picked whichever device opened
// the app last, so an iPad opened a minute before a swarm plan took the island and the phone showed nothing (seen live
// 2026-11-16). A device session's `platform` says which is which: "ios" first, then keys with no platform (an old client
// key on a phone), then the rest (iPad, Mac); newest first within each. Any D1 trouble keeps the newest-first order.
export async function phoneFirst<T extends { keyId: string }>(db: D1Database, devices: T[]): Promise<T[]> {
    if (devices.length < 2) return devices;
    let platform = new Map<string, string | null>();
    try {
        const ids = devices.map((d) => d.keyId).slice(0, 50);
        const rows = await db
            .prepare(`SELECT id, platform FROM api_keys WHERE id IN (${ids.map((_, i) => `?${i + 1}`).join(", ")})`)
            .bind(...ids)
            .all<{ id: string; platform: string | null }>();
        platform = new Map((rows.results ?? []).map((r) => [r.id, r.platform]));
    } catch {
        return devices;
    }
    const rank = (keyId: string) => {
        const p = platform.get(keyId) ?? null;
        return p === "ios" ? 0 : p === null ? 1 : 2;
    };
    return devices.map((d, i) => ({ d, i })).sort((a, b) => rank(a.d.keyId) - rank(b.d.keyId) || a.i - b.i).map(({ d }) => d);
}

export const STALE_S = 120;
export const STALE_READY_S = 30 * 60;
// How long a finished island stays on the Lock Screen (the Dynamic Island lets go at once). Short on purpose: a card
// that sat there for 15 minutes read as "it never ends" (2026-11-13). A result with a link to copy gets a little longer.
export const DISMISS_DONE_S = 60;
export const DISMISS_DONE_LINK_S = 120;
export const DISMISS_FAILED_S = 300;
export const EXPIRE_COUNTER_S = 60;
export const EXPIRE_STAGE_S = 3600;

export const RUN_ID_REGEX = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;
export const TOKEN_REGEX = /^[0-9a-f]{64,200}$/;

// ---- the content state ------------------------------------------------------------

export const STAGES = ["fetching", "uploading", "saving", "reading", "ready", "rendering", "done", "failed"] as const;
export type Stage = (typeof STAGES)[number];

// The stages the device performs and may relay (CONTRACT-LIVE.md 2.1).
export const DEVICE_STAGES: readonly Stage[] = ["uploading", "reading", "ready", "failed"];
// The stages a run is waiting on the server in.
const SERVER_WAIT_STAGES: readonly Stage[] = ["fetching", "saving", "rendering"];

// LiveContentState (Swift property names, camelCase: ActivityKit decodes the pushed
// content-state by property name). Absent optionals are omitted, never null.
export type LiveState = {
    stage: Stage;
    rail: number;
    since: number;
    waking: boolean;
    packing: boolean;
    bytes?: number;
    total?: number;
    framesDone?: number;
    framesTotal?: number;
    title?: string;
    duration?: number;
    resultURL?: string;
    resultBytes?: number;
    resultWidth?: number;
    resultHeight?: number;
    resultSeconds?: number;
    failure?: string;
    code?: string;
    // Set while a Bria background-removal job owns this run (section 67). Absent for a save or a webp,
    // so those states stay byte for byte what they were.
    work?: "rmbg";
};

const INT_KEYS = ["bytes", "total", "framesDone", "framesTotal", "resultBytes", "resultWidth", "resultHeight"] as const;
const NUM_KEYS = ["duration", "resultSeconds"] as const;
const STR_KEYS = ["title", "resultURL", "failure", "code"] as const;
const MAX_STR = 300;

// Canonical key order (the order of the parity fixture), so two equal states
// serialise to the same bytes.
const KEY_ORDER = [
    "stage", "rail", "since", "waking", "packing", "bytes", "total", "framesDone", "framesTotal",
    "title", "duration", "resultURL", "resultBytes", "resultWidth", "resultHeight", "resultSeconds",
    "failure", "code", "work",
] as const;

export function canonical(s: LiveState): LiveState {
    const out: Record<string, unknown> = {};
    const src = s as Record<string, unknown>;
    for (const k of KEY_ORDER) {
        const v = src[k];
        if (v !== undefined && v !== null) out[k] = v;
    }
    return out as LiveState;
}

export const sameState = (a: LiveState | null, b: LiveState | null): boolean =>
    a !== null && b !== null && JSON.stringify(canonical(a)) === JSON.stringify(canonical(b));

const isRecord = (v: unknown): v is Record<string, unknown> =>
    typeof v === "object" && v !== null && !Array.isArray(v);

// The device's state, reduced to the allow-listed keys with their types (null when
// anything is off). Int fields must be integers: Swift decodes a fractional number
// into an Int as an error and would drop the whole update.
export function sanitizeState(raw: unknown): LiveState | null {
    if (!isRecord(raw)) return null;
    if (typeof raw.stage !== "string" || !(STAGES as readonly string[]).includes(raw.stage)) return null;
    const rail = raw.rail;
    if (typeof rail !== "number" || !Number.isInteger(rail) || rail < 0 || rail > 3) return null;
    if (typeof raw.since !== "number" || !Number.isFinite(raw.since)) return null;
    if (typeof raw.waking !== "boolean" || typeof raw.packing !== "boolean") return null;
    const out: Record<string, unknown> = {
        stage: raw.stage,
        rail,
        since: raw.since,
        waking: raw.waking,
        packing: raw.packing,
    };
    for (const k of INT_KEYS) {
        const v = raw[k];
        if (v === undefined || v === null) continue;
        if (typeof v !== "number" || !Number.isSafeInteger(v)) return null;
        out[k] = v;
    }
    for (const k of NUM_KEYS) {
        const v = raw[k];
        if (v === undefined || v === null) continue;
        if (typeof v !== "number" || !Number.isFinite(v)) return null;
        out[k] = v;
    }
    for (const k of STR_KEYS) {
        const v = raw[k];
        if (v === undefined || v === null) continue;
        if (typeof v !== "string" || v.length > MAX_STR) return null;
        out[k] = v;
    }
    if (raw.work === "rmbg") out.work = "rmbg";
    return canonical(out as LiveState);
}

// ---- the server's events and the merge --------------------------------------------

export type LiveSaveEvent =
    | { kind: "progress"; progress: SaveProgress; title?: string | null; duration?: number | null }
    | { kind: "failed"; code: string }
    // the save is in the library (only a share-sheet run the server started ends on it: `serverOnly`)
    | { kind: "saved"; bytes: number | null; width: number | null; height: number | null; seconds: number | null };
export type LiveRenderEvent = (
    | { kind: "accepted"; title?: string | null; duration?: number | null }
    | { kind: "pending"; phase: "fetching" | "decode" | "pack" | null; framesDone: number | null; framesTotal: number | null }
    | { kind: "success"; url: string; bytes: number | null; width: number | null; height: number | null; seconds: number | null }
    | { kind: "failed"; code: string }
) & { work?: "rmbg" };
export type LiveHooks = {
    onSave(sid: string, e: LiveSaveEvent): Promise<void>;
    onRender(sid: string, job: string, e: LiveRenderEvent): Promise<void>;
    // any run with an update token waiting on a server step (the sweep's 2 s cadence)
    hasActiveRuns(): Promise<boolean>;
    // `POST /studio` from the instant share (`live` field): push-start an activity for the new session
    startShare?(keyId: string, sid: string, raw: unknown, awaitsMake: boolean): Promise<void>;
    // a save or make the chat agent or an MCP client started, or a browser extension save (`browser`):
    // push-start the island on the owner's newest iPhone (8.11)
    startAgent?(sid: string, o: { kind: "save" | "make"; job?: string | null; service: string; ref: string; title?: string | null; browser?: boolean }): Promise<void>;
};

// What the merge consumes: the events reduced to the state they describe.
export type StateEvent = (
    | { t: "fetching"; waking: boolean; bytes?: number | null; total?: number | null; title?: string | null; duration?: number | null }
    | { t: "saving"; bytes: number | null; total: number | null; title?: string | null; duration?: number | null }
    | { t: "rendering"; framesDone: number | null; framesTotal: number | null; packing: boolean; title?: string | null; duration?: number | null }
    | { t: "done"; url: string; bytes: number | null; width: number | null; height: number | null; seconds: number | null }
    | { t: "saved"; bytes: number | null; width: number | null; height: number | null; seconds: number | null }
    | { t: "failed"; code: string; phase: "saving" | "rendering" }
) & { work?: "rmbg" | null };

export function stateEventOfSave(e: LiveSaveEvent): StateEvent {
    if (e.kind === "failed") return { t: "failed", code: e.code, phase: "saving" };
    if (e.kind === "saved") return { t: "saved", bytes: e.bytes, width: e.width, height: e.height, seconds: e.seconds };
    const p = e.progress;
    if (p.step === "fetching") {
        // Large alarm-driven stream saves report byte progress while fetching: carry bytes/total so the Live Activity
        // shows GB progress & percent and updates `changedAt` (preventing watchQuiet from ending multi-hour VOD saves).
        if (p.engine === "stream") {
            return { t: "fetching", waking: p.waking, bytes: p.bytes, total: p.total, title: e.title, duration: e.duration };
        }
        return { t: "fetching", waking: p.waking };
    }
    return { t: "saving", bytes: p.bytes, total: p.total, title: e.title, duration: e.duration };
}

export function stateEventOfRender(e: LiveRenderEvent): StateEvent {
    // A webp render clears `work`. A background-removal event sets it. Absent means "not a render event".
    const work = e.work === "rmbg" ? "rmbg" : null;
    switch (e.kind) {
        case "accepted":
            return { t: "rendering", framesDone: null, framesTotal: null, packing: false, title: e.title, duration: e.duration, work };
        case "pending":
            if (e.phase === "decode") {
                return { t: "rendering", framesDone: e.framesDone, framesTotal: e.framesTotal, packing: false, work };
            }
            if (e.phase === "pack") {
                // img2webp has no count: done = total = the frames made
                const n = e.framesTotal ?? e.framesDone;
                return { t: "rendering", framesDone: n, framesTotal: n, packing: true, work };
            }
            return { t: "rendering", framesDone: null, framesTotal: null, packing: false, work };
        case "success":
            return { t: "done", url: e.url, bytes: e.bytes, width: e.width, height: e.height, seconds: e.seconds, work };
        case "failed":
            return { t: "failed", code: e.code, phase: "rendering", work };
    }
}

const stageOf: Record<StateEvent["t"], Stage> = {
    fetching: "fetching",
    saving: "saving",
    rendering: "rendering",
    done: "done",
    // a save with nothing made from it: done with no resultURL (the widget says it is in the library)
    saved: "done",
    failed: "failed",
};

const RAIL: Record<string, number> = { fetching: 0, saving: 1, rendering: 3, done: 3 };

const setNum = (o: LiveState, k: "bytes" | "total" | "framesDone" | "framesTotal" | "resultBytes" | "resultWidth" | "resultHeight", v: number | null | undefined) => {
    if (typeof v === "number" && Number.isSafeInteger(v)) o[k] = v;
};

// The merge rule (CONTRACT-LIVE.md 2.3, same as the app's builder): when the stage
// changes, bytes / total / framesDone / framesTotal / packing reset and `since`
// becomes now (a `fetching` state keeps the registered one); title and duration
// carry over and update when known. `now` is ms; `since` is unix seconds.
export function nextState(prev: LiveState | null, ev: StateEvent, now: number): LiveState {
    const nowS = Math.floor(now / 1000);
    const stage = stageOf[ev.t];
    const same = prev?.stage === stage;
    const out: LiveState = {
        stage,
        rail: stage === "failed" ? (prev?.rail ?? (ev.t === "failed" && ev.phase === "rendering" ? 3 : 1)) : RAIL[stage]!,
        since: stage === "fetching" ? (prev?.since ?? nowS) : same ? prev!.since : nowS,
        waking: false,
        packing: false,
    };
    const title = (ev as { title?: string | null }).title;
    const duration = (ev as { duration?: number | null }).duration;
    const carriedTitle = typeof title === "string" && title !== "" ? title : prev?.title;
    const carriedDuration = typeof duration === "number" && Number.isFinite(duration) ? duration : prev?.duration;

    switch (ev.t) {
        case "fetching":
            out.waking = ev.waking;
            setNum(out, "bytes", ev.bytes);
            setNum(out, "total", ev.total);
            break;
        case "saving":
            setNum(out, "bytes", ev.bytes);
            setNum(out, "total", ev.total);
            break;
        case "rendering":
            out.packing = ev.packing;
            setNum(out, "framesDone", ev.framesDone);
            setNum(out, "framesTotal", ev.framesTotal);
            break;
        case "done":
            out.resultURL = ev.url.slice(0, MAX_STR);
            setNum(out, "resultBytes", ev.bytes);
            setNum(out, "resultWidth", ev.width);
            setNum(out, "resultHeight", ev.height);
            if (typeof ev.seconds === "number" && Number.isFinite(ev.seconds)) out.resultSeconds = ev.seconds;
            break;
        case "saved":
            setNum(out, "resultBytes", ev.bytes);
            setNum(out, "resultWidth", ev.width);
            setNum(out, "resultHeight", ev.height);
            if (typeof ev.seconds === "number" && Number.isFinite(ev.seconds)) out.resultSeconds = ev.seconds;
            break;
        case "failed":
            out.failure = failureKey(ev.code, ev.phase);
            out.code = ev.code.slice(0, MAX_STR);
            break;
    }
    if (carriedTitle !== undefined) out.title = carriedTitle.slice(0, MAX_STR);
    if (carriedDuration !== undefined) out.duration = carriedDuration;
    // null clears it (a webp render after a background removal); absent keeps whatever the run was doing
    const hinted = ev.work;
    const work = hinted === "rmbg" ? "rmbg" : hinted === null ? undefined : prev?.work;
    if (work === "rmbg") out.work = "rmbg";
    return canonical(out);
}

// A port of apple/CobaltKit/Sources/CobaltKit/API/ErrorMap.swift `mapFailure`,
// returning the PipelineFailure case name. A code it cannot place is `server`.
export function failureKey(code: string, phase: "saving" | "rendering"): string {
    if (code.startsWith("error.api.fetch.") || code.startsWith("error.api.content.") || code.startsWith("error.api.link.")) {
        return "fetchFailed";
    }
    switch (code) {
        case "error.webp.no_video":
        case "error.webp.bad_source":
        case "error.webp.download_failed":
            return "fetchFailed";
        case "error.api.auth.key.missing":
            return "keyMissing";
        case "error.api.auth.key.invalid":
        case "error.api.auth.key.not_api_key":
        case "error.api.auth.key.not_found":
            return "keyInvalid";
        case "error.studio.busy":
            return "serverBusy";
        case "error.webp.busy":
            return "renderBusy";
        case "error.webp.job_lost":
        case "error.studio.save_lost":
            return phase === "rendering" ? "renderLost" : "server";
        case "error.studio.expired":
            return "expired";
        case "error.library.too_large":
        case "error.studio.too_large":
        case "error.webp.too_large":
            return "tooLarge";
        case "error.webp.unsupported":
        case "error.library.unsupported":
        case "error.studio.not_video":
            return "unsupported";
        default:
            return "server";
    }
}

// ---- copy and payloads (all lowercase, no sound) ----------------------------------

// The app's Format.bytes: "841 KB", "4.5 MB", "1.2 GB".
export function formatBytes(n: number): string {
    if (n >= 1_000_000_000) return `${(n / 1e9).toFixed(1)} GB`;
    if (n >= 1_000_000) return `${(n / 1e6).toFixed(1)} MB`;
    return `${Math.max(1, Math.round(n / 1e3))} KB`;
}

export type RunAttributes = { run: string; input: "link" | "file"; service: string; ref: string; origin: "app" | "share" };

export const isTerminal = (s: LiveState) => s.stage === "done" || s.stage === "failed";

const secs = (ms: number) => Math.floor(ms / 1000);
const staleDate = (s: LiveState, now: number) => secs(now) + (s.stage === "ready" ? STALE_READY_S : STALE_S);

export function updatePayload(state: LiveState, now: number) {
    return {
        aps: {
            timestamp: secs(now),
            event: "update",
            "content-state": canonical(state),
            "stale-date": staleDate(state, now),
        },
    };
}

export function startPayload(a: RunAttributes, state: LiveState, now: number, alertBody?: string) {
    return {
        aps: {
            timestamp: secs(now),
            event: "start",
            "attributes-type": "CobaltActivityAttributes",
            attributes: { run: a.run, input: a.input, service: a.service, ref: a.ref, origin: a.origin },
            "content-state": canonical(state),
            "stale-date": staleDate(state, now),
            "input-push-token": 1,
            alert: { title: "capystore", body: alertBody ?? (a.input === "file" ? `uploading ${a.ref}` : `fetching from ${a.service}`) },
        },
    };
}

// The lock-screen alert of an agent's push-start (section 8.11); undefined keeps the default.
export function agentAlert(r: Pick<RunRecord, "agent" | "attributes">): string | undefined {
    if (r.agent === "browser") return r.attributes.service ? `saving from ${r.attributes.service} in your browser` : "saving from your browser";
    if (r.agent === "save") return r.attributes.service ? `your agent is saving from ${r.attributes.service}` : "your agent is saving a link";
    if (r.agent === "make") return r.attributes.ref ? `your agent is making something from ${r.attributes.ref}` : "your agent is making something";
    return undefined;
}

// `end`: a finished run dismisses after 15 minutes (done) or 5 (failed) with a short
// alert; an `immediate` end (DELETE) dismisses now, with no alert.
export function endPayload(a: RunAttributes, state: LiveState, now: number, immediate = false) {
    const aps: Record<string, unknown> = {
        timestamp: secs(now),
        event: "end",
        "content-state": canonical(state),
    };
    if (immediate) {
        aps["dismissal-date"] = secs(now);
    } else if (state.stage === "done") {
        aps["dismissal-date"] = secs(now) + (state.resultURL ? DISMISS_DONE_LINK_S : DISMISS_DONE_S);
        aps.alert = {
            // no resultURL: a save the instant share started, now in the library
            title: state.work === "rmbg" ? "background removed" : state.resultURL === undefined && a.origin === "share" ? "saved to capystore" : "webp ready",
            body: typeof state.resultBytes === "number" ? `${a.service} · ${formatBytes(state.resultBytes)}` : a.service,
        };
    } else {
        aps["dismissal-date"] = secs(now) + DISMISS_FAILED_S;
        aps.alert = { title: "capystore couldn't finish", body: "open capystore to see what happened." };
    }
    return { aps };
}

// A run's push payload: today's shape, or the job island's (8.13) for a run registered with `type: "job"`.
export function runPayload(r: Pick<RunRecord, "type" | "attributes" | "state" | "agent">, base: { aps: Record<string, unknown> }, now: number) {
    return r.type === "job" ? asJobPayload(base, jobOfSave(r.attributes, r.state, r.agent), now) : base;
}

// ---- records ----------------------------------------------------------------------

export type StartToken = { token: string; env: Environment; updatedAt: number };
export type RunRecord = {
    run: string;
    keyId: string;
    sid: string | null;
    job: string | null;
    env: Environment;
    updateToken: string | null;
    attributes: RunAttributes;
    state: LiveState;
    // the last content state APNs accepted
    sent: LiveState | null;
    lastPushAt: number;
    startedAt: number | null;
    endedAt: number | null;
    createdAt: number;
    // A push-to-start is recorded here BEFORE it leaves, and kept when its outcome is
    // unknown (sent, no answer seen: Apple may have started the activity). A run whose
    // start was attempted is never sent a second one, so a retry cannot make two
    // activities; a start that provably never reached Apple clears it again.
    startAttemptedAt?: number | null;
    // Failed `end` pushes: how many, and when the sweep tries again (null: gave up, only
    // a client poll retries from then on).
    endTries?: number;
    endRetryAt?: number | null;
    // When `state` last changed (the quiet watchdog); absent on runs from before it: createdAt then.
    changedAt?: number;
    // The device's activity is the one job island (8.13, CONTRACT-JOBLIVE): every push carries JobLiveState.
    type?: "job";
    // Started by the server for an instant share (`startShare`): no device relays its
    // steps, so the save's "saved" ends it, unless a make follows (`awaitsMake`: the
    // render's result ends it then).
    serverOnly?: boolean;
    awaitsMake?: boolean;
    // Started by the server for a job the chat agent or an MCP client began (`startAgent`, section 8.11): the alert
    // that wakes the island says so.
    agent?: "save" | "make" | "browser";
};
// The small per-run index (`live:idx:<key id>:<run>`): everything the caps, the
// cleanup, hasActiveRuns and the end retries need without reading run records.
export type RunIndexEntry = {
    run: string;
    keyId: string;
    sid: string | null;
    createdAt: number;
    endedAt: number | null;
    // an update token and a server step to wait on (the sweep's 2 s cadence)
    active: boolean;
    // when the sweep retries a failed end push
    retryAt: number | null;
};
type Health = { badAt: number; reason: string };

const IDX_PREFIX = "live:idx:";
const idxKey = (keyId: string, run: string) => `${IDX_PREFIX}${keyId}:${run}`;

export type LiveReply = { status: number; body: unknown };
const err = (status: number, code: string): LiveReply => ({ status, body: { status: "error", error: { code } } });
const badRequest = () => err(400, "error.live.bad_request");
const notFound = () => err(404, "error.live.not_found");
const tooManyRuns = () => err(429, "error.live.too_many_runs");
const noContent = (): LiveReply => ({ status: 204, body: null });

export type LiveDeps = {
    storage: KV;
    db: D1Database;
    now: () => number;
    // null: the APNs secrets are not configured (capability false, nothing is sent)
    apns: ApnsClient | null;
    // a new run id for `startAgent` (tests pin it); crypto.randomUUID by default
    uuid?: () => string;
    // arms the job sweep (index.ts: scheduleSweepSoon); called when an end push failed,
    // so the sweep retries it with nobody polling
    scheduleSweep?: () => Promise<void>;
};

const ENVS: readonly string[] = ["sandbox", "production"];
const isEnv = (v: unknown): v is Environment => typeof v === "string" && ENVS.includes(v);

const parseJson = (raw: string): Record<string, unknown> | null => {
    try {
        if (new TextEncoder().encode(raw).length > LIVE_MAX_BODY_BYTES) return null;
        const v = JSON.parse(raw);
        return isRecord(v) ? v : null;
    } catch {
        return null;
    }
};

type Registration = {
    env: Environment;
    updateToken: string | null;
    session: string | null;
    start: boolean;
    attributes: RunAttributes;
    state: LiveState;
    job: boolean;
};

function parseRegistration(run: string, b: Record<string, unknown>): Registration | null {
    if (!isEnv(b.environment)) return null;
    const token = b.update_token;
    if (token !== undefined && token !== null && (typeof token !== "string" || !TOKEN_REGEX.test(token))) return null;
    const session = b.session;
    if (session !== undefined && session !== null && (typeof session !== "string" || !STUDIO_SID_REGEX.test(session))) return null;
    const start = b.start;
    if (start !== undefined && start !== null && typeof start !== "boolean") return null;
    const a = b.attributes;
    if (!isRecord(a) || a.run !== run) return null;
    if (a.input !== "link" && a.input !== "file") return null;
    if (a.origin !== "app" && a.origin !== "share") return null;
    if (typeof a.service !== "string" || a.service.length > 120) return null;
    if (typeof a.ref !== "string" || a.ref.length > 120) return null;
    const state = sanitizeState(b.state);
    if (!state) return null;
    return {
        env: b.environment,
        updateToken: (token as string | null | undefined) ?? null,
        session: (session as string | null | undefined) ?? null,
        start: start === true,
        attributes: { run, input: a.input, service: a.service, ref: a.ref, origin: a.origin },
        state,
        job: b.type === "job",
    };
}

// ---- the service ------------------------------------------------------------------

export class LiveService implements LiveHooks {
    // run id -> the operation running on it (events, polls and the sweep may race)
    private chains = new Map<string, Promise<unknown>>();
    // one at a time: the run caps and the per-key start window are check-then-write
    private gate: Promise<unknown> = Promise.resolve();
    // run id -> the index entry last written (so an unchanged one is not written again)
    private idxSeen = new Map<string, string>();
    // key id -> the health record (null: none). One DO instance owns every write, so this
    // is coherent; it spares a storage read per dispatch and a write per success.
    private health = new Map<string, Health | null>();

    constructor(private d: LiveDeps) {}

    configured(): boolean {
        return this.d.apns !== null;
    }

    private withRun<T>(run: string, fn: () => Promise<T>): Promise<T> {
        const prev = this.chains.get(run) ?? Promise.resolve();
        const p = prev.catch(() => {}).then(fn);
        this.chains.set(run, p);
        const clear = () => {
            if (this.chains.get(run) === p) this.chains.delete(run);
        };
        p.then(clear, clear);
        return p;
    }

    private serial<T>(fn: () => Promise<T>): Promise<T> {
        const p = this.gate.catch(() => {}).then(fn);
        this.gate = p;
        return p;
    }

    // ---- storage ----

    private getRun = (run: string) => this.d.storage.get<RunRecord>(`live:run:${run}`);

    private entryOf(r: RunRecord): RunIndexEntry {
        return {
            run: r.run,
            keyId: r.keyId,
            sid: r.sid,
            createdAt: r.createdAt,
            endedAt: r.endedAt,
            active: !!r.updateToken && !r.endedAt && SERVER_WAIT_STAGES.includes(r.state.stage),
            retryAt: r.updateToken && !r.endedAt && isTerminal(r.state) ? (r.endRetryAt ?? null) : null,
        };
    }

    // The index entry first, then the record: a crash between them leaves an entry
    // without a record (the cleanup removes it), never a record nobody can clean up.
    private async saveRun(r: RunRecord) {
        const e = this.entryOf(r);
        const j = JSON.stringify(e);
        if (this.idxSeen.get(r.run) !== j) {
            await this.d.storage.put(idxKey(r.keyId, r.run), e);
            this.idxSeen.set(r.run, j);
        }
        await this.d.storage.put(`live:run:${r.run}`, r);
    }

    private async removeRun(run: string, keyId: string, sid: string | null) {
        await this.d.storage.delete(`live:run:${run}`);
        await this.d.storage.delete(idxKey(keyId, run));
        this.idxSeen.delete(run);
        if (sid) await this.indexRemove(sid, run);
    }

    private indexOfKey(keyId: string) {
        return this.d.storage.list<RunIndexEntry>({ prefix: `${IDX_PREFIX}${keyId}:` });
    }

    private async indexAdd(sid: string, run: string) {
        const ids = (await this.d.storage.get<string[]>(`live:sid:${sid}`)) ?? [];
        if (!ids.includes(run)) await this.d.storage.put(`live:sid:${sid}`, [...ids, run]);
    }
    private async indexRemove(sid: string, run: string) {
        const ids = (await this.d.storage.get<string[]>(`live:sid:${sid}`)) ?? [];
        const left = ids.filter((id) => id !== run);
        if (left.length === 0) await this.d.storage.delete(`live:sid:${sid}`);
        else if (left.length !== ids.length) await this.d.storage.put(`live:sid:${sid}`, left);
    }

    private async healthOf(keyId: string): Promise<Health | null> {
        if (!this.health.has(keyId)) {
            this.health.set(keyId, (await this.d.storage.get<Health>(`live:health:${keyId}`)) ?? null);
        }
        return this.health.get(keyId) ?? null;
    }
    private async markBad(keyId: string, reason: string) {
        const h: Health = { badAt: this.d.now(), reason: reason.slice(0, 120) };
        await this.d.storage.put(`live:health:${keyId}`, h);
        this.health.set(keyId, h);
    }
    // Every success calls this; it writes only when there is a record to remove.
    private async markOk(keyId: string) {
        if (await this.healthOf(keyId)) {
            await this.d.storage.delete(`live:health:${keyId}`);
            this.health.set(keyId, null);
        }
    }
    private async healthy(keyId: string): Promise<boolean> {
        const h = await this.healthOf(keyId);
        return !h || this.d.now() - h.badAt >= LIVE_HEALTH_MS;
    }

    // ---- sending ----

    // A failed end push: the sweep retries it (bounded, with backoff) so the result is
    // not left on the lock screen as "still working" just because nobody polls.
    private async noteEndFailure(r: RunRecord) {
        const tries = (r.endTries ?? 0) + 1;
        r.endTries = tries;
        const delay = LIVE_END_RETRY_DELAYS_MS[tries - 1];
        r.endRetryAt = delay === undefined ? null : this.d.now() + delay;
        if (r.endRetryAt !== null) {
            try {
                await this.d.scheduleSweep?.();
            } catch (e) {
                console.error("[live] arming the sweep for an end retry failed:", String(e));
            }
        }
    }

    // Applies what APNs said about a run's update token to the record.
    private async settleRun(r: RunRecord, pushed: LiveState, dlv: Delivery, terminal: boolean) {
        switch (dlv.kind) {
            case "sent":
                r.sent = pushed;
                r.lastPushAt = this.d.now();
                r.env = dlv.env;
                if (terminal) {
                    r.endedAt = this.d.now();
                    delete r.endTries;
                    delete r.endRetryAt;
                }
                await this.markOk(r.keyId);
                break;
            case "drop":
                r.updateToken = null;
                if (terminal) {
                    r.endedAt = this.d.now();
                    delete r.endTries;
                    delete r.endRetryAt;
                }
                break;
            case "unhealthy":
                await this.markBad(r.keyId, `${dlv.status} ${dlv.reason}`);
                if (terminal) await this.noteEndFailure(r);
                break;
            case "quiet":
                if (terminal) await this.noteEndFailure(r);
                break;
        }
    }

    // Decides and sends the push for a run whose `state` was just set and applies the
    // answer to the record (the caller saves it). `catchup`: the update token just arrived (or a push-started activity is
    // behind), so push now whatever the coalescing says.
    //
    // Nothing is ever pushed to a run that has ended. A counter (priority 5) is also
    // skipped while the key is unhealthy (an outage must not make every poll and every 2 s
    // sweep wait out a failing push) and, with the helper transport, outside the server
    // stages (a relay would go through containerFetch and renew the container's
    // sleepAfter, keeping it awake through the device-only phases). Stage changes, the end
    // and a catch-up always go.
    private async dispatch(r: RunRecord, catchup = false): Promise<void> {
        const apns = this.d.apns;
        if (!apns || !r.updateToken || r.endedAt) return;
        const s = r.state;
        const terminal = isTerminal(s);
        const now = this.d.now();
        // Keep-alive: is this run still waiting on the server, and has nothing gone to Apple for a while?
        const stillWorking = !terminal && SERVER_WAIT_STAGES.includes(s.stage);
        const pushedBefore = r.lastPushAt > 0;
        const quietTooLong = now - r.lastPushAt >= LIVE_REFRESH_MS;
        const refresh = stillWorking && pushedBefore && quietTooLong;
        // Nothing new to show and no keep-alive due: send nothing.
        if (sameState(s, r.sent) && !refresh) return;
        // an end that failed waits for its backoff (the sweep, or a later poll, retries it)
        if (terminal && !catchup && r.endRetryAt && now < r.endRetryAt) return;
        const stageChanged = r.sent === null || r.sent.stage !== s.stage;
        const counter = !catchup && !stageChanged && !terminal;
        if (counter) {
            if (now - r.lastPushAt < LIVE_COALESCE_MS) return;
            if (apns.via === "helper" && !SERVER_WAIT_STAGES.includes(s.stage)) return;
            if (!(await this.healthy(r.keyId))) return;
        }
        const push: ApnsPush = {
            event: terminal ? "end" : "update",
            priority: counter ? 5 : 10,
            expiration: secs(now) + (counter ? EXPIRE_COUNTER_S : EXPIRE_STAGE_S),
            payload: runPayload(r, terminal ? endPayload(r.attributes, s, now) : updatePayload(s, now), now),
        };
        const dlv = await apns.deliver(r.updateToken, r.env, push, r.run);
        await this.settleRun(r, s, dlv, terminal);
    }

    // ---- hooks from the studio (awaited by the poll or the sweep that caused them) ----

    private async runsOf(sid: string): Promise<string[]> {
        return (await this.d.storage.get<string[]>(`live:sid:${sid}`)) ?? [];
    }

    private async applyEvent(runId: string, ev: StateEvent, job?: { id: string; accepts: boolean }): Promise<void> {
        await this.withRun(runId, async () => {
            const r = await this.getRun(runId);
            if (!r || r.endedAt) return;
            if (job) {
                if (job.accepts) r.job = job.id;
                else if (r.job === null) r.job = job.id;
                else if (r.job !== job.id) return;
            }
            // a finished state is only repeated, never revived
            if (isTerminal(r.state) && ev.t !== "done" && ev.t !== "failed") return;
            // "saved" only ends a run nobody else will end: one the server started, with nothing made after
            if (ev.t === "saved" && (!r.serverOnly || r.awaitsMake)) return;
            const before = JSON.stringify(r);
            const was = r.state;
            r.state = nextState(r.state, ev, this.d.now());
            if (!sameState(was, r.state)) r.changedAt = this.d.now();
            await this.dispatch(r);
            // a poll that changes nothing writes nothing
            if (JSON.stringify(r) !== before) await this.saveRun(r);
        });
    }

    async onSave(sid: string, e: LiveSaveEvent): Promise<void> {
        if (!this.d.apns) return;
        const ev = stateEventOfSave(e);
        await Promise.all((await this.runsOf(sid)).map((run) => this.applyEvent(run, ev)));
    }

    async onRender(sid: string, job: string, e: LiveRenderEvent): Promise<void> {
        if (!this.d.apns) return;
        const ev = stateEventOfRender(e);
        const info = { id: job, accepts: e.kind === "accepted" };
        await Promise.all((await this.runsOf(sid)).map((run) => this.applyEvent(run, ev, info)));
    }

    // From the index (small entries, bounded by the run caps), not by reading run records.
    async hasActiveRuns(): Promise<boolean> {
        if (!this.d.apns) return false;
        const idx = await this.d.storage.list<RunIndexEntry>({ prefix: IDX_PREFIX });
        for (const e of idx.values()) if (e.active) return true;
        return false;
    }

    // The quiet watchdog (sweep): a run that has not ended and whose state has not moved for LIVE_QUIET_END_MS is
    // ended. One waiting on the owner ("ready to trim") goes quietly; any other ends as failed with LIVE_LOST_CODE.
    // A run with no update token yet keeps the failed state, and the token's arrival pushes the end (catch-up).
    // Returns when the next run would go quiet (null: none open), for the sweep to come back.
    async watchQuiet(now: number = this.d.now()): Promise<{ nextInMs: number | null }> {
        if (!this.d.apns) return { nextInMs: null };
        let next: number | null = null;
        for (const e of (await this.d.storage.list<RunIndexEntry>({ prefix: IDX_PREFIX })).values()) {
            if (e.endedAt !== null) continue;
            await this.withRun(e.run, async () => {
                const r = await this.getRun(e.run);
                if (!r || r.endedAt || isTerminal(r.state)) return;
                const quietFor = now - (r.changedAt ?? r.createdAt);
                if (quietFor < LIVE_QUIET_END_MS) {
                    const inMs = LIVE_QUIET_END_MS - quietFor;
                    next = next === null ? inMs : Math.min(next, inMs);
                    return;
                }
                console.log(`[live] quiet run=${r.run.slice(0, 8)} stage=${r.state.stage} ended`);
                if (r.state.stage === "ready") {
                    if (r.updateToken && this.d.apns) {
                        const dlv = await this.d.apns.deliver(
                            r.updateToken,
                            r.env,
                            { event: "end", priority: 10, expiration: secs(now) + EXPIRE_STAGE_S, payload: runPayload(r, endPayload(r.attributes, r.state, now, true), now) },
                            r.run,
                        );
                        if (dlv.kind === "quiet" || dlv.kind === "unhealthy") return; // tried again next pass
                    }
                    r.endedAt = now;
                    await this.saveRun(r);
                    return;
                }
                r.state = { ...r.state, stage: "failed", code: LIVE_LOST_CODE };
                delete r.state.failure;
                r.changedAt = now;
                await this.dispatch(r);
                await this.saveRun(r);
            }).catch((x) => console.error("[live] quiet watch failed:", e.run.slice(0, 8), String(x)));
        }
        return { nextInMs: next };
    }

    // The sweep's retry of end pushes that failed after the result was collected (the
    // render row is not looked at again then, so nothing else would re-send them).
    // Bounded: LIVE_END_RETRY_DELAYS_MS. Worker transport: DO-only work, the container is
    // not touched. Helper transport: an `end` wakes the container, as it always does.
    // Returns when the next retry is due (null: none pending), for the sweep to re-arm.
    async retryEnds(now: number = this.d.now()): Promise<{ nextInMs: number | null }> {
        if (!this.d.apns) return { nextInMs: null };
        const due: RunIndexEntry[] = [];
        for (const e of (await this.d.storage.list<RunIndexEntry>({ prefix: IDX_PREFIX })).values()) {
            if (e.retryAt !== null && e.endedAt === null && e.retryAt <= now) due.push(e);
        }
        await Promise.all(
            due.map((e) =>
                this.withRun(e.run, async () => {
                    const r = await this.getRun(e.run);
                    if (!r) {
                        await this.d.storage.delete(idxKey(e.keyId, e.run));
                        this.idxSeen.delete(e.run);
                        return;
                    }
                    const before = JSON.stringify(r);
                    await this.dispatch(r);
                    if (JSON.stringify(r) !== before) await this.saveRun(r);
                }).catch((x) => console.error("[live] end retry failed:", e.run.slice(0, 8), String(x))),
            ),
        );
        let next: number | null = null;
        for (const e of (await this.d.storage.list<RunIndexEntry>({ prefix: IDX_PREFIX })).values()) {
            if (e.retryAt !== null && e.endedAt === null) {
                const inMs = Math.max(0, e.retryAt - now);
                next = next === null ? inMs : Math.min(next, inMs);
            }
        }
        return { nextInMs: next };
    }

    // Runs older than 8 h or ended more than an hour ago, index entries without runs,
    // start tokens not refreshed for 60 days, stale health marks and start windows.
    // Index-driven: it never reads a run record.
    async cleanup(now: number = this.d.now()): Promise<void> {
        const idx = await this.d.storage.list<RunIndexEntry>({ prefix: IDX_PREFIX });
        const live = new Set<string>();
        for (const [key, e] of idx) {
            if (now - e.createdAt > LIVE_RUN_TTL_MS || (e.endedAt !== null && now - e.endedAt > LIVE_ENDED_TTL_MS)) {
                await this.d.storage.delete(`live:run:${e.run}`);
                await this.d.storage.delete(key);
                this.idxSeen.delete(e.run);
                if (e.sid) await this.indexRemove(e.sid, e.run);
            } else {
                live.add(e.run);
            }
        }
        const index = await this.d.storage.list<string[]>({ prefix: "live:sid:" });
        for (const [key, ids] of index) {
            const left = ids.filter((id) => live.has(id));
            if (left.length === 0) await this.d.storage.delete(key);
            else if (left.length !== ids.length) await this.d.storage.put(key, left);
        }
        const starts = [
            ...(await this.d.storage.list<StartToken>({ prefix: "live:start:" })).entries(),
            ...(await this.d.storage.list<StartToken>({ prefix: JOB_START_PREFIX })).entries(),
        ];
        for (const [key, t] of starts) {
            if (now - t.updatedAt > LIVE_START_TOKEN_TTL_MS) await this.d.storage.delete(key);
        }
        const health = await this.d.storage.list<Health>({ prefix: "live:health:" });
        for (const [key, h] of health) {
            if (now - h.badAt >= LIVE_HEALTH_MS) {
                await this.d.storage.delete(key);
                this.health.set(key.slice("live:health:".length), null);
            }
        }
        const windows = await this.d.storage.list<number>({ prefix: START_WINDOW_PREFIX });
        for (const [key, at] of windows) {
            if (now - at >= LIVE_START_MIN_GAP_MS) await this.d.storage.delete(key);
        }
    }

    // ---- routes ----

    async putStartToken(keyId: string, raw: string): Promise<LiveReply> {
        const b = parseJson(raw);
        if (!b || typeof b.token !== "string" || !TOKEN_REGEX.test(b.token) || !isEnv(b.environment)) return badRequest();
        // `type: "job"` (8.13): the push-to-start token of the job island, kept beside the old type's
        const key = b.type === "job" ? `${JOB_START_PREFIX}${keyId}` : `live:start:${keyId}`;
        await this.d.storage.put(key, { token: b.token, env: b.environment, updatedAt: this.d.now() } satisfies StartToken);
        return noContent();
    }

    async deleteStartToken(keyId: string): Promise<LiveReply> {
        await this.d.storage.delete(`live:start:${keyId}`);
        await this.d.storage.delete(`${JOB_START_PREFIX}${keyId}`);
        return noContent();
    }

    private async sessionOwnedBy(sid: string, keyId: string): Promise<boolean | "error"> {
        try {
            const row = await this.d.db
                .prepare("SELECT key_id FROM studio_sessions WHERE id = ?1")
                .bind(sid)
                .first<{ key_id: string | null }>();
            return !!row && row.key_id === keyId;
        } catch {
            return "error";
        }
    }

    // At most one start push per key per LIVE_START_MIN_GAP_MS, counted when the push is
    // about to go (a failed one uses the window too).
    private reserveStart(keyId: string, now: number): Promise<boolean> {
        return this.serial(async () => {
            const key = `${START_WINDOW_PREFIX}${keyId}`;
            const last = await this.d.storage.get<number>(key);
            if (last !== undefined && now - last < LIVE_START_MIN_GAP_MS) return false;
            await this.d.storage.put(key, now);
            return true;
        });
    }

    // The instant share (CONTRACT-LIVE.md 2.5, APP-API-CONTRACT 8.10): the extension closes at once, so it
    // cannot register the run itself. `POST /studio` carries `live: {run, environment, service, ref}` and
    // the session it created is registered here, as `PUT /live/runs/<run>` with `start: true` would, then
    // marked server-only. Anything malformed is ignored: a save is never refused over its activity.
    async startShare(keyId: string, sid: string, raw: unknown, awaitsMake: boolean): Promise<void> {
        if (!this.d.apns || !isRecord(raw)) return;
        const run = raw.run;
        if (typeof run !== "string" || !RUN_ID_REGEX.test(run) || !isEnv(raw.environment)) return;
        const service = typeof raw.service === "string" ? raw.service.slice(0, 120) : "";
        const ref = typeof raw.ref === "string" ? raw.ref.slice(0, 120) : "";
        if (await this.getRun(run)) return; // a retried create: the run exists already
        const now = this.d.now();
        const body = {
            environment: raw.environment,
            session: sid,
            start: true,
            attributes: { run, input: "link", service, ref, origin: "share" },
            state: { stage: "fetching", rail: 0, since: secs(now), waking: false, packing: false },
        };
        const reply = await this.putRun(keyId, run, JSON.stringify(body));
        if (reply.status !== 200) {
            console.log(`[live] share start skipped: ${reply.status}`);
            return;
        }
        await this.withRun(run, async () => {
            const r = await this.getRun(run);
            if (!r) return;
            r.serverOnly = true;
            if (awaitsMake) r.awaitsMake = true;
            await this.saveRun(r);
        });
        const b = reply.body as { started?: boolean; reason?: string };
        console.log(`[live] share start run=${run.slice(0, 8)} started=${b.started === true}${b.reason ? ` reason=${b.reason}` : ""}`);
    }

    // Agent and MCP jobs (APP-API-CONTRACT.md section 8.11). A save (POST /studio by a `chat:` key) or a make on a saved
    // post (render, slideshow, gallery image) that the chat agent or an MCP client started has no device following it,
    // so nothing would ever ask for an activity. The server push-starts the same save island on the owner's devices:
    // the key whose start token was refreshed most recently in the last 60 days (never a `chat:` key):
    // LIVE_AGENT_MAX_DEVICES. Each device gets its own run held by its own key, so the update token the app reports
    // for a push-started activity registers exactly as an instant share's does. The run is server-only: the save's
    // "saved" ends a save; a make is pinned to its job, whose result ends it. Never refuses or slows the job:
    // anything off (no start token, the 10 s start window, the run caps) just means no island.
    async startAgent(sid: string, o: { kind: "save" | "make"; job?: string | null; service: string; ref: string; title?: string | null; browser?: boolean }): Promise<void> {
        if (!this.d.apns || !STUDIO_SID_REGEX.test(sid)) return;
        const now = this.d.now();
        const starts = [
            ...(await this.d.storage.list<StartToken>({ prefix: "live:start:" })).entries(),
            ...(await this.d.storage.list<StartToken>({ prefix: JOB_START_PREFIX })).entries(),
        ];
        const newest = starts
            .map(([k, t]) => ({ keyId: k.slice(k.startsWith(JOB_START_PREFIX) ? JOB_START_PREFIX.length : "live:start:".length), t }))
            .filter(({ keyId, t }) => !keyId.startsWith("chat:") && now - t.updatedAt < LIVE_START_TOKEN_TTL_MS)
            .sort((a, b) => b.t.updatedAt - a.t.updatedAt)
            // the same token under two keys is one device, and a key with both token kinds is one device too
            .filter((d, i, all) => all.findIndex((x) => x.t.token === d.t.token || x.keyId === d.keyId) === i);
        const devices = (await phoneFirst(this.d.db, newest)).slice(0, LIVE_AGENT_MAX_DEVICES);
        const making = o.kind === "make";
        const state: LiveState = making
            ? { stage: "rendering", rail: RAIL.rendering!, since: secs(now), waking: false, packing: false }
            : { stage: "fetching", rail: RAIL.fetching!, since: secs(now), waking: false, packing: false };
        if (o.title) state.title = o.title.slice(0, MAX_STR);
        for (const { keyId, t } of devices) {
            const run = this.d.uuid?.() ?? crypto.randomUUID();
            const body = {
                environment: t.env,
                session: sid,
                start: true,
                attributes: { run, input: "link", service: o.service.slice(0, 120), ref: o.ref.slice(0, 120), origin: "share" },
                state,
            };
            try {
                // the run is created and pinned to its job before the start push goes, so an event that races it
                // (the render's first progress) already finds it
                const reply = await this.putRun(keyId, run, JSON.stringify(body), { trusted: true, agent: o.browser ? "browser" : o.kind });
                const b = reply.body as { started?: boolean; reason?: string } | null;
                if (reply.status === 200) {
                    await this.withRun(run, async () => {
                        const r = await this.getRun(run);
                        if (!r) return;
                        r.serverOnly = true;
                        if (making && o.job) r.job = o.job;
                        await this.saveRun(r);
                    });
                }
                console.log(`[live] agent ${o.kind} run=${run.slice(0, 8)} key=${keyId.slice(0, 6)} status=${reply.status} started=${b?.started === true}${b?.reason ? ` reason=${b.reason}` : ""}`);
            } catch (e) {
                console.error("[live] agent start failed", String(e));
            }
        }
    }

    // `trusted`: the server's own registration for a session another key made (`startAgent`); never from a route.
    async putRun(keyId: string, run: string, raw: string, opts: { trusted?: boolean; agent?: "save" | "make" | "browser" } = {}): Promise<LiveReply> {
        const b = parseJson(raw);
        const reg = b && parseRegistration(run, b);
        if (!reg) return badRequest();
        if (reg.session && !opts.trusted) {
            const owned = await this.sessionOwnedBy(reg.session, keyId);
            if (owned === "error") return err(503, "error.api.generic");
            if (!owned) return notFound();
        }
        try {
            await this.cleanup();
        } catch (e) {
            console.error("[live] cleanup failed", String(e));
        }
        if (!this.d.apns) {
            return { status: 200, body: { status: "success", pushing: false, started: false, reason: "not_configured" } };
        }

        return this.withRun(run, async () => {
            const now = this.d.now();
            const found = await this.getRun(run);
            if (found && found.keyId !== keyId) {
                // An agent run (8.11) was push-started to a start token the server held under one key, but the app
                // reports the activity's update token with the key it uses now (one phone can hold start tokens under
                // an old key and its current session). Refusing it left the island stuck on its first state forever.
                // The run moves to the reporting key; any other run stays its own key's.
                if (!found.agent || keyId.startsWith("chat:")) return notFound();
                await this.d.storage.delete(idxKey(found.keyId, run));
                this.idxSeen.delete(run);
                found.keyId = keyId;
            }

            const previousSid = found?.sid ?? null;
            const previousToken = found?.updateToken ?? null;
            const targetSid = reg.session ?? previousSid;
            let created: RunRecord | null = null;
            // a new run arms the sweep, whose quiet watchdog ends it if it is never heard from again
            let armSweep = false;

            // Caps, checked and committed together (one at a time) before anything else is
            // written: a key may hold at most LIVE_MAX_OPEN_RUNS_PER_KEY runs that have not
            // ended (LIVE_MAX_RUNS_PER_KEY counting the ended ones kept for an hour), and a
            // session at most LIVE_MAX_RUNS_PER_SID runs. Each run is an alert-bearing push
            // with caller-supplied text, so unbounded runs would be unbounded pushes and
            // unbounded work in the one Durable Object.
            const rejected = await this.serial(async (): Promise<LiveReply | null> => {
                if (!found) {
                    const mine = await this.indexOfKey(keyId);
                    let open = 0;
                    for (const e of mine.values()) if (e.endedAt === null) open++;
                    if (open >= LIVE_MAX_OPEN_RUNS_PER_KEY || mine.size >= LIVE_MAX_RUNS_PER_KEY) return tooManyRuns();
                }
                if (targetSid && targetSid !== previousSid) {
                    const ids = await this.runsOf(targetSid);
                    if (ids.length >= LIVE_MAX_RUNS_PER_SID && !ids.includes(run)) return tooManyRuns();
                    await this.indexAdd(targetSid, run);
                    if (previousSid) await this.indexRemove(previousSid, run);
                }
                if (!found) {
                    created = {
                        run,
                        keyId,
                        sid: reg.session,
                        job: null,
                        env: reg.env,
                        updateToken: reg.updateToken,
                        attributes: reg.attributes,
                        state: reg.state,
                        sent: null,
                        lastPushAt: 0,
                        startedAt: null,
                        endedAt: null,
                        createdAt: now,
                        ...(opts.agent ? { agent: opts.agent } : {}),
                        ...(reg.job ? { type: "job" as const } : {}),
                    };
                    // visible to the next caller's count at once
                    await this.saveRun(created);
                    armSweep = true;
                }
                return null;
            });
            if (rejected) return rejected;
            if (armSweep) {
                try {
                    await this.d.scheduleSweep?.();
                } catch (e) {
                    console.error("[live] arming the sweep for a new run failed:", String(e));
                }
            }

            const r: RunRecord = (found ?? created)!;
            let replaced = false;
            if (found) {
                r.env = reg.env;
                if (reg.job) r.type = "job";
                if (reg.updateToken) r.updateToken = reg.updateToken;
                if (reg.session) r.sid = reg.session;
                // the stored state is replaced only by a device-owned stage
                if (DEVICE_STAGES.includes(reg.state.stage) && !sameState(r.state, reg.state) && !r.endedAt) {
                    r.state = reg.state;
                    r.changedAt = this.d.now();
                    replaced = true;
                }
            }

            let started = false;
            let reason: "no_start_token" | "start_unconfirmed" | "start_rate_limited" | undefined;
            if (reg.start && !r.updateToken && r.startedAt === null && !r.endedAt) {
                if (r.startAttemptedAt) {
                    // An earlier start left the building and its outcome is unknown: Apple may
                    // already have started the activity. Sending another could make two, so it
                    // is NOT re-sent (the conservative choice: at worst this run's activity
                    // never appears, and the app's own local activity or the update token it
                    // reports settles the question).
                    reason = "start_unconfirmed";
                } else {
                    // the job island's token when the device has one (8.13), the old type's otherwise
                    const jobStart = await this.d.storage.get<StartToken>(`${JOB_START_PREFIX}${keyId}`);
                    const startKey = jobStart ? `${JOB_START_PREFIX}${keyId}` : `live:start:${keyId}`;
                    const start = jobStart ?? (await this.d.storage.get<StartToken>(startKey));
                    if (jobStart) r.type = "job";
                    if (!start) {
                        reason = "no_start_token";
                    } else if (!(await this.reserveStart(keyId, now))) {
                        reason = "start_rate_limited";
                    } else {
                        // recorded before any byte leaves
                        r.startAttemptedAt = now;
                        await this.saveRun(r);
                        const push: ApnsPush = {
                            event: "start",
                            priority: 10,
                            expiration: secs(now) + EXPIRE_STAGE_S,
                            payload: runPayload(r, startPayload(r.attributes, r.state, now, agentAlert(r)), now),
                        };
                        const dlv = await this.d.apns!.deliver(start.token, start.env, push, run);
                        if (dlv.kind === "sent") {
                            started = true;
                            r.startedAt = this.d.now();
                            r.sent = r.state;
                            r.lastPushAt = this.d.now();
                            await this.markOk(keyId);
                            if (dlv.env !== start.env) {
                                await this.d.storage.put(startKey, { ...start, env: dlv.env } satisfies StartToken);
                            }
                        } else if (dlv.kind === "drop") {
                            r.startAttemptedAt = null;
                            await this.d.storage.delete(startKey);
                            reason = "no_start_token";
                        } else if (dlv.kind === "unhealthy") {
                            await this.markBad(keyId, `${dlv.status} ${dlv.reason}`);
                            if (dlv.maybeDelivered) reason = "start_unconfirmed";
                            else r.startAttemptedAt = null; // provably not sent (a refusal, a wake or jwt failure): a retry is safe
                        } else {
                            r.startAttemptedAt = null; // 429 or skipped: nothing was accepted
                        }
                    }
                }
            }

            const tokenArrived = !!r.updateToken && r.updateToken !== previousToken;
            if (tokenArrived && !sameState(r.state, r.sent)) await this.dispatch(r, true);
            else if (replaced) await this.dispatch(r);
            await this.saveRun(r);

            const pushing = await this.healthy(keyId);
            return {
                status: 200,
                body: { status: "success", pushing, started, ...(reason ? { reason } : {}) },
            };
        });
    }

    async relayState(keyId: string, run: string, raw: string): Promise<LiveReply> {
        const b = parseJson(raw);
        const state = b && sanitizeState(b.state);
        if (!state) return badRequest();
        const found = await this.getRun(run);
        if (!found || found.keyId !== keyId) return notFound();
        if (!DEVICE_STAGES.includes(state.stage)) return err(409, "error.live.server_stage");
        await this.withRun(run, async () => {
            const r = await this.getRun(run);
            if (!r || r.endedAt) return;
            if (!sameState(r.state, state)) r.changedAt = this.d.now();
            r.state = state;
            await this.dispatch(r);
            await this.saveRun(r);
        });
        return { status: 202, body: { status: "success" } };
    }

    async deleteRun(keyId: string, run: string): Promise<LiveReply> {
        await this.withRun(run, async () => {
            const r = await this.getRun(run);
            if (!r || r.keyId !== keyId) return;
            if (this.d.apns && r.updateToken && !r.endedAt) {
                const now = this.d.now();
                const dlv = await this.d.apns.deliver(
                    r.updateToken,
                    r.env,
                    {
                        event: "end",
                        priority: 10,
                        expiration: secs(now) + EXPIRE_STAGE_S,
                        payload: runPayload(r, endPayload(r.attributes, r.state, now, true), now),
                    },
                    run,
                );
                if (dlv.kind === "unhealthy") await this.markBad(keyId, `${dlv.status} ${dlv.reason}`);
                if (dlv.kind === "sent") await this.markOk(keyId);
            }
            await this.removeRun(run, r.keyId, r.sid);
        });
        return noContent();
    }

    // GET /live/selftest (8.6): never returns the JWT or the key.
    async selftest(): Promise<LiveReply> {
        const apns = this.d.apns;
        if (!apns) return { status: 200, body: { status: "success", configured: false } };
        const now = this.d.now();
        const state: LiveState = { stage: "fetching", rail: 0, since: secs(now), waking: false, packing: false };
        const r = await apns.selftest(updatePayload(state, now), secs(now) + EXPIRE_COUNTER_S);
        return { status: 200, body: { status: "success", configured: true, ...r } };
    }
}

// ---- routing (inside the Durable Object) ------------------------------------------

export const isLiveRoute = (pathname: string) => pathname === "/live" || pathname.startsWith("/live/");
export const isInternalLiveRoute = (pathname: string) => pathname.startsWith("/live/internal/");

// Internal hooks called by the Worker (stream save start) and StreamIngest DO (progress/done/fail).
// Guarded by the internal COBALT_API_KEY and handled before waking the container.
export async function handleInternalLiveRoute(
    service: LiveService,
    request: Request,
    internalKey: string,
): Promise<Response> {
    if (!internalKey || request.headers.get("x-internal-key") !== internalKey) {
        return new Response(null, { status: 403 });
    }
    if (request.method !== "POST") return new Response(null, { status: 405 });
    let body: Record<string, unknown>;
    try {
        const parsed: unknown = await request.json();
        if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) return toResponse(badRequest());
        body = parsed as Record<string, unknown>;
    } catch {
        return toResponse(badRequest());
    }
    const p = new URL(request.url).pathname;
    if (p === "/live/internal/save") {
        const sid = typeof body.sid === "string" ? body.sid : "";
        const ev = body.event as LiveSaveEvent | undefined;
        if (!STUDIO_SID_REGEX.test(sid) || !ev || typeof ev !== "object") return toResponse(badRequest());
        await service.onSave(sid, ev);
        return toResponse({ status: 200, body: { status: "success" } });
    }
    if (p === "/live/internal/start-share") {
        const keyId = typeof body.keyId === "string" ? body.keyId : "";
        const sid = typeof body.sid === "string" ? body.sid : "";
        if (!keyId || !STUDIO_SID_REGEX.test(sid)) return toResponse(badRequest());
        await service.startShare(keyId, sid, body.live, body.awaitsMake === true);
        return toResponse({ status: 200, body: { status: "success" } });
    }
    if (p === "/live/internal/start-agent") {
        const sid = typeof body.sid === "string" ? body.sid : "";
        const opts = body.opts as { kind?: unknown; job?: string | null; service?: unknown; ref?: unknown; title?: string | null; browser?: boolean } | undefined;
        if (
            !STUDIO_SID_REGEX.test(sid) ||
            !opts ||
            (opts.kind !== "save" && opts.kind !== "make") ||
            typeof opts.service !== "string" ||
            typeof opts.ref !== "string"
        ) {
            return toResponse(badRequest());
        }
        await service.startAgent(sid, {
            kind: opts.kind,
            job: opts.job ?? null,
            service: opts.service,
            ref: opts.ref,
            title: opts.title ?? null,
            ...(opts.browser ? { browser: true } : {}),
        });
        return toResponse({ status: 200, body: { status: "success" } });
    }
    return new Response(null, { status: 404 });
}

const toResponse = (r: LiveReply) =>
    r.body === null
        ? new Response(null, { status: r.status })
        : new Response(JSON.stringify(r.body), { status: r.status, headers: { "content-type": "application/json" } });

// Never calls super.fetch and never wakes the container. The Worker sets the key id
// after its D1 lookup; a request without it is refused.
export async function handleLiveRoute(service: LiveService, request: Request): Promise<Response> {
    const keyId = request.headers.get(KEY_ID_HEADER);
    if (!keyId) return new Response(null, { status: 403 });

    const p = new URL(request.url).pathname;
    const m = request.method;
    const reply = async (): Promise<LiveReply> => {
        const body = async (): Promise<string | null> => {
            const declared = Number(request.headers.get("content-length"));
            if (Number.isFinite(declared) && declared > LIVE_MAX_BODY_BYTES) return null;
            const text = await request.text();
            return new TextEncoder().encode(text).length > LIVE_MAX_BODY_BYTES ? null : text;
        };
        if (p === "/live/start-token") {
            if (m === "PUT") {
                const text = await body();
                return text === null ? badRequest() : service.putStartToken(keyId, text);
            }
            if (m === "DELETE") return service.deleteStartToken(keyId);
        }
        if (p === "/live/selftest" && m === "GET") return service.selftest();
        const parts = p.split("/"); // "", "live", "runs", <run>, "state"?
        if (parts[1] === "live" && parts[2] === "runs" && RUN_ID_REGEX.test(parts[3] ?? "")) {
            const run = parts[3]!;
            if (parts.length === 4) {
                if (m === "PUT") {
                    const text = await body();
                    return text === null ? badRequest() : service.putRun(keyId, run, text);
                }
                if (m === "DELETE") return service.deleteRun(keyId, run);
            }
            if (parts.length === 5 && parts[4] === "state" && m === "POST") {
                const text = await body();
                return text === null ? badRequest() : service.relayState(keyId, run, text);
            }
        }
        return { status: 404, body: null };
    };
    return toResponse(await reply());
}
