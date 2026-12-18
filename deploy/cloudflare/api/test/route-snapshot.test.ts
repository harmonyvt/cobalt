// The route snapshot (APP-API-CONTRACT.md section 33.1): what the Worker answers for every path the gate knows, every
// method and every kind of caller, pinned in fixtures/route-snapshot.json. The op registry (src/registry/) takes routes
// over one at a time; each move must leave this file unchanged. A PR that ADDS a route adds lines here and nothing else.
//
// One row per request: status, error code, content type, CORS and cache headers, the body's top-level keys, and the
// container call it made (path and key id), if any. The database is empty and fresh for each path, so a keyed route that
// reads data answers its "nothing here" shape.
//
// To regenerate after an intended change: `npx vitest run test/route-snapshot.test.ts -u`, then read the diff.
import { afterAll, beforeAll, describe, expect, it, vi } from "vitest";
import { createFakeD1 } from "../../test-support/d1-sqlite";
import { hashKey } from "../src/keys";
import { handleRequest, type WorkerEnv } from "../src/worker";
import type { ChatModel, CodeRunner } from "../src/chat";
import { withBatch } from "./d1-batch";
import { MemoryMedia, MemoryOriginals } from "./studio-fakes";

const API = "https://api.capybaraharmony.com";
const WEB = "https://cobalt.capybaraharmony.com";
const MEDIA = "https://media.capybaraharmony.com/";
const SHARE = "https://share.capybaraharmony.com/";
const STAGE = "https://studio.capybaraharmony.com/";
const INTERNAL = "9d3a1c6e-2f4b-4c8d-8e7a-5b1f0a2c3d4e";
const CLIENT = "0b5f2c3e-6c1a-4f5e-9a57-1d0e6c9f2a11";
const UNKNOWN = "11111111-2222-4333-8444-555555555555";
const NOW = 1_800_000_000_000;

const ID16 = "AbCdEfGh12345678";
const ID20 = "AbCdEfGh1234567890Zz";
const SID = "AbCdEfGh1234567890ZzYy";
const RUN = "0b5f2c3e-6c1a-4f5e-9a57-1d0e6c9f2a11";

