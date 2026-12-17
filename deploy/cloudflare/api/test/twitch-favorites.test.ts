import { describe, expect, it } from "vitest";
import { KEY_ID_HEADER } from "../src/headers";
import {
    TWITCH_FAVORITES_MAX_ACTIVE,
    TWITCH_FAVORITES_TOMBSTONE_TTL_MS,
    handleTwitchFavoritesRoute,
    isTwitchFavoritesRoute,
    parseIncomingFavorites,
    sanitizeFavoriteChannel,
    type SyncedFavoriteEntry,
    type TwitchFavoritesStorage,
} from "../src/twitch-favorites";

function memoryStorage(): TwitchFavoritesStorage {
    const map = new Map<string, unknown>();
    return {
        async get<T>(key: string): Promise<T | undefined> {
            return map.get(key) as T | undefined;
        },
        async put(key: string, value: unknown): Promise<void> {
            map.set(key, structuredClone(value));
        },
        async delete(key: string): Promise<boolean> {
            return map.delete(key);
        },
    };
}

function makeRequest(
    method: string,
    path: string,
    body?: unknown,
    keyId: string | null = "key-1",
    extraHeaders?: Record<string, string>,
): Request {
    const headers = new Headers(extraHeaders);
    if (keyId) headers.set(KEY_ID_HEADER, keyId);
    if (body !== undefined) headers.set("content-type", "application/json");
    return new Request(`https://do.internal${path}`, {
        method,
        headers,
        body: body !== undefined ? JSON.stringify(body) : undefined,
    });
}

