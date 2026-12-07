// Alarm-driven large-file ingest (up to 50 GiB, zero container/disk): copies a Range-capable remote video straight into
// R2 `cobalt-originals` via multipart upload, one 50 MB part per alarm tick, pushing progress to Live Activities and
// answering GET /studio/<sid> + DELETE /studio/<sid>/line. Free of Cloudflare imports so tests run under plain node.
import { atReady } from "./hidden";
import { randomBase62 } from "./ids";
import { insertMediaItem, pageLink } from "./library";
import type { LiveSaveEvent } from "./live";
import { readMp4Info, VIDEO_PROBE_BYTES } from "./mp4-info";
import { MAX_POSTER_BYTES, POSTER_NEVER } from "./poster";
import type { PublishBucket } from "./publish";
import {
    MAX_FETCH_BYTES,
    MAX_PUBLIC_MIRROR_BYTES,
    MAX_STREAM_BYTES,
    safeFetch,
} from "./stream-resolve";
import {
    getSession,
    listSuccessfulRenders,
    sessionBody,
    studioErr,
    type OriginalsBucket,
    type SaveProgress,
    type SessionRow,
    type StudioReply,
} from "./studio";
import { publishOriginal, sessionItem, type PurgeFn } from "./visibility";
import { MEDIA_NAME_LENGTH, type KV } from "./webp";

export const STREAM_PART_BYTES = 50_000_000; // 50 MB per part (455 parts for 21.18 GiB; R2 max 10,000 parts)
export const STREAM_CONCURRENCY = 3; // parallel Range parts per alarm tick (3x faster against per-connection throttles)
export const STREAM_MAX_PARTS = 10_000;
export const STREAM_MAX_PART_ATTEMPTS = 5;
export const STREAM_ALARM_GAP_MS = 200;
export const STREAM_RETRY_BASE_MS = 2_000;
export const STREAM_LIVE_PUSH_MS = 5_000;
export const STREAM_FETCH_TIMEOUT_MS = 120_000;
const STATE_KEY = "stream:job";

export type StreamStartInput = {
    sid: string;
    keyId: string;
    service: string;
    pageUrl: string;
    directUrl: string;
    contentType: string;
    ext: string;
    bytes: number;
    etag: string | null;
    title: string | null;
    thumbnailUrl: string | null;
    durationSeconds: number | null;
    wantsPublic: boolean;
};

export type StreamPart = { partNumber: number; etag: string };

export type StreamJobState = {
    sid: string;
    keyId: string;
    service: string;
    pageUrl: string;
    directUrl: string;
    r2Key: string;
    uploadId: string;
    contentType: string;
    ext: string;
    totalBytes: number;
    partSize: number;
    totalParts: number;
    nextPart: number;
    bytesDone: number;
    etag: string | null;
    title: string | null;
    thumbnailUrl: string | null;
    durationSeconds: number | null;
    wantsPublic: boolean;
    parts: StreamPart[];
    partAttempts: number;
    lastLivePushAt: number;
    phase: "fetching" | "storing" | "done" | "error" | "cancelled";
    errorCode?: string | null;
    startedAt: number;
    updatedAt: number;
};

export type StreamLiveHooks = {
    onSave(sid: string, event: LiveSaveEvent): Promise<void>;
};

export type StreamIngestDeps = {
    storage: KV;
    db: D1Database;
    originals: OriginalsBucket;
    media?: PublishBucket;
    mediaBaseUrl?: string;
    shareBaseUrl?: string;
    purge?: PurgeFn;
    now: () => number;
    sleep?: (ms: number) => Promise<void>;
    randomBytes?: (n: number) => Uint8Array;
    fetch?: typeof fetch;
    setAlarm: (inMs: number) => Promise<void>;
    fixedLength?: (stream: ReadableStream, length: number) => ReadableStream;
    live?: StreamLiveHooks;
    partBytes?: number;
    concurrency?: number;
    maxPartAttempts?: number;
    livePushMs?: number;
    alarmGapMs?: number;
    retryBaseMs?: number;
};

const jsonRes = (r: StudioReply) =>
    new Response(JSON.stringify(r.body), { status: r.status, headers: { "content-type": "application/json" } });

export class StreamIngestCore {
    constructor(private d: StreamIngestDeps) {}

