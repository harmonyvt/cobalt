// The probe of "what it's about" (APP-API-CONTRACT.md section 34.2) at the level of the poster tests: the Durable
// Object's StudioService with its sweep, the internal POST /about/kick, a scripted helper answering POST /about, the
// private bucket the frames and sound land in, and the real SQL on node:sqlite. The helper itself (real ffmpeg) is in
// about-helper.test.ts.
import { describe, expect, it } from "vitest";
import { ABOUT_JOB_PREFIX, SAFETY_JOB_PREFIX, parseProbeAnswer } from "../src/about-probe";
import { PILOT_LABELS_KEY, PILOT_REPORT_KEY } from "../src/safety-pilot";
import { SAFETY_MAX_ATTEMPTS, SAFETY_PREP_REV } from "../src/safety";
import { KEY_ID_HEADER } from "../src/headers";
import { handleStudioRoute } from "../src/studio";
import { auth, world, type World } from "./poster-world";
import { fakeJpeg } from "./studio-fakes";

const DAY = 24 * 60 * 60 * 1000;
const b64 = (u: Uint8Array) => Buffer.from(u).toString("base64");
const MP3 = Uint8Array.from([0x49, 0x44, 0x33, 4, 0, 0, 0, 0, 0, 0, 0xff, 0xfb, 0x90]);
const answer = (frames = 3, audio = true) => ({ frames: Array.from({ length: frames }, (_, i) => b64(fakeJpeg(40, i + 1))), audio: audio ? b64(MP3) : null, duration: 9.6 });

type Reply = { status: number; body: unknown };
function probeWorld(replies: (Reply | (() => Reply))[] = []) {
    const calls: { path: string; bytes: number }[] = [];
    let w!: World;
    w = world({
        helperFn: async (path, init) => {
            if (!path.startsWith("/about")) return new Response(JSON.stringify({ status: "error", error: { code: "error.webp.not_found" } }), { status: 404 });
            const bytes = init?.body ? (await new Response(init.body as BodyInit).arrayBuffer()).byteLength : 0;
            calls.push({ path, bytes });
            const next = replies.shift() ?? { status: 200, body: answer() };
            const r = typeof next === "function" ? next() : next;
            return new Response(JSON.stringify(r.body), { status: r.status, headers: { "content-type": "application/json" } });
        },
    });
    const kick = async (limit = 25, key: string | null = "cron:about") => {
        const res = await handleStudioRoute(
            w.studio,
            new Request(`https://do.internal/about/kick?limit=${limit}`, { method: "POST", headers: key ? { [KEY_ID_HEADER]: key } : {} }),
        );
        return { status: res.status, body: res.status === 200 ? ((await res.json()) as any) : null };
    };
    const row = (post: string) => w.db.raw.prepare("SELECT * FROM media_about WHERE post_key = ?").get(post) as any;
    const jobs = () => [...w.kv.m.keys()].filter((k) => k.startsWith(ABOUT_JOB_PREFIX));
    const objects = () => [...w.originals.objects.keys()].filter((k) => k.startsWith("about/")).sort();
    return { w, calls, kick, row, jobs, objects };
}