// Every path family the gate decides on, plus a few that must stay 404.
export const PATHS: string[] = [
    "/",
    `/tunnel?id=a&exp=${NOW + 60_000}&sig=a&sec=a&iv=a`,
    `/tunnel?id=a&exp=${NOW - 60_000}&sig=a&sec=a&iv=a`,
    "/tunnel",
    "/capabilities",
    "/queue",
    "/telemetry",
    "/share/sets",
    "/share/sets/1234567890123456789",
    "/share/sets/bad",
    "/share/collections",
    `/share/collections/${ID16}`,
    `/share/collections/${ID16}/reroll`,
    "/share/collections/bad",
    "/share/groups",
    `/share/groups/${ID16}`,
    "/share/groups/bad",
    // added with private links (section 36)
    "/share/private",
    `/share/private/items/${ID16}`,
    `/share/private/items/${ID16}/rotate`,
    "/share/private/items/bad",
    "/share/private/sets/1234567890123456789",
    "/share/private/sets/1234567890123456789/rotate",
    "/share/private/sets/bad",
    "/share/private/rotate-all",
    "/share/private/settings",
    `/share/collections/${ID16}/privacy`,
    "/stage",
    "/stage/rotate",
    "/stage/action",
    "/stage/pool",
    "/stage/redemptions",
    "/stage/twitch",
    "/stage/twitch/connect",
    "/stage/twitch/session",
    "/stage/rewards/summon",
    "/stage/rewards/bad",
    "/stage/other",
    "/edits",
    "/edits/renders",
    `/edits/renders/${ID20}`,
    "/edits/renders/bad",
    `/edits/${ID16}`,
    `/edits/${ID16}/render`,
    `/edits/${ID16}/other`,
    "/edits/bad",
    "/chat/threads",
    `/chat/threads/${ID16}`,
    `/chat/threads/${ID16}/messages`,
    `/chat/threads/${ID16}/messages/5/collage`,
    `/chat/threads/${ID16}/agents`,
    `/chat/threads/${ID16}/messages/5/collage?offset=0&limit=500`,
    `/chat/threads/${ID16}/other`,
    // added with shared chats (section 46)
    `/chat/threads/${ID16}/share`,
    `/chat/threads/${ID16}/share/rotate`,
    "/chat/threads/bad/share",
    "/chat/threads/bad",
    // added with the registry (section 33.5): the confirm answer, and the Durable Object's internal store, never public
    `/chat/threads/${ID16}/confirm/${ID16}`,
    `/chat/threads/${ID16}/confirm/bad`,
    // added in T7 (section 33.12): a bad thread id on the confirm route is a 404 (its pattern was lost to an import cycle)
    `/chat/threads/bad/confirm/${ID16}`,
    `/chat/pending/${ID16}`,
    // added with the make ops (section 33.8): the daily cap store, the Durable Object's own, never public
    `/chat/budget/${ID16}/renders`,
    "/library/adopt",
    "/emotes",
    // added with the booru tab (section 72)
    "/booru/posts",
    "/booru/posts?tags=a%20b%20c",
    "/booru/viewed",
    "/booru/viewed?date=bad",
    "/booru/autocomplete?q=miku",
    "/booru/settings",
    "/booru/filter",
    "/library",
    "/sync",
    "/library?limit=5",
    "/library?v=3&limit=bad",
    "/library/search",
    "/library/search?q=cats",
    "/library/search/post",
    `/library/search/post?id=${ID16}`,
    // added with "what it's about" (section 34.6): GET (keyed or service) and PATCH (keyed only) /library/about
    "/library/about",
    `/library/about?key=${ID16}`,
    "/library/map",
    // added with hidden posts (section 37): the bulk status, hidden=1 on the library, and the rules
    "/library/status",
    "/library?hidden=1&v=3",
    "/hidden/rules",
    "/hidden/rules/preview",
    `/hidden/rules/${ID16}`,
    "/hidden/rules/bad",
    "/hidden/other",
    // added with search names (section 48): the names, the preview and one post's names
    "/library/names",
    "/library/names/preview",
    "/library/names/post",
    `/library/names/post?key=${ID16}`,
    `/library/names/${ID16}`,
    "/library/names/bad",
    "/library/search/index",
    "/library/videos/dimensions",
    "/library/posters/backfill",
    "/library/visibility/migrate",
    `/library/items/${ID16}`,
    `/library/items/${ID16}/made`,
    `/library/items/${ID16}/file`,
    `/library/items/${ID16}/publish`,
    `/library/items/${ID16}/visibility`,
    `/library/items/${ID16}/studio`,
    `/library/items/${ID16}/studio?queue=maybe`,
    `/library/items/${ID16}/post`,
    `/library/items/${ID16}/audio/level`,
    `/library/items/${ID16}/rmbg`,
    `/library/items/${ID16}/rmbg/${ID20}`,
    `/library/items/${ID16}/other`,
    "/library/items/bad",
    "/library/other",
    // added with audio loudness leveling (v10.1)
    "/audio/settings",
    "/audio/backfill",
    "/rmbg/media/aaaaaaaaaaaaaaaa.aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
    "/webp",
    `/webp/${ID20}`,
    "/webp/bad",
    "/media/AbCdEfGh12.webp",
    "/media/bad",
    "/studio",
    "/studio/upload?name=clip.mp4",
    "/studio/recent",
    "/studio/line",
    "/studio/line/notify",
    `/studio/${SID}`,
    `/studio/${SID}/publish`,
    `/studio/${SID}/notify`,
    `/studio/${SID}/source`,
    `/studio/${SID}/render`,
    `/studio/${SID}/rmbg`,
    `/studio/${SID}/rmbg/${ID20}`,
    `/studio/${SID}/line`,
    `/studio/${SID}/slideshow`,
    `/studio/${SID}/gallery-image`,
    `/studio/${SID}/items/retry`,
    `/studio/${SID}/render/${ID20}`,
    `/studio/${SID}/other`,
    "/studio/bad",
    "/live/start-token",
    "/live/selftest",
    `/live/edits/${ID20}`,
    `/live/edits/${ID20}/push`,
    `/live/runs/${RUN}`,
    `/live/runs/${RUN}/state`,
    `/live/runs/swarm:${ID16}`,
    `/live/runs/swarm:bad`,
    "/live/chat-start-token",
    `/live/chats/${ID16}`,
    `/live/chats/${ID16}/state`,
    "/live/chats/bad",
    "/live/other",
    // Apple TV multi-stream handoff (pending queue fallback)
    "/tv/handoff",
    // Cross-device favourite live streams sync
    "/twitch/favorites",
    // added with the MCP server (section 35): the JSON-RPC endpoint and its upload links (a forged one, a malformed one)
    "/mcp",
    `/mcp/upload/eyJrIjoia2V5LTEiLCJ0IjoiQUFBQUFBQUFBQUFBQUFBQSIsImUiOjF9.${"A".repeat(43)}`,
    "/mcp/upload/bad",
    // signed previews for the MCP app's widgets (MCP-APP-CONTRACT.md section 9)
    `/mcp/media/eyJrIjoia2V5LTEiLCJpIjoiQUFBQUFBQUFBQUFBQUFBQSIsImUiOjF9.${"A".repeat(43)}`,
    `/mcp/media/eyJrIjoia2V5LTEiLCJpIjoiQUFBQUFBQUFBQUFBQUFBQSIsImUiOjF9.${"A".repeat(43)}/poster`,
    "/mcp/media/bad",
    // added with accounts (section 42): device sessions and the owner's keys
    "/auth/exchange",
    // browser extension sign-in (section 65): Safari polls; Chrome trades the code at /auth/exchange
    "/auth/extension/begin",
    "/auth/extension/poll",
    "/auth/extension/other",
    "/auth/me",
    "/auth/sessions",
    "/auth/sessions/0b5f2c3e-6c1a-4f5e-9a57-1d0e6c9f2a99",
    "/auth/sessions/bad",
    "/auth/signout",
    "/auth/signout-others",
    "/auth/keys",
    "/auth/keys/0b5f2c3e-6c1a-4f5e-9a57-1d0e6c9f2a99",
    "/auth/keys/bad",
    "/auth/other",
    // added with agent swarms (section 59): plan and list, one swarm, its pages, the agent's and Harmony's actions
    "/swarms",
    `/swarms/${ID16}`,
    `/swarms/${ID16}/results`,
    `/swarms/${ID16}/results?offset=0&limit=100`,
    `/swarms/${ID16}/board`,
    `/swarms/${ID16}/board?q=cat&sort=score&limit=201`,
    `/swarms/${ID16}/changes`,
    `/swarms/${ID16}/stop`,
    `/swarms/${ID16}/retry`,
    `/swarms/${ID16}/approve`,
    `/swarms/${ID16}/decline`,
    `/swarms/${ID16}/apply`,
    `/swarms/${ID16}/other`,
    "/swarms/bad",
    // added with agents that talk to their owner (section 61): the inbox, messages, one agent, the swarm island's token
    "/swarms/inbox",
    `/swarms/${ID16}/messages`,
    `/swarms/${ID16}/messages?agent=1&after=0`,
    `/swarms/${ID16}/agents/1`,
    `/swarms/${ID16}/agents/0`,
    `/live/swarms/${ID16}`,
    `/live/swarms/${ID16}/push`,
    "/live/swarms/bad",
    // added with Phase 3A (device kernel relay): bridge WebSocket upgrade and status
    "/kernel/bridge",
    "/kernel/status",
    // added with Unkernel R2 rootfs hosting: manifest and resumable binary assets
    "/unkernel/manifest",
    "/unkernel/assets/alpine-cobalt.erofs",
    "/unkernel/assets/bad.txt",
    "/nope",
];

