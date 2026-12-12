// The helper's HTTP API on port 9100, split from supervisor.js (which also
// starts cobalt as a child process) so it can be exercised in tests with
// stubbed cobalt / download / ffmpeg pieces. Plain Node ESM, no dependencies.
//
// Every request needs x-internal-key (the Worker's COBALT_API_KEY); without it
// 403. Only the Durable Object can reach the port. ONE job runs at a time: a
// pending WebP job, upload or fetch makes every new one answer 429.
//
//   POST   /jobs {id,url,start,length?,width,fps,quality}  -> 202 | 429 busy
//                      (no length = to the end of the video; WEBP_MAX_SECONDS gates it)
//   POST   /jobs/upload?id=&start=&length=&width=&fps=15&quality=
//                      body = the video bytes (streamed to disk, at most 200 MB);
//                      the same encode as /jobs, skipping cobalt and the download
//                      -> 202 | 400 | 413 | 429 busy
//   GET    /jobs/:id          -> {status:"pending", phase, frames_done, frames_total} |
//                      {status:"done",...} | {status:"error",error:{code}}
//                      phase: "fetching" (link jobs: cobalt + download) | "decode" (ffmpeg
//                      writing PNG frames, frames_done counts the files on disk) | "pack"
//                      (img2webp, frames_done = frames_total) | null (not known yet)
//   GET    /jobs/:id/file     -> image/webp bytes (once done)
//   DELETE /jobs/:id          -> removes the job and its files
//
// cobalt studio (saving a source video for later renders):
//   POST   /fetch {id,url,items?,item_count?}
//                      -> 202 | 400 | 429 busy   (resolve via cobalt, download at most 200 MB per
//                      file / 500 MB per job to /tmp/fetch/<id>, type each file by its BYTES
//                      (jpeg png webp heic gif, else video), probe duration/size, a 480 px JPEG
//                      thumb for a photo). `items` ("all" | "first-video" | [0,3]) saves several
//                      picker items one after another; a failed item is recorded and the job goes
//                      on (APP-API-CONTRACT 18.2 / 18.7)
//   GET    /fetch/:id         -> {status:"pending", stage:"downloading"|"probing", bytes, total,
//                      item, items_done, items_total} | {status:"done", bytes, contentType, ext,
//                      duration, width, height, title, service, picker_count, items?} (the lead:
//                      the first saved video, else the first saved item) | {status:"error",error:{code}}
//   GET    /fetch/:id/file?i= -> the bytes with content-length (once done; no i = the lead)
//   GET    /fetch/:id/thumb?i= -> image/jpeg, longer side <= 480 (404 when the file has none)
//   DELETE /fetch/:id         -> removes it and its files
//
// Live Activity push fallback (APP-API-CONTRACT.md section 8.4, text binding
// APNS_VIA="helper"): a dumb HTTP/2 relay to Apple. The Durable Object signs the
// JWT and builds the request; this only forwards bytes, so no APNs secret ever
// enters the container.
//   POST   /apns {host,path,headers,body}  -> 200 {status, reason, apns_id} (Apple's
//                      answer; reason from its JSON body) | 400 (any host but
//                      api.push.apple.com / api.sandbox.push.apple.com, a path that
//                      is not /3/device/<token>, a bad body) | 502 transport failure
//                      One node:http2 session per host, reconnected on goaway or
//                      error, 2 s budget for the whole relay (both tries). The helper never logs headers or bodies.
//
// cobalt library (measuring a file that is already stored, see the Worker's
// POST /library/adopt):
//   POST   /probe?id=         body = the video bytes (streamed to /tmp/probe/<id>,
//                      at most 200 MB), probed with ffmpeg, deleted again; answers
//                      at the end of the request -> 200 {duration,width,height}
//                      (duration may be null) | 400 error.studio.not_video (no
//                      video stream, or empty) | 413 | 429 busy
//
// Slideshow (APP-API-CONTRACT.md 18.5 / 18.7, apple/CONTRACT-GALLERY.md 6): photos and videos of one
// gallery into one video. The first input holds the helper (like an upload) until DELETE, or until
// 5 minutes pass with no request for it:
//   PUT    /slideshow/:id/inputs/:n   body = the file (n 0-19, <= 200 MB each, <= 500 MB a job)
//                      -> 204 | 400 | 413 | 429 busy
//   POST   /slideshow/:id/start {width,height,fade,sound,slides:[{n,seconds|null}]}
//                      -> 202 | 400 | 404 | 409 (an input missing, or already started)
//   GET    /slideshow/:id     -> {status:"pending", phase:"composing"|"encoding"|null, done, total} |
//                      {status:"done", bytes, duration, width, height, format} | {status:"error",error:{code}}
//   GET    /slideshow/:id/file -> video/mp4 or image/webp (once done)
//   GET    /slideshow/:id/poster -> image/jpeg, the first frame (once done)
//   DELETE /slideshow/:id     -> 204
//   The start body of a WEBP slideshow (18.10, CONTRACT-GALLERY 6.2, ./make.js) adds format:"webp", quality (low|med|high) and
//   fps (15): a frame list (each photo one webp frame held its seconds, each crossfade 4 blended frames, a video decoded at
//   15 fps) encoded by one img2webp run; width 320|480, no sound, at most 60 s. Seconds of a photo are 0.5-15.
//
// Gallery image (18.11, CONTRACT-GALLERY 6.3-6.4, ./make.js): the photos of a gallery into ONE borderless JPEG. Holds the
// helper exactly like a slideshow (and a slideshow and a gallery image hold it against each other):
//   PUT    /gallery/:id/inputs/:n   body = the photo (n 0-19, <= 200 MB each, <= 500 MB a job) -> 204 | 400 | 413 | 429 busy
//   POST   /gallery/:id/start {layout:"strip"|"grid2"|"grid3"|"row", slides:[{n}]}   (the order they are drawn, 2-20)
//                      -> 202 | 400 | 404 | 409
//   GET    /gallery/:id       -> {status:"pending", phase:"composing", done, total} |
//                      {status:"done", bytes, width, height, cropped:[n...], upscaled:[n...]} | {status:"error",error:{code}}
//                      (cropped / upscaled name input slots: the photo cut to its cell / drawn larger than its own pixels)
//   GET    /gallery/:id/file  -> image/jpeg (once done)
//   DELETE /gallery/:id       -> 204
//
// Poster frames (APP-API-CONTRACT.md section 13): a thumbnail for a stored video (or the picture itself,
// for an image: frame 0).
//   POST   /poster?id=        body = the video bytes (streamed to /tmp/poster/<id>, at most
//                      200 MB); ffmpeg writes ONE JPEG (frame at 10 % of the duration, at most
//                      3 s in; longer side at most 720 px, never upscaled; rotation applied),
//                      the file is deleted, and the answer IS the JPEG: 200 image/jpeg with
//                      content-length | 400 error.studio.not_video | 413 error.studio.too_large
//                      | 422 error.poster.failed (ffmpeg made no frame) | 429 busy (one job at
//                      a time, like /probe) | 502 error.studio.upload_failed
//
// "What it's about" (APP-API-CONTRACT.md section 34.2): frames and sound of a stored video, for the description.
//   POST   /about?id=         body = the video bytes (streamed to /tmp/about/<id>, at most 200 MB); ffmpeg cuts 3 JPEG
//                      frames at 15 %, 50 % and 85 % of the duration (one for a clip under 2 s), long side at most
//                      768 px (never upscaled, rotation applied), and the first 600 s of sound as mono 16 kHz MP3 at
//                      32 kbit/s; everything is deleted and the answer is JSON:
//                      200 {frames, audio, duration, safety: { clips: ["<base64 mp4>", ...], audio: "<base64 mp3>" | null }}
//                      (audio null: no audio stream, or silent: mean volume under -60 dB). safety is the Clef clip
//                      (section 51.2): ~480p, 2 fps, no audio track, ≤60 s; two segments past 60 s; each half sped up
//                      past 120 s. Its audio is the first 300 s of the same soundtrack. The safety cut uses only the
//                      time this request has left. If it does not fit, the frames and sound are still returned and
//                      `safety_deferred` names why. | 400 error.studio.not_video | 413 error.studio.too_large
//                      | 422 error.about.failed (no frame) | 429 busy (one job at a time, like /poster)
//                      | 502 error.studio.upload_failed. 150 s wall for the cutting.
//
//   POST   /safety?id=&kind=clip|still
//                      the same body, for a file that is not the post's lead (the lead's clip is cut inside /about).
//                      kind=clip: the safety mp4s and the 300 s soundtrack. kind=still: one 768 px JPEG.
//                      An animated WebP is image/webp, so the kick asks for kind=still, but ffmpeg skips ANIM/ANMF.
//                      Those bytes are composed here into up to four 768 px JPEGs (webp-anim.js). A file that still
//                      will not decode is 422 error.safety.failed.
//                      200 { clips, audio, stills } | 400 | 413 | 422 error.safety.failed (detail: a short sanitized reason)
//                      | 429 | 502. kind=clip has its own encode budget (SAFETY_ENCODE_MS, after the file is on disk) and an
//                      upload cap (SAFETY_UPLOAD_MS). A still, including an animated WebP, keeps the about budget.
//                      The client leaving kills ffmpeg and the temp dir is removed before the helper is free.
//
//   POST   /emote-fit?crop=x,y,w,h&size=&max_bytes=
//                      body = a picture (gif, png, jpeg, webp, animated or not; <= 64 MB). Fits it for 7TV
//                      (APP-API-CONTRACT 57.10, emote-fit.js): optional crop box (fractions), longest side <= size
//                      (32-1000, default 512, never larger), <= 1000 frames, lossy WebP under max_bytes.
//                      200 image/webp + x-emote-width/-height/-frames/-quality | 400 error.seventv.fit_shape
//                      | 413 | 422 error.seventv.fit_failed / fit_too_big | 429 busy. 150 s wall.

import { spawn } from "node:child_process";
import { createReadStream, createWriteStream, existsSync } from "node:fs";
import { mkdir, readFile, readdir, rm, stat } from "node:fs/promises";
import http from "node:http";
import http2 from "node:http2";
import { createRequire } from "node:module";
import path from "node:path";
import { Transform } from "node:stream";
import { pipeline } from "node:stream/promises";
import { cropToPixels } from "./crop.js";
import { makePoster, renderGalleryImage, renderSlideshowWebp, validateGalleryStart } from "./make.js";
import {
    COBALT_ORIGIN,
    FRAME_RE,
    ID_RE,
    JobError,
    MAX_FETCH_BYTES,
    MAX_JOB_BYTES,
    MAX_OUTPUT_BYTES,
    MAX_POSTER_BYTES,
    SLIDESHOW_N_RE,
    THUMB_MAX_SIDE,
    VIDEO_TYPES,
    downloadToFile,
    effectiveItems,
    buildKeyedExportArgs,
    encodeAnimatedWebp,
    keyMatches,
    parseFetchSelection,
    parseHasAudio,
    parseVideoInfo,
    buildPosterArgs,
    ABOUT_FRAME_SIDE,
    ABOUT_SILENCE_DB,
    aboutTimes,
    buildAboutAudioArgs,
    SAFETY_AUDIO_SECONDS,
    SAFETY_ENCODE_MS,
    SAFETY_MAX_CLIP_BYTES,
    SAFETY_UPLOAD_MS,
    safetyPlan,
    buildSafetyClipArgs,
    buildSafetyAudioArgs,
    prepDetail,
    parseMeanVolume,
    AUDIO_LEVEL_TIMEOUT_MS,
    AUDIO_MEASURE_TIMEOUT_MS,
    AUDIO_SILENCE_LUFS,
    buildLoudnormLevelArgs,
    buildLoudnormMeasureArgs,
    parseAudioTarget,
    parseLoudnormStats,
    checkPublicUrl,
    directHeadOk,
    filenameFromUrl,
    hasDiscordSignature,
    imageDimensions,
    isDiscordAttachment,
    DISCORD_REFUSED,
    logUrl,
    makeSafeFetch,
    parseWebp,
    planClip,
    posterTime,
    readFileHead as readHead,
    refreshDiscordUrl,
    renderSlideshow,
    runProcess,
    resolveSource,
    selectPickerItems,
    serviceFromUrl,
    sniffType,
    sniffVideo,
    studioCode,
    titleFromFilename,
    validateEncodeFields,
    validateFetchInput,
    validateJobInput,
    validateSlideshowStart,
    videoExt,
} from "./lib.js";
import { safetyStillsFromAnimatedWebp } from "./webp-anim.js";
import { EMOTE_FIT_MAX_INPUT, VIDEO_MAX_SECONDS, VIDEO_MIN_SECONDS, fitEmote } from "./emote-fit.js";

/** Sent on every answer (see `createServer`): the Durable Object's `features.gallery` follows it. */
export const HELPER_CAPS_HEADER = "x-cobalt-helper";
// `gallery=1`: the slideshow routes; `make=1`: the slideshow webp, the gallery image routes, `item` renders' (APP-API-CONTRACT 18.8, 18.10-18.13);
// `direct=1`: a pasted link to a media file that cobalt does not know is saved as that file (APP-API-CONTRACT 19);
// `still=1`: a webp of one photo comes out animated (2 frames), so Discord offers "favourite" (APP-API-CONTRACT 18.14)
export const HELPER_CAPS = "gallery=1,make=1,direct=1,still=1";
// `discord=1` is added only while a Discord bot token is set: an old, unsigned Discord attachment link is refreshed
// through Discord's API before it is saved (APP-API-CONTRACT 19.6)
export const HELPER_CAPS_DISCORD = `${HELPER_CAPS},discord=1`;

/** What cobalt says about a link it has no service for: the studio then tries the link as a file (section 19). */
/** How much of a saved file's start is read to type it and read its pixel size (a JPEG's frame header can follow a big EXIF/ICC). */
const HEAD_READ_BYTES = 1 << 20;
const DIRECT_LINK_CODES = new Set(["error.api.link.invalid", "error.api.link.unsupported"]);

/** A slideshow or gallery image nobody has asked about for this long is dropped (the helper is freed). */
export const SLIDESHOW_IDLE_MS = 5 * 60_000;
/** One slideshow (or gallery image) job's whole budget (composing and encoding). */
export const SLIDESHOW_TIMEOUT_MS = 10 * 60_000;