describe("the about probe (34.2)", () => {
    it("a kick makes the rows and queues the videos; the sweep cuts one, stores frames and sound privately and marks it done", async () => {
        const p = probeWorld();
        const a = p.w.seed();
        expect((await p.kick(25, null)).status).toBe(403);
        expect((await p.kick()).body).toEqual({ status: "success", queued: 1, eligible: 1 });
        expect(p.row(a.sid)).toMatchObject({ item_id: a.itemId, probe_state: "pending", probe_attempts: 0 });
        expect(p.jobs()).toEqual([`${ABOUT_JOB_PREFIX}${a.itemId}`]);
        // queued once only
        expect((await p.kick()).body).toEqual({ status: "success", queued: 0, eligible: 1 });

        await p.w.studio.sweep();
        expect(p.calls).toEqual([{ path: `/about?id=${a.itemId}`, bytes: 4096 }]);
        expect(p.objects()).toEqual([`about/${a.itemId}/audio.mp3`, `about/${a.itemId}/frame-1.jpg`, `about/${a.itemId}/frame-2.jpg`, `about/${a.itemId}/frame-3.jpg`]);
        const frame = p.w.originals.objects.get(`about/${a.itemId}/frame-2.jpg`)!;
        expect(frame.contentType).toBe("image/jpeg");
        expect([...frame.bytes]).toEqual([...fakeJpeg(40, 2)]);
        expect(p.w.originals.objects.get(`about/${a.itemId}/audio.mp3`)!.contentType).toBe("audio/mpeg");
        // nothing went to the public bucket
        expect([...p.w.media.objects.keys()]).toEqual([]);
        expect(p.row(a.sid)).toMatchObject({ probe_state: "done", frames: 3, has_audio: 1, probe_attempts: 1, probe_at: p.w.clock.t });
        expect(p.jobs()).toEqual([]);
        expect((await p.kick()).body).toEqual({ status: "success", queued: 0, eligible: 0 });
        await p.w.studio.sweep();
        expect(p.calls).toHaveLength(1);
    });

    it("one job per pass, newest first; a still never gets one", async () => {
        const p = probeWorld();
        const a = p.w.seed();
        p.w.clock.t += 10;
        const b = p.w.seed();
        p.w.clock.t += 10;
        const still = p.w.seed({ content_type: "image/jpeg", r2_key: "originals/still.jpg" });
        expect((await p.kick()).body).toMatchObject({ queued: 2, eligible: 2 });
        expect(p.row(still.sid).probe_state).toBe("none");
        await p.w.studio.sweep();
        expect(p.calls).toHaveLength(1);
        await p.w.studio.sweep();
        expect(p.calls.map((c) => c.path).sort()).toEqual([`/about?id=${a.itemId}`, `/about?id=${b.itemId}`].sort());
        expect((await p.kick(1)).body).toMatchObject({ queued: 0 });
    });

    it("a busy helper is not an attempt; a file with no video becomes 'none'; a failure waits a day, three times at most", async () => {
        const p = probeWorld([
            { status: 429, body: { status: "error", error: { code: "error.webp.busy" } } },
            { status: 500, body: { status: "error", error: { code: "error.studio.upload_failed" } } },
        ]);
        const a = p.w.seed();
        await p.kick();
        await p.w.studio.sweep();
        expect(p.row(a.sid)).toMatchObject({ probe_state: "pending", probe_attempts: 0 });
        expect(p.w.kv.m.get(`${ABOUT_JOB_PREFIX}${a.itemId}`)).toMatchObject({ busy: 1 });
        await p.w.studio.sweep();
        expect(p.row(a.sid)).toMatchObject({ probe_state: "failed", probe_attempts: 1 });
        expect(p.jobs()).toEqual([]);
        expect((await p.kick()).body).toMatchObject({ queued: 0, eligible: 0 });
        p.w.clock.t += DAY + 1;
        expect((await p.kick()).body).toMatchObject({ queued: 1, eligible: 1 });
        p.w.db.raw.prepare("UPDATE media_about SET probe_attempts = 3").run();
        p.w.kv.m.clear();
        p.w.clock.t += DAY + 1;
        expect((await p.kick()).body).toMatchObject({ queued: 0, eligible: 0 });

        const q = probeWorld([{ status: 400, body: { status: "error", error: { code: "error.studio.not_video" } } }]);
        const s = q.w.seed();
        await q.kick();
        await q.w.studio.sweep();
        expect(q.row(s.sid).probe_state).toBe("none");
        expect(q.jobs()).toEqual([]);
    });

    it("an answer that is not frames and sound fails the attempt; a shorter answer clears what an older probe left", async () => {
        const p = probeWorld([{ status: 200, body: { frames: ["bm90IGEganBlZw=="], audio: null } }, { status: 200, body: answer(1, false) }]);
        const a = p.w.seed();
        await p.kick();
        await p.w.studio.sweep();
        expect(p.row(a.sid)).toMatchObject({ probe_state: "failed", probe_attempts: 1 });
        // an older probe's frames and sound
        for (const k of [`about/${a.itemId}/frame-2.jpg`, `about/${a.itemId}/frame-3.jpg`, `about/${a.itemId}/audio.mp3`]) {
            p.w.originals.objects.set(k, { bytes: new Uint8Array(3), contentType: "x", meta: {} });
        }
        p.w.clock.t += DAY + 1;
        await p.kick();
        await p.w.studio.sweep();
        expect(p.row(a.sid)).toMatchObject({ probe_state: "done", frames: 1, has_audio: 0, probe_attempts: 2 });
        expect(p.objects()).toEqual([`about/${a.itemId}/frame-1.jpg`]);
    });

    it("a file deleted after it was queued is dropped without a helper call", async () => {
        const p = probeWorld();
        const a = p.w.seed();
        await p.kick();
        p.w.db.raw.prepare("UPDATE media_items SET deleted_at = 1 WHERE id = ?").run(a.itemId);
        await p.w.studio.sweep();
        expect(p.calls).toEqual([]);
        expect(p.jobs()).toEqual([]);
    });

    it("deleting the post deletes the frames, the sound and the row; a gone post's row goes on the next kick", async () => {
        const p = probeWorld();
        await p.w.addKey();
        const a = p.w.seed();
        const b = p.w.seed();
        await p.kick();
        await p.w.studio.sweep();
        await p.w.studio.sweep();
        expect(p.objects()).toHaveLength(8);
        const res = await p.w.call(`/library/items/${a.itemId}/post`, { method: "DELETE", headers: auth });
        expect(res.status).toBe(200);
        expect(p.objects().every((k) => k.startsWith(`about/${b.itemId}/`))).toBe(true);
        expect(p.row(a.sid)).toBeUndefined();
        // a path that marks the row deleted without the post delete (another route, a retention): the kick cleans up
        p.w.db.raw.prepare("UPDATE media_items SET deleted_at = 1 WHERE id = ?").run(b.itemId);
        await p.kick();
        expect(p.row(b.sid)).toBeUndefined();
        expect(p.objects()).toEqual([]);
    });

    it("stores a safety clip from the same answer and marks the file ready to rate", async () => {
        const mp4 = b64(Uint8Array.from([0, 0, 0, 24, 0x66, 0x74, 0x79, 0x70, 1, 2, 3, 4]));
        const p = probeWorld([{ status: 200, body: { ...answer(), safety: { clips: [mp4], audio: b64(MP3) } } }]);
        const a = p.w.seed();
        await p.kick();
        await p.w.studio.sweep();
        expect(p.row(a.sid).probe_state).toBe("done");
        expect(p.objects()).toContain(`about/${a.itemId}/safety.mp4`);
        expect(p.objects()).toContain(`about/${a.itemId}/safety-audio.mp3`);
        const safety = p.w.db.raw.prepare("SELECT level, prep, clips, has_audio FROM media_safety WHERE item_id = ?").get(a.itemId) as any;
        expect(safety).toMatchObject({ level: "pending", prep: "ready", clips: 1, has_audio: 1 });
    });

    it("a still gets its own safety job; a lead the about probe still has does not", async () => {
        const calls: string[] = [];
        const jpeg = b64(fakeJpeg(20, 1));
        const w = world({
            helperFn: async (path, init) => {
                if (init?.body) await new Response(init.body as BodyInit).arrayBuffer();
                calls.push(path.split("?")[0] + (path.includes("kind=") ? path.slice(path.indexOf("kind=")) : ""));
                if (path.startsWith("/safety")) return new Response(JSON.stringify({ clips: [], audio: null, stills: [jpeg] }), { status: 200, headers: { "content-type": "application/json" } });
                return new Response(JSON.stringify({ status: "error", error: { code: "error.webp.not_found" } }), { status: 404 });
            },
        });
        const still = w.seed({ content_type: "image/jpeg", r2_key: "originals/still.jpg" });
        const kicked = await w.studio.kickSafety(25, { newSince: 0 });
        expect(kicked).toMatchObject({ status: 200, body: { status: "success", queued: 1 } });
        await w.studio.sweep();
        expect(calls.some((c) => c.startsWith("/safety") && c.includes("kind=still"))).toBe(true);
        expect(w.db.raw.prepare("SELECT prep, stills, level FROM media_safety WHERE item_id = ?").get(still.itemId)).toMatchObject({ prep: "ready", stills: 1, level: "pending" });

        const lead = probeWorld();
        lead.w.seed();
        await lead.kick();
        expect(await lead.w.studio.kickSafety(25, { newSince: 0 })).toMatchObject({ body: { queued: 0 } });
    });

    it("queues a safety clip for a pilot id whose about probe is already done, and leaves the rest of the library", async () => {
        const calls: string[] = [];
        const w = world({
            helperFn: async (path, init) => {
                if (init?.body) await new Response(init.body as BodyInit).arrayBuffer();
                calls.push(path);
                return new Response(JSON.stringify({ clips: [], audio: null, stills: [] }), { status: 200, headers: { "content-type": "application/json" } });
            },
        });
        const oldAt = w.clock.t - 49 * 60 * 60 * 1000;
        const seed = (old: boolean) => {
            const s = w.seed();
            if (old) w.db.raw.prepare("UPDATE media_items SET created_at = ? WHERE id = ?").run(oldAt, s.itemId);
            return s;
        };
        const probe = (s: { sid: string; itemId: string }, state: string) => {
            w.db.raw.prepare("INSERT INTO media_about (post_key, item_id, probe_state, updated_at) VALUES (?, ?, ?, ?)").run(s.sid, s.itemId, state, w.clock.t);
        };
        const donePilot = seed(true);
        probe(donePilot, "done");
        const doneOther = seed(true);
        probe(doneOther, "done");
        const recentDone = seed(false);
        probe(recentDone, "done");
        const pendingPilot = seed(true);
        probe(pendingPilot, "pending");

        // Probes that finished before the safety clip existed stay pending, and a new lead still waits for its about job.
        expect(await w.studio.kickSafety(25)).toMatchObject({ body: { queued: 0, eligible: 0 } });

        w.originals.objects.set(PILOT_LABELS_KEY, {
            bytes: new TextEncoder().encode(
                JSON.stringify({
                    items: [
                        { id: donePilot.itemId, label: "old lead" },
                        { id: pendingPilot.itemId, label: "still probing" },
                    ],
                }),
            ),
            contentType: "application/json",
            meta: {},
        });
        expect(await w.studio.kickSafety(25)).toMatchObject({ body: { queued: 2, eligible: 2 } });
        expect(w.kv.m.get(`${SAFETY_JOB_PREFIX}${donePilot.itemId}`)).toMatchObject({ kind: "clip" });
        expect(w.kv.m.get(`${SAFETY_JOB_PREFIX}${pendingPilot.itemId}`)).toMatchObject({ kind: "clip" });
        expect(w.kv.m.has(`${SAFETY_JOB_PREFIX}${doneOther.itemId}`)).toBe(false);
        expect(w.kv.m.has(`${SAFETY_JOB_PREFIX}${recentDone.itemId}`)).toBe(false);

        // Backfill is the other door: it queues the already-probed library, not only the pilot list.
        expect(await w.studio.kickSafety(25, { backfill: true })).toMatchObject({ body: { queued: 2, eligible: 4 } });

        // The about probe can finish the clip while the safety job is still queued. The sweep must not cut it again.
        w.kv.m.set(`${SAFETY_JOB_PREFIX}${donePilot.itemId}`, { at: 1, kind: "clip" });
        w.db.raw.prepare("UPDATE media_safety SET prep = 'ready' WHERE item_id = ?").run(donePilot.itemId);
        await w.studio.sweep();
        expect(calls).toEqual([]);
        expect(w.kv.m.has(`${SAFETY_JOB_PREFIX}${donePilot.itemId}`)).toBe(false);
        expect(w.db.raw.prepare("SELECT prep, level FROM media_safety WHERE item_id = ?").get(donePilot.itemId)).toMatchObject({ prep: "ready", level: "pending" });
    });

    it("parseProbeAnswer accepts 1..3 JPEGs and an MP3 or null, nothing else", () => {
        expect(parseProbeAnswer(answer())).toMatchObject({ duration: 9.6 });
        expect(parseProbeAnswer(answer(1, false))!.audio).toBeNull();
        expect(parseProbeAnswer({ ...answer(), frames: [] })).toBeNull();
        expect(parseProbeAnswer({ ...answer(), frames: [...answer().frames, answer().frames[0]] })).toBeNull();
        expect(parseProbeAnswer({ ...answer(), audio: b64(fakeJpeg(10)) })).toBeNull();
        expect(parseProbeAnswer({ ...answer(), audio: "%%%" })).toBeNull();
        expect(parseProbeAnswer(null)).toBeNull();
        // an MP3 without an ID3 tag starts with a frame sync
        expect(parseProbeAnswer({ ...answer(), audio: b64(Uint8Array.from([0xff, 0xf3, 0x44])) })!.audio).not.toBeNull();
    });

    it("queues an old failed prep once the prep path can read it, from the labels or the report", async () => {
        const w = world();
        const oldAt = w.clock.t - 49 * 60 * 60 * 1000;
        const failed = w.seed({ content_type: "image/webp", r2_key: "originals/a.webp" });
        const stuck = w.seed({ content_type: "image/webp", r2_key: "originals/b.webp" });
        const other = w.seed({ content_type: "image/webp", r2_key: "originals/c.webp" });
        const clefFailed = w.seed();
        for (const s of [failed, stuck, other, clefFailed]) {
            w.db.raw.prepare("UPDATE media_items SET created_at = ? WHERE id = ?").run(oldAt, s.itemId);
        }
        const fail = (id: string, rev: number) => {
            w.db.raw
                .prepare("INSERT INTO media_safety (item_id, level, prep, prep_at, prep_attempts, prep_rev, updated_at) VALUES (?, 'pending', 'failed', ?, ?, ?, 1)")
                .run(id, w.clock.t, SAFETY_MAX_ATTEMPTS, rev);
        };
        fail(failed.itemId, 0);
        fail(stuck.itemId, SAFETY_PREP_REV);
        fail(other.itemId, 0);
        w.db.raw
            .prepare("INSERT INTO media_safety (item_id, level, prep, clips, prep_rev, updated_at) VALUES (?, 'failed', 'ready', 1, ?, 1)")
            .run(clefFailed.itemId, SAFETY_PREP_REV);
        const put = (key: string, body: unknown) => {
            w.originals.objects.set(key, { bytes: new TextEncoder().encode(JSON.stringify(body)), contentType: "application/json", meta: {} });
        };
        put(PILOT_LABELS_KEY, {
            items: [
                { id: failed.itemId, label: "anim" },
                { id: stuck.itemId, label: "still broken" },
            ],
        });
        const first = await w.studio.kickSafety(25);
        expect(first).toMatchObject({ body: { queued: 1, eligible: 1 } });
        expect(w.kv.m.get(`${SAFETY_JOB_PREFIX}${failed.itemId}`)).toMatchObject({ kind: "still" });
        expect(w.kv.m.has(`${SAFETY_JOB_PREFIX}${stuck.itemId}`)).toBe(false);
        expect(w.kv.m.has(`${SAFETY_JOB_PREFIX}${other.itemId}`)).toBe(false);
        expect(w.kv.m.has(`${SAFETY_JOB_PREFIX}${clefFailed.itemId}`)).toBe(false);

        w.originals.objects.delete(PILOT_LABELS_KEY);
        w.kv.m.delete(`${SAFETY_JOB_PREFIX}${failed.itemId}`);
        put(PILOT_REPORT_KEY, {
            labels_hash: "h",
            rows: [
                { id: failed.itemId, label: "anim", clef: null, error: "failed" },
                {
                    id: clefFailed.itemId,
                    label: "clef",
                    clef: { level: "failed", probs: null, gore: false, drawn: false, minor_sexual: false, model: "@cf/cloudflare/clef-omni" },
                    error: "failed",
                },
            ],
        });
        const second = await w.studio.kickSafety(25);
        expect(second).toMatchObject({ body: { queued: 1, eligible: 1 } });
        expect(w.kv.m.has(`${SAFETY_JOB_PREFIX}${failed.itemId}`)).toBe(true);
        expect(w.kv.m.has(`${SAFETY_JOB_PREFIX}${clefFailed.itemId}`)).toBe(false);
    });

    it("an about probe that defers the clip queues one safety job and still finishes", async () => {
        const p = probeWorld([{ status: 200, body: { ...answer(), safety_deferred: "safety prep timed out" } }]);
        const a = p.w.seed();
        await p.kick();
        await p.w.studio.sweep();
        expect(p.row(a.sid).probe_state).toBe("done");
        expect(p.w.kv.m.get(`${SAFETY_JOB_PREFIX}${a.itemId}`)).toMatchObject({ kind: "clip" });
        expect(p.objects().some((k) => k.includes("safety"))).toBe(false);
        // a second sweep does not queue another copy of the same job
        expect(p.w.kv.m.size).toBeGreaterThan(0);
        const before = [...p.w.kv.m.keys()];
        await p.w.studio.kickSafety(25, { newSince: 0 });
        expect([...p.w.kv.m.keys()].filter((k) => k.startsWith(SAFETY_JOB_PREFIX))).toEqual(before.filter((k) => k.startsWith(SAFETY_JOB_PREFIX)));
    });

    it("stores a safety clip from its own job and clears a previous prep error", async () => {
        const mp4 = b64(Uint8Array.from([0, 0, 0, 24, 0x66, 0x74, 0x79, 0x70, 1, 2, 3, 4]));
        const kept: Promise<unknown>[] = [];
        const w = world({
            keep: (p) => {
                kept.push(p);
            },
            helperFn: async (path, init) => {
                if (init?.body) await new Response(init.body as BodyInit).arrayBuffer();
                if (path.startsWith("/safety")) return new Response(JSON.stringify({ clips: [mp4], audio: null, stills: [] }), { status: 200, headers: { "content-type": "application/json" } });
                return new Response(JSON.stringify({ status: "error", error: { code: "error.webp.not_found" } }), { status: 404 });
            },
        });
        const a = w.seed();
        w.db.raw.prepare("INSERT INTO media_safety (item_id, level, prep, prep_error, prep_attempts, updated_at) VALUES (?, 'pending', 'failed', 'old', 2, 1)").run(a.itemId);
        expect(await w.studio.kickSafety(25, { newSince: 0 })).toMatchObject({ body: { queued: 1 } });
        expect(await w.studio.kickSafety(25, { newSince: 0 })).toMatchObject({ body: { queued: 0 } });
        await w.studio.sweep();
        expect(kept.length).toBeGreaterThan(0);
        expect(w.db.raw.prepare("SELECT prep, clips, prep_rev, prep_error, prep_attempts FROM media_safety WHERE item_id = ?").get(a.itemId)).toMatchObject({
            prep: "ready",
            clips: 1,
            prep_rev: SAFETY_PREP_REV,
            prep_error: null,
            prep_attempts: 0,
        });
        expect(w.originals.objects.has(`about/${a.itemId}/safety.mp4`)).toBe(true);
        expect(w.kv.m.has(`${SAFETY_JOB_PREFIX}${a.itemId}`)).toBe(false);
    });

    it("persists a sanitized helper failure", async () => {
        const w = world({
            helperFn: async (path, init) => {
                if (init?.body) await new Response(init.body as BodyInit).arrayBuffer();
                return new Response(JSON.stringify({ status: "error", error: { code: "error.safety.failed", detail: "safety prep timed out\n/tmp/secret.mp4" } }), {
                    status: 422,
                    headers: { "content-type": "application/json" },
                });
            },
        });
        const a = w.seed();
        await w.studio.kickSafety(25, { newSince: 0 });
        await w.studio.sweep();
        const row = w.db.raw.prepare("SELECT prep, prep_attempts, prep_rev, prep_error, clips FROM media_safety WHERE item_id = ?").get(a.itemId) as any;
        expect(row).toMatchObject({ prep: "failed", prep_attempts: 1, prep_rev: SAFETY_PREP_REV, clips: 0 });
        expect(row.prep_error).toContain("error.safety.failed");
        expect(row.prep_error).toContain("safety prep timed out");
        expect(row.prep_error).not.toContain("/tmp");
        expect(row.prep_error).toContain("[path]");
        expect(w.kv.m.has(`${SAFETY_JOB_PREFIX}${a.itemId}`)).toBe(false);
    });

    it("a helper that never answers records a timeout and drops the job", async () => {
        const w = world({
            safetyCallMs: 40,
            helperFn: () => new Promise(() => {}),
        });
        const a = w.seed();
        await w.studio.kickSafety(25, { newSince: 0 });
        await w.studio.sweep();
        const row = w.db.raw.prepare("SELECT prep, prep_attempts, prep_error FROM media_safety WHERE item_id = ?").get(a.itemId) as any;
        expect(row).toMatchObject({ prep: "failed", prep_attempts: 1, prep_error: "safety call timed out" });
        expect(w.kv.m.has(`${SAFETY_JOB_PREFIX}${a.itemId}`)).toBe(false);
    });

    it("retries a prep that failed on the previous rev once, and not again at the cap on this rev", async () => {
        const w = world();
        const old = w.seed();
        w.db.raw.prepare("UPDATE media_items SET created_at = ? WHERE id = ?").run(w.clock.t - 49 * 60 * 60 * 1000, old.itemId);
        w.db.raw
            .prepare("INSERT INTO media_safety (item_id, level, prep, prep_at, prep_attempts, prep_rev, prep_error, updated_at) VALUES (?, 'pending', 'failed', ?, ?, ?, 'safety call timed out', 1)")
            .run(old.itemId, w.clock.t, SAFETY_MAX_ATTEMPTS, SAFETY_PREP_REV - 1);
        w.originals.objects.set(PILOT_LABELS_KEY, {
            bytes: new TextEncoder().encode(JSON.stringify({ items: [{ id: old.itemId, label: "large" }] })),
            contentType: "application/json",
            meta: {},
        });
        expect(await w.studio.kickSafety(25)).toMatchObject({ body: { queued: 1 } });
        expect(await w.studio.kickSafety(25)).toMatchObject({ body: { queued: 0 } });
        w.kv.m.delete(`${SAFETY_JOB_PREFIX}${old.itemId}`);
        w.db.raw.prepare("UPDATE media_safety SET prep_rev = ?, prep_attempts = ? WHERE item_id = ?").run(SAFETY_PREP_REV, SAFETY_MAX_ATTEMPTS, old.itemId);
        expect(await w.studio.kickSafety(25)).toMatchObject({ body: { queued: 0, eligible: 0 } });
    });
});

