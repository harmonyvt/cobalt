import { Container, getContainer } from "@cloudflare/containers";
import { capStaleInflight } from "./stale-inflight";
import { backfillPostDetails, postDetailsConfigFrom } from "./post-details";
import { lookupDepsFrom } from "./registry/ops/post-frame";
import { PORT_HEADER, stripInternalHeaders, KEY_ID_HEADER, SERVICE_HEADER } from "./headers";
import { EMOTE_FIT_PATH } from "./seventv";
import { handleRmbgRoute, RmbgService } from "./rmbg";
import { handleWebpRoute, isWebpRoute, WebpService, type WebpDeps } from "./webp";
import { ApnsClient, apnsConfigFrom, fetchTransport, helperTransport } from "./apns";
import { handleInternalLiveRoute, handleLiveRoute, isInternalLiveRoute, isLiveRoute, LiveService } from "./live";
import { EditLiveService, handleEditLiveRoute, isEditLiveRoute } from "./edit-live";
import { SwarmLiveService, handleSwarmLiveRoute, isSwarmLiveRoute } from "./swarm-live";
import { ChatLiveService, handleChatLiveRoute, isChatLiveRoute } from "./chat-live";
import { handleNotifyRoute, isNotifyRoute } from "./notify-off";
import { handleStudioRoute, isStudioRoute, parseSaveEngineMode, StudioService, type YtDlpDeps } from "./studio";
import { YTDLP_START_PATH, YTDLP_STATE_PATH } from "./ytdlp-path";
import { fetchWithStartRetry } from "./start-retry";
import { runSweep, scheduleSweepSoon, type SweepLive, type SweepScheduler } from "./sweep";
import { runTelemetryRetention } from "./telemetry";
import { capture, cronEvent } from "./posthog";
import { purgeFrom } from "./visibility";
import { releaseHeld } from "./hidden";
import { syncMaintenance } from "./sync";
import { shareBaseFrom } from "./deps";
import { drainIndexer, SEARCH_RUN_BUDGET_MS } from "./embed";
import { refreshNames } from "./names";
import { backfillCaptions, captionerFrom } from "./roast";
import { titlerFrom, titleVideos } from "./ai-titles";
import { ABOUT_RUN_BUDGET_MS, describerFrom, transcriberFrom, writeAbouts } from "./about-writer";
import { rateSafety } from "./safety-clef";
import { safetyConfigFrom } from "./safety";
import { SAFETY_FETCH_MS } from "./about-probe";
import { indexTerms } from "./about";
import { indexMoments, MOMENTS_RUN_BUDGET_MS, timeTranscripts, TRANSCRIPT_RUN_BUDGET_MS } from "./transcripts";
import { setRoastInput } from "./share-sets";
import { embedFrom, handleRequest, type WorkerEnv } from "./worker";
import { KeyCache } from "./keys";
import { withD1Timing } from "./d1-timing";
import { loaderRunner } from "./chat-loader";
import { relayFetch } from "./model-fetch";
import { roomPort, stageRetention } from "./stage";
import { editsRecover, kickRenderers, type RendererNamespace } from "./edits";
import { handleChatBudgetRoute, isChatBudgetRoute } from "./registry/budget";
import { handleChatPendingRoute, isChatPendingRoute } from "./registry/pending";
import { handleTVHandoffRoute, isTVHandoffRoute } from "./tv-handoff";
import { handleTwitchFavoritesRoute, isTwitchFavoritesRoute } from "./twitch-favorites";
export { ModelRelay } from "./model-relay";
export { EditRenderer } from "./edit-renderer";
// The yt-dlp box (APP-API-CONTRACT.md section 49): the studio save's second downloader.
export { YtDlpBox } from "./ytdlp";
export { StageRoom } from "./stage-room";
// The chat's workbench box (APP-API-CONTRACT.md section 33.11) and the Containers library's outbound proxy, which carries
// every request the box makes to its outbound rule (the library finds it in ctx.exports).
export { Workbench } from "./workbench";
// The chat's job hooks (APP-API-CONTRACT.md section 33.14): one object per chat thread.
export { ChatJobs } from "./chat-jobs-do";
export { ChatAgent } from "./chat-agents-do";
// Agent swarms (APP-API-CONTRACT.md section 59): one object per swarm runs its tasks in its alarm.
export { Swarm } from "./swarm-do";
export { SevenTvGate } from "./seventv-gate-do";
export { StreamIngest } from "./stream-ingest-do";
// On-device Unkernel Linux VM WebSocket relay (Phase 3A): one object, "main".
export { DeviceKernelRelay } from "./kernel-relay";
export { ContainerProxy } from "@cloudflare/containers";

