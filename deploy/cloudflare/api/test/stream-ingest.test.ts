import { describe, expect, it } from "vitest";
import { createFakeD1 } from "../../test-support/d1-sqlite";
import { dueTitles } from "../src/ai-titles";
import { hashKey } from "../src/keys";
import { jobOfSave } from "../src/job-live";
import {
    handleInternalLiveRoute,
    LIVE_QUIET_END_MS,
    LiveService,
    nextState,
    stateEventOfSave,
    type LiveSaveEvent,
} from "../src/live";
import { posterBacklog, POSTER_NEVER } from "../src/poster";
import {
    extractNympheliaCatalog,
    MAX_FETCH_BYTES,
    MAX_PUBLIC_MIRROR_BYTES,
    MAX_STREAM_BYTES,
    nympheliaSlug,
    resolveStreamTarget,
} from "../src/stream-resolve";
import { handleStreamIngestRoute, StreamIngestCore } from "../src/stream-ingest";
import { setVisibility, toggleable } from "../src/visibility";
import { handleRequest, type WorkerEnv } from "../src/worker";
import { MemoryKV, MemoryMedia, MemoryOriginals } from "./studio-fakes";

const API = "https://api.capybaraharmony.com";
const WEB = "https://cobalt.capybaraharmony.com";
const MEDIA = "https://media.capybaraharmony.com/";
const INTERNAL = "9d3a1c6e-2f4b-4c8d-8e7a-5b1f0a2c3d4e";
const CLIENT = "0b5f2c3e-6c1a-4f5e-9a57-1d0e6c9f2a11";
const NOW = 1_800_000_000_000;

const JPEG_BYTES = new Uint8Array([0xff, 0xd8, 0xff, 0xe0, 0x00, 0x10, 0x4a, 0x46, 0x49, 0x46, 0x00, 0x01, 0xff, 0xd9]);

// Minimal ISO-BMFF header with ftyp + moov (mvhd duration=120s, tkhd 1920x1080, hdlr vide) so mp4Info parses it.
function fakeMp4Bytes(totalSize: number): Uint8Array {
    const u32 = (n: number) => [(n >>> 24) & 255, (n >>> 16) & 255, (n >>> 8) & 255, n & 255];
    const str = (s: string) => [...s].map((c) => c.charCodeAt(0));
    const box = (type: string, body: number[]) => [...u32(body.length + 8), ...str(type), ...body];

    const ftyp = box("ftyp", [...str("isom"), ...u32(0), ...str("isom")]);
    // mvhd v0: version/flags(4) + ctime(4) + mtime(4) + timescale(4)=1000 + duration(4)=120000
    const mvhd = box("mvhd", [...new Array(12).fill(0), ...u32(1000), ...u32(120_000), ...new Array(80).fill(0)]);
    // tkhd v0: width at offset 76 (1920<<16), height at offset 80 (1080<<16)
    const tkhdBody = new Array(84).fill(0);
    const w = u32(1920 * 65536);
    const h = u32(1080 * 65536);
    tkhdBody.splice(76, 4, ...w);
    tkhdBody.splice(80, 4, ...h);
    const tkhd = box("tkhd", tkhdBody);
    const hdlr = box("hdlr", [...new Array(8).fill(0), ...str("vide"), ...new Array(16).fill(0)]);
    const mdia = box("mdia", hdlr);
    const trak = box("trak", [...tkhd, ...mdia]);
    const moov = box("moov", [...mvhd, ...trak]);
    const header = [...ftyp, ...moov];
    const out = new Uint8Array(Math.max(totalSize, header.length));
    out.set(header, 0);
    for (let i = header.length; i < out.length; i++) out[i] = i & 0xff;
    return out;
}

