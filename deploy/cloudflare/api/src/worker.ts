// The Worker's request handling, separated from index.ts (which imports the
// Containers library and so cannot load under plain node) so the whole flow,
// op registry -> D1 lookup -> handler / Durable Object / container, is testable with fakes.
//
// Every API route is an op (src/registry/, APP-API-CONTRACT.md 33): this file only picks the host, checks the internal
// key, strips the internal headers, hands the request to the registry, and answers what no op takes (gate.ts).
import { shareHost, stageDepsFrom, type ContainerStub, type StageEdge } from "./deps";
import { decide, isStudioPath } from "./gate";
import { SERVICE_HEADER, stripInternalHeaders } from "./headers";
import type { PublishBucket } from "./publish";
import { serviceAuthorized } from "./service-auth";
import { countryOf, type KeyCache } from "./keys";
import { handleOp, opBase, REGISTRY, type Registry } from "./registry/index";
import type { RouteHost } from "./registry/op";
import type { OriginalsBucket } from "./studio";
import { preflight, withStudioCors, type EdgeDeps } from "./studio-edge";

export interface WorkerEnv {
    API_URL: string;
    CORS_URL: string;
    // Secret UUIDv4 used ONLY between this Worker and the container.
    COBALT_API_KEY: string;
    // D1 database `cobalt-keys`, table api_keys (d1/migrations/0001_api_keys.sql)
    DB: D1Database;
    // R2 bucket `cobalt-originals` (private): stored source videos of cobalt
    // studio sessions, read only by this Worker and the Durable Object.
    ORIGINALS: OriginalsBucket;
    // R2 bucket `cobalt-media` (public) and its base URL: studio publish copies
    // an original here from the Worker itself.
    MEDIA: PublishBucket;
    MEDIA_BASE_URL: string;
    // Cloudflare Images (section 39.5): cutouts decode pictures and lift subjects (`segment: "foreground"`) through it.
    // Absent: only colour cutouts of PNGs and the app's own cutouts work, and `features.cutout_auto` is false.
    IMAGES?: unknown;
    // Live Activity push (section 8). Secrets: absent or empty means no pushes and
    // `features.live_activity_push` false. The bundle id and transport have defaults.
    APNS_KEY_P8?: string;
    APNS_KEY_ID?: string;
    APNS_TEAM_ID?: string;
    APNS_BUNDLE_ID?: string;
    APNS_VIA?: string;
    // Edge-cache purge for the public bucket (section 16): the zone id (a plain var) and a Cache Purge
    // token (a secret). Absent or empty: no purge, `cache_cleared: null`.
    MEDIA_ZONE_ID?: string;
    MEDIA_PURGE_TOKEN?: string;
    // Old Discord attachment links (section 19.6): a Discord bot token, a secret. Handed to the container's helper
    // only; absent or empty means Discord links save exactly as before and `features.discord_refresh` is false.
    DISCORD_BOT_TOKEN?: string;
    // Library search (section 21): the private Hugging Face Space's URL (a plain var), the Hugging Face
    // token that may call it and the Space's own EMBED_KEY (secrets). No URL or token: search is off.
    EMBED_URL?: string;
    // The Space's Hub id (owner/name, a plain var): a sleeping Space that refuses a wake-up is restarted.
    EMBED_SPACE?: string;
    EMBED_TOKEN?: string;
    EMBED_KEY?: string;
    // Rich link pages (section 22): https://<share host>/ (a plain var). The Worker answers that host
    // itself, before the gate. Absent or empty: no pages, `share_base_url: null`.
    SHARE_BASE_URL?: string;
    // Unified Cloudflare AI Gateway URL (root or `/anthropic`); preferred over legacy `ROAST_BASE_URL`.
    AI_GATEWAY_BASE_URL?: string;
    // Roast captions (section 25): the Anthropic key and legacy optional AI Gateway URL (secrets), the model.
    ANTHROPIC_API_KEY?: string;
    ROAST_BASE_URL?: string;
    ROAST_MODEL?: string;
    // Swarm runner model override (defaults to Haiku 5.5 independently of CHAT_MODEL).
    SWARM_MODEL?: string;
    // AI video titles (section 53): the OpenRouter key (a secret), the model, and "0" to turn them off.
    OPENROUTER_API_KEY?: string;
    // PostHog (section 58, src/posthog.ts): empty or missing turns every event off
    POSTHOG_PROJECT_TOKEN?: string;
    POSTHOG_HOST?: string;
    AI_TITLE_MODEL?: string;
    AI_TITLES?: string;
    // Chat (section 27): the model (a plain var; the key is ANTHROPIC_API_KEY) and the Worker Loader
    // binding the model's code runs in. The runner itself comes in through EdgeDeps (index.ts).
    CHAT_MODEL?: string;
    LOADER?: unknown;
    // "What it's about" (section 34): the description model (a plain var; the key is ANTHROPIC_API_KEY) and Workers AI,
    // which transcribes the sound with Whisper (about-writer.ts). Without AI the words are written without the sound.
    ABOUT_MODEL?: string;
    // Timed transcripts (section 47.1): the speech model, "assemblyai" (default) or "whisper".
    TRANSCRIBE_MODEL?: string;
    AI?: { run(model: string, inputs: Record<string, unknown>): Promise<unknown> };
    // Safety ratings (section 51). Stage level cap, flag probabilities, how many Clef calls one cron makes
    // (0 = off), "1" to rate the whole library, and how many hours back a new save is still queued.
    SAFETY_STAGE_MAX?: string;
    SAFETY_GORE_AT?: string;
    SAFETY_MINOR_AT?: string;
    SAFETY_DRAWN_AT?: string;
    SAFETY_PER_RUN?: string;
    SAFETY_BACKFILL?: string;
    SAFETY_NEW_HOURS?: string;
    // Stage (section 30): https://<stage host>/ (a plain var; the Worker answers that host itself, before the gate) and
    // the three Twitch secrets. Absent or not https: no stage. Missing secrets: canvas and store only.
    STAGE_BASE_URL?: string;
    // post frames (APP-API-CONTRACT.md section 52.1): the 15-minute cron's lookups of new saves' details
    POST_DETAILS_PER_RUN?: string;
    POST_DETAILS_NEW_HOURS?: string;
    TWITCH_CLIENT_ID?: string;
    TWITCH_CLIENT_SECRET?: string;
    TWITCH_EVENTSUB_SECRET?: string;
    // Editor (section 31): the EditRenderer Durable Object namespace (two instances, "r0" and "r1"). Absent: no editor,
    // every /edits route answers 404 error.edit.off and `features.editor` is false. With it, the flag also needs migration 0021.
    EDIT_RENDERER?: DurableObjectNamespace;
    // Chat saves (section 33.7): how many links one chat thread may save in any 24 hours (a plain var, default 20; "0"
    // turns the chat's saves off).
    CHAT_DAILY_SAVES?: string;
    // The chat AI's daily cap on files it starts making per thread (section 33.8, a plain var; default 10).
    CHAT_DAILY_RENDERS?: string;
    // The chat's workbench box (section 33.11): the Workbench Durable Object namespace (one object, "main") and its daily
    // cap of awake minutes (default 60, "0" turns it off). Absent: the chat AI is never offered cobalt.box.*.
    WORKBENCH?: DurableObjectNamespace;
    WORKBENCH_DAILY_MINUTES?: string;
    // The yt-dlp box (section 49, src/ytdlp.ts): one object, "main". Absent: every save uses cobalt and the chat/MCP are
    // never offered cobalt.ytdlp.*.
    YTDLP?: DurableObjectNamespace;
    // The chat's job hooks (section 33.14): the ChatJobs Durable Object namespace (one object per chat thread). Absent:
    // cobalt.jobs.onDone only looks at the job, it never continues the chat.
    CHAT_JOBS?: DurableObjectNamespace;
    // Sub-agents (section 43): the ChatAgent Durable Object namespace (one object per sub-agent, its replies run in its
    // alarm). Absent: cobalt.agents is not offered.
    CHAT_AGENTS?: DurableObjectNamespace;
    // How many sub-agents one chat may start per UTC day (default 20, "0" turns sub-agents off).
    CHAT_DAILY_AGENTS?: string;
    // Agent swarms (section 59): the Swarm Durable Object namespace (one object per swarm, its tasks run in its alarm).
    // Absent (or no ANTHROPIC_API_KEY): swarm.plan still stores plans, swarm.approve answers 503 error.swarm.off.
    SWARMS?: DurableObjectNamespace;
    // Section 62.5: the SevenTvGate Durable Object namespace (one object, "gate"), the pace of every 7TV API call.
    SEVENTV_GATE?: DurableObjectNamespace;
    // Alarm-driven large-file stream ingest (src/stream-ingest-do.ts): one object per studio session.
    STREAM_INGEST?: DurableObjectNamespace;
    // Phase 3A: the DeviceKernelRelay Durable Object namespace (one object, "main"), bridging attached iPhone/Mac
    // Unkernel Linux VMs for kernel.* MCP tools and device-first box.* routing.
    KERNEL_RELAY?: DurableObjectNamespace;
    // Section 62.1: the hosts an https media ref may name (comma separated); default cdn.7tv.app and the house hosts.
    MEDIA_HOSTS?: string;
    // The most one swarm's dollar cap may be (default 10), and the dollars all swarms may spend per UTC day (default 5).
    SWARM_MAX_USD?: string;
    SWARM_DAILY_USD?: string;
    // How long a swarm agent waits for an answer to its question, in ms (section 61.2; default 10 minutes, for tests).
    SWARM_ASK_WAIT_MS?: string;
    // "1": every request's D1 round trips are counted and one JSON line per request is logged (src/d1-timing.ts).
    // Anything else: DB is the plain binding and nothing is logged.
    D1_TIMING?: string;
}