describe("twitch-favorites DO storage routes", () => {
    it("matches only /twitch/favorites", () => {
        expect(isTwitchFavoritesRoute("/twitch/favorites")).toBe(true);
        expect(isTwitchFavoritesRoute("/twitch/favorites/extra")).toBe(false);
        expect(isTwitchFavoritesRoute("/tv/handoff")).toBe(false);
    });

    it("canonicalizes Twitch, Kick, and YouTube channel keys preserving YouTube ID case", () => {
        expect(sanitizeFavoriteChannel("  Caedrel ")).toBe("caedrel");
        expect(sanitizeFavoriteChannel("KICK:xQc")).toBe("kick:xqc");
        expect(sanitizeFavoriteChannel("YT:@LofiGirl")).toBe("yt:@lofigirl");
        expect(sanitizeFavoriteChannel("yt:dQw4w9WgXcQ")).toBe("yt:dQw4w9WgXcQ");
        expect(sanitizeFavoriteChannel("YT:channel/UC_x5XG1OV2P6uZZ5FSM9Ttw")).toBe("yt:channel/UC_x5XG1OV2P6uZZ5FSM9Ttw");
        expect(sanitizeFavoriteChannel("")).toBeNull();
        expect(sanitizeFavoriteChannel("has space")).toBeNull();
    });

    it("validates and clamps incoming payloads", () => {
        const now = 1_750_000_000_000;
        expect(parseIncomingFavorites(null, now)).toBeNull();
        expect(parseIncomingFavorites({}, now)).toBeNull();
        expect(parseIncomingFavorites({ items: "nope" }, now)).toBeNull();

        const parsed = parseIncomingFavorites(
            {
                items: [
                    {
                        channel: "Caedrel",
                        displayName: "Caedrel",
                        platform: "twitch",
                        platformUserID: "92038375",
                        addedAtMs: now - 5_000,
                        updatedAtMs: now + 999_999_999, // far future should be clamped
                        removed: false,
                    },
                    {
                        channel: "kick:XQC",
                        displayName: "",
                        addedAtMs: now - 1_000,
                        updatedAtMs: now,
                        removed: false,
                    },
                    {
                        channel: "bad channel with spaces",
                        displayName: "Bad",
                    },
                ],
            },
            now,
        );

        expect(parsed).toHaveLength(2);
        expect(parsed?.[0]).toEqual({
            channel: "caedrel",
            displayName: "Caedrel",
            platform: "twitch",
            platformUserID: "92038375",
            addedAtMs: now - 5_000,
            updatedAtMs: now + 5 * 60 * 1000,
            removed: false,
        });
        expect(parsed?.[1]).toEqual({
            channel: "kick:xqc",
            displayName: "xqc",
            platform: "kick",
            platformUserID: null,
            addedAtMs: now - 1_000,
            updatedAtMs: now,
            removed: false,
        });
    });

    it("rejects unauthenticated requests, invalid PUT payloads, and unsupported methods", async () => {
        const storage = memoryStorage();
        const now = 1_750_000_000_000;

        const unauth = await handleTwitchFavoritesRoute(storage, makeRequest("GET", "/twitch/favorites", undefined, null), now);
        expect(unauth.status).toBe(401);

        const badPut = await handleTwitchFavoritesRoute(storage, makeRequest("PUT", "/twitch/favorites", { nope: true }), now);
        expect(badPut.status).toBe(400);

        const badMethod = await handleTwitchFavoritesRoute(storage, makeRequest("DELETE", "/twitch/favorites"), now);
        expect(badMethod.status).toBe(405);
    });

    it("returns empty favourites with ETag 304 support before any PUT", async () => {
        const storage = memoryStorage();
        const t0 = 1_750_000_000_000;

        const res = await handleTwitchFavoritesRoute(storage, makeRequest("GET", "/twitch/favorites"), t0);
        expect(res.status).toBe(200);
        const etag = res.headers.get("etag");
        expect(etag).toBe('"0"');
        const json = (await res.json()) as { version: number; updatedAtMs: number; favorites: SyncedFavoriteEntry[]; items: SyncedFavoriteEntry[] };
        expect(json.version).toBe(1);
        expect(json.updatedAtMs).toBe(0);
        expect(json.favorites).toEqual([]);
        expect(json.items).toEqual([]);

        const notMod = await handleTwitchFavoritesRoute(
            storage,
            makeRequest("GET", "/twitch/favorites", undefined, "key-1", { "if-none-match": etag ?? "" }),
            t0 + 100,
        );
        expect(notMod.status).toBe(304);
    });

    it("merges multi-device adds, LWW tombstones, re-adds, and preserves earliest addedAtMs", async () => {
        const storage = memoryStorage();
        const t0 = 1_750_000_000_000;

        // Device 1 (iPhone) favourites caedrel and xqc.
        const put1 = await handleTwitchFavoritesRoute(
            storage,
            makeRequest("PUT", "/twitch/favorites", {
                items: [
                    { channel: "caedrel", displayName: "Caedrel", platform: "twitch", platformUserID: "92038375", addedAtMs: t0 - 10_000, updatedAtMs: t0, removed: false },
                    { channel: "xqc", displayName: "xQc", platform: "twitch", platformUserID: "71092938", addedAtMs: t0 - 5_000, updatedAtMs: t0, removed: false },
                ],
            }),
            t0,
        );
        expect(put1.status).toBe(200);
        const json1 = (await put1.json()) as { favorites: SyncedFavoriteEntry[]; updatedAtMs: number };
        expect(json1.favorites.map((f) => f.channel)).toEqual(["caedrel", "xqc"]);

        // Device 2 (Apple TV) had kick:trainwreckstv locally and pushes without knowing about iPhone's favourites yet.
        const put2 = await handleTwitchFavoritesRoute(
            storage,
            makeRequest(
                "PUT",
                "/twitch/favorites",
                {
                    items: [
                        { channel: "kick:trainwreckstv", displayName: "Trainwreckstv", platform: "kick", addedAtMs: t0 + 1_000, updatedAtMs: t0 + 1_000, removed: false },
                    ],
                },
                "key-tv",
            ),
            t0 + 1_000,
        );
        const json2 = (await put2.json()) as { favorites: SyncedFavoriteEntry[] };
        expect(json2.favorites.map((f) => f.channel)).toEqual(["caedrel", "xqc", "kick:trainwreckstv"]);

        // Device 1 unfavourites xqc at t0 + 5_000.
        const put3 = await handleTwitchFavoritesRoute(
            storage,
            makeRequest("PUT", "/twitch/favorites", {
                items: [
                    { channel: "xqc", displayName: "xQc", platform: "twitch", addedAtMs: 0, updatedAtMs: t0 + 5_000, removed: true },
                ],
            }),
            t0 + 5_000,
        );
        const json3 = (await put3.json()) as { favorites: SyncedFavoriteEntry[]; items: SyncedFavoriteEntry[] };
        expect(json3.favorites.map((f) => f.channel)).toEqual(["caedrel", "kick:trainwreckstv"]);
        expect(json3.items.find((i) => i.channel === "xqc")?.removed).toBe(true);

        // Device 2 (stale) still had xqc from t0 — pushing its older active record must NOT resurrect xqc.
        const put4 = await handleTwitchFavoritesRoute(
            storage,
            makeRequest(
                "PUT",
                "/twitch/favorites",
                {
                    items: [
                        { channel: "xqc", displayName: "xQc", platform: "twitch", addedAtMs: t0 - 5_000, updatedAtMs: t0, removed: false },
                    ],
                },
                "key-tv",
            ),
            t0 + 6_000,
        );
        const json4 = (await put4.json()) as { favorites: SyncedFavoriteEntry[] };
        expect(json4.favorites.map((f) => f.channel)).toEqual(["caedrel", "kick:trainwreckstv"]);

        // Device 2 explicitly re-favourites xqc at t0 + 10_000 — newer add beats older tombstone.
        const put5 = await handleTwitchFavoritesRoute(
            storage,
            makeRequest(
                "PUT",
                "/twitch/favorites",
                {
                    items: [
                        { channel: "xqc", displayName: "xQc", platform: "twitch", addedAtMs: t0 + 10_000, updatedAtMs: t0 + 10_000, removed: false },
                    ],
                },
                "key-tv",
            ),
            t0 + 10_000,
        );
        const json5 = (await put5.json()) as { favorites: SyncedFavoriteEntry[] };
        expect(json5.favorites.map((f) => f.channel)).toEqual(["caedrel", "kick:trainwreckstv", "xqc"]);
    });

    it("prunes expired tombstones and caps active favourites at max limit", async () => {
        const storage = memoryStorage();
        const t0 = 1_750_000_000_000;

        const many = Array.from({ length: TWITCH_FAVORITES_MAX_ACTIVE + 10 }, (_, idx) => ({
            channel: `chan_${idx}`,
            displayName: `Chan ${idx}`,
            platform: "twitch" as const,
            addedAtMs: t0 + idx,
            updatedAtMs: t0 + idx,
            removed: false,
        }));
        const putMany = await handleTwitchFavoritesRoute(
            storage,
            makeRequest("PUT", "/twitch/favorites", {
                items: [
                    ...many,
                    { channel: "old_removed", displayName: "Old", platform: "twitch", addedAtMs: 0, updatedAtMs: t0, removed: true },
                ],
            }),
            t0 + 200,
        );
        const jsonMany = (await putMany.json()) as { favorites: SyncedFavoriteEntry[]; items: SyncedFavoriteEntry[] };
        expect(jsonMany.favorites).toHaveLength(TWITCH_FAVORITES_MAX_ACTIVE);
        expect(jsonMany.items.some((i) => i.channel === "old_removed" && i.removed)).toBe(true);

        // After 30+ days, GET prunes the expired tombstone.
        const later = await handleTwitchFavoritesRoute(
            storage,
            makeRequest("GET", "/twitch/favorites"),
            t0 + TWITCH_FAVORITES_TOMBSTONE_TTL_MS + 1_000,
        );
        const jsonLater = (await later.json()) as { items: SyncedFavoriteEntry[] };
        expect(jsonLater.items.some((i) => i.channel === "old_removed")).toBe(false);
    });
});