    private fetchImpl(): typeof fetch {
        return this.d.fetch ?? ((...a: Parameters<typeof fetch>) => fetch(...a));
    }

    private async load(): Promise<StreamJobState | null> {
        return (await this.d.storage.get<StreamJobState>(STATE_KEY)) ?? null;
    }

    private async save(s: StreamJobState): Promise<void> {
        await this.d.storage.put(STATE_KEY, s);
    }

    private async pushLive(sid: string, event: LiveSaveEvent): Promise<void> {
        if (!this.d.live) return;
        try {
            await this.d.live.onSave(sid, event);
        } catch (e) {
            console.error("[stream-ingest] live push failed", sid, String(e));
        }
    }

    private progressOf(s: StreamJobState): SaveProgress {
        return {
            step: s.phase === "storing" ? "storing" : "fetching",
            bytes: s.bytesDone,
            total: s.totalBytes,
            waking: false,
            engine: "stream",
        };
    }

    async start(input: StreamStartInput): Promise<StudioReply> {
        if (!this.d.originals.createMultipartUpload || !this.d.originals.resumeMultipartUpload) {
            return studioErr(501, "error.api.unsupported");
        }
        if (!Number.isSafeInteger(input.bytes) || input.bytes <= 0) {
            return studioErr(400, "error.studio.invalid_params");
        }
        if (input.bytes > MAX_STREAM_BYTES) {
            return studioErr(413, "error.studio.too_large");
        }
        const existing = await this.load();
        if (existing && existing.sid === input.sid && existing.phase !== "error" && existing.phase !== "cancelled") {
            return { status: 200, body: { status: "success", id: existing.sid, engine: "stream" } };
        }

        const basePartSize = this.d.partBytes ?? STREAM_PART_BYTES;
        // Scale part size up if a huge file would exceed R2's 10,000-part limit.
        const partSize = Math.max(basePartSize, Math.ceil(input.bytes / STREAM_MAX_PARTS));
        const totalParts = Math.max(1, Math.ceil(input.bytes / partSize));
        const r2Key = `originals/${input.sid}.${input.ext}`;
        const now = this.d.now();

        let mp: { uploadId: string };
        try {
            mp = await this.d.originals.createMultipartUpload(r2Key, {
                httpMetadata: { contentType: input.contentType },
                customMetadata: {
                    keyId: input.keyId,
                    source: input.pageUrl.slice(0, 1000),
                    sessionId: input.sid,
                    createdAt: String(now),
                },
            });
        } catch (e) {
            console.error("[stream-ingest] createMultipartUpload failed", input.sid, String(e));
            await this.failSession(input.sid, "error.studio.storage", null);
            return studioErr(502, "error.studio.storage");
        }

        const state: StreamJobState = {
            sid: input.sid,
            keyId: input.keyId,
            service: input.service,
            pageUrl: input.pageUrl,
            directUrl: input.directUrl,
            r2Key,
            uploadId: mp.uploadId,
            contentType: input.contentType,
            ext: input.ext,
            totalBytes: input.bytes,
            partSize,
            totalParts,
            nextPart: 1,
            bytesDone: 0,
            etag: input.etag,
            title: input.title,
            thumbnailUrl: input.thumbnailUrl,
            durationSeconds: input.durationSeconds,
            wantsPublic: input.wantsPublic && input.bytes <= MAX_PUBLIC_MIRROR_BYTES,
            parts: [],
            partAttempts: 0,
            lastLivePushAt: now,
            phase: "fetching",
            startedAt: now,
            updatedAt: now,
        };
        await this.save(state);
        await this.pushLive(input.sid, {
            kind: "progress",
            progress: this.progressOf(state),
            title: state.title,
            duration: state.durationSeconds,
        });
        await this.d.setAlarm(0);
        return { status: 201, body: { status: "success", id: input.sid, engine: "stream", total_parts: totalParts } };
    }