// The op registry the Worker routes through (section 33); tests pass their own. `keyCache` is the isolate's key cache
// (src/keys.ts): index.ts passes its one; without it every key check is a D1 statement.
export type RegistryEdge = { registry?: Registry; keyCache?: KeyCache };

export { embedFrom, type ContainerStub, type StageEdge } from "./deps";
export { bodyLink, describeBody, extractFirstUrl, logRequest, normalizeUrlField, type BodyInfo } from "./request-log";

// Lowercase only: the API rejects a key file with any other spelling.
const UUID_REGEX = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;

export async function handleRequest(
    incoming: Request,
    env: WorkerEnv,
    container: ContainerStub,
    deps: Partial<EdgeDeps> & StageEdge & RegistryEdge = {},
): Promise<Response> {
    const stream =
        deps.stream ??
        (env.STREAM_INGEST
            ? {
                  status: (sid: string, waitSeconds: number) =>
                      env.STREAM_INGEST!.get(env.STREAM_INGEST!.idFromName(sid)).fetch(
                          new Request(`https://do.internal/status?sid=${encodeURIComponent(sid)}&wait=${waitSeconds}`, {
                              headers: { "x-internal-key": env.COBALT_API_KEY },
                          }),
                      ),
                  cancel: (sid: string, keyId: string) =>
                      env.STREAM_INGEST!.get(env.STREAM_INGEST!.idFromName(sid)).fetch(
                          new Request(`https://do.internal/cancel?sid=${encodeURIComponent(sid)}&keyId=${encodeURIComponent(keyId)}`, {
                              method: "DELETE",
                              headers: { "x-internal-key": env.COBALT_API_KEY },
                          }),
                      ),
              }
            : undefined);
    const edge: EdgeDeps = {
        now: deps.now ?? (() => Date.now()),
        sleep: deps.sleep ?? ((ms) => new Promise((r) => setTimeout(r, ms))),
        fixedLength: deps.fixedLength,
        captioner: deps.captioner,
        chatModel: deps.chatModel,
        codeRunner: deps.codeRunner,
        waitUntil: deps.waitUntil,
        // the Anthropic relay (src/model-fetch.ts): without it, chat and captions call from the local colo
        modelFetch: deps.modelFetch,
        stream,
        streamFetch: deps.streamFetch,
    };
    const registry = deps.registry ?? REGISTRY;
    // The share, stage and other studio.* hosts are ops of their own (src/registry/ops/hosts.ts): their pages need no
    // key, never reach the API's routes, and see the request as it came.
    const host = hostOf(env, edge, deps, new URL(incoming.url).hostname);
    if (host !== "api") {
        const url = new URL(incoming.url);
        const res = await handleOp(registry, opBase(env, container, edge, registry, deps, deps.keyCache), { request: incoming, url, service: false, host });
        return res ?? new Response(null, { status: 404 });
    }
    const res = await handleInner(incoming, env, container, edge, deps);
    // Every /studio* response, rejections included, carries the studio page's
    // origin (STUDIO-CONTRACT.md); the page is the only intended caller.
    return isStudioPath(new URL(incoming.url).pathname) ? withStudioCors(res, env.CORS_URL) : res;
}