// The relay's whole budget for one push (see APNS_TIMEOUT_MS inside createHelper).
export const APNS_DEFAULT_TIMEOUT_MS = 2000;

/**
 * @typedef {{id: string, status: "pending"|"done"|"error", createdAt: number,
 *   dir: string, error?: {code: string}, result?: any,
 *   proc?: import("node:child_process").ChildProcess,
 *   progress?: {phase: "fetching"|"decode"|"pack", total: number|null, frames?: number, framesDir?: string},
 *   fetchProgress?: {stage: "downloading"|"probing", bytes: number, total: number|null,
 *                    item: number|null, itemsDone: number, itemsTotal: number|null},
 *   files?: Map<number, {file: string, thumb: string|null, contentType: string}>,
 *   lead?: number}} Job
 *
 * @typedef {{id: string, kind: "slideshow"|"gallery", status: "pending"|"done"|"error", started: boolean, createdAt: number,
 *   touched: number, dir: string, files: Map<number, string>, sizes: Map<number, number>,
 *   phase: "composing"|"encoding"|null, done: number, total: number,
 *   format?: "mp4"|"webp",
 *   error?: {code: string}, result?: Record<string, unknown>,
 *   proc?: import("node:child_process").ChildProcess}} SlideshowJob  (a slideshow, or a gallery image: 18.11)
 */

/**
 * @param {{
 *   appDir?: string, internalKey?: string, workDir?: string, fetchDir?: string, probeDir?: string,
 *   posterDir?: string, posterTimeoutMs?: number, aboutDir?: string, aboutTimeoutMs?: number,
 *   safetyTimeoutMs?: number, safetyUploadMs?: number,
 *   cobaltOrigin?: string, apiOrigin?: string,
 *   ffmpegTimeoutMs?: number, downloadTimeoutMs?: number, fetchTimeoutMs?: number,
 *   maxFetchBytes?: number, maxJobBytes?: number, keepJobs?: number, jobTtlMs?: number,
 *   slideshowDir?: string, galleryDir?: string, slideshowIdleMs?: number, slideshowTimeoutMs?: number,
 *   probeAV?: (input: string) => Promise<{duration: number|null, width: number|null, height: number|null, hasAudio: boolean}>,
 *   ffmpegPath?: () => string, img2webpPath?: () => string,
 *   probe?: (input: string) => Promise<{duration: number|null, width: number|null, height: number|null}>,
 *   waitForCobalt?: () => Promise<void>,
 *   resolveSource?: typeof resolveSource,
 *   downloadToFile?: typeof downloadToFile,
 *   fetchPolicy?: Parameters<typeof makeSafeFetch>[0], maxSavePixels?: number,
 *   encodeAnimatedWebp?: typeof encodeAnimatedWebp,
 *   apnsOrigin?: (host: string) => string,
 *   apnsTimeoutMs?: number,
 *   discordToken?: string, discordApi?: string, discordHosts?: string[],
 * }} [opts] everything but the paths and the key defaults to the real thing;
 *   tests replace the pieces that need cobalt, the network or ffmpeg.
 */