    private async copyOnePart(state: StreamJobState, partNumber: number): Promise<{ partNumber: number; etag: string; resEtag: string | null }> {
        const start = (partNumber - 1) * state.partSize;
        const end = Math.min(state.totalBytes - 1, start + state.partSize - 1);
        const chunkLen = end - start + 1;

        const fetched = await safeFetch(
            state.directUrl,
            {
                method: "GET",
                headers: { range: `bytes=${start}-${end}` },
                signal: AbortSignal.timeout(STREAM_FETCH_TIMEOUT_MS),
            },
            this.fetchImpl(),
        );
        if (!fetched) throw new Error("fetch_blocked");
        const { res } = fetched;
        const okSingle = res.status === 200 && state.totalParts === 1 && start === 0;
        if (res.status !== 206 && !okSingle) {
            await res.body?.cancel().catch(() => {});
            throw new Error(`http_${res.status}`);
        }
        const resEtag = res.headers.get("etag");
        if (state.etag && resEtag && state.etag !== resEtag) {
            await res.body?.cancel().catch(() => {});
            throw new Error("etag_changed");
        }
        const clRaw = res.headers.get("content-length");
        if (clRaw !== null && Number(clRaw) !== chunkLen) {
            await res.body?.cancel().catch(() => {});
            throw new Error(`short_header_${clRaw}_${chunkLen}`);
        }
        if (!res.body) throw new Error("empty_body");

        const body = this.d.fixedLength ? this.d.fixedLength(res.body, chunkLen) : res.body;
        const mp = this.d.originals.resumeMultipartUpload!(state.r2Key, state.uploadId);
        const uploaded = await mp.uploadPart(partNumber, body);
        return { partNumber: uploaded.partNumber, etag: uploaded.etag, resEtag };
    }

    private bytesOfParts(state: StreamJobState): number {
        let total = 0;
        for (const p of state.parts) {
            const start = (p.partNumber - 1) * state.partSize;
            const end = Math.min(state.totalBytes - 1, start + state.partSize - 1);
            if (end >= start) total += end - start + 1;
        }
        return Math.min(state.totalBytes, total);
    }

    async tick(): Promise<void> {
        const state = await this.load();
        if (!state || state.phase === "done" || state.phase === "error" || state.phase === "cancelled") return;

        const row = await getSession(this.d.db, state.sid).catch(() => null);
        if (!row || row.status !== "saving" || this.d.now() > row.expires_at) {
            await this.abortMultipart(state);
            await this.d.storage.delete(STATE_KEY).catch(() => {});
            return;
        }

        const have = new Set(state.parts.map((p) => p.partNumber));
        const concurrency = Math.max(1, this.d.concurrency ?? STREAM_CONCURRENCY);
        const batch: number[] = [];
        for (let n = Math.max(1, state.nextPart); n <= state.totalParts && batch.length < concurrency; n++) {
            if (!have.has(n)) batch.push(n);
        }
        if (batch.length === 0) {
            state.parts.sort((a, b) => a.partNumber - b.partNumber);
            await this.finalize(state);
            return;
        }

        const settled = await Promise.allSettled(batch.map((n) => this.copyOnePart(state, n)));
        let succeeded = 0;
        let fatal = false;
        let firstErr = "";
        for (let i = 0; i < settled.length; i++) {
            const r = settled[i]!;
            const partNumber = batch[i]!;
            if (r.status === "fulfilled") {
                if (!have.has(r.value.partNumber)) {
                    state.parts.push({ partNumber: r.value.partNumber, etag: r.value.etag });
                    have.add(r.value.partNumber);
                }
                if (!state.etag && r.value.resEtag) state.etag = r.value.resEtag;
                succeeded += 1;
            } else {
                const msg = r.reason instanceof Error ? r.reason.message : String(r.reason);
                console.error("[stream-ingest] part failed", state.sid, partNumber, msg);
                if (!firstErr) firstErr = msg;
                if (msg === "etag_changed" || msg === "fetch_blocked") fatal = true;
            }
        }

        const now = this.d.now();
        state.updatedAt = now;
        if (succeeded > 0) {
            state.parts.sort((a, b) => a.partNumber - b.partNumber);
            while (state.nextPart <= state.totalParts && have.has(state.nextPart)) {
                state.nextPart += 1;
            }
            state.bytesDone = this.bytesOfParts(state);
            state.partAttempts = 0;

            const isLast = state.parts.length >= state.totalParts && state.nextPart > state.totalParts;
            if (isLast) state.phase = "storing";
            await this.save(state);

            const pushGap = this.d.livePushMs ?? STREAM_LIVE_PUSH_MS;
            if (isLast || now - state.lastLivePushAt >= pushGap) {
                state.lastLivePushAt = now;
                await this.save(state);
                await this.pushLive(state.sid, {
                    kind: "progress",
                    progress: this.progressOf(state),
                    title: state.title,
                    duration: state.durationSeconds,
                });
            }

            if (isLast) {
                await this.finalize(state);
            } else {
                await this.d.setAlarm(this.d.alarmGapMs ?? STREAM_ALARM_GAP_MS);
            }
            return;
        }

        state.partAttempts += 1;
        const maxAttempts = this.d.maxPartAttempts ?? STREAM_MAX_PART_ATTEMPTS;
        if (fatal || state.partAttempts >= maxAttempts) {
            await this.abortMultipart(state);
            state.phase = "error";
            state.errorCode = "error.studio.fetch_failed";
            await this.save(state);
            await this.failSession(state.sid, "error.studio.fetch_failed", state);
            await this.d.storage.delete(STATE_KEY).catch(() => {});
            return;
        }
        await this.save(state);
        const retryMs = (this.d.retryBaseMs ?? STREAM_RETRY_BASE_MS) * Math.min(16, 2 ** (state.partAttempts - 1));
        await this.d.setAlarm(retryMs);
    }

