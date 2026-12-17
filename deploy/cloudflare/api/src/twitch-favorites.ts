// Cross-device favourite live streams sync: stored in the main Durable Object's KV storage (`twitch:favorites:v1`)
// so favouriting or unfavouriting a Twitch, Kick, or YouTube stream on iPhone, iPad, Mac, or Apple TV syncs across
// every device and triggers offline 7TV emote pinning everywhere. Never wakes the container.
// Free of Cloudflare imports so unit tests run directly under Node.

import { KEY_ID_HEADER } from "./headers";

export const TWITCH_FAVORITES_PATH = "/twitch/favorites";
export const TWITCH_FAVORITES_MAX_ACTIVE = 100;
export const TWITCH_FAVORITES_MAX_TOMBSTONES = 100;
export const TWITCH_FAVORITES_TOMBSTONE_TTL_MS = 30 * 24 * 60 * 60 * 1000;

const STORAGE_KEY = "twitch:favorites:v1";
const CHANNEL_REGEX = /^[a-z0-9_:@./-]{1,120}$/i;
const MAX_FUTURE_SKEW_MS = 5 * 60 * 1000;

export type SyncedFavoritePlatform = "twitch" | "kick" | "youtube";

const VALID_PLATFORMS = new Set<SyncedFavoritePlatform>(["twitch", "kick", "youtube"]);

export type SyncedFavoriteEntry = {
    channel: string;
    displayName: string;
    platform: SyncedFavoritePlatform;
    platformUserID: string | null;
    addedAtMs: number;
    updatedAtMs: number;
    removed: boolean;
};

export type SyncedFavoritesDoc = {
    version: 1;
    updatedAtMs: number;
    items: SyncedFavoriteEntry[];
};

export type TwitchFavoritesStorage = {
    get<T>(key: string): Promise<T | undefined>;
    put(key: string, value: unknown): Promise<void>;
    delete(key: string): Promise<boolean>;
};

export const isTwitchFavoritesRoute = (pathname: string): boolean => pathname === TWITCH_FAVORITES_PATH;

/**
 * Canonicalizes a stream key matching Swift `StreamAddress.canonicalKey(for:)`:
 * - Twitch logins & Kick slugs (`kick:...`) are lowercased.
 * - YouTube `@handle` keys (`yt:@...`) are lowercased.
 * - YouTube 11-char video IDs (`yt:<videoId>`) and channel IDs (`yt:channel/<UC...>`) preserve exact case.
 */
export function sanitizeFavoriteChannel(raw: unknown): string | null {
    if (typeof raw !== "string") return null;
    const trimmed = raw.trim();
    if (!trimmed || !CHANNEL_REGEX.test(trimmed)) return null;

    const lower = trimmed.toLowerCase();
    if (lower.startsWith("yt:")) {
        const body = trimmed.slice(3);
        if (!body) return null;
        if (body.startsWith("@")) {
            return `yt:${body.toLowerCase()}`;
        }
        if (body.toLowerCase().startsWith("channel/")) {
            const cid = body.slice(8);
            return cid ? `yt:channel/${cid}` : null;
        }
        return `yt:${body}`;
    }
    if (lower.startsWith("kick:")) {
        const slug = lower.slice(5);
        return slug ? `kick:${slug}` : null;
    }
    return lower;
}

function inferPlatform(channel: string, rawPlatform: unknown): SyncedFavoritePlatform {
    if (channel.startsWith("kick:")) return "kick";
    if (channel.startsWith("yt:")) return "youtube";
    if (typeof rawPlatform === "string" && VALID_PLATFORMS.has(rawPlatform as SyncedFavoritePlatform)) {
        return rawPlatform as SyncedFavoritePlatform;
    }
    return "twitch";
}

function defaultDisplayName(channel: string): string {
    if (channel.startsWith("kick:")) return channel.slice(5);
    if (channel.startsWith("yt:channel/")) return channel.slice("yt:channel/".length);
    if (channel.startsWith("yt:")) return channel.slice(3);
    return channel;
}

function sanitizeOptionalString(raw: unknown, maxLen: number): string | null {
    if (typeof raw !== "string") return null;
    const trimmed = raw.trim();
    if (!trimmed) return null;
    return trimmed.slice(0, maxLen);
}

function sanitizeTimestampMs(raw: unknown, fallback: number, maxAllowed: number): number {
    if (typeof raw !== "number" || !Number.isFinite(raw)) return fallback;
    const floored = Math.floor(raw);
    if (floored < 0) return fallback;
    return Math.min(floored, maxAllowed);
}