const METHODS = ["GET", "HEAD", "POST", "PUT", "PATCH", "DELETE", "OPTIONS"] as const;

type Caller = { name: string; headers: Record<string, string> };
// Who is asking. "web" is a keyed call from the web app's origin (the CORS header); the OPTIONS-only callers are the
// preflights from the right origin and a wrong one.
const CALLERS: Caller[] = [
    { name: "anon", headers: {} },
    { name: "not_api_key", headers: { authorization: `Bearer ${CLIENT}` } },
    { name: "malformed", headers: { authorization: "Api-Key NOT-A-UUID" } },
    { name: "unknown_key", headers: { authorization: `Api-Key ${UNKNOWN}` } },
    { name: "key", headers: { authorization: `Api-Key ${CLIENT}` } },
    { name: "service", headers: { "x-cobalt-service": INTERNAL } },
    { name: "web", headers: { authorization: `Api-Key ${CLIENT}`, origin: WEB } },
    { name: "web_service", headers: { "x-cobalt-service": INTERNAL, origin: WEB } },
    { name: "other_origin", headers: { authorization: `Api-Key ${CLIENT}`, origin: "https://evil.example" } },
];

// The public hosts answered before the gate: a few rows so a registry change that leaks onto them shows.
const HOST_CASES: { host: string; path: string }[] = [
    { host: SHARE, path: "/AbCdEfGh12" },
    { host: SHARE, path: "/g/1234567890123456789" },
    { host: SHARE, path: "/library" },
    // section 36: a private link's page and file (unknown keys: 404)
    { host: SHARE, path: "/p/AbCdEfGh1234567890ZzYy" },
    { host: SHARE, path: "/p/AbCdEfGh1234567890ZzYy/1.mp4" },
    // section 46: a shared chat's page, JSON and file (unknown keys: 404)
    { host: SHARE, path: "/c/AbCdEfGh1234567890ZzYy" },
    { host: SHARE, path: "/c/AbCdEfGh1234567890ZzYy/chat.json" },
    { host: SHARE, path: "/c/AbCdEfGh1234567890ZzYy/1.mp4" },
    { host: STAGE, path: "/live/abc" },
    { host: STAGE, path: "/store" },
    { host: STAGE, path: "/library" },
];