export function createHelper(opts = {}) {
    const APP_DIR = opts.appDir ?? "/app";
    const INTERNAL_KEY = opts.internalKey ?? "";
    const WORK_DIR = opts.workDir ?? "/tmp/webp";
    const FETCH_DIR = opts.fetchDir ?? "/tmp/fetch";
    const PROBE_DIR = opts.probeDir ?? "/tmp/probe";
    const POSTER_DIR = opts.posterDir ?? "/tmp/poster";
    const ABOUT_DIR = opts.aboutDir ?? "/tmp/about";
    // the whole cut (frames and sound) of one POST /about. Safety clips inside /about use only what is left of this.
    const ABOUT_TIMEOUT_MS = opts.aboutTimeoutMs ?? 150_000;
    // POST /safety kind=clip, after the file is on disk. Not the about budget: a multi-minute decode does not fit in 150 s
    // on the basic instance, and the about probe must not grow to match.
    const SAFETY_TIMEOUT_MS = opts.safetyTimeoutMs ?? SAFETY_ENCODE_MS;
    const SAFETY_UPLOAD_TIMEOUT_MS = opts.safetyUploadMs ?? SAFETY_UPLOAD_MS;
    // one frame out of a local file: a second or two; the budget only stops a hung ffmpeg
    const POSTER_TIMEOUT_MS = opts.posterTimeoutMs ?? 30_000;
    const COBALT = opts.cobaltOrigin ?? COBALT_ORIGIN;
    const FFMPEG_TIMEOUT_MS = opts.ffmpegTimeoutMs ?? 240_000;
    const DOWNLOAD_TIMEOUT_MS = opts.downloadTimeoutMs ?? 120_000;
    // 200 MB over the container's network takes longer than a 720p clip
    const FETCH_TIMEOUT_MS = opts.fetchTimeoutMs ?? 240_000;
    const MAX_FETCH = opts.maxFetchBytes ?? MAX_FETCH_BYTES;
    const MAX_JOB = opts.maxJobBytes ?? MAX_JOB_BYTES;
    const SLIDESHOW_DIR = opts.slideshowDir ?? "/tmp/slideshow";
    const GALLERY_DIR = opts.galleryDir ?? "/tmp/gallery";
    const SLIDESHOW_IDLE = opts.slideshowIdleMs ?? SLIDESHOW_IDLE_MS;
    const SLIDESHOW_TIMEOUT = opts.slideshowTimeoutMs ?? SLIDESHOW_TIMEOUT_MS;
    const KEEP_JOBS = opts.keepJobs ?? 20;
    const JOB_TTL_MS = opts.jobTtlMs ?? 30 * 60_000;
    const apiOrigin = opts.apiOrigin;
    // A Discord bot token (DISCORD_BOT_TOKEN, APP-API-CONTRACT 19.6): with one, a Discord attachment link that has no
    // signature, or whose download is refused, is signed afresh by Discord and saved from that link. Never logged.
    const DISCORD_TOKEN = (opts.discordToken ?? "").trim();
    const DISCORD_API = opts.discordApi;
    const DISCORD_HOSTS = opts.discordHosts;
    const capsHeader = DISCORD_TOKEN ? HELPER_CAPS_DISCORD : HELPER_CAPS;

    const doResolve = opts.resolveSource ?? resolveSource;
    // Everything that is not cobalt's own /tunnel (a redirect or picker item, a direct link) is fetched from a host
    // this code does not control: through the public-only fetch (hop-by-hop redirect checks, resolved-address
    // check, ports 80/443). `fetchPolicy` is for tests only (a local origin).
    const safeFetch = makeSafeFetch(opts.fetchPolicy);
    // A still or gif bigger than this is refused from its header bytes, before any decoder sees it (a 797 KB PNG of
    // 16000x16000 cost ~950 MB to thumbnail, in a 1 GiB container). The gallery's own working ceiling.
    // 64 MP: a 48 MP phone photo (8064x6048) must save; a thumb costs ~3.7 bytes a pixel, so ~240 MB at the cap
    const MAX_SAVE_PIXELS = opts.maxSavePixels ?? 64e6;
    const cobaltOrigin = new URL(COBALT).origin;
    const isOurTunnel = (u) => {
        try {
            const x = new URL(u);
            return x.origin === cobaltOrigin && x.pathname === "/tunnel";
        } catch {
            return false;
        }
    };
    const doDownload =
        opts.downloadToFile ??
        ((o) => downloadToFile(isOurTunnel(o.url) ? o : { ...o, fetchImpl: o.fetchImpl ?? safeFetch }));
    const doEncode = opts.encodeAnimatedWebp ?? encodeAnimatedWebp;
    // where the APNs hosts are reached (tests point this at a local h2c server)
    const apnsOrigin = opts.apnsOrigin ?? ((host) => `https://${host}`);
    // ONE budget for the whole relay (both tries on a stale session): at most 2 s, so the
    // helper always answers before the Durable Object gives up on it (APNS_CALL_MS = 2500
    // in src/apns.ts). A relay that outlived the DO's ceiling could still deliver a push
    // the DO had already written off, and its retry would then duplicate it.
    const APNS_TIMEOUT_MS = Math.min(opts.apnsTimeoutMs ?? APNS_DEFAULT_TIMEOUT_MS, APNS_DEFAULT_TIMEOUT_MS);

    /** @type {Map<string, Job>} insertion order = age */
    const jobs = new Map();
    /** @type {Map<string, Job>} */
    const fetches = new Map();

    /** probes and poster frames in flight (POST /probe, POST /poster): they hold the helper like a job does */
    const probing = new Set();

    /** @type {Map<string, SlideshowJob>} a slideshow holds the helper from its first input until DELETE or idle */
    const slideshows = new Map();
    /** @type {Map<string, SlideshowJob>} a gallery image holds it the same way (APP-API-CONTRACT 18.11) */
    const galleries = new Map();
    const makeMaps = () => [slideshows, galleries];

    const busy = () => {
        reapSlideshows();
        return (
            probing.size > 0 ||
            // a slideshow holds the helper while it is being filled, started and encoded; one that has finished (or
            // failed, a timeout included) stays only to be collected and no longer keeps anything else out
            makeMaps().some((m) => [...m.values()].some((j) => j.status === "pending")) ||
            [...jobs.values(), ...fetches.values()].some((j) => j.status === "pending")
        );
    };

    /** @param {SlideshowJob} job */
    async function dropSlideshow(job) {
        // out of the map first, synchronously: the helper is free as soon as this returns
        const map = job.kind === "gallery" ? galleries : slideshows;
        if (map.get(job.id) === job) map.delete(job.id);
        job.proc?.kill("SIGKILL");
        await rm(job.dir, { recursive: true, force: true }).catch(() => {});
    }

    function reapSlideshows() {
        const now = Date.now();
        for (const job of makeMaps().flatMap((m) => [...m.values()])) {
            if (now - job.touched > SLIDESHOW_IDLE) void dropSlideshow(job);
        }
    }

    /** @param {Map<string, Job>} map @param {Job} job */
    async function drop(map, job) {
        map.delete(job.id);
        job.proc?.kill("SIGKILL");
        await rm(job.dir, { recursive: true, force: true }).catch(() => {});
    }

    function evictOld() {
        const now = Date.now();
        for (const map of [jobs, fetches]) {
            for (const job of [...map.values()]) {
                if (job.status !== "pending" && now - job.createdAt > JOB_TTL_MS) {
                    void drop(map, job);
                }
            }
            for (const job of [...map.values()]) {
                if (map.size <= KEEP_JOBS) break;
                if (job.status !== "pending") void drop(map, job);
            }
        }
    }
    const evictTimer = setInterval(evictOld, 60_000);
    evictTimer.unref();
    const reapTimer = setInterval(reapSlideshows, Math.max(50, Math.min(SLIDESHOW_IDLE / 2, 30_000)));
    reapTimer.unref();

    const waitForCobalt =
        opts.waitForCobalt ??
        (async () => {
            for (let i = 0; i < 120; i++) {
                try {
                    await fetch(`${COBALT}/`, { signal: AbortSignal.timeout(2000) });
                    return;
                } catch {
                    await new Promise((r) => setTimeout(r, 500));
                }
            }
            throw new JobError("error.webp.upstream");
        });

    const ffmpegPath =
        opts.ffmpegPath ??
        (() => {
            if (process.env.FFMPEG_PATH) return process.env.FFMPEG_PATH;
            const req = createRequire(path.join(APP_DIR, "package.json"));
            return req("ffmpeg-static");
        });
    const img2webpPath = opts.img2webpPath ?? (() => process.env.IMG2WEBP_PATH || "img2webp");

    /**
     * What `ffmpeg -i file` says about a file: its stderr (stream info), "" when ffmpeg cannot run.
     * With no output ffmpeg exits 1; that is expected.
     * @param {string} input
     * @returns {Promise<string>}
     */
    const probeRaw = (input) =>
        new Promise((resolve) => {
            const ff = spawn(
                ffmpegPath(),
                ["-nostdin", "-hide_banner", "-protocol_whitelist", "file,pipe", "-i", input],
                { stdio: ["ignore", "ignore", "pipe"] },
            );
            let err = "";
            // The stream info sits in the first lines; keep the head.
            ff.stderr.on("data", (d) => {
                if (err.length < 65536) err += d;
            });
            ffmpegChild = ff;
            const timer = setTimeout(() => ff.kill("SIGKILL"), 15_000);
            const finish = (text) => {
                clearTimeout(timer);
                if (ffmpegChild === ff) ffmpegChild = null;
                resolve(text);
            };
            ff.on("error", () => finish(""));
            ff.on("close", () => finish(err));
        });

    /**
     * Duration, width and height of a video, or nulls when ffmpeg cannot say.
     * @param {string} input
     */
    const probe = opts.probe ?? (async (input) => parseVideoInfo(await probeRaw(input)));

    /** `probe` plus whether there is an audio stream (the slideshow keeps a video's own sound). */
    const probeAV =
        opts.probeAV ??
        (async (input) => {
            const err = await probeRaw(input);
            return { ...parseVideoInfo(err), hasAudio: parseHasAudio(err) };
        });

    // --- WebP jobs ---------------------------------------------------------------

    // The encode half shared by POST /jobs (after cobalt + download) and
    // POST /jobs/upload (after the body landed on disk).
    /** @param {Job} job @param {any} p @param {string} input @param {string | null} srcFilename @param {string} service */
    async function encodeJob(job, p, input, srcFilename, service) {
        const format = p.format && p.format !== "webp" ? p.format : "webp";
        const ext = format === "webm" ? "webm" : format === "prores" ? "mov" : format === "mp4" ? "mp4" : "webp";
        const contentType = format === "webm" ? "video/webm" : format === "prores" ? "video/quicktime" : format === "mp4" ? "video/mp4" : "image/webp";
        job.outName = `out.${ext}`;
        job.contentType = contentType;
        const output = path.join(job.dir, job.outName);
        const framesDir = path.join(job.dir, "frames");
        // the probe is part of "decode": the count is not known until it ends
        job.progress = { phase: "decode", total: null, framesDir };
        const info = await probe(input);
        const plan = planClip({ start: p.start, length: p.length, duration: info.duration });
        if (!plan.ok) throw new JobError(plan.code);
        // The crop (normalized, display orientation) becomes whole even pixels of the size
        // probed here (rotation applied: what ffmpeg's filter graph sees). Too small, or a
        // source whose size ffmpeg could not read, is no render.
        /** @type {import("./crop.js").CropPx | null} */
        let cropPx = null;
        if (p.crop) {
            if (info.width === null || info.height === null) throw new JobError("error.webp.encode_failed");
            cropPx = cropToPixels(p.crop, info.width, info.height);
            if (!cropPx) throw new JobError("error.webp.invalid_params");
        }
        job.progress = { phase: "decode", total: Math.max(1, Math.round(plan.seconds * p.fps)), framesDir };
        if (plan.truncated) {
            console.error(
                `[webp-helper] duration unknown for ${p.id}: encoding at most ${plan.seconds}s`,
            );
        }

        // WebM / ProRes / MP4: one ffmpeg of the same window. The animated WebP stays
        // PNG frames then img2webp (section 66).
        if (format !== "webp") {
            await runProcess({
                bin: ffmpegPath(),
                args: buildKeyedExportArgs({
                    input,
                    output,
                    start: p.start,
                    length: plan.seconds,
                    width: p.width,
                    fps: p.fps,
                    format,
                    crop: cropPx,
                    ...(p.key ? { key: p.key } : {}),
                    ...(p.background ? { background: p.background } : {}),
                }),
                timeoutMs: FFMPEG_TIMEOUT_MS,
                label: "ffmpeg",
                onChild: (c) => {
                    job.proc = c;
                },
            });
            await rm(input, { force: true });
            const { size } = await stat(output);
            if (size > MAX_OUTPUT_BYTES) throw new JobError("error.webp.too_large");
            const base = (srcFilename || "").replace(/\.[^.]*$/, "");
            const scaledW = info.width ? Math.min(p.width, info.width) : p.width;
            const scaledH = info.width && info.height ? Math.max(2, Math.round((scaledW * info.height) / info.width / 2) * 2) : 0;
            job.result = {
                bytes: size,
                width: scaledW,
                height: scaledH,
                seconds: plan.seconds,
                filename: `${base || "cobalt"}.${ext}`,
                contentType,
                service,
            };
            job.status = "done";
            return;
        }

        // ffmpeg -> PNG frames -> img2webp with forced keyframes (frames dir is
        // removed by encodeAnimatedWebp, success or failure); one 240 s budget.
        const enc = await doEncode({
            ffmpegBin: ffmpegPath(),
            img2webpBin: img2webpPath(),
            input,
            output,
            framesDir,
            start: p.start,
            length: plan.seconds,
            width: p.width,
            fps: p.fps,
            quality: p.quality,
            crop: cropPx,
            ...(p.key ? { key: p.key } : {}),
            ...(p.background ? { background: p.background } : {}),
            timeoutMs: FFMPEG_TIMEOUT_MS,
            onChild: (c) => {
                job.proc = c;
            },
            onPhase: (phase, info) => {
                if (phase === "decode") {
                    job.progress = { phase: "decode", total: info.total ?? job.progress?.total ?? null, framesDir };
                } else {
                    job.progress = { phase: "pack", total: info.frames ?? null, frames: info.frames, framesDir };
                }
            },
        });
        console.error(
            `[webp-helper] ${p.id}: ${enc.frames} frames, ${enc.frameBytes} bytes of PNG on disk at peak`,
        );
        await rm(input, { force: true });

        const { size } = await stat(output);
        if (size > MAX_OUTPUT_BYTES) throw new JobError("error.webp.too_large");

        const webp = parseWebp(await readFile(output));
        if (!webp) throw new JobError("error.webp.encode_failed");
        const base = (srcFilename || "").replace(/\.[^.]*$/, "");
        job.result = {
            bytes: size,
            width: webp.width || p.width,
            height: webp.height || 0,
            seconds: webp.frames ? Math.round(webp.durationMs / 100) / 10 : plan.seconds,
            filename: `${base || "cobalt"}.webp`,
            service,
        };
        job.status = "done";
    }

    /** @param {Job} job @param {Error} e */
    async function failJob(job, e) {
        if (!(e instanceof JobError)) console.error("[webp-helper] job failed:", e);
        // files first, then the status: a poller that sees "error" can rely on
        // the directory being gone (the job stays pending, i.e. busy, meanwhile)
        await rm(job.dir, { recursive: true, force: true }).catch(() => {});
        job.error = {
            code: e instanceof JobError ? e.code : "error.webp.encode_failed",
        };
        job.status = "error";
    }

    /** @param {Job} job @param {any} p */
    async function runJob(job, p) {
        const input = path.join(job.dir, "in");
        job.progress = { phase: "fetching", total: null };
        try {
            await mkdir(job.dir, { recursive: true });
            await waitForCobalt();

            const src = await doResolve({
                url: p.url,
                internalKey: INTERNAL_KEY,
                origin: COBALT,
                apiOrigin,
                signal: AbortSignal.timeout(60_000),
            });

            await doDownload({
                url: src.url,
                dest: input,
                signal: AbortSignal.timeout(DOWNLOAD_TIMEOUT_MS),
            });

            await encodeJob(job, p, input, src.filename, serviceFromUrl(p.url));
        } catch (e) {
            await failJob(job, /** @type {Error} */ (e));
        }
    }

    // --- studio fetches -----------------------------------------------------------

    /**
     * One 480 px JPEG thumb of a saved photo. Best effort: false when ffmpeg cannot read it
     * (a HEIC without a decoder): the photo is saved all the same.
     * @param {string} input @param {string} output
     */
    async function makeThumb(input, output) {
        try {
            await runProcess({
                bin: ffmpegPath(),
                args: buildPosterArgs({ input, output, side: THUMB_MAX_SIDE }),
                timeoutMs: POSTER_TIMEOUT_MS,
                label: "thumb",
            });
        } catch {
            await rm(output, { force: true }).catch(() => {});
            return false;
        }
        return ((await stat(output).catch(() => null))?.size ?? 0) > 0;
    }

    /**
     * Downloads one file to `input`, types it by its bytes and probes it. A still image (jpeg png
     * webp heic) keeps its real type, `duration: null`, and gets a thumb at `thumbOut`; a GIF is
     * `image/gif`; everything else is a video, as it has always been (it must have a video stream).
     * With `direct` (a pasted link to a file, section 19) no service vouches for the file, so its bytes must: a
     * still or a GIF by `sniffType`, a video only when `sniffVideo` knows its container (mp4/mov/m4v/webm/mkv) AND
     * it has a video stream; anything else is `error.webp.bad_source`. A video's extension then comes from the bytes.
     * @param {Job} job
     * @param {{url: string, input: string, thumbOut: string, filename: string | null, maxBytes: number,
     *          index: number, itemsDone: number, direct?: boolean}} o
     */
    async function fetchOne(job, o) {
        /** @type {string | null} */
        let contentType = null;
        const progress = (stage, bytes, total) => {
            job.fetchProgress = {
                stage,
                bytes,
                total,
                item: o.index,
                itemsDone: o.itemsDone,
                itemsTotal: job.fetchProgress?.itemsTotal ?? null,
            };
        };
        progress("downloading", 0, null);
        const bytes = await doDownload({
            url: o.url,
            dest: o.input,
            maxBytes: o.maxBytes,
            signal: AbortSignal.timeout(FETCH_TIMEOUT_MS),
            // a direct link's first bytes must be an image or a known video container, or the download stops there
            acceptHead: o.direct ? directHeadOk : undefined,
            onResponse: (res) => {
                contentType = res.headers.get("content-type");
            },
            onProgress: (done, total) => progress("downloading", done, total),
        });

        progress("probing", bytes, null);
        const head = await readHead(o.input, HEAD_READ_BYTES);
        const sniffed = sniffType(head);
        if (sniffed) {
            // every still and gif (a direct link, a picker or gallery photo): the size from the header bytes, before ffmpeg
            const dims = imageDimensions(head);
            if (dims && dims.width * dims.height > MAX_SAVE_PIXELS) throw new JobError("error.webp.too_large");
            // a direct link has no service to vouch for it: a header that does not say its size is not an image
            if (!dims && o.direct) throw new JobError("error.webp.bad_source");
        }
        const container = o.direct && !sniffed ? sniffVideo(head) : null;
        if (o.direct && !sniffed && !container) throw new JobError("error.webp.bad_source");
        const info = await probe(o.input);
        if (sniffed?.type === "image") {
            // a still: its type comes from its bytes, never from what cobalt or the CDN called it.
            // A jpeg, png or webp that ffmpeg cannot size is broken; a HEIC may just lack a decoder.
            if (sniffed.ext !== "heic" && (info.width === null || info.height === null)) {
                throw new JobError("error.webp.bad_source");
            }
            const thumb = await makeThumb(o.input, o.thumbOut);
            return {
                bytes,
                contentType: sniffed.contentType,
                ext: sniffed.ext,
                duration: null,
                width: info.width,
                height: info.height,
                thumb,
            };
        }
        // no video stream: audio or a broken file is no use here
        if (info.width === null || info.height === null) throw new JobError("error.webp.bad_source");
        // a real GIF is labelled as one (the studio already takes `image/gif` from uploads),
        // not as an mp4 that no video player can open
        const gif = sniffed?.type === "gif";
        const ext = gif ? "gif" : container ? container.ext : videoExt({ contentType, filename: o.filename });
        return {
            bytes,
            contentType: gif ? "image/gif" : VIDEO_TYPES[ext],
            ext,
            duration: info.duration,
            width: info.width,
            height: info.height,
            thumb: false,
        };
    }

    /**
     * A freshly signed copy of a Discord attachment link that still passes the public-URL rule, or null.
     * @param {URL} u
     */
    async function refreshDiscord(u) {
        const fresh = await refreshDiscordUrl(u, {
            token: DISCORD_TOKEN,
            apiBase: DISCORD_API,
            hosts: DISCORD_HOSTS,
            signal: AbortSignal.timeout(FETCH_TIMEOUT_MS),
        });
        if (!fresh || !checkPublicUrl(fresh, opts.fetchPolicy)) return null;
        console.log("[webp-helper] discord link refreshed", logUrl(fresh));
        return fresh;
    }

    /** @param {Job} job @param {{id: string, url: string, items?: "all"|"first-video"|number[], item_count?: number}} p */
    async function runFetch(job, p) {
        job.fetchProgress = { stage: "downloading", bytes: 0, total: null, item: null, itemsDone: 0, itemsTotal: null };
        const nn = (i) => String(i).padStart(2, "0");
        // set when cobalt had no service for the link and the link itself is being tried as a file (section 19):
        // whatever then goes wrong ends with cobalt's own error, as it always did
        /** @type {JobError | null} */
        let directOriginal = null;
        // a direct Discord attachment link that may still be refreshed once if its download is refused (19.6)
        /** @type {URL | null} */
        let discordRetry = null;
        try {
            await mkdir(job.dir, { recursive: true });
            await waitForCobalt();

            /** @type {Awaited<ReturnType<typeof resolveSource>> & {direct?: boolean}} */
            let src;
            try {
                src = await doResolve({
                    url: p.url,
                    internalKey: INTERNAL_KEY,
                    origin: COBALT,
                    apiOrigin,
                    signal: AbortSignal.timeout(60_000),
                    picker: true,
                });
            } catch (e) {
                const u = e instanceof JobError && DIRECT_LINK_CODES.has(e.code) ? checkPublicUrl(p.url, opts.fetchPolicy) : null;
                if (!u) throw e;
                // a pasted link to a media file: the file is the one item. Host and path only in the log.
                directOriginal = /** @type {JobError} */ (e);
                console.log("[webp-helper] direct link", logUrl(p.url));
                let url = u.toString();
                if (DISCORD_TOKEN && isDiscordAttachment(u, DISCORD_HOSTS)) {
                    // an unsigned link is refused by Discord whatever asks for it: refresh it first (one try);
                    // a signed one is downloaded as it is and refreshed only when Discord refuses it
                    if (hasDiscordSignature(u)) discordRetry = u;
                    else url = (await refreshDiscord(u)) ?? url;
                }
                src = { url, filename: filenameFromUrl(u), direct: true };
            }

            // A plain answer (tunnel / redirect) is a picker of one of unknown type. The count the
            // client saw must be the count here, or the indices would name the wrong items.
            const picker = Array.isArray(src.picker) ? src.picker : null;
            const entries = picker ?? [{ i: 0, type: null, url: src.url }];
            if (p.item_count !== undefined && p.item_count !== entries.length) {
                throw new JobError("error.studio.gallery_changed");
            }
            // a client that sent no `items` and a photo-only picker of 2+ saves it whole (18.9)
            const items = effectiveItems(entries, p.items);
            const sel = selectPickerItems(entries, items);
            if (!sel.ok) throw new JobError(sel.code);
            const service = serviceFromUrl(p.url);
            const title = picker ? null : titleFromFilename(src.filename);
            const pickerCount = picker ? entries.length : null;
            job.files = new Map();
            job.fetchProgress = { ...job.fetchProgress, itemsTotal: sel.indices.length };

            // `items` absent, "first-video", or a link that is not a picker at all ("all" on a plain video):
            // one file, exactly today's job and answer (no `items` list, so the API stores `originals/<sid>.<ext>`)
            if (items === undefined || items === "first-video" || !picker) {
                // one file: today's job (a one-item picker included)
                const index = sel.indices[0];
                const e = entries[index];
                if (!e.url) throw new JobError("error.webp.bad_source");
                const input = path.join(job.dir, "in");
                const thumbOut = path.join(job.dir, "thumb.jpg");
                const one = (/** @type {string} */ url) =>
                    fetchOne(job, {
                        url,
                        input,
                        thumbOut,
                        filename: src.filename,
                        maxBytes: MAX_FETCH,
                        index,
                        itemsDone: 0,
                        direct: src.direct,
                    });
                const retry = discordRetry;
                const r = await one(e.url).catch(async (err) => {
                    // an expired signature: Discord answers 403/404. Ask for a new one and try once more.
                    if (!retry || !(err instanceof JobError) || !DISCORD_REFUSED.has(/** @type {any} */ (err).status)) throw err;
                    const fresh = await refreshDiscord(retry);
                    if (!fresh) throw err;
                    return one(fresh);
                });
                job.files.set(index, { file: input, thumb: r.thumb ? thumbOut : null, contentType: r.contentType });
                job.lead = index;
                job.result = {
                    bytes: r.bytes,
                    contentType: r.contentType,
                    ext: r.ext,
                    duration: r.duration,
                    width: r.width,
                    height: r.height,
                    title,
                    service,
                    picker_count: pickerCount,
                    // the link was a file, not a post: the Durable Object keeps it without its query (section 19.2)
                    ...(src.direct ? { direct: true } : {}),
                };
                job.status = "done";
                return;
            }

            // several (or "all", or "first-video"): one after another, a failed item recorded
            /** @type {any[]} */
            const list = [];
            let total = 0;
            for (const index of sel.indices) {
                const e = entries[index];
                const input = path.join(job.dir, `item-${nn(index)}`);
                const thumbOut = path.join(job.dir, `thumb-${nn(index)}.jpg`);
                try {
                    if (!e.url) throw new JobError("error.webp.bad_source");
                    const room = MAX_JOB - total;
                    if (room <= 0) throw new JobError("error.webp.too_large");
                    const r = await fetchOne(job, {
                        url: e.url,
                        input,
                        thumbOut,
                        filename: src.filename,
                        maxBytes: Math.min(MAX_FETCH, room),
                        index,
                        itemsDone: list.length,
                    });
                    total += r.bytes;
                    job.files.set(index, { file: input, thumb: r.thumb ? thumbOut : null, contentType: r.contentType });
                    list.push({ i: index, status: "done", ...r });
                } catch (err) {
                    if (!(err instanceof JobError)) console.error("[webp-helper] fetch item failed:", err);
                    await rm(input, { force: true }).catch(() => {});
                    await rm(thumbOut, { force: true }).catch(() => {});
                    list.push({
                        i: index,
                        status: "error",
                        code: err instanceof JobError ? studioCode(err.code) : "error.webp.download_failed",
                    });
                }
            }
            const done = list.filter((it) => it.status === "done");
            // the job fails only when nothing was saved, with the first item's code
            if (done.length === 0) throw new JobError(list[0].code);
            const lead = done.find((it) => it.contentType.startsWith("video/")) ?? done[0];
            job.lead = lead.i;
            job.result = {
                bytes: lead.bytes,
                contentType: lead.contentType,
                ext: lead.ext,
                duration: lead.duration,
                width: lead.width,
                height: lead.height,
                title,
                service,
                picker_count: pickerCount,
                items: list,
            };
            job.status = "done";
        } catch (e) {
            if (directOriginal) {
                // a file bigger than the cap says so; every other reason (refused host, html, json, a file that is
                // no image or video, a download that failed) is the answer cobalt gave for the link
                const tooLarge = e instanceof JobError && e.code === "error.webp.too_large";
                console.log("[webp-helper] direct link failed:", e instanceof JobError ? e.code : "error", logUrl(p.url));
                e = tooLarge ? e : directOriginal;
            }
            const code = e instanceof JobError ? studioCode(e.code) : "error.webp.download_failed";
            if (!directOriginal && !(e instanceof JobError)) console.error("[webp-helper] fetch failed:", e);
            await rm(job.dir, { recursive: true, force: true }).catch(() => {});
            job.error = { code };
            job.status = "error";
        }
    }

    // --- HTTP ---------------------------------------------------------------------

    /** @param {http.ServerResponse} res @param {number} code @param {unknown} obj */
    const send = (res, code, obj) => {
        const body = JSON.stringify(obj);
        res.writeHead(code, {
            "content-type": "application/json",
            "content-length": Buffer.byteLength(body),
        });
        res.end(body);
    };
    /**
     * @param {string} errCode
     * @param {string} [detail]
     */
    const errorBody = (errCode, detail) => {
        const error = { code: errCode };
        const clean = typeof detail === "string" ? prepDetail(detail) : "";
        if (clean) error.detail = clean;
        return { status: "error", error };
    };
    /** @param {http.ServerResponse} res @param {number} code @param {string} errCode @param {string} [detail] */
    const fail = (res, code, errCode, detail) => send(res, code, errorBody(errCode, detail));

    // Answer without reading the request body (busy, too large, bad params): the
    // response goes out with `connection: close`, then the socket is torn down
    // so an in-flight upload stops instead of being drained.
    /** @param {http.IncomingMessage} req @param {http.ServerResponse} res @param {number} code @param {string} errCode @param {string} [detail] */
    function failAndClose(req, res, code, errCode, detail) {
        const body = JSON.stringify(errorBody(errCode, detail));
        res.writeHead(code, {
            "content-type": "application/json",
            "content-length": Buffer.byteLength(body),
            connection: "close",
        });
        res.end(body, () => req.destroy());
    }

    /** @param {http.IncomingMessage} req */
    function readBody(req, limit = 8192) {
        return new Promise((resolve, reject) => {
            let n = 0;
            const chunks = [];
            req.on("data", (c) => {
                n += c.length;
                if (n > limit) {
                    reject(new Error("too large"));
                    req.destroy();
                } else chunks.push(c);
            });
            req.on("end", () => resolve(Buffer.concat(chunks).toString("utf8")));
            req.on("error", reject);
        });
    }

    /** @param {http.IncomingMessage} req @param {http.ServerResponse} res @param {URL} url */
    async function handleUpload(req, res, url) {
        if (req.method !== "POST") return fail(res, 405, "error.webp.bad_request");
        const q = url.searchParams;
        const id = q.get("id") ?? "";
        const enc = validateEncodeFields(
            {
                start: q.get("start") ?? 0,
                length: q.get("length"),
                width: q.get("width"),
                fps: q.get("fps") ?? 15,
                quality: q.get("quality"),
                crop: q.get("crop"),
            },
            // the DO limits studio clips itself (0.5 s to 10 s)
            { minLength: 0.5 },
        );
        if (!ID_RE.test(id) || !enc) return failAndClose(req, res, 400, "error.webp.invalid_params");
        if (busy() || jobs.has(id)) return failAndClose(req, res, 429, "error.webp.busy");

        const declared = Number(req.headers["content-length"]);
        if (Number.isFinite(declared) && declared > MAX_FETCH) {
            return failAndClose(req, res, 413, "error.webp.too_large");
        }

        /** @type {Job} */
        const job = {
            id,
            status: "pending",
            createdAt: Date.now(),
            dir: path.join(WORK_DIR, id),
        };
        jobs.set(id, job);
        evictOld();
        const p = { id, ...enc };
        const input = path.join(job.dir, "in");

        // The request body goes straight to disk (a local file: moov-at-end
        // mp4s need seeking), refusing anything over the cap.
        let n = 0;
        const counter = new Transform({
            transform(chunk, _e, cb) {
                n += chunk.length;
                if (n > MAX_FETCH) cb(new JobError("error.webp.too_large"));
                else cb(null, chunk);
            },
        });
        try {
            await mkdir(job.dir, { recursive: true });
            await pipeline(req, counter, createWriteStream(input));
            if (n === 0) throw new JobError("error.webp.bad_source");
        } catch (e) {
            const code = e instanceof JobError ? e.code : "error.webp.download_failed";
            await drop(jobs, job);
            if (!res.headersSent && !res.destroyed) {
                return failAndClose(req, res, code === "error.webp.too_large" ? 413 : 400, code);
            }
            return;
        }

        send(res, 202, { status: "pending", id });
        void encodeJob(job, p, input, null, "studio").catch((e) => failJob(job, e));
    }

    // POST /probe?id=: the body goes to disk, ffmpeg reads the stream info, the
    // file is deleted. One request, one answer (the caller awaits it; a probe of
    // a stored upload is a few seconds at most).
    /** @param {http.IncomingMessage} req @param {http.ServerResponse} res @param {URL} url */
    async function handleProbe(req, res, url) {
        if (req.method !== "POST") return fail(res, 405, "error.webp.bad_request");
        const id = url.searchParams.get("id") ?? "";
        if (!ID_RE.test(id)) return failAndClose(req, res, 400, "error.webp.invalid_params");
        if (busy()) return failAndClose(req, res, 429, "error.webp.busy");

        const declared = Number(req.headers["content-length"]);
        if (Number.isFinite(declared) && declared > MAX_FETCH) {
            return failAndClose(req, res, 413, "error.studio.too_large");
        }

        probing.add(id);
        const dir = path.join(PROBE_DIR, id);
        const input = path.join(dir, "in");
        let n = 0;
        const counter = new Transform({
            transform(chunk, _e, cb) {
                n += chunk.length;
                if (n > MAX_FETCH) cb(new JobError("error.studio.too_large"));
                else cb(null, chunk);
            },
        });
        /** @type {{duration: number|null, width: number|null, height: number|null} | null} */
        let info = null;
        let code = "";
        try {
            await mkdir(dir, { recursive: true });
            await pipeline(req, counter, createWriteStream(input));
            if (n === 0) throw new JobError("error.studio.not_video");
            info = await probe(input);
            // no video stream: audio, a document or a broken file is no use here
            if (info.width === null || info.height === null) {
                info = null;
                throw new JobError("error.studio.not_video");
            }
        } catch (e) {
            code = e instanceof JobError ? e.code : "error.studio.upload_failed";
            if (!(e instanceof JobError)) console.error("[webp-helper] probe failed:", e);
        }
        // files first, then the answer (and the helper stays busy until both):
        // whoever sees the answer can rely on the directory being gone
        await rm(dir, { recursive: true, force: true }).catch(() => {});
        probing.delete(id);
        if (res.headersSent || res.destroyed) return;
        if (info) return send(res, 200, info);
        return failAndClose(
            req,
            res,
            code === "error.studio.too_large" ? 413 : code === "error.studio.not_video" ? 400 : 502,
            code,
        );
    }

    // POST /poster?id=: the body goes to disk, ffmpeg writes one JPEG frame, the file is
    // deleted, and the JPEG is the answer (a few tens of KB). One request, one answer; the
    // helper is busy until the directory is gone (like /probe). A frame past the end of a
    // clip that reports a longer duration than it has is retried at the very start.
    /** @param {http.IncomingMessage} req @param {http.ServerResponse} res @param {URL} url */
    async function handlePoster(req, res, url) {
        if (req.method !== "POST") return fail(res, 405, "error.webp.bad_request");
        const id = url.searchParams.get("id") ?? "";
        if (!ID_RE.test(id)) return failAndClose(req, res, 400, "error.webp.invalid_params");
        if (busy()) return failAndClose(req, res, 429, "error.webp.busy");

        const declared = Number(req.headers["content-length"]);
        if (Number.isFinite(declared) && declared > MAX_FETCH) {
            return failAndClose(req, res, 413, "error.studio.too_large");
        }

        probing.add(id);
        const dir = path.join(POSTER_DIR, id);
        const input = path.join(dir, "in");
        const output = path.join(dir, "poster.jpg");
        let n = 0;
        const counter = new Transform({
            transform(chunk, _e, cb) {
                n += chunk.length;
                if (n > MAX_FETCH) cb(new JobError("error.studio.too_large"));
                else cb(null, chunk);
            },
        });
        /** @param {number | null} at null = no seek (an image) */
        const frame = async (at) => {
            await rm(output, { force: true });
            try {
                await runProcess({
                    bin: ffmpegPath(),
                    args: buildPosterArgs({ input, output, at }),
                    timeoutMs: POSTER_TIMEOUT_MS,
                    label: `poster ${id}`,
                });
            } catch (e) {
                // a timeout is final; any other failure may just be a seek past the end
                if (e instanceof JobError && e.code === "error.webp.timeout") throw e;
                return false;
            }
            return (await stat(output).catch(() => null))?.size > 0;
        };
        /** @type {Buffer | null} */
        let jpeg = null;
        let code = "";
        try {
            await mkdir(dir, { recursive: true });
            await pipeline(req, counter, createWriteStream(input));
            if (n === 0) throw new JobError("error.studio.not_video");
            let made;
            if (sniffType(await readHead(input, 12))?.type === "image") {
                // a picture has one frame, frame 0: no seek (a 0.004 s seek past it writes nothing)
                made = await frame(null);
            } else {
                const info = await probe(input);
                // no video stream: audio, a document or a broken file has no frame to show
                if (info.width === null || info.height === null) throw new JobError("error.studio.not_video");
                const at = posterTime(info.duration);
                made = await frame(at);
                if (!made && at > 0) made = await frame(0);
            }
            if (!made) throw new JobError("error.poster.failed");
            const { size } = await stat(output);
            if (size > MAX_POSTER_BYTES) throw new JobError("error.poster.failed");
            jpeg = await readFile(output);
        } catch (e) {
            code = e instanceof JobError ? e.code : "error.studio.upload_failed";
            if (code === "error.webp.timeout") code = "error.poster.failed";
            if (!(e instanceof JobError)) console.error("[webp-helper] poster failed:", e);
        }
        // files first, then the answer (and the helper stays busy until both)
        await rm(dir, { recursive: true, force: true }).catch(() => {});
        probing.delete(id);
        if (res.headersSent || res.destroyed) return;
        if (jpeg) {
            res.writeHead(200, { "content-type": "image/jpeg", "content-length": jpeg.length });
            return void res.end(jpeg);
        }
        return failAndClose(
            req,
            res,
            code === "error.studio.too_large"
                ? 413
                : code === "error.studio.not_video"
                  ? 400
                  : code === "error.poster.failed"
                    ? 422
                    : 502,
            code,
        );
    }

    /** @type {import("node:child_process").ChildProcess | null} */
    let ffmpegChild = null;
    // The client going away (the worker gave up, or the container fetch was aborted) must not leave ffmpeg
    // running and the helper busy. One job at a time, so one child is enough. probeRaw and the clip encode both
    // publish their child here.
    const killFfmpeg = () => {
        const child = ffmpegChild;
        if (child && child.exitCode === null && !child.killed) child.kill("SIGKILL");
    };
    /**
     * Stop ffmpeg if the client leaves before the response is finished.
     * @param {http.IncomingMessage} req
     * @param {http.ServerResponse} res
     */
    function watchClient(req, res) {
        const onGone = () => {
            if (!res.writableEnded) killFfmpeg();
        };
        req.on("aborted", onGone);
        res.on("close", onGone);
        return () => {
            req.off("aborted", onGone);
            res.off("close", onGone);
        };
    }

    /**
     * ffmpeg with its stderr kept (the head and the tail: volumedetect prints at the end), inside `timeoutMs`.
     * Resolves with the exit code (null: killed) and the stderr.
     * @param {string[]} args @param {number} timeoutMs
     * @returns {Promise<{code: number | null, stderr: string, timedOut: boolean}>}
     */
    const runFfmpegCapture = (args, timeoutMs) =>
        new Promise((resolve) => {
            if (!(timeoutMs > 0)) return resolve({ code: null, stderr: "", timedOut: true });
            let child;
            try {
                child = spawn(ffmpegPath(), args, { stdio: ["ignore", "ignore", "pipe"] });
            } catch {
                return resolve({ code: null, stderr: "", timedOut: false });
            }
            ffmpegChild = child;
            let err = "";
            child.stderr?.on("data", (d) => {
                err = (err + d).slice(-16384);
            });
            let timedOut = false;
            let settled = false;
            const timer = setTimeout(() => {
                timedOut = true;
                child.kill("SIGKILL");
            }, timeoutMs);
            const finish = (code) => {
                if (settled) return;
                settled = true;
                clearTimeout(timer);
                if (ffmpegChild === child) ffmpegChild = null;
                resolve({ code, stderr: err, timedOut });
            };
            child.on("error", () => finish(null));
            child.on("close", (code) => finish(code));
        });

    // The Clef clip: at most two mp4s covering the whole duration (section 51.2). Throws error.about.failed.
    /** @param {string} input @param {string} dir @param {number | null} duration @param {number} deadline */
    async function cutSafetyClips(input, dir, duration, deadline) {
        const plan = safetyPlan(duration);
        /** @type {string[]} */
        const clips = [];
        for (let i = 0; i < plan.parts.length; i++) {
            const part = plan.parts[i];
            const output = path.join(dir, `safety-${i + 1}.mp4`);
            const r = await runFfmpegCapture(
                buildSafetyClipArgs({ input, output, start: part.start, duration: part.duration, setpts: part.setpts }),
                Math.max(1, deadline - Date.now()),
            );
            if (r.timedOut) throw new JobError("error.about.failed", "safety prep timed out");
            const size = (await stat(output).catch(() => null))?.size ?? 0;
            if (size > SAFETY_MAX_CLIP_BYTES) throw new JobError("error.about.failed", "safety clip too large");
            if (r.code !== 0 || size <= 32) throw new JobError("error.about.failed", "safety clip encode failed");
            clips.push((await readFile(output)).toString("base64"));
        }
        return clips;
    }

    // The first 300 s of sound, or `reuse` when the probe's MP3 is already within that cap.
    /** @param {string} input @param {string} dir @param {number} deadline @param {string | null} reuse */
    async function cutSafetyAudio(input, dir, deadline, reuse) {
        if (reuse) return reuse;
        const output = path.join(dir, "safety-audio.mp3");
        const r = await runFfmpegCapture(buildSafetyAudioArgs({ input, output }), Math.max(1, deadline - Date.now()));
        if (r.timedOut) throw new JobError("error.about.failed", "safety prep timed out");
        const size = (await stat(output).catch(() => null))?.size ?? 0;
        if (r.code !== 0 || size <= 0) return null;
        return (await readFile(output)).toString("base64");
    }

    // POST /about?id=: the body goes to disk, ffmpeg cuts the frames, the sound and the safety clip, everything is
    // deleted, and the answer is JSON. One request, one answer; the helper is busy until the directory is gone.
    /** @param {http.IncomingMessage} req @param {http.ServerResponse} res @param {URL} url */
    async function handleAbout(req, res, url) {
        if (req.method !== "POST") return fail(res, 405, "error.webp.bad_request");
        const id = url.searchParams.get("id") ?? "";
        if (!ID_RE.test(id)) return failAndClose(req, res, 400, "error.webp.invalid_params");
        if (busy()) return failAndClose(req, res, 429, "error.webp.busy");

        const declared = Number(req.headers["content-length"]);
        if (Number.isFinite(declared) && declared > MAX_FETCH) {
            return failAndClose(req, res, 413, "error.studio.too_large");
        }

        probing.add(id);
        const unwatch = watchClient(req, res);
        const dir = path.join(ABOUT_DIR, id);
        const input = path.join(dir, "in");
        let n = 0;
        const counter = new Transform({
            transform(chunk, _e, cb) {
                n += chunk.length;
                if (n > MAX_FETCH) cb(new JobError("error.studio.too_large"));
                else cb(null, chunk);
            },
        });
        /** @type {{frames: string[], audio: string | null, duration: number | null} | null} */
        let answer = null;
        let code = "";
        try {
            await mkdir(dir, { recursive: true });
            await pipeline(req, counter, createWriteStream(input));
            if (n === 0) throw new JobError("error.studio.not_video");
            const deadline = Date.now() + ABOUT_TIMEOUT_MS;
            const info = await probeAV(input);
            if (info.width === null || info.height === null) throw new JobError("error.studio.not_video");

            /** @type {string[]} */
            const frames = [];
            let triedStart = false;
            for (const [i, at] of aboutTimes(info.duration).entries()) {
                const output = path.join(dir, `frame-${i + 1}.jpg`);
                const cut = async (t) => {
                    const r = await runFfmpegCapture(buildPosterArgs({ input, output, at: t, side: ABOUT_FRAME_SIDE }), deadline - Date.now());
                    if (r.timedOut) throw new JobError("error.about.failed");
                    const size = (await stat(output).catch(() => null))?.size ?? 0;
                    return r.code === 0 && size > 0 && size <= MAX_POSTER_BYTES;
                };
                let made = await cut(at);
                // a seek past the end of a clip that reports a longer duration than it has: the very start, once
                if (!made && at > 0 && !triedStart) {
                    triedStart = true;
                    made = await cut(0);
                }
                if (made) frames.push((await readFile(output)).toString("base64"));
            }
            if (frames.length === 0) throw new JobError("error.about.failed");

            /** @type {string | null} */
            let audio = null;
            /** @type {{ integrated_lufs: number, true_peak_dbtp: number, lra_lu: number, threshold_lufs: number, offset_db: number } | null} */
            let loudness = null;
            const fast = url.searchParams.get("fast") === "1";
            if (info.hasAudio) {
                const output = path.join(dir, "audio.mp3");
                const r = await runFfmpegCapture(buildAboutAudioArgs({ input, output }), deadline - Date.now());
                const mean = parseMeanVolume(r.stderr);
                const size = (await stat(output).catch(() => null))?.size ?? 0;
                // silent (or no measurement): no sound worth transcribing
                if (r.code === 0 && size > 0 && mean !== null && mean >= ABOUT_SILENCE_DB) audio = (await readFile(output)).toString("base64");
                // Piggyback EBU R128 Pass 1 loudness measurement while `input` is already on disk (zero extra R2 read).
                // Skipped on fast on-demand probes (the background audio kick still measures it).
                const leftForLoudness = deadline - Date.now();
                if (!fast && leftForLoudness >= 2000) {
                    const lr = await runFfmpegCapture(buildLoudnormMeasureArgs({ input }), Math.min(leftForLoudness, AUDIO_MEASURE_TIMEOUT_MS));
                    const stats = lr.code === 0 ? parseLoudnormStats(lr.stderr) : null;
                    if (stats) {
                        loudness = {
                            integrated_lufs: stats.integrated_lufs,
                            true_peak_dbtp: stats.true_peak_dbtp,
                            lra_lu: stats.lra_lu,
                            threshold_lufs: stats.threshold_lufs,
                            offset_db: stats.offset_db,
                        };
                    }
                }
            } else {
                loudness = { integrated_lufs: -99, true_peak_dbtp: -99, lra_lu: 0, threshold_lufs: -99, offset_db: 0 };
            }
            // Safety uses only the time the about probe has left. It does not extend this request. When the cut
            // does not fit (or `fast=1` asks for quick frames + sound), the frames and sound still succeed and the
            // worker queues a safety job of its own.
            const safetyLeft = Math.min(deadline - Date.now(), SAFETY_TIMEOUT_MS);
            /** @type {string | null} */
            let safetyDeferred = null;
            /** @type {{ clips: string[], audio: string | null } | null} */
            let safety = null;
            if (fast) {
                safetyDeferred = "deferred for fast probe";
            } else if (safetyLeft < 1000) {
                safetyDeferred = "safety prep timed out";
            } else {
                const safetyDeadline = Date.now() + safetyLeft;
                try {
                    const clips = await cutSafetyClips(input, dir, info.duration, safetyDeadline);
                    const safetyAudio = audio
                        ? await cutSafetyAudio(
                              input,
                              dir,
                              safetyDeadline,
                              info.duration != null && info.duration <= SAFETY_AUDIO_SECONDS ? audio : null,
                          )
                        : null;
                    safety = { clips, audio: safetyAudio };
                } catch (e) {
                    if (!(e instanceof JobError) || e.code !== "error.about.failed") throw e;
                    safetyDeferred = e.detail || "safety prep failed";
                }
            }
            answer = {
                frames,
                audio,
                duration: info.duration ?? null,
                ...(loudness ? { loudness } : {}),
                ...(safety ? { safety } : {}),
                ...(safetyDeferred ? { safety_deferred: safetyDeferred } : {}),
            };
        } catch (e) {
            code = e instanceof JobError ? e.code : "error.studio.upload_failed";
            if (code === "error.webp.timeout" || code === "error.webp.encode_failed") code = "error.about.failed";
            if (!(e instanceof JobError)) console.error("[webp-helper] about failed:", e);
        }
        // files first, then the answer (and the helper stays busy until both)
        killFfmpeg();
        unwatch();
        await rm(dir, { recursive: true, force: true }).catch(() => {});
        probing.delete(id);
        if (res.headersSent || res.destroyed) return;
        if (answer) return send(res, 200, answer);
        return failAndClose(
            req,
            res,
            code === "error.studio.too_large" ? 413 : code === "error.studio.not_video" ? 400 : code === "error.about.failed" ? 422 : 502,
            code,
        );
    }

    // POST /audio/measure?id=&target=-14|-16: standalone EBU R128 Pass 1 measurement (used for backfill and
    // direct on-demand measurement when the about probe hasn't run on an item).
    /** @param {http.IncomingMessage} req @param {http.ServerResponse} res @param {URL} url */
    async function handleAudioMeasure(req, res, url) {
        if (req.method !== "POST") return fail(res, 405, "error.webp.bad_request");
        const id = url.searchParams.get("id") ?? "";
        const target = parseAudioTarget(url.searchParams.get("target"));
        if (!ID_RE.test(id) || target === null) return failAndClose(req, res, 400, "error.webp.invalid_params");
        if (busy()) return failAndClose(req, res, 429, "error.webp.busy");
        const declared = Number(req.headers["content-length"]);
        if (Number.isFinite(declared) && declared > MAX_FETCH) return failAndClose(req, res, 413, "error.studio.too_large");

        const key = `am-${id}`;
        probing.add(key);
        const unwatch = watchClient(req, res);
        const dir = path.join(ABOUT_DIR, key);
        const input = path.join(dir, "in");
        let n = 0;
        const counter = new Transform({
            transform(chunk, _e, cb) {
                n += chunk.length;
                if (n > MAX_FETCH) cb(new JobError("error.studio.too_large"));
                else cb(null, chunk);
            },
        });
        /** @type {{ has_audio: boolean, duration: number | null, loudness: { integrated_lufs: number, true_peak_dbtp: number, lra_lu: number, threshold_lufs: number, offset_db: number } } | null} */
        let answer = null;
        let code = "";
        let detail = "";
        try {
            await mkdir(dir, { recursive: true });
            await pipeline(req, counter, createWriteStream(input));
            if (n === 0) throw new JobError("error.studio.not_video");
            const info = await probeAV(input);
            if (!info.hasAudio) {
                answer = {
                    has_audio: false,
                    duration: info.duration ?? null,
                    loudness: { integrated_lufs: -99, true_peak_dbtp: -99, lra_lu: 0, threshold_lufs: -99, offset_db: 0 },
                };
            } else {
                const r = await runFfmpegCapture(buildLoudnormMeasureArgs({ input, target }), AUDIO_MEASURE_TIMEOUT_MS);
                if (r.timedOut) throw new JobError("error.audio.failed", "audio measure timed out");
                const stats = r.code === 0 ? parseLoudnormStats(r.stderr) : null;
                if (!stats) throw new JobError("error.audio.failed", "loudnorm stats missing");
                answer = {
                    has_audio: true,
                    duration: info.duration ?? null,
                    loudness: {
                        integrated_lufs: stats.integrated_lufs,
                        true_peak_dbtp: stats.true_peak_dbtp,
                        lra_lu: stats.lra_lu,
                        threshold_lufs: stats.threshold_lufs,
                        offset_db: stats.offset_db,
                    },
                };
            }
        } catch (e) {
            if (e instanceof JobError) {
                code = e.code;
                detail = e.detail || "";
            } else {
                code = "error.audio.failed";
                console.error("[webp-helper] audio measure failed:", e);
            }
        } finally {
            killFfmpeg();
            unwatch();
            await rm(dir, { recursive: true, force: true }).catch(() => {});
            probing.delete(key);
        }
        if (res.headersSent || res.destroyed) return;
        if (answer) return send(res, 200, answer);
        const status = code === "error.studio.too_large" ? 413 : code === "error.studio.not_video" ? 400 : 422;
        return failAndClose(req, res, status, code, detail);
    }

    // POST /audio/level?id=&target=-14|-16[&mi=&mtp=&mlra=&mthresh=&offset=]: Pass 2 non-destructive leveling.
    // Keeps the video bitstream untouched (`-c:v copy`, falling back to libx264 only when the source codec cannot
    // be muxed into MP4) and applies two-pass loudnorm (running Pass 1 automatically if measured params weren't supplied).
    /** @param {http.IncomingMessage} req @param {http.ServerResponse} res @param {URL} url */
    async function handleAudioLevel(req, res, url) {
        if (req.method !== "POST") return fail(res, 405, "error.webp.bad_request");
        const id = url.searchParams.get("id") ?? "";
        const target = parseAudioTarget(url.searchParams.get("target"));
        if (!ID_RE.test(id) || target === null) return failAndClose(req, res, 400, "error.webp.invalid_params");
        if (busy()) return failAndClose(req, res, 429, "error.webp.busy");
        const declared = Number(req.headers["content-length"]);
        if (Number.isFinite(declared) && declared > MAX_FETCH) return failAndClose(req, res, 413, "error.studio.too_large");

        const optNum = (k) => {
            const raw = url.searchParams.get(k);
            if (raw === null || raw === "") return null;
            const v = Number(raw);
            return Number.isFinite(v) ? v : NaN;
        };
        const qMi = optNum("mi");
        const qMtp = optNum("mtp");
        const qMlra = optNum("mlra");
        const qMthresh = optNum("mthresh");
        const qOffset = optNum("offset");
        if ([qMi, qMtp, qMlra, qMthresh, qOffset].some((v) => Number.isNaN(v))) {
            return failAndClose(req, res, 400, "error.webp.invalid_params");
        }
        /** @type {{ integrated_lufs: number, true_peak_dbtp: number, lra_lu: number, threshold_lufs: number, offset_db: number } | null} */
        let measured =
            qMi !== null && qMtp !== null && qMlra !== null && qMthresh !== null && qOffset !== null
                ? { integrated_lufs: qMi, true_peak_dbtp: qMtp, lra_lu: qMlra, threshold_lufs: qMthresh, offset_db: qOffset }
                : null;

        const key = `al-${id}`;
        probing.add(key);
        const unwatch = watchClient(req, res);
        const dir = path.join(ABOUT_DIR, key);
        const input = path.join(dir, "in");
        const output = path.join(dir, "out.mp4");
        let n = 0;
        const counter = new Transform({
            transform(chunk, _e, cb) {
                n += chunk.length;
                if (n > MAX_FETCH) cb(new JobError("error.studio.too_large"));
                else cb(null, chunk);
            },
        });
        let code = "";
        let detail = "";
        let okOut = false;
        let outSize = 0;
        /** @type {ReturnType<typeof parseLoudnormStats>} */
        let pass2Stats = null;
        /** @type {{ duration: number | null, width: number | null, height: number | null, hasAudio: boolean } | null} */
        let info = null;
        try {
            await mkdir(dir, { recursive: true });
            await pipeline(req, counter, createWriteStream(input));
            if (n === 0) throw new JobError("error.studio.not_video");
            const deadline = Date.now() + AUDIO_LEVEL_TIMEOUT_MS;
            info = await probeAV(input);
            if (!info.hasAudio) throw new JobError("error.audio.no_audio", "video has no audio stream");

            if (!measured) {
                const m = await runFfmpegCapture(buildLoudnormMeasureArgs({ input, target }), Math.min(deadline - Date.now(), AUDIO_MEASURE_TIMEOUT_MS));
                if (m.timedOut) throw new JobError("error.audio.failed", "audio measure timed out");
                const stats = m.code === 0 ? parseLoudnormStats(m.stderr) : null;
                if (!stats) throw new JobError("error.audio.failed", "loudnorm pass 1 failed");
                measured = {
                    integrated_lufs: stats.integrated_lufs,
                    true_peak_dbtp: stats.true_peak_dbtp,
                    lra_lu: stats.lra_lu,
                    threshold_lufs: stats.threshold_lufs,
                    offset_db: stats.offset_db,
                };
            }
            if (measured.integrated_lufs <= AUDIO_SILENCE_LUFS) {
                throw new JobError("error.audio.silent", "audio track is silent");
            }

            let r = await runFfmpegCapture(buildLoudnormLevelArgs({ input, output, target, measured, reencodeVideo: false }), deadline - Date.now());
            if (r.timedOut) throw new JobError("error.audio.failed", "audio level timed out");
            outSize = (await stat(output).catch(() => null))?.size ?? 0;
            // Fallback: exotic video codecs (e.g. VP8/Theora in WebM) cannot be stream-copied into MP4.
            if (r.code !== 0 || outSize <= 32) {
                await rm(output, { force: true }).catch(() => {});
                r = await runFfmpegCapture(buildLoudnormLevelArgs({ input, output, target, measured, reencodeVideo: true }), deadline - Date.now());
                if (r.timedOut) throw new JobError("error.audio.failed", "audio level timed out");
                outSize = (await stat(output).catch(() => null))?.size ?? 0;
            }
            if (r.code !== 0 || outSize <= 32) throw new JobError("error.audio.failed", "loudnorm pass 2 failed");
            if (outSize > MAX_FETCH) throw new JobError("error.studio.too_large", "leveled output too large");
            pass2Stats = parseLoudnormStats(r.stderr);
            okOut = true;
            if (!res.headersSent && !res.destroyed) {
                /** @type {Record<string, string | number>} */
                const headers = {
                    "content-type": "video/mp4",
                    "content-length": outSize,
                    "x-audio-input-lufs": String(measured.integrated_lufs),
                    "x-audio-input-tp": String(measured.true_peak_dbtp),
                    "x-audio-input-lra": String(measured.lra_lu),
                    "x-audio-input-thresh": String(measured.threshold_lufs),
                    "x-audio-offset": String(measured.offset_db),
                    "x-audio-target-lufs": String(target),
                };
                if (pass2Stats?.output_lufs !== null && pass2Stats?.output_lufs !== undefined) {
                    headers["x-audio-output-lufs"] = String(pass2Stats.output_lufs);
                }
                if (pass2Stats?.output_true_peak !== null && pass2Stats?.output_true_peak !== undefined) {
                    headers["x-audio-output-tp"] = String(pass2Stats.output_true_peak);
                }
                if (pass2Stats?.normalization_type) headers["x-audio-norm-type"] = pass2Stats.normalization_type;
                if (info.width !== null) headers["x-audio-width"] = String(info.width);
                if (info.height !== null) headers["x-audio-height"] = String(info.height);
                if (info.duration !== null) headers["x-audio-duration"] = String(info.duration);
                res.writeHead(200, headers);
                await pipeline(createReadStream(output), res);
            }
        } catch (e) {
            if (e instanceof JobError) {
                code = e.code;
                detail = e.detail || "";
            } else if (!okOut) {
                code = "error.audio.failed";
                console.error("[webp-helper] audio level failed:", e);
            }
        } finally {
            killFfmpeg();
            unwatch();
            await rm(dir, { recursive: true, force: true }).catch(() => {});
            probing.delete(key);
        }
        if (okOut || res.headersSent || res.destroyed) return;
        const status = code === "error.studio.too_large" ? 413 : code === "error.studio.not_video" ? 400 : 422;
        return failAndClose(req, res, status, code, detail);
    }

    // POST /safety?id=&kind=clip|still: the same body as /about, for a file that is not the lead. A still is one 768 px
    // JPEG (up to four of those fit in one Clef request; a single photo is one). A clip is the safety mp4s.
    /** @param {http.IncomingMessage} req @param {http.ServerResponse} res @param {URL} url */
    async function handleSafety(req, res, url) {
        if (req.method !== "POST") return fail(res, 405, "error.webp.bad_request");
        const id = url.searchParams.get("id") ?? "";
        const kind = url.searchParams.get("kind");
        if (!ID_RE.test(id) || (kind !== "clip" && kind !== "still")) return failAndClose(req, res, 400, "error.webp.invalid_params");
        if (busy()) return failAndClose(req, res, 429, "error.webp.busy");
        const declared = Number(req.headers["content-length"]);
        if (Number.isFinite(declared) && declared > MAX_FETCH) return failAndClose(req, res, 413, "error.studio.too_large");

        probing.add(id);
        const unwatch = watchClient(req, res);
        const dir = path.join(ABOUT_DIR, `s-${id}`);
        const input = path.join(dir, "in");
        let n = 0;
        const counter = new Transform({
            transform(chunk, _e, cb) {
                n += chunk.length;
                if (n > MAX_FETCH) cb(new JobError("error.studio.too_large"));
                else cb(null, chunk);
            },
        });
        /** @type {{ clips: string[], audio: string | null, stills: string[] } | null} */
        let answer = null;
        let code = "";
        /** @type {string} */
        let detail = "";
        let uploadTimedOut = false;
        // Clips only. A still (including an animated WebP) keeps the about budget and has no upload cap of its own.
        const uploadTimer =
            kind === "clip"
                ? setTimeout(() => {
                      uploadTimedOut = true;
                      // Fail the copy without destroying the socket, so the 422 can still be sent.
                      counter.destroy(new Error("safety upload timed out"));
                  }, SAFETY_UPLOAD_TIMEOUT_MS)
                : undefined;
        try {
            await mkdir(dir, { recursive: true });
            try {
                await pipeline(req, counter, createWriteStream(input));
            } finally {
                if (uploadTimer !== undefined) clearTimeout(uploadTimer);
            }
            if (uploadTimedOut) throw new JobError("error.safety.failed", "safety upload timed out");
            if (n === 0) throw new JobError("error.studio.not_video");
            // Animated WebP is asked for as kind=still (its content type is image/webp). ffmpeg cannot read
            // ANIM/ANMF, so compose the frames first. null means it is not an animated WebP. That path keeps
            // the about budget: the eight pilot WebPs already rate, and this must not slow them down.
            const stillDeadline = Date.now() + ABOUT_TIMEOUT_MS;
            const webpStills = await safetyStillsFromAnimatedWebp({ ffmpeg: ffmpegPath(), input, dir, deadline: stillDeadline });
            if (webpStills) {
                answer = { clips: [], audio: null, stills: webpStills.map((b) => b.toString("base64")) };
            } else if (kind === "still") {
                const output = path.join(dir, "still.jpg");
                const r = await runFfmpegCapture(buildPosterArgs({ input, output, side: ABOUT_FRAME_SIDE }), Math.max(1, stillDeadline - Date.now()));
                if (r.timedOut) throw new JobError("error.safety.failed", "safety prep timed out");
                const size = (await stat(output).catch(() => null))?.size ?? 0;
                if (r.code !== 0 || size <= 0 || size > MAX_POSTER_BYTES) throw new JobError("error.safety.failed", "safety still encode failed");
                answer = { clips: [], audio: null, stills: [(await readFile(output)).toString("base64")] };
            } else {
                const info = await probeAV(input);
                if (info.width === null || info.height === null) throw new JobError("error.studio.not_video");
                const encodeDeadline = Date.now() + SAFETY_TIMEOUT_MS;
                const clips = await cutSafetyClips(input, dir, info.duration, encodeDeadline);
                const audio = info.hasAudio ? await cutSafetyAudio(input, dir, encodeDeadline, null) : null;
                answer = { clips, audio, stills: [] };
            }
        } catch (e) {
            if (uploadTimedOut) {
                code = "error.safety.failed";
                detail = "safety upload timed out";
            } else if (e instanceof JobError) {
                code = e.code === "error.about.failed" ? "error.safety.failed" : e.code;
                detail = e.detail || "";
            } else {
                code = "error.studio.upload_failed";
                console.error("[webp-helper] safety failed:", e);
            }
        } finally {
            if (uploadTimer !== undefined) clearTimeout(uploadTimer);
            killFfmpeg();
            unwatch();
            await rm(dir, { recursive: true, force: true }).catch(() => {});
            probing.delete(id);
        }
        if (res.headersSent || res.destroyed) return;
        if (answer) return send(res, 200, answer);
        return failAndClose(
            req,
            res,
            code === "error.studio.too_large" ? 413 : code === "error.studio.not_video" ? 400 : code === "error.safety.failed" ? 422 : 502,
            code,
            detail,
        );
    }

    // POST /emote-fit: a picture made to fit 7TV's limits (APP-API-CONTRACT 57.10). Holds the helper like /safety.
    /** @param {http.IncomingMessage} req @param {http.ServerResponse} res @param {URL} url */
    async function handleEmoteFit(req, res, url) {
        if (req.method !== "POST") return fail(res, 405, "error.webp.bad_request");
        const cropRaw = url.searchParams.get("crop");
        const sizeRaw = url.searchParams.get("size");
        const maxRaw = url.searchParams.get("max_bytes");
        /** @type {{x: number, y: number, w: number, h: number} | null} */
        let crop = null;
        if (cropRaw) {
            const v = cropRaw.split(",").map(Number);
            const [x, y, w, h] = v;
            if (v.length !== 4 || v.some((n) => !Number.isFinite(n)) || x < 0 || y < 0 || w <= 0 || h <= 0 || x + w > 1.0001 || y + h > 1.0001) {
                return failAndClose(req, res, 400, "error.webp.invalid_params");
            }
            crop = { x, y, w, h };
        }
        const size = sizeRaw ? Number(sizeRaw) : null;
        const maxBytes = Number(maxRaw);
        if ((size !== null && !(Number.isInteger(size) && size >= 32 && size <= 1000)) || !(Number.isInteger(maxBytes) && maxBytes >= 1024)) {
            return failAndClose(req, res, 400, "error.webp.invalid_params");
        }
        // section 71.3: stretch, format, quality, fps, video moment, bounce, frame
        const q = url.searchParams;
        const num = (/** @type {string} */ k) => (q.has(k) ? Number(q.get(k)) : null);
        /** @type {{w: number, h: number} | null} */
        let stretch = null;
        if (q.has("stretch")) {
            const v = String(q.get("stretch")).split(",").map(Number);
            if (v.length !== 2 || v.some((n) => !(n >= 0.25 && n <= 4))) return failAndClose(req, res, 400, "error.webp.invalid_params");
            stretch = { w: v[0], h: v[1] };
        }
        const format = q.get("format") ?? "webp";
        const quality = num("quality");
        const fps = num("fps");
        const startRaw = num("start");
        const endRaw = num("end");
        const frame = num("frame");
        const type = (q.get("type") ?? "").split(";")[0].trim().toLowerCase();
        const video = type.startsWith("video/");
        const bounce = q.get("bounce") === "1";
        const start = startRaw ?? 0;
        const end = endRaw ?? start + 3;
        if (
            !["webp", "gif", "png"].includes(format) ||
            (quality !== null && !(Number.isInteger(quality) && quality >= 1 && quality <= 100)) ||
            (fps !== null && !(Number.isInteger(fps) && fps >= 5 && fps <= 50)) ||
            (startRaw !== null && !(startRaw >= 0 && startRaw <= 86400)) ||
            (endRaw !== null && !(endRaw > 0 && endRaw <= 86400)) ||
            (frame !== null && !(frame >= 0 && frame <= 86400)) ||
            (type !== "" && !/^(image|video)\/[a-z0-9.+-]+$/.test(type)) ||
            (video && !(end - start >= VIDEO_MIN_SECONDS - 1e-9 && end - start <= VIDEO_MAX_SECONDS + 1e-9))
        ) {
            return failAndClose(req, res, 400, "error.webp.invalid_params");
        }
        if (busy()) return failAndClose(req, res, 429, "error.webp.busy");
        const declared = Number(req.headers["content-length"]);
        if (Number.isFinite(declared) && declared > EMOTE_FIT_MAX_INPUT) return failAndClose(req, res, 413, "error.studio.too_large");

        const id = `fit-${Date.now().toString(36)}`;
        probing.add(id);
        const unwatch = watchClient(req, res);
        const dir = path.join(ABOUT_DIR, id);
        const input = path.join(dir, "in");
        let n = 0;
        const counter = new Transform({
            transform(chunk, _e, cb) {
                n += chunk.length;
                if (n > EMOTE_FIT_MAX_INPUT) cb(new JobError("error.studio.too_large"));
                else cb(null, chunk);
            },
        });
        /** @type {Awaited<ReturnType<typeof fitEmote>> | null} */
        let answer = null;
        let code = "";
        let detail = "";
        try {
            await mkdir(dir, { recursive: true });
            await pipeline(req, counter, createWriteStream(input));
            if (n === 0) throw new JobError("error.seventv.fit_failed", "empty file");
            answer = await fitEmote({
                ffmpeg: ffmpegPath(),
                img2webp: img2webpPath(),
                input,
                dir,
                crop,
                size,
                maxBytes,
                stretch,
                format: /** @type {"webp" | "gif" | "png"} */ (format),
                quality,
                fps,
                video,
                start: startRaw,
                end: endRaw,
                bounce,
                frame,
                onChild: (/** @type {any} */ c) => {
                    ffmpegChild = c;
                },
            });
        } catch (e) {
            if (e instanceof JobError) {
                code = e.code;
                detail = e.detail || "";
            } else {
                code = "error.seventv.fit_failed";
                console.error("[webp-helper] emote-fit failed:", e);
            }
        } finally {
            killFfmpeg();
            unwatch();
            await rm(dir, { recursive: true, force: true }).catch(() => {});
            probing.delete(id);
        }
        if (res.headersSent || res.destroyed) return;
        if (answer) {
            res.writeHead(200, {
                "content-type": `image/${answer.format}`,
                "content-length": answer.bytes.length,
                "x-emote-width": String(answer.width),
                "x-emote-height": String(answer.height),
                "x-emote-frames": String(answer.frames),
                "x-emote-quality": String(answer.quality),
                "x-emote-format": answer.format,
                "x-emote-duration": String(answer.durationMs),
                "x-emote-over-cap": answer.overCap ? "1" : "0",
            });
            return res.end(answer.bytes);
        }
        const status = code === "error.studio.too_large" ? 413 : code === "error.seventv.fit_shape" ? 400 : 422;
        return failAndClose(req, res, status, code, detail);
    }

    /** @param {http.IncomingMessage} req @param {http.ServerResponse} res @param {URL} url */
    async function handleFetchRoute(req, res, url) {
        const { pathname } = url;
        const m = pathname.match(/^\/fetch(?:\/([A-Za-z0-9]+)(\/file|\/thumb)?)?$/);
        if (!m) return fail(res, 404, "error.webp.not_found");
        const [, id, sub] = m;
        const file = sub === "/file";
        const thumb = sub === "/thumb";

        if (!id) {
            if (req.method !== "POST") return fail(res, 405, "error.webp.bad_request");
            let body;
            try {
                body = JSON.parse(await readBody(req));
            } catch {
                return fail(res, 400, "error.webp.invalid_params");
            }
            const base = validateFetchInput(body);
            if (!base) return fail(res, 400, "error.webp.invalid_params");
            const sel = parseFetchSelection(body);
            if (!sel.ok) return fail(res, 400, "error.studio.invalid_params");
            const { ok: _ok, ...gallery } = sel;
            const p = { ...base, ...gallery };
            if (busy() || fetches.has(p.id)) return fail(res, 429, "error.webp.busy");

            /** @type {Job} */
            const job = {
                id: p.id,
                status: "pending",
                createdAt: Date.now(),
                dir: path.join(FETCH_DIR, p.id),
            };
            fetches.set(p.id, job);
            evictOld();
            void runFetch(job, p);
            return send(res, 202, { status: "pending", id: p.id });
        }

        if (!ID_RE.test(id)) return fail(res, 404, "error.webp.not_found");
        const job = fetches.get(id);
        if (!job) return fail(res, 404, "error.webp.not_found");

        if (req.method === "DELETE" && !file) {
            await drop(fetches, job);
            return send(res, 200, { status: "success" });
        }
        if (req.method !== "GET") return fail(res, 405, "error.webp.bad_request");

        if (file || thumb) {
            if (job.status !== "done") return fail(res, 409, "error.webp.not_ready");
            // ?i= names an item; none = the lead (the single file of a plain save)
            const iq = url.searchParams.get("i");
            if (iq !== null && !/^\d{1,2}$/.test(iq)) return fail(res, 404, "error.webp.not_found");
            const entry = job.files?.get(iq === null ? (job.lead ?? 0) : Number(iq));
            if (!entry) return fail(res, 404, "error.webp.not_found");
            const target = thumb ? entry.thumb : entry.file;
            if (!target) return fail(res, 404, "error.webp.not_found");
            const st = await stat(target).catch(() => null);
            if (!st) return fail(res, 404, "error.webp.not_found");
            res.writeHead(200, {
                "content-type": thumb ? "image/jpeg" : entry.contentType,
                "content-length": st.size,
            });
            return void pipeline(createReadStream(target), res).catch(() => res.destroy());
        }

        if (job.status === "pending") {
            const fp = job.fetchProgress;
            return send(res, 200, {
                status: "pending",
                stage: fp?.stage ?? "downloading",
                bytes: fp?.bytes ?? 0,
                total: fp?.total ?? null,
                item: fp?.item ?? null,
                items_done: fp?.itemsDone ?? 0,
                items_total: fp?.itemsTotal ?? null,
            });
        }
        if (job.status === "error") return send(res, 200, { status: "error", error: job.error });
        return send(res, 200, { status: "done", ...job.result });
    }

    /**
     * The progress fields of a pending WebP job. Honest by construction:
     * during "decode" the count is the PNG frames on disk now, less one (the
     * newest file may still be being written), capped at the expected total;
     * during "pack" there is no count, so done = total = the frames made.
     * @param {Job} job
     */
    async function jobProgress(job) {
        const pr = job.progress;
        if (!pr) return { phase: null, frames_done: null, frames_total: null };
        if (pr.phase === "fetching") return { phase: "fetching", frames_done: null, frames_total: null };
        if (pr.phase === "pack") {
            const n = pr.frames ?? pr.total ?? null;
            return { phase: "pack", frames_done: n, frames_total: n };
        }
        let done = 0;
        try {
            const names = await readdir(pr.framesDir ?? path.join(job.dir, "frames"));
            done = Math.max(0, names.filter((n) => FRAME_RE.test(n)).length - 1);
        } catch {
            // the frames dir does not exist yet (probe, or ffmpeg not started)
        }
        if (pr.total !== null) done = Math.min(done, pr.total);
        return { phase: "decode", frames_done: done, frames_total: pr.total };
    }

    // ---- POST /apns: the Live Activity push relay ---------------------------------

    const APNS_HOSTS = new Set(["api.push.apple.com", "api.sandbox.push.apple.com"]);
    const APNS_PATH = /^\/3\/device\/[0-9A-Za-z]{1,200}$/;
    // only the headers a push needs are forwarded, whatever the caller sends
    const APNS_HEADERS = new Set([
        "authorization",
        "apns-topic",
        "apns-push-type",
        "apns-priority",
        "apns-expiration",
        "apns-id",
        "apns-collapse-id",
        "content-type",
    ]);
    /** @type {Map<string, import("node:http2").ClientHttp2Session>} one session per host */
    const apnsSessions = new Map();

    /** @param {string} host */
    function apnsSession(host) {
        const have = apnsSessions.get(host);
        if (have && !have.closed && !have.destroyed) return have;
        const session = http2.connect(apnsOrigin(host));
        const forget = () => {
            if (apnsSessions.get(host) === session) apnsSessions.delete(host);
        };
        session.on("error", forget);
        session.on("close", forget);
        session.on("goaway", () => {
            forget();
            session.close();
        });
        // an idle session is closed; the next push opens a fresh one
        session.setTimeout(5 * 60_000, () => session.close());
        apnsSessions.set(host, session);
        return session;
    }

    /**
     * One relay attempt on the host's session. Rejects with {sessionError: true} when
     * the session failed before any answer (a stale session: the caller retries once
     * on a fresh one).
     * @param {{host: string, path: string, headers: Record<string,string>, body: string}} p
     * @returns {Promise<{status: number, reason: string|null, apns_id: string|null}>}
     */
    function apnsOnce(p, timeoutMs) {
        return new Promise((resolve, reject) => {
            let settled = false;
            const done = (fn, v) => {
                if (settled) return;
                settled = true;
                clearTimeout(timer);
                session?.off("error", onSessionError);
                fn(v);
            };
            const onSessionError = (e) => {
                done(reject, Object.assign(new Error(String(e?.message ?? e)), { sessionError: !answered }));
            };
            let answered = false;
            let session;
            try {
                session = apnsSession(p.host);
            } catch (e) {
                return reject(Object.assign(new Error(String(e?.message ?? e)), { sessionError: true }));
            }
            const timer = setTimeout(() => {
                try {
                    req.close(http2.constants.NGHTTP2_CANCEL);
                } catch {}
                done(reject, new Error(`apns ${p.host} timed out after ${timeoutMs} ms`));
            }, timeoutMs);
            /** @type {import("node:http2").ClientHttp2Stream} */
            let req;
            try {
                req = session.request({
                    ":method": "POST",
                    ":path": p.path,
                    ...p.headers,
                });
            } catch (e) {
                return done(reject, Object.assign(new Error(String(e?.message ?? e)), { sessionError: true }));
            }
            let status = 0;
            let apnsId = null;
            const chunks = [];
            req.on("response", (h) => {
                answered = true;
                status = Number(h[":status"]) || 0;
                const id = h["apns-id"];
                apnsId = typeof id === "string" ? id : null;
            });
            req.on("data", (c) => {
                if (chunks.length < 64) chunks.push(c);
            });
            req.on("end", () => {
                // a stream that ended with no response headers is a dead session, not an
                // answer of status 0 (the caller would read that as "Apple said nothing")
                if (!answered) {
                    return done(reject, Object.assign(new Error("apns stream ended without a response"), { sessionError: true }));
                }
                let reason = null;
                try {
                    const j = JSON.parse(Buffer.concat(chunks).toString("utf8"));
                    if (typeof j?.reason === "string") reason = j.reason;
                } catch {}
                done(resolve, { status, reason, apns_id: apnsId });
            });
            req.on("error", (e) => {
                done(reject, Object.assign(new Error(String(e?.message ?? e)), { sessionError: !answered }));
            });
            req.on("close", () => {
                // closed without an end (a reset): an error unless already settled
                done(reject, Object.assign(new Error("apns stream closed"), { sessionError: !answered }));
            });
            session.on("error", onSessionError);
            req.end(p.body);
        });
    }

    /** @param {http.IncomingMessage} req @param {http.ServerResponse} res */
    async function handleApns(req, res) {
        if (req.method !== "POST") return fail(res, 405, "error.apns.bad_request");
        // a declared size over the limit is answered without reading the body
        if (Number(req.headers["content-length"]) > 16_384) return failAndClose(req, res, 400, "error.apns.bad_request");
        let body;
        try {
            body = JSON.parse(await readBody(req, 16_384));
        } catch {
            return fail(res, 400, "error.apns.bad_request");
        }
        const host = body?.host;
        const pathValue = body?.path;
        const rawHeaders = body?.headers;
        const payload = body?.body;
        if (typeof host !== "string" || !APNS_HOSTS.has(host)) return fail(res, 400, "error.apns.bad_host");
        if (typeof pathValue !== "string" || !APNS_PATH.test(pathValue)) return fail(res, 400, "error.apns.bad_request");
        if (typeof payload !== "string" || payload.length > 8192) return fail(res, 400, "error.apns.bad_request");
        if (!rawHeaders || typeof rawHeaders !== "object" || Array.isArray(rawHeaders)) {
            return fail(res, 400, "error.apns.bad_request");
        }
        /** @type {Record<string,string>} */
        const headers = {};
        for (const [k, v] of Object.entries(rawHeaders)) {
            const name = k.toLowerCase();
            if (APNS_HEADERS.has(name) && typeof v === "string") headers[name] = v;
        }
        const job = { host, path: pathValue, headers, body: payload };
        try {
            const deadline = Date.now() + APNS_TIMEOUT_MS;
            let out;
            try {
                out = await apnsOnce(job, APNS_TIMEOUT_MS);
            } catch (e) {
                if (!e?.sessionError) throw e;
                // a stale session (Apple closed it): once more on a fresh one, inside
                // what is left of the one budget
                apnsSessions.get(host)?.destroy();
                apnsSessions.delete(host);
                const left = deadline - Date.now();
                if (left < 50) throw e;
                out = await apnsOnce(job, left);
            }
            return send(res, 200, out);
        } catch (e) {
            // the message can name the host but never carries the request
            console.error("[webp-helper] apns relay failed:", String(e?.message ?? e).slice(0, 200));
            return send(res, 502, { status: "error", error: { code: "error.apns.transport", message: String(e?.message ?? e).slice(0, 200) } });
        }
    }

    // ---- slideshow and gallery image (APP-API-CONTRACT 18.7, 18.10, 18.11) -----------------------------

    /** logs the version of the encoder once per process, at the first webp made (the Alpine package's version is not otherwise known) */
    let img2webpLogged = false;
    function logEncoderOnce() {
        if (img2webpLogged) return;
        img2webpLogged = true;
        try {
            const c = spawn(img2webpPath(), ["-version"], { stdio: ["ignore", "pipe", "pipe"] });
            let out = "";
            c.stdout.on("data", (d) => (out += d));
            c.stderr.on("data", (d) => (out += d));
            c.on("error", () => console.error("[webp-helper] img2webp: not found"));
            c.on("close", () => console.error(`[webp-helper] img2webp ${out.trim().split("\n")[0] ?? "?"}`));
        } catch {
            // best effort
        }
    }

    /**
     * Runs a started slideshow (mp4 or webp) or gallery image job.
     * @param {SlideshowJob} job @param {any} plan the validated start body
     */
    async function runMake(job, plan) {
        const gallery = job.kind === "gallery";
        const webp = !gallery && plan.format === "webp";
        const map = gallery ? galleries : slideshows;
        const output = path.join(job.dir, gallery ? "out.jpg" : webp ? "out.webp" : "out.mp4");
        // the whole job's budget, probing included: whatever is still running then is killed and the job fails with
        // error.webp.timeout (the renderers' own budget covers their ffmpeg runs; this covers a hung probe too)
        const watchdog = setTimeout(() => {
            if (job.status !== "pending" || map.get(job.id) !== job) return;
            job.error = { code: "error.webp.timeout" };
            job.status = "error";
            job.proc?.kill("SIGKILL");
            void rm(job.dir, { recursive: true, force: true }).catch(() => {});
        }, SLIDESHOW_TIMEOUT + 2000);
        const onChild = (c) => {
            job.proc = c;
        };
        const onPhase = (phase, { done, total }) => {
            job.phase = phase;
            job.done = done;
            job.total = total;
        };
        try {
            /** @type {Record<string, unknown>} */
            let result;
            if (gallery) {
                const r = await renderGalleryImage({
                    ffmpegBin: ffmpegPath(),
                    output,
                    files: job.files,
                    plan,
                    probeAV,
                    timeoutMs: SLIDESHOW_TIMEOUT,
                    onChild,
                    onPhase,
                });
                result = { bytes: r.bytes, width: r.width, height: r.height, cropped: r.cropped, upscaled: r.upscaled };
            } else if (webp) {
                logEncoderOnce();
                const r = await renderSlideshowWebp({
                    ffmpegBin: ffmpegPath(),
                    img2webpBin: img2webpPath(),
                    dir: job.dir,
                    output,
                    files: job.files,
                    plan,
                    probeAV,
                    timeoutMs: SLIDESHOW_TIMEOUT,
                    maxOutputBytes: MAX_OUTPUT_BYTES,
                    onChild,
                    onPhase,
                });
                result = { bytes: r.bytes, duration: r.duration, width: r.width, height: r.height, format: "webp" };
            } else {
                const r = await renderSlideshow({
                    ffmpegBin: ffmpegPath(),
                    dir: job.dir,
                    output,
                    files: job.files,
                    plan,
                    probeAV,
                    timeoutMs: SLIDESHOW_TIMEOUT,
                    maxOutputBytes: MAX_FETCH,
                    onChild,
                    onPhase,
                });
                // (an mp4's poster is made when it is asked for, GET /slideshow/:id/poster: the API makes its own with a poster job)
                result = { ...r, format: "mp4" };
            }
            // the inputs and the composed stills are no longer needed; only the result stays
            for (const f of [...job.files.values()]) await rm(f, { force: true }).catch(() => {});
            for (const f of await readdir(job.dir).catch(() => [])) {
                if (/^s-\d+\.jpg$/.test(f)) await rm(path.join(job.dir, f), { force: true }).catch(() => {});
            }
            if (job.status === "pending") {
                job.result = result;
                job.status = "done";
            }
        } catch (e) {
            if (!(e instanceof JobError)) console.error(`[webp-helper] ${job.kind} failed:`, e);
            // a dropped job (DELETE, reaped) has nothing left to record; a timed-out one already says so
            if (map.get(job.id) === job && job.status === "pending") {
                await rm(job.dir, { recursive: true, force: true }).catch(() => {});
                job.error = { code: e instanceof JobError ? e.code : "error.webp.encode_failed" };
                job.status = "error";
            }
        } finally {
            clearTimeout(watchdog);
            job.proc = undefined;
        }
    }

    /**
     * `/slideshow/:id/...` (18.7, 18.10) and `/gallery/:id/...` (18.11): the same hold / reap / busy rules, two kinds of job.
     * @param {"slideshow" | "gallery"} kind @param {http.IncomingMessage} req @param {http.ServerResponse} res @param {string} pathname
     */
    async function handleMakeRoute(kind, req, res, pathname) {
        const m = pathname.match(new RegExp(`^/${kind}/([A-Za-z0-9]+)(?:/(start|file|poster)|/inputs/([^/]*))?$`));
        if (!m) return fail(res, 404, "error.webp.not_found");
        const [, id, sub, nRaw] = m;
        const isInput = nRaw !== undefined;
        const map = kind === "gallery" ? galleries : slideshows;

        // PUT /slideshow/:id/inputs/:n
        if (isInput) {
            if (req.method !== "PUT") return failAndClose(req, res, 405, "error.webp.bad_request");
            if (!ID_RE.test(id) || !SLIDESHOW_N_RE.test(nRaw)) return failAndClose(req, res, 400, "error.webp.invalid_params");
            const n = Number(nRaw);
            let job = map.get(id);
            if (!job && busy()) return failAndClose(req, res, 429, "error.webp.busy");
            if (job?.started) return failAndClose(req, res, 409, "error.webp.bad_request");
            const others = job ? [...job.sizes].filter(([k]) => k !== n).reduce((t, [, v]) => t + v, 0) : 0;
            const declared = Number(req.headers["content-length"]);
            if (Number.isFinite(declared) && (declared > MAX_FETCH || others + declared > MAX_JOB)) {
                return failAndClose(req, res, 413, "error.studio.too_large");
            }
            let created = false;
            if (!job) {
                created = true;
                job = {
                    id,
                    kind,
                    status: "pending",
                    started: false,
                    createdAt: Date.now(),
                    touched: Date.now(),
                    dir: path.join(kind === "gallery" ? GALLERY_DIR : SLIDESHOW_DIR, id),
                    files: new Map(),
                    sizes: new Map(),
                    phase: null,
                    done: 0,
                    total: 0,
                };
                map.set(id, job);
            }
            const mine = job;
            mine.touched = Date.now();
            const file = path.join(mine.dir, `input-${n}`);
            let got = 0;
            const counter = new Transform({
                transform(chunk, _e, cb) {
                    got += chunk.length;
                    mine.sizes.set(n, got);
                    mine.touched = Date.now();
                    if (got > MAX_FETCH || others + got > MAX_JOB) cb(new JobError("error.studio.too_large"));
                    else cb(null, chunk);
                },
            });
            let code = "";
            try {
                await mkdir(mine.dir, { recursive: true });
                mine.files.delete(n);
                mine.sizes.delete(n);
                await pipeline(req, counter, createWriteStream(file));
                if (got === 0) throw new JobError("error.webp.bad_source");
                if (map.get(id) !== mine) throw new JobError("error.webp.not_found");
                mine.files.set(n, file);
                mine.sizes.set(n, got);
                mine.touched = Date.now();
            } catch (e) {
                code = e instanceof JobError ? e.code : "error.webp.download_failed";
                mine.sizes.delete(n);
                await rm(file, { force: true }).catch(() => {});
                // a request that created the job and saved nothing must not keep the helper
                if (created && mine.files.size === 0) await dropSlideshow(mine);
            }
            if (res.headersSent || res.destroyed) return;
            if (code) return failAndClose(req, res, code === "error.studio.too_large" ? 413 : code === "error.webp.not_found" ? 404 : 400, code);
            res.writeHead(204);
            return void res.end();
        }

        if (!ID_RE.test(id)) return fail(res, 404, "error.webp.not_found");

        // DELETE /slideshow/:id (idempotent: a job already reaped is still a 204)
        if (!sub && req.method === "DELETE") {
            const job = map.get(id);
            if (job) await dropSlideshow(job);
            res.writeHead(204);
            return void res.end();
        }

        const job = map.get(id);
        if (!job) return fail(res, 404, "error.webp.not_found");
        if (sub === "poster" && kind === "gallery") return fail(res, 404, "error.webp.not_found");

        // POST /slideshow/:id/start
        if (sub === "start") {
            if (req.method !== "POST") return fail(res, 405, "error.webp.bad_request");
            job.touched = Date.now();
            let body;
            try {
                body = JSON.parse(await readBody(req));
            } catch {
                return fail(res, 400, "error.webp.invalid_params");
            }
            const plan = kind === "gallery" ? validateGalleryStart(body) : validateSlideshowStart(body);
            if (!plan) return fail(res, 400, "error.webp.invalid_params");
            if (job.started) return fail(res, 409, "error.webp.bad_request");
            // every slide needs its input on disk
            if (plan.slides.some((sl) => !job.files.has(sl.n))) return fail(res, 409, "error.webp.not_ready");
            job.started = true;
            job.phase = "composing";
            job.done = 0;
            job.total = kind === "gallery" ? plan.slides.length : plan.slides.filter((sl) => sl.seconds !== null).length;
            job.format = kind === "gallery" ? undefined : (plan.format ?? "mp4");
            send(res, 202, { status: "pending", id });
            void runMake(job, plan);
            return;
        }

        if (req.method !== "GET") return fail(res, 405, "error.webp.bad_request");
        job.touched = Date.now();

        // GET /slideshow/:id/file (video/mp4 or image/webp), GET /gallery/:id/file (image/jpeg), GET /slideshow/:id/poster (image/jpeg)
        if (sub === "file" || sub === "poster") {
            if (job.status !== "done") return fail(res, 409, "error.webp.not_ready");
            const poster = sub === "poster";
            const name = poster ? "poster.jpg" : kind === "gallery" ? "out.jpg" : job.format === "webp" ? "out.webp" : "out.mp4";
            const type = poster || kind === "gallery" ? "image/jpeg" : job.format === "webp" ? "image/webp" : "video/mp4";
            const out = path.join(job.dir, name);
            // an mp4's first frame, made now (a webp's was made with it)
            if (poster && job.format !== "webp" && !existsSync(out)) {
                await makePoster({ ffmpegBin: ffmpegPath(), input: path.join(job.dir, "out.mp4"), output: out, at: 0, timeoutMs: POSTER_TIMEOUT_MS, onChild: (c) => { job.proc = c; } });
                job.proc = undefined;
            }
            const st = await stat(out).catch(() => null);
            if (!st) return fail(res, 404, "error.webp.not_found");
            res.writeHead(200, { "content-type": type, "content-length": st.size });
            return void pipeline(createReadStream(out), res).catch(() => res.destroy());
        }

        // GET /slideshow/:id
        if (job.status === "pending") {
            return send(res, 200, { status: "pending", phase: job.phase, done: job.done, total: job.total });
        }
        if (job.status === "error") return send(res, 200, { status: "error", error: job.error });
        return send(res, 200, { status: "done", ...job.result });
    }

    const server = http.createServer(async (req, res) => {
        try {
            // what this helper can do, on every answer: the Durable Object reads it so the API advertises
            // `features.gallery` only while the container really runs a helper with the slideshow routes
            res.setHeader(HELPER_CAPS_HEADER, capsHeader);
            if (!keyMatches(req.headers["x-internal-key"], INTERNAL_KEY)) {
                return fail(res, 403, "error.webp.forbidden");
            }
            const url = new URL(req.url || "/", "http://helper");
            const { pathname } = url;

            if (pathname === "/apns") return await handleApns(req, res);
            if (pathname === "/jobs/upload") return await handleUpload(req, res, url);
            if (pathname === "/probe") return await handleProbe(req, res, url);
            if (pathname === "/poster") return await handlePoster(req, res, url);
            if (pathname === "/about") return await handleAbout(req, res, url);
            if (pathname === "/audio/measure") return await handleAudioMeasure(req, res, url);
            if (pathname === "/audio/level") return await handleAudioLevel(req, res, url);
            if (pathname === "/safety") return await handleSafety(req, res, url);
            if (pathname === "/emote-fit") return await handleEmoteFit(req, res, url);
            if (pathname === "/fetch" || pathname.startsWith("/fetch/")) {
                return await handleFetchRoute(req, res, url);
            }
            if (pathname.startsWith("/slideshow/")) return await handleMakeRoute("slideshow", req, res, pathname);
            if (pathname.startsWith("/gallery/")) return await handleMakeRoute("gallery", req, res, pathname);

            const m = pathname.match(/^\/jobs(?:\/([A-Za-z0-9]+)(\/file)?)?$/);
            if (!m) return fail(res, 404, "error.webp.not_found");
            const [, id, file] = m;

            if (!id) {
                if (req.method !== "POST") return fail(res, 405, "error.webp.bad_request");
                let body;
                try {
                    body = JSON.parse(await readBody(req));
                } catch {
                    return fail(res, 400, "error.webp.invalid_params");
                }
                const p = validateJobInput(body);
                if (!p) return fail(res, 400, "error.webp.invalid_params");
                if (busy() || jobs.has(p.id)) return fail(res, 429, "error.webp.busy");

                /** @type {Job} */
                const job = {
                    id: p.id,
                    status: "pending",
                    createdAt: Date.now(),
                    dir: path.join(WORK_DIR, p.id),
                };
                jobs.set(p.id, job);
                evictOld();
                void runJob(job, p);
                return send(res, 202, { status: "pending", id: p.id });
            }

            if (!ID_RE.test(id)) return fail(res, 404, "error.webp.not_found");
            const job = jobs.get(id);
            if (!job) return fail(res, 404, "error.webp.not_found");

            if (req.method === "DELETE" && !file) {
                await drop(jobs, job);
                return send(res, 200, { status: "success" });
            }
            if (req.method !== "GET") return fail(res, 405, "error.webp.bad_request");

            if (file) {
                if (job.status !== "done") return fail(res, 409, "error.webp.not_ready");
                const out = path.join(job.dir, job.outName || "out.webp");
                const { size } = await stat(out);
                res.writeHead(200, {
                    "content-type": job.contentType || "image/webp",
                    "content-length": size,
                });
                return void createReadStream(out).pipe(res);
            }

            if (job.status === "pending") {
                return send(res, 200, { status: "pending", ...(await jobProgress(job)) });
            }
            if (job.status === "error") {
                return send(res, 200, { status: "error", error: job.error });
            }
            return send(res, 200, { status: "done", ...job.result });
        } catch (e) {
            console.error("[webp-helper] request failed:", e);
            if (!res.headersSent) fail(res, 500, "error.webp.encode_failed");
            else res.destroy();
        }
    });

    return {
        server,
        jobs,
        fetches,
        slideshows,
        galleries,
        /** SIGKILL every running child (cobalt died: nothing can finish). */
        killAll() {
            for (const job of [...jobs.values(), ...fetches.values(), ...slideshows.values(), ...galleries.values()]) job.proc?.kill("SIGKILL");
        },
        close() {
            clearInterval(evictTimer);
            clearInterval(reapTimer);
            for (const session of apnsSessions.values()) session.destroy();
            apnsSessions.clear();
            server.close();
        },
    };
}
