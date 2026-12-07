// Worker-side URL resolution and Range probe for large direct-stream saves (e.g. vods.nymphelia.co -> archive.org MP4s,
// or any direct Range-capable video over the container's 200 MB cap). Free of Cloudflare imports so tests run under node.
import { checkOutbound } from "./workbench-rules";

// Matches helper/server.js MAX_FETCH_BYTES and ytdlp/server.mjs MAX_BYTES (200 MB).
export const MAX_FETCH_BYTES = 200 * 1024 * 1024;
// Upper cap for alarm-driven R2 multipart stream ingests (50 GiB = ~1,074 × 50 MB parts, well below R2's 10,000 parts).
export const MAX_STREAM_BYTES = 50 * 1024 ** 3;
// R2 single bucket.put() ceiling (5 GiB): visibility.ts mirrorOut() copies in one put().
export const MAX_PUBLIC_MIRROR_BYTES = 5 * 1024 ** 3;

export const MAX_REDIRECTS = 5;
const RESOLVE_TIMEOUT_MS = 12_000;
const BUNDLE_MAX_CHARS = 8_000_000;

const VIDEO_EXT_BY_TYPE: Record<string, string> = {
    "video/mp4": "mp4",
    "video/quicktime": "mov",
    "video/webm": "webm",
};

const VIDEO_TYPE_BY_EXT: Record<string, string> = {
    mp4: "video/mp4",
    mov: "video/quicktime",
    webm: "video/webm",
};

export type ResolvedStreamTarget = {
    service: string;
    pageUrl: string;
    directUrl: string;
    finalUrl: string;
    contentType: string;
    ext: string;
    bytes: number;
    etag: string | null;
    title: string | null;
    thumbnailUrl: string | null;
    durationSeconds: number | null;
};

export type ResolveResult =
    | { kind: "stream"; target: ResolvedStreamTarget }
    | { kind: "too_large"; bytes: number }
    | { kind: "none" };

// Matches vods.nymphelia.co's client-side slugifier (`Yb(e)` in its SPA bundle).
export function nympheliaSlug(title: string, createdAt: string): string | null {
    const d = new Date(createdAt);
    if (Number.isNaN(d.getTime())) return null;
    const t = (title || "")
        .toLowerCase()
        .replace(/[\u{1F000}-\u{1FAFF}\u{2600}-\u{27BF}]/gu, "")
        .replace(/[^\p{L}\p{N}]+/gu, "-")
        .replace(/-+/g, "-")
        .replace(/^-|-$/g, "")
        .slice(0, 60)
        .replace(/-$/, "");
    const pad = (n: number) => String(n).padStart(2, "0");
    return `${t}-${d.getUTCFullYear()}-${pad(d.getUTCMonth() + 1)}-${pad(d.getUTCDate())}-${pad(d.getUTCHours())}${pad(d.getUTCMinutes())}`;
}

export function parseDurationHms(raw: unknown): number | null {
    if (typeof raw === "number" && Number.isFinite(raw) && raw > 0) return raw;
    if (typeof raw !== "string") return null;
    const parts = raw.trim().split(":").map((s) => Number(s));
    if (parts.length < 2 || parts.length > 3 || parts.some((n) => !Number.isFinite(n) || n < 0)) return null;
    let total = 0;
    for (const n of parts) total = total * 60 + n;
    return total > 0 ? total : null;
}

type SiteVod = {
    service: string;
    pageUrl: string;
    directUrl: string;
    title: string | null;
    thumbnailUrl: string | null;
    durationSeconds: number | null;
};

// Extract the JSON array passed to `JSON.parse(\`[...]\`)` in vods.nymphelia.co's bundle.
export function extractNympheliaCatalog(bundle: string): Record<string, unknown>[] {
    const marker = "JSON.parse(`[{";
    let pos = 0;
    while (pos < bundle.length) {
        const at = bundle.indexOf(marker, pos);
        if (at === -1) return [];
        const start = at + "JSON.parse(`".length;
        // Walk to the matching unescaped backtick.
        let i = start;
        let out = "";
        let closed = false;
        while (i < bundle.length) {
            const ch = bundle[i]!;
            if (ch === "\\") {
                const next = bundle[i + 1];
                if (next === "`" || next === "$" || next === "\\") {
                    out += next;
                    i += 2;
                    continue;
                }
                out += ch;
                i += 1;
                continue;
            }
            if (ch === "`") {
                closed = true;
                break;
            }
            out += ch;
            i += 1;
        }
        if (closed) {
            try {
                const parsed: unknown = JSON.parse(out);
                if (Array.isArray(parsed) && parsed.some((x) => x && typeof x === "object" && "video_url" in x)) {
                    return parsed as Record<string, unknown>[];
                }
            } catch {
                // try next JSON.parse(`[{ occurrence
            }
        }
        pos = at + marker.length;
    }
    return [];
}