export interface Env extends WorkerEnv {
    COBALT: DurableObjectNamespace<CobaltContainer>;
    // R2 bucket `cobalt-media` (animated WebP files) and the public base URL it
    // is served from (custom domain on the bucket), with a trailing slash.
    MEDIA: R2Bucket;
    MEDIA_BASE_URL: string;
    // The private bucket `cobalt-originals`; the structural type the studio
    // code needs (OriginalsBucket) is checked against the real R2Bucket here.
    ORIGINALS: R2Bucket;
    // Worker version metadata. Its id changes on every deploy and is part of
    // the container env below, so the env fingerprint changes and the running
    // container is restarted onto the new image/helper code on the next request.
    VERSION?: { id: string; tag?: string; timestamp?: string };
    // The Anthropic relay (src/model-relay.ts): chat and captions call the model through it.
    MODEL_RELAY?: DurableObjectNamespace;
    // The stage's canvas room (src/stage-room.ts, APP-API-CONTRACT.md section 30): one instance, "main".
    STAGE_ROOM?: DurableObjectNamespace;
    // The editor's render containers (src/edit-renderer.ts, APP-API-CONTRACT.md section 31): two instances, "r0" and "r1".
    // Declared on WorkerEnv (src/worker.ts), which this interface extends: the Worker needs it for the routes and the flag.
    // "fallback" (default): cobalt first, yt-dlp when cobalt cannot; "first": yt-dlp first (section 49.2).
    SAVE_ENGINE?: string;
}

// The studio's view of the yt-dlp box (section 49): its one object, "main". A failed start rejects (the save counts a miss).
function ytdlpDeps(ns: DurableObjectNamespace): YtDlpDeps {
    const box = () => ns.get(ns.idFromName("main"));
    return {
        helper: (path, init) =>
            box().fetch(
                new Request(`http://ytdlp${path}`, {
                    ...init,
                    ...(init?.body instanceof ReadableStream ? { duplex: "half" } : {}),
                } as RequestInit),
            ),
        ensureRunning: async () => {
            const res = await box().fetch(`http://ytdlp${YTDLP_START_PATH}`, { method: "POST" });
            await res.body?.cancel().catch(() => {});
            if (!res.ok) throw new Error(`ytdlp start answered ${res.status}`);
        },
        isRunning: async () => {
            const res = await box().fetch(`http://ytdlp${YTDLP_STATE_PATH}`);
            if (!res.ok) throw new Error(`ytdlp state answered ${res.status}`);
            return ((await res.json()) as { running?: unknown }).running === true;
        },
    };
}

// Container sleep backstop (src/stale-inflight.ts): an in-flight count with no real activity for 10 minutes no longer
// keeps any of our containers (cobalt, editor, workbench, yt-dlp: one shared library class) awake.
capStaleInflight(Container);

// cobalt's API port and the webp helper's port (helper/supervisor.js).
const COBALT_PORT = 9000;
const HELPER_PORT = 9100;

export class CobaltContainer extends Container<Env> {
    defaultPort = COBALT_PORT;
    // 45 s idle (was 2 min): memory is billed on the provisioned 1 GiB for every
    // second awake, and it was the only charge on the bill (2026-10-02). Running
    // jobs keep it awake through their own polls / renewActivityTimeout.
    sleepAfter = "45s";

    private webp: WebpService;
    private helperCall!: WebpDeps["helper"];
    private studio: StudioService;
    private live: LiveService;
    private rmbg!: RmbgService;
    private editLive: EditLiveService;
    private swarmLive: SwarmLiveService;
    private chatLive: ChatLiveService;

