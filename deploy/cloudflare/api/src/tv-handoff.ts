// Pending Apple TV multi-stream handoff (10-minute TTL): stored in the main Durable Object's KV storage
// (`tv:handoff:pending`) so when Apple TV's app was closed during "Send to Apple TV", opening Capystore on Apple TV
// picks it up immediately and launches straight into those 1–4 streams + merged chat. Never wakes the container.
// Free of Cloudflare imports so unit tests run directly under Node.

import { KEY_ID_HEADER } from "./headers";

export const TV_HANDOFF_PATH = "/tv/handoff";
export const TV_HANDOFF_TTL_MS = 10 * 60 * 1000;
export const TV_HANDOFF_MAX_CHANNELS = 4;

const STORAGE_KEY = "tv:handoff:pending";
const CHANNEL_REGEX = /^[a-z0-9_:@./-]{1,120}$/i;

export type TVHandoffLayoutMode = "spotlight" | "grid" | "split7030" | "stacked" | "theaterStrip";

const VALID_LAYOUT_MODES = new Set<TVHandoffLayoutMode>(["spotlight", "grid", "split7030", "stacked", "theaterStrip"]);

export type PendingTVHandoff = {
    version: number;
    id: string;
    channels: string[];
    focusedChannel: string | null;
    layoutMode: TVHandoffLayoutMode;
    chatFilterChannel: string | null;
    showChat: boolean;
    audioMixAll: boolean;
    channelVolumes?: Record<string, number>;
    senderName: string | null;
    sentAtMs: number;
    expiresAtMs: number;
};

export type TVHandoffStorage = {
    get<T>(key: string): Promise<T | undefined>;
    put(key: string, value: unknown): Promise<void>;
    delete(key: string): Promise<boolean>;
};

export const isTVHandoffRoute = (pathname: string): boolean => pathname === TV_HANDOFF_PATH;

function sanitizeChannel(raw: unknown): string | null {
    if (typeof raw !== "string") return null;
    const trimmed = raw.trim().toLowerCase();
    if (!trimmed || !CHANNEL_REGEX.test(trimmed)) return null;
    return trimmed;
}

function sanitizeOptionalString(raw: unknown, maxLen: number): string | null {
    if (typeof raw !== "string") return null;
    const trimmed = raw.trim();
    if (!trimmed) return null;
    return trimmed.slice(0, maxLen);
}

export function parsePendingTVHandoff(body: unknown, now: number): PendingTVHandoff | null {
    if (!body || typeof body !== "object") return null;
    const obj = body as Record<string, unknown>;
    if (!Array.isArray(obj.channels)) return null;

    const channels: string[] = [];
    const seen = new Set<string>();
    for (const raw of obj.channels) {
        const ch = sanitizeChannel(raw);
        if (!ch || seen.has(ch)) continue;
        seen.add(ch);
        channels.push(ch);
        if (channels.length >= TV_HANDOFF_MAX_CHANNELS) break;
    }
    if (channels.length === 0) return null;

    const rawFocused = sanitizeChannel(obj.focusedChannel);
    const focusedChannel = rawFocused && seen.has(rawFocused) ? rawFocused : channels[0];

    const rawLayout = typeof obj.layoutMode === "string" ? (obj.layoutMode as TVHandoffLayoutMode) : "spotlight";
    const layoutMode: TVHandoffLayoutMode = VALID_LAYOUT_MODES.has(rawLayout) ? rawLayout : "spotlight";

    const rawFilter = sanitizeChannel(obj.chatFilterChannel);
    const chatFilterChannel = rawFilter && seen.has(rawFilter) ? rawFilter : null;

    const showChat = typeof obj.showChat === "boolean" ? obj.showChat : true;
    const audioMixAll = typeof obj.audioMixAll === "boolean" ? obj.audioMixAll : false;

    let channelVolumes: Record<string, number> | undefined;
    if (obj.channelVolumes && typeof obj.channelVolumes === "object" && !Array.isArray(obj.channelVolumes)) {
        const cleanedVols: Record<string, number> = {};
        for (const [k, v] of Object.entries(obj.channelVolumes as Record<string, unknown>)) {
            const ch = sanitizeChannel(k);
            if (!ch || !seen.has(ch) || typeof v !== "number" || !Number.isFinite(v)) continue;
            cleanedVols[ch] = Math.max(0, Math.min(1, v));
        }
        if (Object.keys(cleanedVols).length > 0) {
            channelVolumes = cleanedVols;
        }
    }

    const senderName = sanitizeOptionalString(obj.senderName, 64);

    const rawId = sanitizeOptionalString(obj.id, 64);
    const id = rawId ?? `${now.toString(36)}-${Math.random().toString(36).slice(2, 10)}`;

    const rawSentAt = typeof obj.sentAtMs === "number" && Number.isFinite(obj.sentAtMs) ? Math.floor(obj.sentAtMs) : now;
    // Clamp clock skew to within +-60s of server time so TTL is authoritative.
    const sentAtMs = Math.min(Math.max(rawSentAt, now - 60_000), now + 60_000);
    const expiresAtMs = now + TV_HANDOFF_TTL_MS;

    return {
        version: 2,
        id,
        channels,
        focusedChannel,
        layoutMode,
        chatFilterChannel,
        showChat,
        audioMixAll,
        ...(channelVolumes ? { channelVolumes } : {}),
        senderName,
        sentAtMs,
        expiresAtMs,
    };
}

export async function handleTVHandoffRoute(
    storage: TVHandoffStorage,
    request: Request,
    now: number,
): Promise<Response> {
    const url = new URL(request.url);
    if (url.pathname !== TV_HANDOFF_PATH) {
        return Response.json({ status: "error", error: { code: "error.tv.not_found" } }, { status: 404 });
    }
    if (!request.headers.get(KEY_ID_HEADER)) {
        return Response.json({ status: "error", error: { code: "error.api.auth.jwt.missing" } }, { status: 401 });
    }

    if (request.method === "PUT") {
        const body = await request.json().catch(() => null);
        const handoff = parsePendingTVHandoff(body, now);
        if (!handoff) {
            return Response.json(
                { status: "error", error: { code: "error.tv.bad_request" } },
                { status: 400 },
            );
        }
        await storage.put(STORAGE_KEY, handoff);
        return Response.json({
            status: "success",
            handoff,
            expires_at: handoff.expiresAtMs,
        });
    }

    if (request.method === "GET") {
        const stored = await storage.get<PendingTVHandoff>(STORAGE_KEY);
        if (!stored) {
            return Response.json({ status: "success", handoff: null });
        }
        if (stored.expiresAtMs <= now) {
            await storage.delete(STORAGE_KEY);
            return Response.json({ status: "success", handoff: null });
        }
        const consume = url.searchParams.get("consume") === "1" || url.searchParams.get("consume") === "true";
        const etag = `"${stored.id}"`;
        if (!consume) {
            const inm = request.headers.get("if-none-match")?.trim();
            if (inm === etag || inm === `W/${etag}`) {
                return new Response(null, { status: 304, headers: { etag } });
            }
        }
        if (consume) {
            await storage.delete(STORAGE_KEY);
        }
        return Response.json({ status: "success", handoff: stored }, { headers: { etag } });
    }

    if (request.method === "DELETE") {
        await storage.delete(STORAGE_KEY);
        return Response.json({ status: "success" });
    }

    return Response.json({ status: "error", error: { code: "error.api.method_not_allowed" } }, { status: 405 });
}
