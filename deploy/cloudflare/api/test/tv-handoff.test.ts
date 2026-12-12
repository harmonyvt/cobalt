import { describe, expect, it } from "vitest";
import { KEY_ID_HEADER } from "../src/headers";
import {
    handleTVHandoffRoute,
    isTVHandoffRoute,
    parsePendingTVHandoff,
    TV_HANDOFF_TTL_MS,
    type TVHandoffStorage,
} from "../src/tv-handoff";

function memoryStorage(): TVHandoffStorage {
    const map = new Map<string, unknown>();
    return {
        async get<T>(key: string): Promise<T | undefined> {
            return map.get(key) as T | undefined;
        },
        async put(key: string, value: unknown): Promise<void> {
            map.set(key, value);
        },
        async delete(key: string): Promise<boolean> {
            return map.delete(key);
        },
    };
}

function makeRequest(method: string, path: string, body?: unknown, keyId: string | null = "key-1"): Request {
    const headers: Record<string, string> = {};
    if (keyId) headers[KEY_ID_HEADER] = keyId;
    if (body !== undefined) headers["content-type"] = "application/json";
    return new Request(`https://api.capybaraharmony.com${path}`, {
        method,
        headers,
        body: body === undefined ? undefined : JSON.stringify(body),
    });
}

describe("tv-handoff DO storage routes", () => {
    it("matches only /tv/handoff", () => {
        expect(isTVHandoffRoute("/tv/handoff")).toBe(true);
        expect(isTVHandoffRoute("/tv/handoff/extra")).toBe(false);
        expect(isTVHandoffRoute("/stage")).toBe(false);
    });

    it("normalizes, deduplicates, and caps channels at 4", () => {
        const now = 1_800_000_000_000;
        const parsed = parsePendingTVHandoff(
            {
                id: "handoff-1",
                channels: ["  XQC ", "kick:xqc", "xqc", "yt:@lofi", "caedrel", "extra"],
                focusedChannel: "YT:@LOFI",
                layoutMode: "split7030",
                chatFilterChannel: "kick:xqc",
                showChat: false,
                audioMixAll: true,
                channelVolumes: { XQC: 1.0, "kick:xqc": 0.35, unknown: 0.9 },
                senderName: "Harmony's iPhone",
                sentAtMs: now - 5_000,
            },
            now,
        );
        expect(parsed).toEqual({
            version: 2,
            id: "handoff-1",
            channels: ["xqc", "kick:xqc", "yt:@lofi", "caedrel"],
            focusedChannel: "yt:@lofi",
            layoutMode: "split7030",
            chatFilterChannel: "kick:xqc",
            showChat: false,
            audioMixAll: true,
            channelVolumes: { xqc: 1.0, "kick:xqc": 0.35 },
            senderName: "Harmony's iPhone",
            sentAtMs: now - 5_000,
            expiresAtMs: now + TV_HANDOFF_TTL_MS,
        });
    });

    it("falls back focusedChannel and chatFilterChannel when not in channels", () => {
        const now = 1_800_000_000_000;
        const parsed = parsePendingTVHandoff(
            {
                channels: ["caedrel", "xqc"],
                focusedChannel: "unknown",
                chatFilterChannel: "unknown",
                layoutMode: "bogus",
            },
            now,
        );
        expect(parsed?.focusedChannel).toBe("caedrel");
        expect(parsed?.chatFilterChannel).toBeNull();
        expect(parsed?.layoutMode).toBe("spotlight");
        expect(parsed?.showChat).toBe(true);
        expect(parsed?.audioMixAll).toBe(false);
    });

    it("rejects empty channel lists and unauthenticated requests", async () => {
        const storage = memoryStorage();
        const now = 1_800_000_000_000;

        const unauth = await handleTVHandoffRoute(storage, makeRequest("GET", "/tv/handoff", undefined, null), now);
        expect(unauth.status).toBe(401);

        const bad = await handleTVHandoffRoute(storage, makeRequest("PUT", "/tv/handoff", { channels: [] }), now);
        expect(bad.status).toBe(400);
    });

    it("stores, reads, consumes, expires, and clears pending handoffs", async () => {
        const storage = memoryStorage();
        const t0 = 1_800_000_000_000;

        const empty = await handleTVHandoffRoute(storage, makeRequest("GET", "/tv/handoff"), t0);
        expect(empty.status).toBe(200);
        expect(await empty.json()).toEqual({ status: "success", handoff: null });

        const putRes = await handleTVHandoffRoute(
            storage,
            makeRequest("PUT", "/tv/handoff", {
                id: "abc123",
                channels: ["xqc", "caedrel"],
                focusedChannel: "caedrel",
                layoutMode: "grid",
                chatFilterChannel: null,
                showChat: true,
                senderName: "MacBook Pro",
            }),
            t0,
        );
        expect(putRes.status).toBe(200);
        const putJson = (await putRes.json()) as { status: string; expires_at: number; handoff: { id: string } };
        expect(putJson.status).toBe("success");
        expect(putJson.expires_at).toBe(t0 + TV_HANDOFF_TTL_MS);
        expect(putJson.handoff.id).toBe("abc123");

        // Non-consuming GET leaves it in storage
        const peekRes = await handleTVHandoffRoute(storage, makeRequest("GET", "/tv/handoff"), t0 + 1_000);
        expect(((await peekRes.json()) as { handoff: { id: string } | null }).handoff?.id).toBe("abc123");

        // Consuming GET returns and clears it
        const takeRes = await handleTVHandoffRoute(storage, makeRequest("GET", "/tv/handoff?consume=1"), t0 + 2_000);
        expect(((await takeRes.json()) as { handoff: { id: string } | null }).handoff?.id).toBe("abc123");

        const afterTake = await handleTVHandoffRoute(storage, makeRequest("GET", "/tv/handoff"), t0 + 3_000);
        expect(((await afterTake.json()) as { handoff: unknown }).handoff).toBeNull();

        // Expiration after TTL
        await handleTVHandoffRoute(storage, makeRequest("PUT", "/tv/handoff", { id: "exp-1", channels: ["xqc"] }), t0);
        const expired = await handleTVHandoffRoute(
            storage,
            makeRequest("GET", "/tv/handoff"),
            t0 + TV_HANDOFF_TTL_MS + 1,
        );
        expect(((await expired.json()) as { handoff: unknown }).handoff).toBeNull();

        // Explicit DELETE
        await handleTVHandoffRoute(storage, makeRequest("PUT", "/tv/handoff", { id: "del-1", channels: ["xqc"] }), t0);
        const delRes = await handleTVHandoffRoute(storage, makeRequest("DELETE", "/tv/handoff"), t0 + 100);
        expect(delRes.status).toBe(200);
        const afterDel = await handleTVHandoffRoute(storage, makeRequest("GET", "/tv/handoff"), t0 + 200);
        expect(((await afterDel.json()) as { handoff: unknown }).handoff).toBeNull();
    });
});