    constructor(ctx: DurableObjectState<{}>, env: Env) {
        super(ctx, env);
        // Worker secrets are not visible inside the container, so they are
        // handed over through envVars, which the library passes on start.
        this.envVars = {
            API_URL: env.API_URL,
            API_PORT: "9000",
            // A container rollout does not restart a running instance, and the
            // env fingerprint only covered env, so after the whole-video deploy
            // (2026-09-30) the old helper kept answering and rejected jobs
            // without `length`. The deploy id forces one restart per deploy.
            COBALT_DEPLOY_VERSION: env.VERSION?.id ?? "unknown",
            API_KEY_URL: "file:///tmp/keys.json",
            API_AUTH_REQUIRED: "1",
            CORS_WILDCARD: "0",
            CORS_URL: env.CORS_URL,
            // written to /tmp/keys.json by the image's CMD
            COBALT_KEYS_JSON: JSON.stringify({
                [env.COBALT_API_KEY]: { limit: 60 },
            }),
            // The webp helper (port 9100) only answers requests that carry this.
            COBALT_INTERNAL_KEY: env.COBALT_API_KEY,
            // Longest clip turned into a WebP (error.webp.too_long beyond it).
            // 30 s per the owner (2026-10-19; it was 10 s). The clean img2webp
            // encoder took 51 s for a 9.6 s clip on the basic instance, so a
            // 30 s clip is about 160 s: the encode budget doubles from 240 s to
            // 480 s for headroom (= MAX_RENDER_SECONDS in studio.ts).
            WEBP_MAX_SECONDS: "30",
            WEBP_FFMPEG_TIMEOUT_MS: "480000",
            // Old Discord attachment links (APP-API-CONTRACT.md 19.6): the helper asks Discord to sign them again.
            // Only set when the secret is there, so the container's env stays exactly as before without it.
            ...(env.DISCORD_BOT_TOKEN?.trim() ? { DISCORD_BOT_TOKEN: env.DISCORD_BOT_TOKEN.trim() } : {}),
        };

        const webpDeps: WebpDeps = {
            storage: this.ctx.storage,
            bucket: this.env.MEDIA,
            mediaBaseUrl: env.MEDIA_BASE_URL,
            db: env.DB,
            now: () => Date.now(),
            sleep: (ms) => new Promise((r) => setTimeout(r, ms)),
            ensureRunning: () =>
                this.startAndWaitForPorts([COBALT_PORT, HELPER_PORT]),
            // containerFetch renews the sleepAfter timer on every call, so each
            // poll of a running job counts as activity.
            scheduleSweep: () => this.scheduleSweepSoon(),
            helper: (path, init) => {
                const headers = new Headers(init?.headers);
                headers.set("x-internal-key", this.env.COBALT_API_KEY);
                // Job calls are async and return at once. The calls that move
                // a video (up to 200 MB) get a long budget: the result
                // download (/file) and the studio upload into the helper.
                const bulk =
                    path.startsWith("/jobs/upload") ||
                    path.startsWith("/probe") ||
                    path.startsWith("/poster") ||
                    path.startsWith("/about") ||
                    path.startsWith("/safety") ||
                    path.startsWith("/audio/") ||
                    path.startsWith("/emote-fit") ||
                    (path.startsWith("/fetch/") && path.endsWith("/file"));
                // A clip's own signal sits past the worker's SAFETY_CALL_MS. Stills and /about stay on 300 s.
                const safetyClip = path.startsWith("/safety") && path.includes("kind=clip");
                const timeout = safetyClip ? SAFETY_FETCH_MS : bulk ? 300_000 : path.endsWith("/file") ? 60_000 : 15_000;
                return this.containerFetch(
                    new Request(`http://helper${path}`, {
                        ...init,
                        headers,
                        // a streamed body needs half-duplex in some runtimes
                        ...(init?.body instanceof ReadableStream ? { duplex: "half" } : {}),
                        signal: AbortSignal.timeout(timeout),
                    } as RequestInit),
                    HELPER_PORT,
                );
            },
        };
        this.webp = new WebpService(webpDeps);
        this.helperCall = webpDeps.helper;

        // Live Activity push (APP-API-CONTRACT.md section 8). The APNs secrets are read
        // here and by the Worker (the capability flag); none of them goes into
        // envVars above, so the container never sees them and the env fingerprint
        // does not change. Without all three the service stores nothing and sends
        // nothing (capability false). The DO signs and builds every request; with
        // APNS_VIA=helper the helper only relays the bytes (POST /apns).
        const apnsConfig = apnsConfigFrom(env);
        // one client (one provider token) for the run activities and the editor's render activities
        const apns = apnsConfig
                ? new ApnsClient({
                      ...apnsConfig,
                      now: webpDeps.now,
                      // the provider token survives DO evictions (Apple: one per 20 minutes)
                      storage: this.ctx.storage,
                      transport:
                          apnsConfig.via === "helper"
                              ? helperTransport({
                                    helper: webpDeps.helper,
                                    isRunning: () => this.ctx.container?.running ?? false,
                                    ensureRunning: webpDeps.ensureRunning,
                                })
                              : fetchTransport((url, init) => fetch(url, init)),
                  })
                : null;
        this.live = new LiveService({
            storage: this.ctx.storage,
            db: env.DB,
            now: webpDeps.now,
            // a failed `end` push is retried by the sweep: arm it
            scheduleSweep: () => this.scheduleSweepSoon(),
            apns,
        });
        this.rmbg = new RmbgService({
            storage: this.ctx.storage,
            db: env.DB,
            originals: env.ORIGINALS,
            ai: env.AI,
            now: () => Date.now(),
            sleep: (ms) => new Promise((r) => setTimeout(r, ms)),
            fetch,
            waitUntil: (p) => this.ctx.waitUntil(p),
            live: this.live,
        });
        // editor renders (section 32): the app's token, pushes from the EditRenderer's ticks
        this.editLive = new EditLiveService({ storage: this.ctx.storage, db: env.DB, now: webpDeps.now, apns });
        // swarms (section 61.5): the approve island on the owner's newest device, pushed from the swarm ops and runner
        this.swarmLive = new SwarmLiveService({ storage: this.ctx.storage, db: env.DB, now: webpDeps.now, apns, scheduleSweep: () => this.scheduleSweepSoon() });
        // chat replies shown on the owner's other devices (section 27.9): the start tokens, pushes from the chat route
        this.chatLive = new ChatLiveService({ storage: this.ctx.storage, now: webpDeps.now, apns, scheduleSweep: () => this.scheduleSweepSoon() });

        // cobalt studio: saves a link into the private R2 bucket (advanced by
        // the studio page's polls, which reach this DO through the Worker) and
        // renders WebPs from the stored copy. The video moves helper -> R2 and
        // R2 -> helper as streams; only metadata is held here.
        this.studio = new StudioService({
            db: env.DB,
            storage: this.ctx.storage,
            originals: env.ORIGINALS,
            webp: this.webp,
            webBaseUrl: env.CORS_URL,
            now: webpDeps.now,
            sleep: webpDeps.sleep,
            ensureRunning: webpDeps.ensureRunning,
            helper: webpDeps.helper,
            scheduleSweep: webpDeps.scheduleSweep,
            isRunning: () => this.ctx.container?.running ?? false,
            // R2 needs a known length for a stream body.
            fixedLength: (stream, length, onChunk) => {
                const fls = new FixedLengthStream(length);
                // Copy chunk by chunk. `stream.pipeTo(fls.writable)` threw
                // "Inter-TransformStream ReadableStream.pipeTo() is not
                // implemented" on the containerFetch body, the error was
                // swallowed, and the R2 put waited forever until the DO was
                // killed (Workers Logs, 2026-10-01). Errors abort the writable,
                // which fails the R2 put instead of hanging it.
                void (async () => {
                    const reader = stream.getReader();
                    const writer = fls.writable.getWriter();
                    try {
                        for (;;) {
                            const { done, value } = await reader.read();
                            if (done) break;
                            await writer.write(value);
                            onChunk?.(value.byteLength);
                        }
                        await writer.close();
                    } catch (e) {
                        console.error("[studio] copy to R2 failed", String(e));
                        await writer.abort(e).catch(() => {});
                        await reader.cancel(e).catch(() => {});
                    }
                })();
                return fls.readable;
            },
            renew: () => this.renewActivityTimeout(),
            // The sweep stops waiting after 30 s. This holds the about/safety job until it records the clip or the error.
            keep: (p) => this.ctx.waitUntil(p),
            live: this.live,
            // server-made posters and `public: true` hosting (APP-API-CONTRACT.md section 13)
            media: env.MEDIA,
            mediaBaseUrl: env.MEDIA_BASE_URL,
            // a gallery link's moving previews read a public-only video back (section 29)
            mediaRead: env.MEDIA,
            // edge-cache purge for `public: true` hosting (section 16)
            purge: purgeFrom(env),
            // the second downloader (section 49)
            ytdlp: env.YTDLP ? ytdlpDeps(env.YTDLP) : undefined,
            saveEngine: parseSaveEngineMode(env.SAVE_ENGINE),
        });
    }