// Fetch with manual redirect following and SSRF validation on every hop.
export async function safeFetch(
    rawUrl: string,
    init: RequestInit,
    fetchImpl: typeof fetch = (...a) => fetch(...a),
    maxRedirects = MAX_REDIRECTS,
): Promise<{ res: Response; finalUrl: string } | null> {
    let current = rawUrl;
    for (let hop = 0; hop <= maxRedirects; hop++) {
        const check = checkOutbound(current);
        if (!check.ok) return null;
        const res = await fetchImpl(check.url.toString(), { ...init, redirect: "manual" });
        if (res.status >= 300 && res.status < 400) {
            const loc = res.headers.get("location");
            await res.body?.cancel().catch(() => {});
            if (!loc) return null;
            try {
                current = new URL(loc, check.url).toString();
            } catch {
                return null;
            }
            continue;
        }
        return { res, finalUrl: check.url.toString() };
    }
    return null;
}

const NYMPHELIA_VOD_RE = /^\/vod\/([^/?#]+)\/?$/;

export async function resolveNympheliaVod(
    rawUrl: string,
    fetchImpl: typeof fetch = (...a) => fetch(...a),
): Promise<SiteVod | null> {
    let u: URL;
    try {
        u = new URL(rawUrl);
    } catch {
        return null;
    }
    if (u.hostname.toLowerCase() !== "vods.nymphelia.co") return null;
    const match = NYMPHELIA_VOD_RE.exec(u.pathname);
    if (!match) return null;
    const wantedSlug = decodeURIComponent(match[1]!).toLowerCase();

    const pageRes = await safeFetch(
        `${u.origin}/`,
        { method: "GET", headers: { accept: "text/html" }, signal: AbortSignal.timeout(RESOLVE_TIMEOUT_MS) },
        fetchImpl,
    );
    if (!pageRes || !pageRes.res.ok) {
        await pageRes?.res.body?.cancel().catch(() => {});
        return null;
    }
    const html = await pageRes.res.text();
    const scriptMatch = /<script[^>]+src=["']([^"']*\/assets\/index-[^"']+\.js)["']/i.exec(html);
    if (!scriptMatch) return null;
    let bundleUrl: string;
    try {
        bundleUrl = new URL(scriptMatch[1]!, u.origin).toString();
    } catch {
        return null;
    }
    const bundleRes = await safeFetch(
        bundleUrl,
        { method: "GET", signal: AbortSignal.timeout(RESOLVE_TIMEOUT_MS) },
        fetchImpl,
    );
    if (!bundleRes || !bundleRes.res.ok) {
        await bundleRes?.res.body?.cancel().catch(() => {});
        return null;
    }
    const bundle = await bundleRes.res.text();
    if (bundle.length > BUNDLE_MAX_CHARS) return null;
    const catalog = extractNympheliaCatalog(bundle);
    const entry = catalog.find((item) => {
        if (typeof item.title !== "string" || typeof item.createdAt !== "string") return false;
        const slug = nympheliaSlug(item.title, item.createdAt);
        return slug !== null && slug.toLowerCase() === wantedSlug;
    });
    if (!entry || typeof entry.video_url !== "string" || !/^https?:\/\//i.test(entry.video_url)) return null;

    let thumbnailUrl: string | null = null;
    if (typeof entry.thumbnail_source === "string" && /^https?:\/\//i.test(entry.thumbnail_source)) {
        thumbnailUrl = entry.thumbnail_source;
    } else if (typeof entry.thumbnail_url === "string" && entry.thumbnail_url.trim()) {
        try {
            thumbnailUrl = new URL(entry.thumbnail_url, u.origin).toString();
        } catch {
            thumbnailUrl = null;
        }
    }
    return {
        service: "nymphelia",
        pageUrl: `${u.origin}/vod/${match[1]!}`,
        directUrl: entry.video_url,
        title: typeof entry.title === "string" && entry.title.trim() ? entry.title.trim().slice(0, 200) : null,
        thumbnailUrl,
        durationSeconds: parseDurationHms(entry.duration),
    };
}

function resolveVideoType(rawContentType: string | null, urlStr: string): { contentType: string; ext: string } | null {
    const ct = (rawContentType ?? "").split(";")[0]!.trim().toLowerCase();
    if (ct && VIDEO_EXT_BY_TYPE[ct]) return { contentType: ct, ext: VIDEO_EXT_BY_TYPE[ct]! };
    if (!ct || ct === "application/octet-stream" || ct === "binary/octet-stream") {
        try {
            const m = /\.([a-z0-9]{2,5})$/i.exec(new URL(urlStr).pathname);
            const ext = m?.[1]?.toLowerCase();
            if (ext && VIDEO_TYPE_BY_EXT[ext]) return { contentType: VIDEO_TYPE_BY_EXT[ext]!, ext };
        } catch {
            return null;
        }
    }
    return null;
}

function looksLikeDirectVideoUrl(rawUrl: string): boolean {
    try {
        const u = new URL(rawUrl);
        return /\.(mp4|mov|webm)$/i.test(u.pathname);
    } catch {
        return false;
    }
}

export type DirectRangeProbe = {
    finalUrl: string;
    contentType: string;
    ext: string;
    bytes: number;
    etag: string | null;
    acceptRanges: boolean;
};

export async function probeDirectRange(
    rawUrl: string,
    fetchImpl: typeof fetch = (...a) => fetch(...a),
): Promise<DirectRangeProbe | null> {
    const head = await safeFetch(
        rawUrl,
        { method: "HEAD", signal: AbortSignal.timeout(RESOLVE_TIMEOUT_MS) },
        fetchImpl,
    );
    if (head && head.res.ok) {
        await head.res.body?.cancel().catch(() => {});
        const lenRaw = head.res.headers.get("content-length");
        const bytes = lenRaw && /^\d{1,16}$/.test(lenRaw) ? Number(lenRaw) : NaN;
        const acceptRanges = (head.res.headers.get("accept-ranges") ?? "").toLowerCase().includes("bytes");
        const type = resolveVideoType(head.res.headers.get("content-type"), head.finalUrl);
        if (type && Number.isSafeInteger(bytes) && bytes > 0) {
            return {
                finalUrl: head.finalUrl,
                contentType: type.contentType,
                ext: type.ext,
                bytes,
                etag: head.res.headers.get("etag"),
                acceptRanges,
            };
        }
    } else {
        await head?.res.body?.cancel().catch(() => {});
    }

    // Fallback: a 1-byte Range GET handles origins that reject HEAD (405) or omit Accept-Ranges on HEAD.
    const probe = await safeFetch(
        rawUrl,
        { method: "GET", headers: { range: "bytes=0-0" }, signal: AbortSignal.timeout(RESOLVE_TIMEOUT_MS) },
        fetchImpl,
    );
    if (!probe) return null;
    await probe.res.body?.cancel().catch(() => {});
    if (probe.res.status !== 206) return null;
    const cr = probe.res.headers.get("content-range") ?? "";
    const m = /^bytes\s+0-0\/(\d{1,16})$/i.exec(cr.trim());
    if (!m) return null;
    const bytes = Number(m[1]);
    const type = resolveVideoType(probe.res.headers.get("content-type"), probe.finalUrl);
    if (!type || !Number.isSafeInteger(bytes) || bytes <= 0) return null;
    return {
        finalUrl: probe.finalUrl,
        contentType: type.contentType,
        ext: type.ext,
        bytes,
        etag: probe.res.headers.get("etag"),
        acceptRanges: true,
    };
}

function serviceOfDirectUrl(rawUrl: string): string {
    try {
        const host = new URL(rawUrl).hostname.toLowerCase().replace(/^www\./, "");
        if (host === "archive.org" || host.endsWith(".archive.org")) return "archive";
        return host.split(".")[0] || "link";
    } catch {
        return "link";
    }
}

export async function resolveStreamTarget(
    rawUrl: string,
    opts: { fetch?: typeof fetch; forceStream?: boolean; minBytes?: number; maxBytes?: number } = {},
): Promise<ResolveResult> {
    const fetchImpl = opts.fetch ?? ((...a: Parameters<typeof fetch>) => fetch(...a));
    const minBytes = opts.minBytes ?? MAX_FETCH_BYTES;
    const maxBytes = opts.maxBytes ?? MAX_STREAM_BYTES;

    const site = await resolveNympheliaVod(rawUrl, fetchImpl).catch(() => null);
    if (!site && !opts.forceStream && !looksLikeDirectVideoUrl(rawUrl)) {
        return { kind: "none" };
    }

    const candidateUrl = site?.directUrl ?? rawUrl;
    const probe = await probeDirectRange(candidateUrl, fetchImpl).catch(() => null);
    if (!probe || !probe.acceptRanges) return { kind: "none" };
    if (probe.bytes > maxBytes) return { kind: "too_large", bytes: probe.bytes };

    // Site-resolved links (vods.nymphelia.co) always use the stream engine because cobalt/yt-dlp cannot parse them;
    // generic direct links only switch to stream above the 200 MB container ceiling unless `forceStream` was asked.
    if (!site && !opts.forceStream && probe.bytes <= minBytes) {
        return { kind: "none" };
    }

    return {
        kind: "stream",
        target: {
            service: site?.service ?? serviceOfDirectUrl(rawUrl),
            pageUrl: site?.pageUrl ?? rawUrl,
            directUrl: candidateUrl,
            finalUrl: probe.finalUrl,
            contentType: probe.contentType,
            ext: probe.ext,
            bytes: probe.bytes,
            etag: probe.etag,
            title: site?.title ?? null,
            thumbnailUrl: site?.thumbnailUrl ?? null,
            durationSeconds: site?.durationSeconds ?? null,
        },
    };
}