describe("stream-resolve", () => {
    it("matches vods.nymphelia.co slugifier verbatim", () => {
        expect(nympheliaSlug("show me ur spotify wrapped ♡ !links", "2026-12-04T00:00:00.000Z")).toBe(
            "show-me-ur-spotify-wrapped-links-2026-12-04-0000",
        );
    });

    it("extracts catalog JSON from the SPA bundle and resolves a 21.18 GiB archive.org MP4", async () => {
        const videoUrl =
            "https://archive.org/download/NYMPHELIA-GAMING26/%5B12-04-26%5D(2)%20nyaphelia%20-%20show%20me%20ur%20spotify%20wrapped%20%E2%99%A1%20!links.mp4";
        const redirectedUrl =
            "https://ia600603.us.archive.org/20/items/NYMPHELIA-GAMING26/%5B12-04-26%5D(2)%20nyaphelia%20-%20show%20me%20ur%20spotify%20wrapped%20%E2%99%A1%20!links.mp4";
        const thumbUrl = "https://archive.org/download/NYMPHELIA-GAMING26/thumb.jpg";
        const catalog = [
            {
                title: "show me ur spotify wrapped ♡ !links",
                createdAt: "2026-12-04T00:00:00.000Z",
                duration: "06:39:38",
                thumbnail_source: thumbUrl,
                video_url: videoUrl,
            },
        ];
        const bundle = `var x=1,Wb=JSON.parse(\`${JSON.stringify(catalog)}\`),y=2;`;
        expect(extractNympheliaCatalog(bundle)).toHaveLength(1);

        const fakeFetch: typeof fetch = async (input, init) => {
            const u = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
            if (u === "https://vods.nymphelia.co/") {
                return new Response(`<html><head><script type="module" src="/assets/index-ABC.js"></script></head></html>`, {
                    headers: { "content-type": "text/html" },
                });
            }
            if (u === "https://vods.nymphelia.co/assets/index-ABC.js") {
                return new Response(bundle, { headers: { "content-type": "application/javascript" } });
            }
            if (u === videoUrl && init?.method === "HEAD") {
                return new Response(null, { status: 302, headers: { location: redirectedUrl } });
            }
            if (u === redirectedUrl && init?.method === "HEAD") {
                return new Response(null, {
                    status: 200,
                    headers: {
                        "content-type": "video/mp4",
                        "content-length": "22744562186",
                        "accept-ranges": "bytes",
                        etag: '"6b162dfa-54bae7a0a"',
                    },
                });
            }
            return new Response(null, { status: 404 });
        };

        const res = await resolveStreamTarget(
            "https://vods.nymphelia.co/vod/show-me-ur-spotify-wrapped-links-2026-12-04-0000",
            { fetch: fakeFetch },
        );
        expect(res.kind).toBe("stream");
        if (res.kind !== "stream") return;
        expect(res.target.service).toBe("nymphelia");
        expect(res.target.bytes).toBe(22_744_562_186);
        expect(res.target.durationSeconds).toBe(6 * 3600 + 39 * 60 + 38);
        expect(res.target.thumbnailUrl).toBe(thumbUrl);
        expect(res.target.title).toBe("show me ur spotify wrapped ♡ !links");
    });

    it("blocks SSRF redirects and rejects files above MAX_STREAM_BYTES", async () => {
        const ssrfFetch: typeof fetch = async (input) => {
            const u = String(input);
            if (u.startsWith("https://cdn.example.com/")) {
                return new Response(null, { status: 302, headers: { location: "http://127.0.0.1/secret.mp4" } });
            }
            throw new Error("should not reach private host");
        };
        expect((await resolveStreamTarget("https://cdn.example.com/big.mp4", { fetch: ssrfFetch })).kind).toBe("none");

        const hugeFetch: typeof fetch = async () =>
            new Response(null, {
                status: 200,
                headers: {
                    "content-type": "video/mp4",
                    "content-length": String(MAX_STREAM_BYTES + 1),
                    "accept-ranges": "bytes",
                },
            });
        expect((await resolveStreamTarget("https://cdn.example.com/huge.mp4", { fetch: hugeFetch })).kind).toBe("too_large");

        const smallFetch: typeof fetch = async () =>
            new Response(null, {
                status: 200,
                headers: {
                    "content-type": "video/mp4",
                    "content-length": String(10 * 1024 * 1024),
                    "accept-ranges": "bytes",
                },
            });
        // Small generic direct link falls through to cobalt/yt-dlp unless forceStream is true.
        expect((await resolveStreamTarget("https://cdn.example.com/small.mp4", { fetch: smallFetch })).kind).toBe("none");
        expect((await resolveStreamTarget("https://cdn.example.com/small.mp4", { fetch: smallFetch, forceStream: true })).kind).toBe(
            "stream",
        );
    });
});