    // ---- the job sweep (APP-API-CONTRACT.md section 6) ------------------------------
    // A render's result is collected into R2 only when somebody polls, and the
    // container sleeps 45 s after its last activity, so a client that went away
    // mid-render lost its WebP. Instead the Containers library's own scheduler
    // (schedule(), which runs inside the library's alarm loop; overriding
    // alarm() would fight it) calls sweepJobs() every few seconds for as long as
    // something is pending. Each pass makes helper calls, which renew the
    // container's activity timer, so it stays awake exactly while a job or a
    // save is pending (bounded by the budgets in StudioService.sweep()), and the
    // 45 s sleep applies as usual when nothing is.
    //
    // The pass itself and its de-duplication (storage key `sweep:at`) live in
    // sweep.ts, testable under plain node; these only wire them to the library.
    private sweepScheduler(): SweepScheduler {
        return {
            storage: this.ctx.storage,
            now: () => Date.now(),
            schedule: (seconds) => this.schedule(seconds, "sweepJobs"),
        };
    }

    async scheduleSweepSoon(): Promise<void> {
        await scheduleSweepSoon(this.sweepScheduler());
    }

    // What the sweep asks of the Live Activity services: the run store's housekeeping and end retries, plus the chat
    // replies' watchdog (a reply whose Worker went silent is ended as interrupted).
    private sweepLive(): SweepLive {
        const live = this.live;
        const chat = this.chatLive;
        const swarm = this.swarmLive;
        return {
            hasActiveRuns: () => live.hasActiveRuns(),
            cleanup: (now) => live.cleanup(now),
            // the swarm islands' expiries and keep-alives ride on the quiet pass (at most a minute apart)
            watchQuiet: async (now) => {
                const runs = await live.watchQuiet(now);
                const swarms = await swarm.watch(now).catch((e) => (console.error("[cobalt-do] swarm live watch failed", String(e)), { nextInMs: null }));
                const times = [runs.nextInMs, swarms.nextInMs].filter((ms): ms is number => ms !== null);
                return { nextInMs: times.length > 0 ? Math.min(...times) : null };
            },
            retryEnds: async (now) => {
                // Both run in the same sweep pass.
                const runs = await live.retryEnds(now);
                const chats = await chat.watch(now);
                // The sweep comes back for whichever needs it first (null: neither needs it).
                const times = [runs.nextInMs, chats.nextInMs].filter((ms): ms is number => ms !== null);
                return { nextInMs: times.length > 0 ? Math.min(...times) : null };
            },
        };
    }

        // The schedule's callback (public: the library looks the method up by name).
    async sweepJobs(): Promise<void> {
        await runSweep(this.sweepScheduler(), () => this.studio.sweep(), undefined, this.sweepLive());
    }

    // A container rollout restarts the running instance with the env it was
    // last started with, so a rotated internal key never reaches it and every
    // request fails with auth.key.not_found. Remember which env the container
    // was started with and restart it when that no longer matches.
    private async envFingerprint(): Promise<string> {
        const digest = await crypto.subtle.digest(
            "SHA-256",
            new TextEncoder().encode(JSON.stringify(this.envVars)),
        );
        return [...new Uint8Array(digest)]
            .map((b) => b.toString(16).padStart(2, "0"))
            .join("");
    }

    override async onStart(): Promise<void> {
        await this.ctx.storage.put("envFingerprint", await this.envFingerprint());
    }

    override async fetch(request: Request): Promise<Response> {
        // Never let an exception escape as Cloudflare's opaque "Error 1101:
        // Worker threw exception" (seen on a /webp poll right after a deploy,
        // 2026-09-30): answer cobalt-style JSON carrying the message instead.
        try {
            return await this.handle(request);
        } catch (e) {
            const detail = e instanceof Error ? `${e.name}: ${e.message}` : String(e);
            console.error("[cobalt-do] unhandled", detail);
            return new Response(
                JSON.stringify({ status: "error", error: { code: "error.api.generic", detail } }),
                { status: 500, headers: { "content-type": "application/json" } },
            );
        }
    }