// Which of the Worker's hosts a request came to. The stage host counts only while the stage is on; any other studio.*
// host is routed here too and must not reach the API.
function hostOf(env: WorkerEnv, edge: EdgeDeps, se: StageEdge, hostname: string): RouteHost {
    const share = shareHost(env);
    if (share && hostname === share) return "share";
    const stage = stageDepsFrom(env, edge, se);
    if (stage && hostname === new URL(stage.stageBaseUrl).hostname) return "stage";
    if (hostname.startsWith("studio.")) return "studio";
    return "api";
}

async function handleInner(
    incoming: Request,
    env: WorkerEnv,
    container: ContainerStub,
    edge: EdgeDeps,
    stageEdge: StageEdge & RegistryEdge = {},
): Promise<Response> {
    // Misconfiguration must not wake (and crash-loop) the container: the
    // API refuses to load a key file that has a non-UUID key.
    if (!env.COBALT_API_KEY || !UUID_REGEX.test(env.COBALT_API_KEY)) {
        return new Response(JSON.stringify({ status: "error", error: { code: "error.api.generic" } }), {
            status: 503,
            headers: { "content-type": "application/json" },
        });
    }

    // The library service credential is read before the headers are stripped;
    // a wrong or empty value is simply "not the service".
    const isService = await serviceAuthorized(incoming.headers.get(SERVICE_HEADER), env.COBALT_API_KEY);

    // Security: drop headers only this Worker may set, from EVERY request,
    // before anything can forward it (see headers.ts).
    const request = new Request(incoming, { headers: stripInternalHeaders(incoming.headers) });

    const url = new URL(request.url);
    const origin = request.headers.get("Origin");
    const allowOrigin = origin === env.CORS_URL ? origin : undefined;

    // Every route is an op (section 33.12).
    const registry = stageEdge.registry ?? REGISTRY;
    const byOp = await handleOp(registry, opBase(env, container, edge, registry, stageEdge, stageEdge.keyCache), { request, url, service: isService, allowOrigin, country: countryOf(incoming) });
    if (byOp) return byOp;

    // What no op takes: preflights, and a bodyless 404 for everything else.
    const decision = decide(
        {
            method: request.method,
            pathname: url.pathname,
            searchParams: url.searchParams,
            origin,
            authorization: request.headers.get("Authorization"),
            service: isService,
        },
        { corsUrl: env.CORS_URL, now: edge.now() },
    );
    // Studio preflights are answered by the Worker (204), never forwarded.
    if (decision.action === "preflight") return preflight(env.CORS_URL);
    // One named instance for everything: upstream cobalt answers its own preflights.
    if (decision.action === "forward") return container.fetch(request);
    return new Response(null, { status: decision.status });
}