const model: ChatModel = {
    model: "claude-haiku-5-5",
    async turn() {
        return { content: [{ type: "text", text: "hi" }], stop_reason: "end_turn" };
    },
    async title() {
        return null;
    },
};
const runner: CodeRunner = async () => ({ result: null, logs: [], calls: 0 });

const renderers = {
    idFromName: (n: string) => n,
    get: () => ({ fetch: async () => new Response(null, { status: 202 }) }),
};

let KEY_HASH = "";
const realFetch = globalThis.fetch;
beforeAll(async () => {
    KEY_HASH = await hashKey(CLIENT);
    // nothing in a snapshot run may reach the internet
    globalThis.fetch = vi.fn(async (input: RequestInfo | URL) => {
        throw new Error(`no network in the route snapshot: ${String(input instanceof Request ? input.url : input)}`);
    }) as typeof fetch;
});
afterAll(() => {
    globalThis.fetch = realFetch;
});

function freshWorld() {
    const db = withBatch(createFakeD1());
    db.raw.prepare("INSERT INTO api_keys (id, name, key_hash, prefix, created_at) VALUES (?, ?, ?, ?, ?)").run("key-1", "test", KEY_HASH, "0b5f2c3e", 1);
    const env: WorkerEnv = {
        API_URL: `${API}/`,
        CORS_URL: WEB,
        COBALT_API_KEY: INTERNAL,
        DB: db as unknown as D1Database,
        ORIGINALS: new MemoryOriginals(),
        MEDIA: new MemoryMedia(),
        MEDIA_BASE_URL: MEDIA,
        SHARE_BASE_URL: SHARE,
        STAGE_BASE_URL: STAGE,
        EDIT_RENDERER: renderers as unknown as DurableObjectNamespace,
    };
    const calls: string[] = [];
    const container = {
        async fetch(req: Request): Promise<Response> {
            const u = new URL(req.url);
            const key = req.headers.get("x-cobalt-key-id");
            const auth = req.headers.get("authorization");
            calls.push(
                `${req.method} ${u.pathname}${u.search}${key ? ` key=${key}` : ""}${auth ? ` auth=${auth === `Api-Key ${INTERNAL}` ? "internal" : "client"}` : ""}`,
            );
            await req.body?.cancel().catch(() => {});
            if (u.pathname === "/helper/caps") return Response.json({ gallery: true, make: true, direct: true, still: true });
            return Response.json({ status: "ok" });
        },
    };
    return { env, container, calls };
}