describe("StreamIngestCore alarm loop + Live Activities", () => {
    it("streams multi-part Range slices via alarms, retries a transient 503, pushes Live Activity updates, probes MP4, and stores poster", async () => {
        const db = createFakeD1();
        const storage = new MemoryKV();
        const originals = new MemoryOriginals();
        const media = new MemoryMedia();
        let clock = NOW;
        const alarms: number[] = [];
        const liveEvents: { sid: string; event: LiveSaveEvent }[] = [];

        const payload = fakeMp4Bytes(2500);
        const sid = "AbCdEfGh1234567890ZzYy";
        await db
            .prepare(
                `INSERT INTO studio_sessions (id, key_id, link, service, title, status, bytes, created_at, expires_at, engine)
                 VALUES (?1, 'k1', 'https://vods.nymphelia.co/vod/test', 'nymphelia', 'Spotify Wrapped', 'saving', ?2, ?3, ?4, 'stream')`,
            )
            .bind(sid, payload.length, clock, clock + 86_400_000)
            .run();

        let failedPart2Once = false;
        const fakeFetch: typeof fetch = async (input, init) => {
            const u = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
            if (u === "https://archive.org/thumb.jpg") {
                return new Response(JPEG_BYTES, { status: 200, headers: { "content-type": "image/jpeg" } });
            }
            const range = new Headers(init?.headers).get("range") ?? "";
            const m = /^bytes=(\d+)-(\d+)$/.exec(range);
            if (!m) return new Response(null, { status: 400 });
            const start = Number(m[1]);
            const end = Number(m[2]);
            if (start === 1000 && !failedPart2Once) {
                failedPart2Once = true;
                return new Response("busy", { status: 503 });
            }
            const slice = payload.subarray(start, end + 1);
            return new Response(slice, {
                status: 206,
                headers: {
                    "content-type": "video/mp4",
                    "content-length": String(slice.byteLength),
                    "content-range": `bytes ${start}-${end}/${payload.length}`,
                    etag: '"vod-v1"',
                },
            });
        };

        const core = new StreamIngestCore({
            storage,
            db,
            originals,
            media,
            mediaBaseUrl: MEDIA,
            now: () => clock,
            fetch: fakeFetch,
            setAlarm: async (ms) => {
                alarms.push(ms);
            },
            live: {
                onSave: async (id, event) => {
                    liveEvents.push({ sid: id, event });
                },
            },
            partBytes: 1000, // 3 parts: 0..999, 1000..1999, 2000..2499
            concurrency: 1,
            livePushMs: 1000,
            retryBaseMs: 500,
        });

        const started = await core.start({
            sid,
            keyId: "k1",
            service: "nymphelia",
            pageUrl: "https://vods.nymphelia.co/vod/test",
            directUrl: "https://archive.org/download/test.mp4",
            contentType: "video/mp4",
            ext: "mp4",
            bytes: payload.length,
            etag: '"vod-v1"',
            title: "Spotify Wrapped",
            thumbnailUrl: "https://archive.org/thumb.jpg",
            durationSeconds: 120,
            wantsPublic: false,
        });
        expect(started.status).toBe(201);
        expect(alarms).toHaveLength(1);
        expect(liveEvents[0]?.event).toMatchObject({
            kind: "progress",
            progress: { step: "fetching", bytes: 0, total: 2500, engine: "stream" },
        });

        // Tick 1: part 1 (0..999)
        clock += 2000;
        await core.tick();
        const mid = await core.status(sid, 0);
        expect(mid.status).toBe(200);
        expect(mid.body).toMatchObject({
            status: "saving",
            step: "fetching",
            step_bytes: 1000,
            step_total: 2500,
            engine: "stream",
            parts_done: 1,
            parts_total: 3,
        });

        // Tick 2: part 2 hits 503 -> scheduled retry
        clock += 2000;
        await core.tick();
        expect(alarms[alarms.length - 1]).toBe(500);

        // Tick 3: part 2 succeeds (1000..1999)
        clock += 2000;
        await core.tick();

        // Tick 4: part 3 (2000..2499) completes & finalizes
        clock += 2000;
        await core.tick();

        // Stored object matches byte-for-byte
        const stored = originals.objects.get(`originals/${sid}.mp4`);
        expect(stored?.bytes).toEqual(payload);

        // D1 session + media_items populated with MP4 dimensions/duration & poster
        const session = await db.prepare("SELECT * FROM studio_sessions WHERE id = ?1").bind(sid).first<any>();
        expect(session.status).toBe("ready");
        expect(session.width).toBe(1920);
        expect(session.height).toBe(1080);
        expect(session.duration).toBe(120);
        expect(session.poster).toMatch(/^https:\/\/media\.capybaraharmony\.com\/[A-Za-z0-9]+\.jpg$/);

        const item = await db.prepare("SELECT * FROM media_items WHERE session_id = ?1").bind(sid).first<any>();
        expect(item).toBeTruthy();
        expect(item.bytes).toBe(2500);
        expect(item.link).toBe("https://vods.nymphelia.co/vod/test");
        expect(item.poster).toBe(session.poster);

        // Live Activity received fetching -> fetching -> storing -> saved
        expect(liveEvents.map((e) => e.event.kind)).toEqual(["progress", "progress", "progress", "progress", "saved"]);
        expect(liveEvents[liveEvents.length - 1]?.event).toEqual({
            kind: "saved",
            bytes: 2500,
            width: 1920,
            height: 1080,
            seconds: 120,
        });
    });

    it("aborts R2 multipart upload and notifies Live Activity on cancel", async () => {
        const db = createFakeD1();
        const storage = new MemoryKV();
        const originals = new MemoryOriginals();
        const liveEvents: LiveSaveEvent[] = [];
        const sid = "CancelSid1234567890AbC";
        await db
            .prepare(
                `INSERT INTO studio_sessions (id, key_id, link, service, status, bytes, created_at, expires_at, engine)
                 VALUES (?1, 'k1', 'https://archive.org/v.mp4', 'archive', 'saving', 5000, ?2, ?3, 'stream')`,
            )
            .bind(sid, NOW, NOW + 86_400_000)
            .run();

        const core = new StreamIngestCore({
            storage,
            db,
            originals,
            now: () => NOW,
            setAlarm: async () => {},
            live: { onSave: async (_id, ev) => void liveEvents.push(ev) },
            partBytes: 1000,
        });
        await core.start({
            sid,
            keyId: "k1",
            service: "archive",
            pageUrl: "https://archive.org/v.mp4",
            directUrl: "https://archive.org/v.mp4",
            contentType: "video/mp4",
            ext: "mp4",
            bytes: 5000,
            etag: null,
            title: null,
            thumbnailUrl: null,
            durationSeconds: null,
            wantsPublic: false,
        });

        const cancelled = await core.cancel(sid, "k1");
        expect(cancelled.status).toBe(200);
        const mp = [...originals.multiparts.values()][0]!;
        expect(mp.aborted).toBe(true);
        const row = await db.prepare("SELECT status, error_code FROM studio_sessions WHERE id = ?1").bind(sid).first<any>();
        expect(row).toEqual({ status: "error", error_code: "error.studio.cancelled" });
        expect(liveEvents[liveEvents.length - 1]).toEqual({ kind: "failed", code: "error.studio.cancelled" });
    });

    it("copies 3 parts in parallel per tick, preserves succeeded parts when one fails, and keeps Live Activity alive past 10 minutes", async () => {
        const db = createFakeD1();
        const storage = new MemoryKV();
        const originals = new MemoryOriginals();
        const payload = fakeMp4Bytes(4500); // 5 parts at 1000 B
        const sid = "ParallelSid1234567890A";
        let clock = NOW;

        await db
            .prepare(
                `INSERT INTO studio_sessions (id, key_id, link, service, title, status, bytes, created_at, expires_at, engine)
                 VALUES (?1, 'k1', 'https://vods.nymphelia.co/vod/par', 'nymphelia', 'Long VOD', 'saving', ?2, ?3, ?4, 'stream')`,
            )
            .bind(sid, payload.length, clock, clock + 86_400_000)
            .run();

        let failPart2 = true;
        const fakeFetch: typeof fetch = async (_input, init) => {
            const range = new Headers(init?.headers).get("range") ?? "";
            const m = /^bytes=(\d+)-(\d+)$/.exec(range)!;
            const start = Number(m[1]);
            const end = Number(m[2]);
            if (start === 1000 && failPart2) {
                failPart2 = false;
                return new Response("throttled", { status: 503 });
            }
            const slice = payload.subarray(start, end + 1);
            return new Response(slice, {
                status: 206,
                headers: {
                    "content-type": "video/mp4",
                    "content-length": String(slice.byteLength),
                    "content-range": `bytes ${start}-${end}/${payload.length}`,
                },
            });
        };

        const core = new StreamIngestCore({
            storage,
            db,
            originals,
            now: () => clock,
            fetch: fakeFetch,
            setAlarm: async () => {},
            partBytes: 1000,
            concurrency: 3,
        });
        await core.start({
            sid,
            keyId: "k1",
            service: "nymphelia",
            pageUrl: "https://vods.nymphelia.co/vod/par",
            directUrl: "https://archive.org/download/par.mp4",
            contentType: "video/mp4",
            ext: "mp4",
            bytes: payload.length,
            etag: null,
            title: "Long VOD",
            thumbnailUrl: null,
            durationSeconds: 120,
            wantsPublic: false,
        });

        // Tick 1: parts 1 & 3 succeed, part 2 fails -> nextPart stays 2, bytesDone = 2000
        await core.tick();
        const mid = (await core.status(sid, 0)).body as Record<string, unknown>;
        expect(mid.parts_done).toBe(2);
        expect(mid.step_bytes).toBe(2000);

        // Tick 2: parts 2, 4, 5 all succeed in one parallel batch -> finalized cleanly
        await core.tick();
        expect(originals.objects.get(`originals/${sid}.mp4`)?.bytes).toEqual(payload);

        // Verify live.ts carries stream bytes/total on fetching -> jobOfSave shows GB/% & watchQuiet stays alive past 10 min
        const ev = stateEventOfSave({
            kind: "progress",
            progress: { step: "fetching", bytes: 1_400_000_000, total: 22_744_562_186, waking: false, engine: "stream" },
            title: "Long VOD",
            duration: 23978,
        });
        const s1 = nextState(null, ev, clock);
        expect(s1.bytes).toBe(1_400_000_000);
        expect(s1.total).toBe(22_744_562_186);
        const job = jobOfSave({ run: "r1", input: "link", service: "nymphelia", ref: "vod", origin: "share" }, s1);
        expect(job.state.detail).toBe("1.4 GB of 22.7 GB");
        expect(job.state.compact).toBe("6%");

        // LiveService watchQuiet stays alive across >10 min when bytes advance every 5 min
        const liveKv = new MemoryKV();
        const delivered: string[] = [];
        const fakeApns = {
            via: "worker" as const,
            deliver: async (_tok: string, _env: unknown, push: { event: string }) => {
                delivered.push(push.event);
                return { kind: "sent" as const, env: "production" as const };
            },
        };
        const live = new LiveService({ storage: liveKv, db, now: () => clock, apns: fakeApns as any });
        const runId = "0b5f2c3e-6c1a-4f5e-9a57-1d0e6c9f2a11";
        await live.putRun(
            "k1",
            runId,
            JSON.stringify({
                environment: "production",
                session: sid,
                updateToken: "a".repeat(64),
                attributes: { run: runId, input: "link", service: "nymphelia", ref: "vod", origin: "share" },
                state: { stage: "fetching", rail: 0, since: Math.floor(clock / 1000), waking: false, packing: false },
            }),
            { trusted: true },
        );
        // Advance 6 min, report progress -> resets changedAt
        clock += 6 * 60 * 1000;
        await live.onSave(sid, {
            kind: "progress",
            progress: { step: "fetching", bytes: 500_000_000, total: 22_744_562_186, waking: false, engine: "stream" },
        });
        // Advance another 6 min (12 min total > LIVE_QUIET_END_MS) -> must NOT end as lost!
        clock += 6 * 60 * 1000;
        await live.watchQuiet(clock);
        expect(delivered).not.toContain("end");
        expect(LIVE_QUIET_END_MS).toBe(10 * 60 * 1000);
    });
});