    private async finalize(state: StreamJobState): Promise<void> {
        let obj: { size: number } | null;
        try {
            const mp = this.d.originals.resumeMultipartUpload!(state.r2Key, state.uploadId);
            obj = await mp.complete(state.parts);
        } catch (e) {
            console.error("[stream-ingest] complete failed", state.sid, String(e));
            await this.abortMultipart(state);
            await this.failSession(state.sid, "error.studio.storage", state);
            await this.d.storage.delete(STATE_KEY).catch(() => {});
            return;
        }
        const storedBytes = obj?.size ?? state.totalBytes;
        if (!obj || storedBytes !== state.totalBytes) {
            console.error("[stream-ingest] size mismatch", state.sid, storedBytes, state.totalBytes);
            await this.d.originals.delete(state.r2Key).catch(() => {});
            await this.failSession(state.sid, "error.studio.storage", state);
            await this.d.storage.delete(STATE_KEY).catch(() => {});
            return;
        }

        // Probe MP4/WebM header via a 2 MiB ranged read from R2 (zero container wake).
        let width: number | null = null;
        let height: number | null = null;
        let duration: number | null = state.durationSeconds;
        try {
            const info = await readMp4Info(async (offset, length) => {
                const slice = await this.d.originals.get(state.r2Key, { range: { offset, length } });
                if (!slice) return null;
                return { bytes: new Uint8Array(await new Response(slice.body).arrayBuffer()), size: slice.size };
            }, VIDEO_PROBE_BYTES);
            if (info) {
                width = info.width ?? null;
                height = info.height ?? null;
                duration = info.duration ?? duration;
            }
        } catch (e) {
            console.error("[stream-ingest] header probe failed", state.sid, String(e));
        }

        // Store the VOD's own thumbnail directly into MEDIA when available (avoids ffmpeg /poster).
        const poster = state.thumbnailUrl ? await this.storePosterFromUrl(state.sid, state.thumbnailUrl) : null;
        const now = this.d.now();

        const res = await this.d.db
            .prepare(
                `UPDATE studio_sessions
                    SET status = 'ready', error_code = NULL, r2_key = ?1, content_type = ?2,
                        bytes = ?3, duration = ?4, width = ?5, height = ?6, title = ?7, poster = ?8
                  WHERE id = ?9 AND status = 'saving' AND expires_at > ?10`,
            )
            .bind(
                state.r2Key,
                state.contentType,
                storedBytes,
                duration,
                width,
                height,
                state.title,
                poster?.url ?? null,
                state.sid,
                now,
            )
            .run();

        if (Number(res.meta?.changes ?? 0) === 0) {
            await this.d.originals.delete(state.r2Key).catch(() => {});
            if (poster) await this.d.media?.delete(poster.name).catch(() => {});
            await this.d.storage.delete(STATE_KEY).catch(() => {});
            return;
        }

        const itemId = await insertMediaItem(
            this.d.db,
            {
                kind: "private",
                source: "saved",
                bucket: "originals",
                r2_key: state.r2Key,
                name: state.title ?? `${state.sid}.${state.ext}`,
                content_type: state.contentType,
                bytes: storedBytes,
                width,
                height,
                duration,
                link: pageLink(state.pageUrl),
                session_id: state.sid,
                key_id: state.keyId || null,
                created_at: now,
                poster: poster?.url ?? null,
            },
            this.d.randomBytes,
        );

        // Mark oversized videos without a poster as POSTER_NEVER so poster.ts doesn't stream 21 GiB to ffmpeg.
        if (itemId && !poster && storedBytes > MAX_FETCH_BYTES) {
            await this.d.db
                .prepare("UPDATE media_items SET poster_at = ?1 WHERE id = ?2 AND poster IS NULL")
                .bind(POSTER_NEVER, itemId)
                .run()
                .catch(() => {});
        }

        // Auto-hide rules and optional public mirroring (only when <= 5 GiB).
        if (itemId && this.d.media && this.d.mediaBaseUrl) {
            try {
                const visDeps = {
                    db: this.d.db,
                    originals: this.d.originals,
                    media: this.d.media,
                    mediaBaseUrl: this.d.mediaBaseUrl,
                    now: this.d.now,
                    randomBytes: this.d.randomBytes,
                    purge: this.d.purge,
                    shareBaseUrl: this.d.shareBaseUrl,
                };
                const gate = await atReady(
                    { db: this.d.db, vis: visDeps, shareBaseUrl: this.d.shareBaseUrl, now: this.d.now, keyId: state.keyId, randomBytes: this.d.randomBytes },
                    itemId,
                    state.wantsPublic,
                );
                if (state.wantsPublic && gate === "go" && storedBytes <= MAX_PUBLIC_MIRROR_BYTES) {
                    const row = await this.d.db
                        .prepare("SELECT * FROM media_items WHERE id = ?1 AND deleted_at IS NULL LIMIT 1")
                        .bind(itemId)
                        .first<import("./visibility").MediaRow>();
                    if (row) {
                        const pub = await publishOriginal(visDeps, row, state.keyId);
                        const pubUrl = (pub.body as { url?: unknown })?.url;
                        if (pub.status === 201 && typeof pubUrl === "string") {
                            await this.d.db
                                .prepare("UPDATE studio_sessions SET public_state = 'ready', public_url = ?1 WHERE id = ?2")
                                .bind(pubUrl, state.sid)
                                .run()
                                .catch(() => {});
                        } else {
                            await this.d.db
                                .prepare("UPDATE studio_sessions SET public_state = 'failed' WHERE id = ?1")
                                .bind(state.sid)
                                .run()
                                .catch(() => {});
                        }
                    }
                }
            } catch (e) {
                console.error("[stream-ingest] afterReady failed", state.sid, String(e));
            }
        }

        state.phase = "done";
        state.bytesDone = storedBytes;
        state.updatedAt = now;
        await this.pushLive(state.sid, {
            kind: "saved",
            bytes: storedBytes,
            width,
            height,
            seconds: duration,
        });
        await this.d.storage.delete(STATE_KEY).catch(() => {});
    }