describe("on-demand about probe (POST /about/probe)", () => {
    const callProbe = async (w: World, key: string | null, headerKey: string | null = "chat:t1") => {
        const q = key !== null ? `?key=${encodeURIComponent(key)}` : "";
        const res = await handleStudioRoute(
            w.studio,
            new Request(`https://do.internal/about/probe${q}`, { method: "POST", headers: headerKey ? { [KEY_ID_HEADER]: headerKey } : {} }),
        );
        return { status: res.status, body: res.headers.get("content-type")?.includes("json") ? ((await res.json()) as any) : null };
    };

    it("syncs the row, calls helper with fast=1, stores frames + audio, defers safety, and is idempotent", async () => {
        const p = probeWorld([{ status: 200, body: { ...answer(3, true), safety_deferred: "deferred for fast probe" } }]);
        const a = p.w.seed();
        // No kick happened yet — media_about does not even have a row!
        expect(p.row(a.sid)).toBeUndefined();
        expect((await callProbe(p.w, a.sid, null)).status).toBe(403);
        expect((await callProbe(p.w, "")).status).toBe(400);
        expect((await callProbe(p.w, "missing-post")).status).toBe(404);

        const r = await callProbe(p.w, a.sid);
        expect(r.status).toBe(200);
        expect(r.body).toMatchObject({ status: "success", state: "done", item_id: a.itemId, has_audio: true });
        expect(p.calls).toEqual([{ path: `/about?id=${a.itemId}&fast=1`, bytes: 4096 }]);
        expect(p.objects()).toEqual([`about/${a.itemId}/audio.mp3`, `about/${a.itemId}/frame-1.jpg`, `about/${a.itemId}/frame-2.jpg`, `about/${a.itemId}/frame-3.jpg`]);
        expect(p.row(a.sid)).toMatchObject({ probe_state: "done", frames: 3, has_audio: 1, probe_attempts: 1 });
        // Safety clip was queued asynchronously for the background sweep.
        expect(p.w.kv.m.has(`${SAFETY_JOB_PREFIX}${a.itemId}`)).toBe(true);

        // Second call sees probe_state === 'done' and returns immediately without touching the helper.
        const second = await callProbe(p.w, a.sid);
        expect(second.status).toBe(200);
        expect(second.body).toMatchObject({ status: "success", state: "done", item_id: a.itemId, has_audio: true });
        expect(p.calls).toHaveLength(1);
    });

    it("marks stills as none without calling helper, and queues at front on 429 busy", async () => {
        const p = probeWorld([{ status: 429, body: { status: "error", error: { code: "error.webp.busy" } } }]);
        const still = p.w.seed({ content_type: "image/png", r2_key: "originals/pic.png" });
        const video = p.w.seed();

        const rs = await callProbe(p.w, still.sid);
        expect(rs.status).toBe(200);
        expect(rs.body).toMatchObject({ status: "success", state: "none", has_audio: false });
        expect(p.calls).toHaveLength(0);

        const rv = await callProbe(p.w, video.sid);
        expect(rv.status).toBe(200);
        expect(rv.body).toMatchObject({ status: "success", state: "busy", has_audio: false });
        expect(p.row(video.sid)).toMatchObject({ probe_state: "pending", probe_attempts: 0 });
        expect(p.w.kv.m.get(`${ABOUT_JOB_PREFIX}${video.itemId}`)).toMatchObject({ at: 0, busy: 1 });
    });
});