export function parseIncomingFavorites(body: unknown, now: number): SyncedFavoriteEntry[] | null {
    if (!body || typeof body !== "object" || Array.isArray(body)) return null;
    const obj = body as Record<string, unknown>;
    const rawList = Array.isArray(obj.items) ? obj.items : Array.isArray(obj.favorites) ? obj.favorites : null;
    if (!rawList) return null;

    const maxAllowed = now + MAX_FUTURE_SKEW_MS;
    const byChannel = new Map<string, SyncedFavoriteEntry>();

    // Bound incoming batch size so an abusive payload can't churn memory.
    const cap = Math.min(rawList.length, 500);
    for (let i = 0; i < cap; i++) {
        const raw = rawList[i];
        if (!raw || typeof raw !== "object" || Array.isArray(raw)) continue;
        const rec = raw as Record<string, unknown>;
        const channel = sanitizeFavoriteChannel(rec.channel);
        if (!channel) continue;

        const platform = inferPlatform(channel, rec.platform);
        const removed = typeof rec.removed === "boolean" ? rec.removed : false;
        const updatedAtMs = sanitizeTimestampMs(rec.updatedAtMs, now, maxAllowed);
        const addedFallback = removed ? 0 : updatedAtMs;
        const addedAtMs = sanitizeTimestampMs(rec.addedAtMs, addedFallback, maxAllowed);
        const displayName = sanitizeOptionalString(rec.displayName, 80) ?? defaultDisplayName(channel);
        const platformUserID = sanitizeOptionalString(rec.platformUserID, 64);

        const entry: SyncedFavoriteEntry = {
            channel,
            displayName,
            platform,
            platformUserID,
            addedAtMs,
            updatedAtMs,
            removed,
        };

        const prev = byChannel.get(channel);
        if (!prev || entry.updatedAtMs >= prev.updatedAtMs) {
            byChannel.set(channel, entry);
        }
    }

    return Array.from(byChannel.values());
}

function isExpiredTombstone(entry: SyncedFavoriteEntry, now: number): boolean {
    return entry.removed && now - entry.updatedAtMs > TWITCH_FAVORITES_TOMBSTONE_TTL_MS;
}

function mergeTwoEntries(existing: SyncedFavoriteEntry, incoming: SyncedFavoriteEntry): SyncedFavoriteEntry {
    if (incoming.updatedAtMs > existing.updatedAtMs) {
        if (!incoming.removed && !existing.removed) {
            const addedAtMs =
                existing.addedAtMs > 0 && incoming.addedAtMs > 0
                    ? Math.min(existing.addedAtMs, incoming.addedAtMs)
                    : incoming.addedAtMs || existing.addedAtMs;
            return {
                ...incoming,
                addedAtMs,
                platformUserID: incoming.platformUserID ?? existing.platformUserID,
            };
        }
        return incoming;
    }

    if (existing.updatedAtMs > incoming.updatedAtMs) {
        // Existing wins, but opportunistically keep a newly-resolved platformUserID if both are active.
        if (!existing.removed && !incoming.removed && !existing.platformUserID && incoming.platformUserID) {
            return { ...existing, platformUserID: incoming.platformUserID };
        }
        return existing;
    }

    // Equal updatedAtMs tie-breaker: prefer incoming's active/removed state; merge metadata when both active.
    if (!incoming.removed && !existing.removed) {
        const addedAtMs =
            existing.addedAtMs > 0 && incoming.addedAtMs > 0
                ? Math.min(existing.addedAtMs, incoming.addedAtMs)
                : incoming.addedAtMs || existing.addedAtMs;
        return {
            ...incoming,
            addedAtMs,
            platformUserID: incoming.platformUserID ?? existing.platformUserID,
        };
    }
    return incoming;
}

function finalizeItems(entries: Iterable<SyncedFavoriteEntry>, now: number): {
    active: SyncedFavoriteEntry[];
    tombstones: SyncedFavoriteEntry[];
    items: SyncedFavoriteEntry[];
} {
    let active: SyncedFavoriteEntry[] = [];
    let tombstones: SyncedFavoriteEntry[] = [];

    for (const entry of entries) {
        if (entry.removed) {
            if (!isExpiredTombstone(entry, now)) {
                tombstones.push(entry);
            }
        } else {
            active.push(entry);
        }
    }

    if (active.length > TWITCH_FAVORITES_MAX_ACTIVE) {
        active.sort((a, b) => b.updatedAtMs - a.updatedAtMs || b.addedAtMs - a.addedAtMs);
        active = active.slice(0, TWITCH_FAVORITES_MAX_ACTIVE);
    }
    active.sort((a, b) => a.addedAtMs - b.addedAtMs || a.channel.localeCompare(b.channel));

    tombstones.sort((a, b) => b.updatedAtMs - a.updatedAtMs || a.channel.localeCompare(b.channel));
    if (tombstones.length > TWITCH_FAVORITES_MAX_TOMBSTONES) {
        tombstones = tombstones.slice(0, TWITCH_FAVORITES_MAX_TOMBSTONES);
    }

    return {
        active,
        tombstones,
        items: [...active, ...tombstones],
    };
}