    private async storePosterFromUrl(sid: string, rawUrl: string): Promise<{ name: string; url: string } | null> {
        if (!this.d.media || !this.d.mediaBaseUrl) return null;
        try {
            const fetched = await safeFetch(
                rawUrl,
                { method: "GET", signal: AbortSignal.timeout(15_000) },
                this.fetchImpl(),
            );
            if (!fetched || !fetched.res.ok) {
                await fetched?.res.body?.cancel().catch(() => {});
                return null;
            }
            const buf = await fetched.res.arrayBuffer();
            const bytes = new Uint8Array(buf);
            if (bytes.byteLength < 3 || bytes.byteLength > MAX_POSTER_BYTES || bytes[0] !== 0xff || bytes[1] !== 0xd8) {
                return null;
            }
            const name = `${randomBase62(MEDIA_NAME_LENGTH, this.d.randomBytes)}.jpg`;
            const base = this.d.mediaBaseUrl.endsWith("/") ? this.d.mediaBaseUrl : `${this.d.mediaBaseUrl}/`;
            await this.d.media.put(name, buf, {
                httpMetadata: { contentType: "image/jpeg", cacheControl: "public, max-age=31536000, immutable" },
                customMetadata: { poster: "1", sessionId: sid, createdAt: String(this.d.now()) },
            });
            return { name, url: base + name };
        } catch (e) {
            console.error("[stream-ingest] poster fetch failed", sid, String(e));
            return null;
        }
    }