describe("Worker end-to-end (Mobile Share + Live Activity + Cancel) & large-file guards", () => {
    it("routes POST /studio -> StreamIngest DO -> GET /studio/:sid -> DELETE /studio/:sid/line without waking container", async () => {
        const db = createFakeD1();
        const keyHash = await hashKey(CLIENT);
        await db
            .prepare("INSERT INTO api_keys (id, name, key_hash, prefix, created_at) VALUES ('k1', 'phone', ?1, '0b5f2c3e', ?2)")
            .bind(keyHash, NOW)
            .run();

        const originals = new MemoryOriginals();
        const media = new MemoryMedia();
        const streamCores = new Map<string, StreamIngestCore>();
        const containerCalls: string[] = [];

        const liveService = new LiveService({ storage: new MemoryKV(), db, now: () => NOW, apns: null });

        const container = {
            async fetch(req: Request) {
                const p = new URL(req.url).pathname;
                containerCalls.push(p);
                if (p.startsWith("/live/internal/")) {
                    return handleInternalLiveRoute(liveService, req, INTERNAL);
                }
                return new Response(JSON.stringify({ status: "error" }), { status: 500 });
            },
        };

        const streamNs = {
            idFromName: (name: string) => name as unknown as DurableObjectId,
            get: (id: DurableObjectId) => {
                const name = String(id);
                let core = streamCores.get(name);
                if (!core) {
                    core = new StreamIngestCore({
                        storage: new MemoryKV(),
                        db,
                        originals,
                        media,
                        mediaBaseUrl: MEDIA,
                        now: () => NOW,
                        setAlarm: async () => {},
                        partBytes: 50_000_000,
                    });
                    streamCores.set(name, core);
                }
                return { fetch: (req: Request) => handleStreamIngestRoute(core!, req, INTERNAL) };
            },
        } as unknown as DurableObjectNamespace;

        const env: WorkerEnv = {
            API_URL: `${API}/`,
            CORS_URL: WEB,
            COBALT_API_KEY: INTERNAL,
            DB: db,
            ORIGINALS: originals,
            MEDIA: media,
            MEDIA_BASE_URL: MEDIA,
            STREAM_INGEST: streamNs,
        };

        const streamFetch: typeof fetch = async () =>
            new Response(null, {
                status: 200,
                headers: {
                    "content-type": "video/mp4",
                    "content-length": "22744562186",
                    "accept-ranges": "bytes",
                },
            });

        // Mobile share sheet POST /studio with live start payload
        const createRes = await handleRequest(
            new Request(`${API}/studio`, {
                method: "POST",
                headers: {
                    authorization: `Api-Key ${CLIENT}`,
                    "content-type": "application/json",
                },
                body: JSON.stringify({
                    url: "https://archive.org/download/vod/big.mp4",
                    origin: "share",
                    public: true, // >5 GiB -> automatically kept private
                    live: {
                        run: "0b5f2c3e-6c1a-4f5e-9a57-1d0e6c9f2a11",
                        environment: "production",
                        service: "archive",
                        ref: "big.mp4",
                    },
                }),
            }),
            env,
            container,
            { now: () => NOW, streamFetch },
        );
        expect(createRes.status).toBe(201);
        const created = (await createRes.json()) as { id: string; engine: string; queued: boolean };
        expect(created.engine).toBe("stream");
        expect(created.queued).toBe(false);
        // Only the container-free live hook was called on CobaltContainer, never POST /studio!
        expect(containerCalls).toEqual(["/live/internal/start-share"]);

        // Poll GET /studio/:sid -> served by StreamIngest DO without touching CobaltContainer
        const pollRes = await handleRequest(
            new Request(`${API}/studio/${created.id}`),
            env,
            container,
            { now: () => NOW, streamFetch },
        );
        expect(pollRes.status).toBe(200);
        const polled = (await pollRes.json()) as Record<string, unknown>;
        expect(polled.status).toBe("saving");
        expect(polled.engine).toBe("stream");
        expect(polled.step_total).toBe(22_744_562_186);
        expect(polled.public_state).toBeNull();
        expect(containerCalls).toEqual(["/live/internal/start-share"]);

        // Cancel via DELETE /studio/:sid/line -> routed to StreamIngest DO
        const cancelRes = await handleRequest(
            new Request(`${API}/studio/${created.id}/line`, {
                method: "DELETE",
                headers: { authorization: `Api-Key ${CLIENT}` },
            }),
            env,
            container,
            { now: () => NOW, streamFetch },
        );
        expect(cancelRes.status).toBe(200);
        expect(containerCalls).toEqual(["/live/internal/start-share"]);

        // MCP save_link -> library.save -> StreamIngest DO + Live Activity start-agent + job_status progress
        const mcpSaveRes = await handleRequest(
            new Request(`${API}/mcp`, {
                method: "POST",
                headers: {
                    authorization: `Bearer ${CLIENT}`,
                    "content-type": "application/json",
                    accept: "application/json, text/event-stream",
                },
                body: JSON.stringify({
                    jsonrpc: "2.0",
                    id: 1,
                    method: "tools/call",
                    params: {
                        name: "save_link",
                        arguments: { url: "https://archive.org/download/vod/big.mp4" },
                    },
                }),
            }),
            env,
            container,
            { now: () => NOW, streamFetch },
        );
        expect(mcpSaveRes.status).toBe(200);
        const mcpSaveBody = (await mcpSaveRes.json()) as { result: { structuredContent: { state: string; job: string } } };
        expect(mcpSaveBody.result.structuredContent.state).toBe("running");
        const mcpJob = mcpSaveBody.result.structuredContent.job;
        expect(mcpJob).toMatch(/^save:/);
        expect(containerCalls).toEqual(["/live/internal/start-share", "/live/internal/start-agent"]);

        const mcpJobRes = await handleRequest(
            new Request(`${API}/mcp`, {
                method: "POST",
                headers: {
                    authorization: `Bearer ${CLIENT}`,
                    "content-type": "application/json",
                    accept: "application/json, text/event-stream",
                },
                body: JSON.stringify({
                    jsonrpc: "2.0",
                    id: 2,
                    method: "tools/call",
                    params: {
                        name: "job_status",
                        arguments: { job: mcpJob, seconds: 0 },
                    },
                }),
            }),
            env,
            container,
            { now: () => NOW, streamFetch },
        );
        expect(mcpJobRes.status).toBe(200);
        const mcpJobBody = (await mcpJobRes.json()) as {
            result: { content: { text: string }[]; structuredContent: { state: string; progress: number } };
        };
        expect(mcpJobBody.result.structuredContent.state).toBe("running");
        expect(mcpJobBody.result.content[0]?.text).toContain("22.7 GB");
        expect(mcpJobBody.result.content[0]?.text).toContain("part 0/455");
    });

    it("enforces large-file guards in visibility, poster backlog, and AI titles", async () => {
        const db = createFakeD1();
        const bigBytes = MAX_PUBLIC_MIRROR_BYTES + 1024;
        await db
            .prepare(
                `INSERT INTO media_items (id, kind, source, bucket, r2_key, name, content_type, bytes, duration, created_at, visibility, post_key)
                 VALUES ('big1', 'private', 'saved', 'originals', 'originals/big1.mp4', 'vod.mp4', 'video/mp4', ?1, 23978, ?2, 'private', 'big1')`,
            )
            .bind(bigBytes, NOW)
            .run();

        // 1. Visibility: >5 GiB originals are not toggleable to public
        expect(toggleable({ bucket: "originals", source: "saved", r2_key: "originals/big1.mp4", bytes: bigBytes })).toBe(false);
        expect(toggleable({ bucket: "originals", source: "saved", r2_key: "originals/small.mp4", bytes: MAX_FETCH_BYTES })).toBe(true);
        const visRes = await setVisibility(
            {
                db,
                originals: new MemoryOriginals(),
                media: new MemoryMedia(),
                mediaBaseUrl: MEDIA,
                now: () => NOW,
            },
            "big1",
            true,
            "k1",
        );
        expect(visRes.status).toBe(409);

        // 2. Poster backlog skips >200 MB files
        expect(await posterBacklog(db, NOW)).toBe(0);

        // 3. AI titles skips >500 MB / >30 min videos even if marked public
        await db
            .prepare(
                `INSERT INTO media_items (id, kind, source, bucket, r2_key, public_key, name, content_type, bytes, duration, created_at, visibility, post_key)
                 VALUES ('pubbig', 'public', 'saved', 'media', 'AbCdEfGh12.mp4', 'AbCdEfGh12.mp4', 'vod.mp4', 'video/mp4', ?1, 23978, ?2, 'public', 'pubbig')`,
            )
            .bind(600 * 1024 * 1024, NOW)
            .run();
        expect(await dueTitles(db, MEDIA, "minimax/minimax-m3.1-flash", NOW)).toEqual([]);
        expect(POSTER_NEVER).toBe(Number.MAX_SAFE_INTEGER);
    });
});