function entriesEqual(a: SyncedFavoriteEntry[], b: SyncedFavoriteEntry[]): boolean {
    if (a.length !== b.length) return false;
    for (let i = 0; i < a.length; i++) {
        const x = a[i];
        const y = b[i];
        if (
            x.channel !== y.channel ||
            x.displayName !== y.displayName ||
            x.platform !== y.platform ||
            x.platformUserID !== y.platformUserID ||
            x.addedAtMs !== y.addedAtMs ||
            x.updatedAtMs !== y.updatedAtMs ||
            x.removed !== y.removed
        ) {
            return false;
        }
    }
    return true;
}

export function mergeFavoritesDoc(
    existing: SyncedFavoritesDoc | undefined,
    incoming: SyncedFavoriteEntry[],
    now: number,
): { doc: SyncedFavoritesDoc; active: SyncedFavoriteEntry[]; changed: boolean } {
    const baseDoc: SyncedFavoritesDoc = existing ?? { version: 1, updatedAtMs: 0, items: [] };
    const baseline = finalizeItems(baseDoc.items, now);

    const byChannel = new Map<string, SyncedFavoriteEntry>();
    for (const entry of baseline.items) {
        byChannel.set(entry.channel, entry);
    }

    for (const entry of incoming) {
        if (isExpiredTombstone(entry, now)) continue;
        const cur = byChannel.get(entry.channel);
        if (!cur) {
            byChannel.set(entry.channel, entry);
        } else {
            byChannel.set(entry.channel, mergeTwoEntries(cur, entry));
        }
    }

    const merged = finalizeItems(byChannel.values(), now);
    const itemsChanged = !entriesEqual(baseline.items, merged.items);
    const prunedStored = baseDoc.items.length !== baseline.items.length;
    const changed = itemsChanged || prunedStored;

    let maxItemUpdated = 0;
    for (const item of merged.items) {
        if (item.updatedAtMs > maxItemUpdated) maxItemUpdated = item.updatedAtMs;
    }

    const updatedAtMs = itemsChanged
        ? Math.max(now, baseDoc.updatedAtMs + 1, maxItemUpdated)
        : baseDoc.updatedAtMs;

    return {
        doc: {
            version: 1,
            updatedAtMs,
            items: merged.items,
        },
        active: merged.active,
        changed,
    };
}

export async function handleTwitchFavoritesRoute(
    storage: TwitchFavoritesStorage,
    request: Request,
    now: number,
): Promise<Response> {
    const url = new URL(request.url);
    if (url.pathname !== TWITCH_FAVORITES_PATH) {
        return Response.json({ status: "error", error: { code: "error.twitch.not_found" } }, { status: 404 });
    }
    if (!request.headers.get(KEY_ID_HEADER)) {
        return Response.json({ status: "error", error: { code: "error.api.auth.jwt.missing" } }, { status: 401 });
    }

    if (request.method === "GET") {
        const stored = await storage.get<SyncedFavoritesDoc>(STORAGE_KEY);
        const baseDoc: SyncedFavoritesDoc = stored ?? { version: 1, updatedAtMs: 0, items: [] };
        const { active, items } = finalizeItems(baseDoc.items, now);
        if (stored && items.length !== stored.items.length) {
            await storage.put(STORAGE_KEY, { version: 1, updatedAtMs: baseDoc.updatedAtMs, items });
        }

        const etag = `"${baseDoc.updatedAtMs}"`;
        const inm = request.headers.get("if-none-match")?.trim();
        if (inm === etag || inm === `W/${etag}`) {
            return new Response(null, { status: 304, headers: { etag } });
        }

        return Response.json(
            {
                status: "success",
                version: 1,
                updatedAtMs: baseDoc.updatedAtMs,
                favorites: active,
                items,
            },
            { headers: { etag } },
        );
    }

    if (request.method === "PUT") {
        const body = await request.json().catch(() => null);
        const incoming = parseIncomingFavorites(body, now);
        if (!incoming) {
            return Response.json(
                { status: "error", error: { code: "error.twitch.bad_request" } },
                { status: 400 },
            );
        }

        const stored = await storage.get<SyncedFavoritesDoc>(STORAGE_KEY);
        const { doc, active, changed } = mergeFavoritesDoc(stored, incoming, now);
        if (changed || !stored) {
            await storage.put(STORAGE_KEY, doc);
        }

        const etag = `"${doc.updatedAtMs}"`;
        return Response.json(
            {
                status: "success",
                version: 1,
                updatedAtMs: doc.updatedAtMs,
                favorites: active,
                items: doc.items,
            },
            { headers: { etag } },
        );
    }

    return Response.json({ status: "error", error: { code: "error.api.method_not_allowed" } }, { status: 405 });
}