    private async abortMultipart(state: StreamJobState): Promise<void> {
        try {
            const mp = this.d.originals.resumeMultipartUpload?.(state.r2Key, state.uploadId);
            await mp?.abort();
        } catch (e) {
            console.error("[stream-ingest] abort failed", state.sid, String(e));
        }
    }

    private async failSession(sid: string, code: string, state: StreamJobState | null): Promise<void> {
        await this.d.db
            .prepare("UPDATE studio_sessions SET status = 'error', error_code = ?1 WHERE id = ?2 AND status = 'saving'")
            .bind(code, sid)
            .run()
            .catch(() => {});
        await this.d.db
            .prepare("DELETE FROM media_titles WHERE post_key = ?1")
            .bind(sid)
            .run()
            .catch(() => {});
        if (state) {
            await this.pushLive(sid, { kind: "failed", code });
        }
    }

    async status(sid: string, waitSeconds = 0): Promise<StudioReply> {
        const deadline = this.d.now() + Math.min(25, Math.max(0, waitSeconds)) * 1000;
        const sleep = this.d.sleep ?? ((ms: number) => new Promise((r) => setTimeout(r, ms)));
        let initialBytes: number | null = null;

        for (;;) {
            const row = await getSession(this.d.db, sid).catch(() => null);
            if (!row) return studioErr(404, "error.studio.not_found");
            if (this.d.now() > row.expires_at) return studioErr(410, "error.studio.expired");

            const state = await this.load();
            if (row.status !== "saving" || !state || state.sid !== sid) {
                const renders = row.status === "ready" ? await listSuccessfulRenders(this.d.db, sid).catch(() => []) : [];
                return { status: 200, body: sessionBody(row, renders, null, await sessionItem(this.d.db, row.r2_key)) };
            }
            if (initialBytes === null) initialBytes = state.bytesDone;
            if (state.bytesDone !== initialBytes || this.d.now() >= deadline) {
                const body = sessionBody(row, [], this.progressOf(state), await sessionItem(this.d.db, row.r2_key));
                return {
                    status: 200,
                    body: {
                        ...body,
                        parts_done: state.parts.length,
                        parts_total: state.totalParts,
                    },
                };
            }
            await sleep(Math.min(1000, Math.max(50, deadline - this.d.now())));
        }
    }

    async cancel(sid: string, keyId: string): Promise<StudioReply> {
        const row = await getSession(this.d.db, sid).catch(() => null);
        if (!row) return studioErr(404, "error.studio.not_found");
        if (row.key_id && row.key_id !== keyId) return studioErr(403, "error.auth.forbidden");
        if (row.status !== "saving") return studioErr(409, "error.studio.not_waiting");

        const state = await this.load();
        if (state && state.sid === sid) {
            state.phase = "cancelled";
            await this.save(state);
            await this.abortMultipart(state);
            await this.d.storage.delete(STATE_KEY).catch(() => {});
        }
        await this.failSession(sid, "error.studio.cancelled", state);
        return { status: 200, body: { status: "success", id: sid, cancelled: true } };
    }
}

export async function handleStreamIngestRoute(
    core: StreamIngestCore,
    request: Request,
    internalKey: string,
): Promise<Response> {
    if (!internalKey || request.headers.get("x-internal-key") !== internalKey) {
        return new Response(null, { status: 403 });
    }
    const url = new URL(request.url);
    const p = url.pathname;
    if (request.method === "POST" && p === "/start") {
        let body: StreamStartInput;
        try {
            body = (await request.json()) as StreamStartInput;
        } catch {
            return jsonRes(studioErr(400, "error.studio.invalid_params"));
        }
        return jsonRes(await core.start(body));
    }
    if (request.method === "GET" && p === "/status") {
        const sid = url.searchParams.get("sid") ?? "";
        const wait = Number(url.searchParams.get("wait") ?? "0");
        return jsonRes(await core.status(sid, Number.isFinite(wait) ? wait : 0));
    }
    if (request.method === "DELETE" && p === "/cancel") {
        const sid = url.searchParams.get("sid") ?? "";
        const keyId = url.searchParams.get("keyId") ?? "";
        return jsonRes(await core.cancel(sid, keyId));
    }
    return new Response(null, { status: 404 });
}
