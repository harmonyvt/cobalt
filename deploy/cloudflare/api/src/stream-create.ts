// Worker-side entry point for alarm-driven StreamIngest saves (used by both POST /studio and MCP/chat library.save).
// Checks whether a URL resolves to a large Range-capable media stream (or explicit engine="stream"), writes the
// studio_sessions row, triggers Live Activity push-to-start on CobaltContainer (without waking the container), and
// dispatches to the per-session StreamIngest Durable Object.
import { MAX_PUBLIC_MIRROR_BYTES, resolveStreamTarget } from "./stream-resolve";
import type { StreamStartInput } from "./stream-ingest";
import {
    agentRef,
    cleanTitle,
    getSession,
    MAX_BODY_BYTES,
    mintSid,
    SESSION_TTL_MS,
    studioErr,
    upsertTitle,
    type StudioReply,
} from "./studio";
import type { OpContext } from "./registry/op";

const json = (r: StudioReply) =>
    new Response(JSON.stringify(r.body), { status: r.status, headers: { "content-type": "application/json" } });

const parseFlag = (v: unknown): boolean | null => {
    if (v === undefined || v === null) return false;
    if (typeof v === "boolean") return v;
    return null;
};

async function insertStreamSession(
    db: D1Database,
    row: {
        sid: string;
        keyId: string;
        link: string;
        service: string;
        title: string | null;
        bytes: number;
        now: number;
        expiresAt: number;
        publicState: "pending" | null;
    },
): Promise<void> {
    try {
        await db
            .prepare(
                `INSERT INTO studio_sessions (id, key_id, link, service, title, status, bytes, created_at, expires_at, public_state, engine)
                 VALUES (?1, ?2, ?3, ?4, ?5, 'saving', ?6, ?7, ?8, ?9, 'stream')`,
            )
            .bind(row.sid, row.keyId, row.link, row.service, row.title, row.bytes, row.now, row.expiresAt, row.publicState)
            .run();
    } catch (e) {
        // Fallback when migration 0048 has not been applied yet on a remote DB.
        if (!String(e).includes("no such column")) throw e;
        await db
            .prepare(
                `INSERT INTO studio_sessions (id, key_id, link, service, title, status, bytes, created_at, expires_at, public_state)
                 VALUES (?1, ?2, ?3, ?4, ?5, 'saving', ?6, ?7, ?8, ?9)`,
            )
            .bind(row.sid, row.keyId, row.link, row.service, row.title, row.bytes, row.now, row.expiresAt, row.publicState)
            .run();
    }
}

export type StreamCreateOutcome = { handled: false } | { handled: true; response: Response };