    private async handle(request: Request): Promise<Response> {
        // Chat confirm cards (APP-API-CONTRACT.md section 33.5): DO storage only, never the container.
        if (isChatPendingRoute(new URL(request.url).pathname)) {
            return handleChatPendingRoute(this.ctx.storage, request, Date.now());
        }
        // Pending Apple TV multi-stream handoff (10-minute TTL): DO storage only, never the container.
        if (isTVHandoffRoute(new URL(request.url).pathname)) {
            return handleTVHandoffRoute(this.ctx.storage, request, Date.now());
        }
        // Cross-device favourite live streams sync: DO storage only, never the container.
        if (isTwitchFavoritesRoute(new URL(request.url).pathname)) {
            return handleTwitchFavoritesRoute(this.ctx.storage, request, Date.now());
        }
        // The chat AI's daily caps (section 33.8): DO storage only.
        if (isChatBudgetRoute(new URL(request.url).pathname)) {
            return handleChatBudgetRoute(this.ctx.storage, request, Date.now());
        }
        // Live Activity routes (token and run store, APNs) never touch the
        // container: answered first, before the env-fingerprint restart below, and
        // never through super.fetch. The key id header is the Worker's word.
        if (isEditLiveRoute(new URL(request.url).pathname)) {
            return handleEditLiveRoute(this.editLive, request, this.env.COBALT_API_KEY);
        }
        if (isSwarmLiveRoute(new URL(request.url).pathname)) {
            return handleSwarmLiveRoute(this.swarmLive, request, this.env.COBALT_API_KEY);
        }
        if (isChatLiveRoute(new URL(request.url).pathname)) {
            return handleChatLiveRoute(this.chatLive, request, this.env.COBALT_API_KEY);
        }
        if (isInternalLiveRoute(new URL(request.url).pathname)) {
            return handleInternalLiveRoute(this.live, request, this.env.COBALT_API_KEY);
        }
        if (isLiveRoute(new URL(request.url).pathname)) {
            return handleLiveRoute(this.live, request);
        }
        // Background removal (section 67): DO storage and the AI binding, never the container.
        if (new URL(request.url).pathname === "/rmbg" || new URL(request.url).pathname.startsWith("/rmbg/")) {
            return handleRmbgRoute(this.rmbg, request);
        }

        // The retired Hark opt-in (PUT|DELETE /studio/<sid>/notify) answers "bridge off" from D1 alone, like
        // the live routes: never wakes or restarts the container.
        if (isNotifyRoute(new URL(request.url).pathname)) {
            return handleNotifyRoute(this.env.DB, request);
        }

        if (this.ctx.container?.running) {
            const started = await this.ctx.storage.get<string>("envFingerprint");
            if (started !== (await this.envFingerprint())) {
                try {
                    await this.destroy();
                } catch (e) {
                    console.error("[cobalt-do] destroy for env change failed", String(e));
                }
                for (let i = 0; i < 50 && this.ctx.container?.running; i++) {
                    await new Promise((r) => setTimeout(r, 200));
                }
            }
        }

        const { pathname } = new URL(request.url);
        // 7TV emote fit (APP-API-CONTRACT.md 57.10): the Worker's upload op hands the picture to the helper. Internal
        // only: the caller proves itself with COBALT_API_KEY, which no client holds.
        if (pathname === EMOTE_FIT_PATH) {
            if (request.method !== "POST" || request.headers.get("x-internal-key") !== this.env.COBALT_API_KEY) {
                return new Response(JSON.stringify({ status: "error", error: { code: "error.api.not_found" } }), { status: 404, headers: { "content-type": "application/json" } });
            }
            await this.startAndWaitForPorts([COBALT_PORT, HELPER_PORT]);
            const headers: Record<string, string> = { "content-type": "application/octet-stream" };
            const len = request.headers.get("content-length");
            if (len) headers["content-length"] = len;
            return this.helperCall(`/emote-fit${new URL(request.url).search}`, { method: "POST", headers, body: request.body });
        }
        if (isStudioRoute(pathname)) {
            // POST /studio carries the key id the Worker set after its D1
            // lookup; the render routes are capability URLs (no key).
            return handleStudioRoute(this.studio, request);
        }
        if (isWebpRoute(pathname)) {
            // The key id header is the Worker's word (set after its D1 lookup).
            return handleWebpRoute(this.webp, request);
        }

        // Defence in depth: the Worker already strips these, and the library's
        // Container.fetch would honour a client-chosen port (see headers.ts).
        if (
            request.headers.has(PORT_HEADER) ||
            request.headers.has(KEY_ID_HEADER) ||
            request.headers.has(SERVICE_HEADER)
        ) {
            request = new Request(request, {
                headers: stripInternalHeaders(request.headers),
            });
        }
        // A start that fails right after a deploy is tried again instead of answering 500/503 (src/start-retry.ts).
        return fetchWithStartRetry(request, (r) => super.fetch(r));
    }
}

