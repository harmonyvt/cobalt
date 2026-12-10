#!/usr/bin/env node
import { mkdirSync, readFileSync } from "node:fs";
import path from "node:path";

const HELPER_MODULE = process.env.HELPER_SERVER_PATH || "/app/helper/server.js";
const { createHelper } = await import(HELPER_MODULE);

function resolveTmpRoot() {
    if (process.env.TMPDIR) return process.env.TMPDIR;
    try {
        const mounts = readFileSync("/proc/mounts", "utf8");
        if (mounts.includes(" /mnt/io ")) {
            const candidate = "/mnt/io/.tmp";
            mkdirSync(candidate, { recursive: true });
            return candidate;
        }
    } catch {}
    return "/tmp";
}

const TMP_ROOT = resolveTmpRoot();
process.env.TMPDIR = TMP_ROOT;

const HOST = process.env.HELPER_HOST || "127.0.0.1";
const PORT = Number(process.env.HELPER_PORT || process.env.WEBP_HELPER_PORT || 9100);
const FFMPEG_PATH = process.env.FFMPEG_PATH || "/usr/bin/ffmpeg";
const IMG2WEBP_PATH = process.env.IMG2WEBP_PATH || "/usr/bin/img2webp";

let apiOrigin;
try {
    apiOrigin = process.env.API_URL ? new URL(process.env.API_URL).origin : undefined;
} catch {}

const helper = createHelper({
    appDir: process.env.COBALT_APP_DIR || "/app/api",
    internalKey: process.env.COBALT_INTERNAL_KEY || "",
    workDir: process.env.WEBP_WORK_DIR || path.join(TMP_ROOT, "webp"),
    fetchDir: process.env.STUDIO_FETCH_DIR || path.join(TMP_ROOT, "fetch"),
    probeDir: path.join(TMP_ROOT, "probe"),
    posterDir: path.join(TMP_ROOT, "poster"),
    aboutDir: path.join(TMP_ROOT, "about"),
    slideshowDir: path.join(TMP_ROOT, "slideshow"),
    galleryDir: path.join(TMP_ROOT, "gallery"),
    cobaltOrigin: process.env.WEBP_COBALT_ORIGIN || "http://127.0.0.1:9000",
    apiOrigin,
    ffmpegTimeoutMs: Number(process.env.WEBP_FFMPEG_TIMEOUT_MS || 240_000),
    ffmpegPath: () => FFMPEG_PATH,
    img2webpPath: () => IMG2WEBP_PATH,
});

for (const sig of ["SIGTERM", "SIGINT"]) {
    process.on(sig, () => {
        helper.killAll();
        helper.close();
        process.exit(0);
    });
}

helper.server.on("error", (err) => {
    console.error("[helper-local] listen error:", err);
    process.exit(1);
});

helper.server.listen(PORT, HOST, () => {
    console.log(`[helper-local] listening on ${HOST}:${PORT} (tmp=${TMP_ROOT})`);
});