export async function tryStartStreamSave(
    ctx: OpContext,
    keyId: string,
    rawBody: string,
): Promise<StreamCreateOutcome> {
    const ns = ctx.env.STREAM_INGEST;
    if (!ns) return { handled: false };
    if (rawBody.length > MAX_BODY_BYTES) return { handled: false };

    let b: Record<string, unknown>;
    try {
        const parsed: unknown = JSON.parse(rawBody);
        if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) return { handled: false };
        b = parsed as Record<string, unknown>;
    } catch {
        return { handled: false };
    }

    const rawUrl = typeof b.url === "string" ? b.url.trim() : "";
    if (!/^https?:\/\/\S+$/i.test(rawUrl)) return { handled: false };

    const engineField = b.engine;
    const explicitStream = engineField === "stream";
    if (engineField === "cobalt" || engineField === "ytdlp") return { handled: false };
    if (engineField !== undefined && engineField !== null && !explicitStream) return { handled: false };

    // Galleries, slideshows, gallery images, and booru posts stay on CobaltContainer.
    if (
        b.items !== undefined ||
        b.slideshow !== undefined ||
        b.gallery_image !== undefined ||
        b.booru !== undefined
    ) {
        if (explicitStream) return { handled: true, response: json(studioErr(400, "error.studio.invalid_params")) };
        return { handled: false };
    }

    const resolved = await resolveStreamTarget(rawUrl, {
        fetch: ctx.edge.streamFetch,
        forceStream: explicitStream,
    });
    if (resolved.kind === "too_large") {
        return { handled: true, response: json(studioErr(413, "error.studio.too_large")) };
    }
    if (resolved.kind === "none") {
        if (explicitStream) return { handled: true, response: json(studioErr(400, "error.studio.unsupported")) };
        return { handled: false };
    }

    // Validate the remaining fields identically to StudioService.create.
    if (b.public !== undefined && b.public !== null && typeof b.public !== "boolean") {
        return { handled: true, response: json(studioErr(400, "error.studio.invalid_params")) };
    }
    const wantsPublicRaw = b.public === true;
    const origin = b.origin;
    if (origin !== undefined && origin !== null && origin !== "share" && origin !== "extension") {
        return { handled: true, response: json(studioErr(400, "error.studio.invalid_params")) };
    }
    const fromShare = origin === "share";
    const fromExtension = origin === "extension";
    if (b.phone !== undefined && b.phone !== null && typeof b.phone !== "boolean") {
        return { handled: true, response: json(studioErr(400, "error.studio.invalid_params")) };
    }
    const phoneOn = b.phone !== false;
    const queueFlag = parseFlag(b.queue);
    if (queueFlag === null) return { handled: true, response: json(studioErr(400, "error.studio.invalid_params")) };
    const wantsQueue = queueFlag || fromShare;

    let customTitle: string | null = null;
    if (b.title !== undefined) {
        const t = cleanTitle(b.title);
        if (!t.ok) return { handled: true, response: json(studioErr(400, "error.library.bad_title")) };
        customTitle = t.title;
    }

    const target = resolved.target;
    // R2 single put() caps at 5 GiB: keep >5 GiB saves private (shareable via /p/<key> private links).
    const wantsPublic = wantsPublicRaw && target.bytes <= MAX_PUBLIC_MIRROR_BYTES;
    const sid = mintSid();
    const now = ctx.now();
    const displayTitle = customTitle ?? target.title;

    try {
        await insertStreamSession(ctx.db, {
            sid,
            keyId,
            link: target.pageUrl,
            service: target.service,
            title: displayTitle,
            bytes: target.bytes,
            now,
            expiresAt: now + SESSION_TTL_MS,
            publicState: wantsPublic ? "pending" : null,
        });
    } catch (e) {
        console.error("[stream-create] D1 insert failed", sid, String(e));
        return { handled: true, response: json(studioErr(503, "error.api.generic")) };
    }

    if (customTitle !== null) {
        await upsertTitle(ctx.db, sid, customTitle, keyId, now).catch((e) => {
            console.error("[stream-create] could not store title", sid, String(e));
        });
    }

    // Start Live Activity on CobaltContainer's container-free /live/internal/* route before kicking the DO.
    const internalHeaders = {
        "content-type": "application/json",
        "x-internal-key": ctx.env.COBALT_API_KEY,
    };
    if (fromShare && b.live !== undefined && b.live !== null) {
        await ctx.container
            .fetch(
                new Request("https://do.internal/live/internal/start-share", {
                    method: "POST",
                    headers: internalHeaders,
                    body: JSON.stringify({ keyId, sid, live: b.live, awaitsMake: false }),
                }),
            )
            .then((r) => r.body?.cancel().catch(() => {}))
            .catch((e) => console.error("[stream-create] live share start failed", sid, String(e)));
    }
    if (keyId.startsWith("chat:") || (fromExtension && phoneOn)) {
        const ref = displayTitle ?? agentRef(target.pageUrl);
        await ctx.container
            .fetch(
                new Request("https://do.internal/live/internal/start-agent", {
                    method: "POST",
                    headers: internalHeaders,
                    body: JSON.stringify({
                        sid,
                        opts: {
                            kind: "save",
                            service: target.service,
                            ref,
                            title: displayTitle,
                            ...(fromExtension ? { browser: true } : {}),
                        },
                    }),
                }),
            )
            .then((r) => r.body?.cancel().catch(() => {}))
            .catch((e) => console.error("[stream-create] live agent start failed", sid, String(e)));
    }

    const startInput: StreamStartInput = {
        sid,
        keyId,
        service: target.service,
        pageUrl: target.pageUrl,
        directUrl: target.directUrl,
        contentType: target.contentType,
        ext: target.ext,
        bytes: target.bytes,
        etag: target.etag,
        title: displayTitle,
        thumbnailUrl: target.thumbnailUrl,
        durationSeconds: target.durationSeconds,
        wantsPublic,
    };

    try {
        const stub = ns.get(ns.idFromName(sid));
        const res = await stub.fetch(
            new Request("https://do.internal/start", {
                method: "POST",
                headers: internalHeaders,
                body: JSON.stringify(startInput),
            }),
        );
        if (!res.ok) {
            const errBody = await res.text().catch(() => "");
            console.error("[stream-create] DO start failed", sid, res.status, errBody.slice(0, 200));
            await ctx.db
                .prepare("UPDATE studio_sessions SET status = 'error', error_code = 'error.studio.storage' WHERE id = ?1")
                .bind(sid)
                .run()
                .catch(() => {});
            return { handled: true, response: json(studioErr(502, "error.studio.storage")) };
        }
        await res.body?.cancel().catch(() => {});
    } catch (e) {
        console.error("[stream-create] DO start threw", sid, String(e));
        await ctx.db
            .prepare("UPDATE studio_sessions SET status = 'error', error_code = 'error.studio.storage' WHERE id = ?1")
            .bind(sid)
            .run()
            .catch(() => {});
        return { handled: true, response: json(studioErr(502, "error.studio.storage")) };
    }

    const base = ctx.env.CORS_URL.replace(/\/+$/, "");
    return {
        handled: true,
        response: json({
            status: 201,
            body: {
                status: "success",
                id: sid,
                url: `${base}/studio/${sid}`,
                engine: "stream",
                ...(wantsQueue ? { queued: false, queue_ahead: 0 } : {}),
            },
        }),
    };
}

export async function tryCancelStreamSave(
    ctx: OpContext,
    sid: string,
    keyId: string,
): Promise<Response | null> {
    if (!ctx.edge.stream) return null;
    const row = await getSession(ctx.db, sid).catch(() => null);
    if (!row || row.engine !== "stream") return null;
    return ctx.edge.stream.cancel(sid, keyId);
}