// The search indexer's trigger (cloudflare.config.ts); any other cron is the daily one.
const SEARCH_CRON = "*/15 * * * *";
// The roast backfill's share of each 15-minute run (the search indexer gets the rest).
const ROAST_RUN_BUDGET_MS = 90_000;
// The cron's wake-up GET to the search Space (a boot takes about 20 s).
const SPACE_WAKE_MS = 60_000;
// The word list's vectors after the indexer (APP-API-CONTRACT.md section 34.5), inside the indexer's share of the run.
const TERMS_RUN_BUDGET_MS = 45_000;

// The isolate's key cache (src/keys.ts): a client key checked in the last minute is answered from here, not from D1.
// Module scope, so it lives as long as the isolate and is shared by every request it serves; the Durable Objects
// (other isolates) have none.
const KEY_CACHE = new KeyCache();

export default {
    async fetch(request: Request, env: Env, ctx: ExecutionContext): Promise<Response> {
        // With D1_TIMING "1" the handler sees DB wrapped in a counter and one JSON line per request is logged
        // (src/d1-timing.ts); otherwise `e` is `env` itself.
        return withD1Timing(request, env, (e) =>
            handleRequest(request, e, getContainer(env.COBALT, "main"), {
                // chat (APP-API-CONTRACT.md section 27): the model's code runs in a Dynamic Worker; a reply keeps
                // going after the app goes away
                codeRunner: env.LOADER ? loaderRunner(env.LOADER as WorkerLoader) : undefined,
                waitUntil: (p) => ctx.waitUntil(p),
                modelFetch: env.MODEL_RELAY ? relayFetch(env.MODEL_RELAY as any) : undefined,
                // stage (section 30): the canvas WebSockets and the events pushed to them
                stageRoom: env.STAGE_ROOM ? roomPort(env.STAGE_ROOM as any) : undefined,
                keyCache: KEY_CACHE,
            }),
        );
    },
    // Daily cron (cloudflare.config.ts triggers): telemetry retention, 30 days (D1 and R2
    // only, the container and the Durable Object are not touched), and the poster backfill:
    // a kick that queues up to 100 saved videos still without a server-made poster (the
    // Durable Object only writes records and arms its sweep; the container wakes only if
    // there is something to do, and a row that failed is not tried again for a day).
    async scheduled(controller: ScheduledController, env: Env, ctx: ExecutionContext): Promise<void> {
        // section 58: one PostHog `cron_run` per trigger, whatever happens inside it
        const started = Date.now();
        const laps: Record<string, number> = {};
        let ok = true;
        try {
            await runScheduled(controller, env, ctx, laps);
        } catch (e) {
            ok = false;
            throw e;
        } finally {
            await capture(env, (p) => ctx.waitUntil(p), [cronEvent(controller.cron === SEARCH_CRON ? "every-15-min" : "daily", Date.now(), Date.now() - started, ok, { cron: controller.cron, ...laps })]);
        }
    },
} satisfies ExportedHandler<Env>;