async function row(world: ReturnType<typeof freshWorld>, req: Request): Promise<string> {
    world.calls.length = 0;
    let res: Response;
    try {
        res = await handleRequest(req, world.env, world.container, {
            now: () => NOW,
            sleep: async () => {},
            chatModel: model,
            codeRunner: runner,
            stageEmbed: null,
        });
    } catch (e) {
        return `THREW ${e instanceof Error ? e.message : String(e)}`;
    }
    const ct = (res.headers.get("content-type") ?? "").split(";")[0]!.trim();
    let shape = "";
    if (req.method !== "HEAD" && ct === "application/json") {
        const body = await res.json().catch(() => undefined);
        if (body && typeof body === "object" && !Array.isArray(body)) {
            const code = (body as any)?.error?.code;
            shape = `${code ? ` code=${code}` : ""} keys=${Object.keys(body).sort().join(",")}`;
        } else shape = ` body=${JSON.stringify(body)}`;
    } else {
        await res.body?.cancel().catch(() => {});
    }
    const h = (n: string, label: string) => (res.headers.get(n) ? ` ${label}=${res.headers.get(n)}` : "");
    return [
        `${res.status}`,
        ct ? ` ct=${ct}` : "",
        h("access-control-allow-origin", "acao"),
        h("access-control-allow-methods", "acam"),
        h("cache-control", "cc"),
        shape,
        world.calls.length ? ` -> ${world.calls.join(" | ")}` : "",
    ].join("");
}

const bodyFor = (method: string) => (method === "POST" || method === "PUT" || method === "PATCH" ? "{}" : undefined);

export async function snapshotRows(): Promise<Record<string, string>> {
    const out: Record<string, string> = {};
    for (const path of PATHS) {
        const world = freshWorld();
        for (const method of METHODS) {
            for (const caller of CALLERS) {
                const body = bodyFor(method);
                const req = new Request(`${API}${path}`, {
                    method,
                    headers: { ...caller.headers, ...(body ? { "content-type": "application/json" } : {}) },
                    body,
                });
                out[`${method} ${path} [${caller.name}]`] = await row(world, req);
            }
        }
    }
    for (const c of HOST_CASES) {
        const world = freshWorld();
        for (const method of ["GET", "POST", "OPTIONS"]) {
            const req = new Request(`${c.host.replace(/\/$/, "")}${c.path}`, { method, body: bodyFor(method) });
            out[`${method} ${new URL(c.host).hostname}${c.path}`] = await row(world, req);
        }
    }
    return out;
}

describe("the route snapshot", () => {
    it("answers every pinned path, method and caller exactly as before", { timeout: 120_000 }, async () => {
        const rows = await snapshotRows();
        await expect(JSON.stringify(rows, null, 1) + "\n").toMatchFileSnapshot("fixtures/route-snapshot.json");
    });
});