async function runScheduled(
    controller: ScheduledController,
    env: Env,
    ctx: ExecutionContext,
    laps: Record<string, number> = {},
): Promise<void> {
    // section 58: how long each step of the run took (`<step>_ms` on the `cron_run` event), so a slow run names its step
    let lapStart = Date.now();
    const lap = (name: string) => {
        const now = Date.now();
        laps[`${name}_ms`] = now - lapStart;
        lapStart = now;
    };
    {
        // Every 15 minutes (the second trigger): the library search indexer drains its queue for up to
        // SEARCH_RUN_BUDGET_MS (APP-API-CONTRACT.md sections 21 and 23). D1 and the Hugging Face Space
        // only; the container is not touched. Awaited, not waitUntil: the run is the handler's work.
        if (controller.cron === SEARCH_CRON) {
            // Change log upkeep (migration 0038): fill any post key the migration's batches did not reach, and drop
            // delete markers past their month. A caught-up library is two cheap statements. Before 0038 it just logs.
            try {
                await syncMaintenance(env.DB, Date.now());
            } catch (e) {
                console.error("[sync] maintenance failed", e instanceof Error ? e.message.slice(0, 200) : "error");
            }
            lap("sync");
            // Editor (section 31.9): re-queue renders whose renderer went away, and kick both instances when anything is
            // queued. D1 only unless there is work; an owner without migration 0021 just logs.
            if (env.EDIT_RENDERER) {
                try {
                    const r = await editsRecover({
                        db: env.DB,
                        now: () => Date.now(),
                        kick: kickRenderers(env.EDIT_RENDERER as unknown as RendererNamespace),
                    });
                    if (r.requeued || r.lost || r.cancelled || r.queued) console.log("[edits] recover", JSON.stringify(r));
                } catch (e) {
                    console.error("[edits] recover failed", e instanceof Error ? e.name : "error");
                }
                lap("edits");
            }
            // Roast captions (section 25): new public files and gallery links, and the backfill. Anthropic
            // and D1 only; up to ROAST_RUN_BUDGET_MS, then the search indexer below.
            const captioner = captionerFrom(env, env.MODEL_RELAY ? relayFetch(env.MODEL_RELAY as any) : undefined);
            if (captioner) {
                try {
                    const r = await backfillCaptions({
                        db: env.DB,
                        captioner,
                        mediaBaseUrl: env.MEDIA_BASE_URL,
                        now: () => Date.now(),
                        budgetMs: ROAST_RUN_BUDGET_MS,
                        setInput: (id) => setRoastInput({ db: env.DB, mediaBaseUrl: env.MEDIA_BASE_URL }, id),
                    });
                    if (r.written || r.failed) console.log("[roast] captions", JSON.stringify(r));
                } catch (e) {
                    console.error("[roast] backfill failed", e instanceof Error ? e.name : "error");
                }
                lap("captions");
            }
            // AI video titles (section 53): new public videos and the backlog. OpenRouter and D1 only; up to
            // AI_TITLE_RUN_BUDGET_MS. Before migration 0037 it just logs.
            const titler = titlerFrom(env);
            if (titler) {
                try {
                    const r = await titleVideos({ db: env.DB, titler, mediaBaseUrl: env.MEDIA_BASE_URL, now: () => Date.now() });
                    if (r.written || r.kept || r.failed) console.log("[titles] run", JSON.stringify(r));
                } catch (e) {
                    console.error("[titles] run failed", e instanceof Error ? e.message.slice(0, 200) : "error");
                }
                lap("titles");
            }
            const client = embedFrom(env);
            // "What it's about" (section 34): with search on and the Anthropic key. The kick brings the rows up to date and
            // queues the probes in the Durable Object (records only: the container wakes only for the sweep's jobs); the
            // writer then describes what the probes made, for up to ABOUT_RUN_BUDGET_MS. Before migration 0022 both just log.
            const describer = client ? describerFrom(env, env.MODEL_RELAY ? relayFetch(env.MODEL_RELAY as any) : undefined) : null;
            if (describer) {
                try {
                    const res = await getContainer(env.COBALT, "main").fetch(
                        new Request("https://do.internal/about/kick?limit=25", { method: "POST", headers: { [KEY_ID_HEADER]: "cron:about" } }),
                    );
                    const body = await res.text().catch(() => "");
                    if (!res.ok || !body.includes('"queued":0')) console.log("[about] kick", res.status, body.slice(0, 200));
                } catch (e) {
                    console.error("[about] kick failed", e instanceof Error ? e.name : "error");
                }
                lap("about_kick");
                // Timed transcripts (section 47): the probes' sound heard with the time of every word (and every post heard
                // before this section heard again), before the writer, which then reuses the words.
                const transcriber = transcriberFrom(env.AI, env.TRANSCRIBE_MODEL);
                if (transcriber) {
                    try {
                        const r = await timeTranscripts({ db: env.DB, originals: env.ORIGINALS, transcriber, now: () => Date.now(), budgetMs: TRANSCRIPT_RUN_BUDGET_MS });
                        if (r.heard || r.failed || r.removed) console.log("[transcript] heard", JSON.stringify(r));
                    } catch (e) {
                        console.error("[transcript] pass failed", e instanceof Error ? e.message.slice(0, 200) : "error");
                    }
                    lap("transcripts");
                }
                try {
                    const r = await writeAbouts({
                        db: env.DB,
                        originals: env.ORIGINALS,
                        media: env.MEDIA,
                        mediaBaseUrl: env.MEDIA_BASE_URL,
                        describer,
                        transcriber,
                        now: () => Date.now(),
                        budgetMs: ABOUT_RUN_BUDGET_MS,
                    });
                    if (r.written || r.failed) console.log("[about] words", JSON.stringify(r));
                } catch (e) {
                    console.error("[about] words failed", e instanceof Error ? e.name : "error");
                }
                lap("about");
            }
            // Safety clips and Clef ratings (section 51). The kick only writes records; the sweep cuts the clip.
            // New files and the pilot list, unless SAFETY_BACKFILL=1. Clef runs here, on the Workers AI binding.
            const safetyCfg = safetyConfigFrom(env);
            try {
                const q = new URLSearchParams({ limit: "25", hours: String(safetyCfg.newHours) });
                if (safetyCfg.backfill) q.set("backfill", "1");
                const res = await getContainer(env.COBALT, "main").fetch(
                    new Request(`https://do.internal/safety/kick?${q}`, { method: "POST", headers: { [KEY_ID_HEADER]: "cron:safety" } }),
                );
                const body = await res.text().catch(() => "");
                if (!res.ok || !body.includes('"queued":0')) console.log("[safety] kick", res.status, body.slice(0, 200));
            } catch (e) {
                console.error("[safety] kick failed", e instanceof Error ? e.name : "error");
            }
            lap("safety_kick");
            // EBU R128 loudness measurement & auto-leveling (v10.1): queues recent unmeasured videos and pending auto-level renders.
            try {
                const res = await getContainer(env.COBALT, "main").fetch(
                    new Request("https://do.internal/audio/kick?limit=25", { method: "POST", headers: { [KEY_ID_HEADER]: "cron:audio" } }),
                );
                const body = await res.text().catch(() => "");
                if (!res.ok || (!body.includes('"queued_measure":0') || !body.includes('"queued_level":0'))) {
                    console.log("[audio] kick", res.status, body.slice(0, 200));
                }
            } catch (e) {
                console.error("[audio] kick failed", e instanceof Error ? e.name : "error");
            }
            lap("audio_kick");
            if (env.AI) {
                try {
                    const r = await rateSafety({ db: env.DB, originals: env.ORIGINALS, ai: env.AI, now: () => Date.now(), cfg: safetyCfg });
                    if (r.rated || r.failed || r.pilot) console.log("[safety] rated", JSON.stringify(r));
                } catch (e) {
                    console.error("[safety] rate failed", e instanceof Error ? e.name : "error");
                }
                lap("safety");
            }
            // Hidden posts (section 37.3): saves held for an about rule are hidden or published once their words are
            // written (at once while "what it's about" is off; at the latest an hour after they were held). D1 and R2.
            try {
                const r = await releaseHeld(
                    {
                        db: env.DB,
                        vis: { db: env.DB, originals: env.ORIGINALS, media: env.MEDIA, mediaBaseUrl: env.MEDIA_BASE_URL, now: () => Date.now(), purge: purgeFrom(env) },
                        shareBaseUrl: shareBaseFrom(env),
                        now: () => Date.now(),
                        keyId: "cron:hidden",
                    },
                    { aboutOn: !!describer },
                );
                if (r.hidden || r.published) console.log("[hidden] held", JSON.stringify(r));
            } catch (e) {
                console.error("[hidden] held failed", e instanceof Error ? e.name : "error");
            }
            lap("hidden");
            // Post frames (section 52.1): the details of new saves, looked up while the post is still there. D1, the
            // yt-dlp box (only when there is a new save) and the sites' public lookups.
            try {
                const r = await backfillPostDetails(lookupDepsFrom(env, env.DB, () => Date.now()), postDetailsConfigFrom(env));
                if (r.looked) console.log("[post] details", JSON.stringify(r));
            } catch (e) {
                console.error("[post] details failed", e instanceof Error ? e.name : "error");
            }
            lap("post_details");
            if (!client) return;
            // Keep the Space awake: a free Space sleeps after 48 h without traffic, a sleeping one answers the
            // indexer's POSTs at once without waking, and a search would then wait while it boots. A GET every
            // run is traffic (and wakes it if it slept anyway). Under a second when it is up.
            if (client.wake && !(await client.wake(SPACE_WAKE_MS))) console.log("[search] space did not answer its wake-up");
            lap("space_wake");
            // Search names (section 48.2): meanings embedded, then every name's point rewritten. D1 and the Space.
            try {
                const r = await refreshNames({ db: env.DB, client, now: () => Date.now() });
                if (r.embedded || r.points || r.unavailable) console.log("[names] refresh", JSON.stringify(r));
            } catch (e) {
                console.error("[names] refresh failed", e instanceof Error ? e.name : "error");
            }
            lap("names");
            let indexed = 0;
            try {
                const r = await drainIndexer({
                    db: env.DB,
                    client,
                    mediaBaseUrl: env.MEDIA_BASE_URL,
                    now: () => Date.now(),
                    // the run must end inside the 15 minutes: the words' and the word list's time comes out of it
                    budgetMs: SEARCH_RUN_BUDGET_MS - TERMS_RUN_BUDGET_MS - MOMENTS_RUN_BUDGET_MS - (describer ? ABOUT_RUN_BUDGET_MS + TRANSCRIPT_RUN_BUDGET_MS : 0),
                    trigger: "cron",
                });
                if (r.indexed || r.failed || r.removed || r.unavailable) console.log("[search] index", JSON.stringify(r));
                indexed = r.indexed;
            } catch (e) {
                console.error("[search] index failed", e instanceof Error ? e.name : "error");
            }
            lap("index");
            // Moments (section 47.4): a vector for each stretch of speech, so a search finds the moment.
            try {
                const m = await indexMoments({ db: env.DB, client, now: () => Date.now(), budgetMs: MOMENTS_RUN_BUDGET_MS });
                if (m.embedded || m.removed || m.unavailable) console.log("[moments] index", JSON.stringify(m));
            } catch (e) {
                console.error("[moments] index failed", e instanceof Error ? e.message.slice(0, 200) : "error");
            }
            lap("moments");
            // The word list (section 34.5): new terms embedded in query mode, and every term's average after posts moved.
            try {
                const t = await indexTerms({ db: env.DB, client, now: () => Date.now(), budgetMs: TERMS_RUN_BUDGET_MS, refreshMeans: indexed > 0 });
                if (t.added || t.embedded || t.unavailable) console.log("[about] terms", JSON.stringify(t));
            } catch (e) {
                console.error("[about] terms failed", e instanceof Error ? e.name : "error");
            }
            lap("terms");
            return;
        }
        ctx.waitUntil(
            runTelemetryRetention({ db: env.DB, originals: env.ORIGINALS, now: () => Date.now() }).then(
                (r) => console.log("[telemetry] retention", JSON.stringify(r)),
                (e) => console.error("[telemetry] retention failed", e instanceof Error ? e.name : "error"),
            ),
        );
        // stage redemptions older than 30 days, and spent EventSub message ids (section 30.2)
        ctx.waitUntil(
            stageRetention(env.DB, Date.now()).then(
                (r) => console.log("[stage] retention", JSON.stringify(r)),
                (e) => console.error("[stage] retention failed", e instanceof Error ? e.name : "error"),
            ),
        );
        ctx.waitUntil(
            getContainer(env.COBALT, "main")
                .fetch(
                    new Request("https://do.internal/posters/kick?limit=100", {
                        method: "POST",
                        headers: { [KEY_ID_HEADER]: "cron:posters" },
                    }),
                )
                .then(
                    async (res) => console.log("[posters] daily kick", res.status, await res.text().catch(() => "")),
                    (e) => console.error("[posters] daily kick failed", e instanceof Error ? e.name : "error"),
                ),
        );
    }
}
