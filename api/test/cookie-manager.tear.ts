import { assert, choice, expect, host, test, type Choice } from "@anomaly/tear/mbt";
import { mkdtempSync, rmSync, readFileSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

type Act =
    | { op: "load"; kind: "valid" | "invalid-youtube" }
    | { op: "update"; header: string }
    | { op: "flush" };

type Reply = { ok: true; changed?: boolean } | { ok: false; error: string };

interface Snap {
    inMemory: string | null;
    onDisk: unknown;
    hasFlushed: boolean;
}

interface App {
    dir: string;
    filePath: string;
    mod: typeof import("../src/processing/cookie/manager.js");
    intervalCb: (() => void) | null;
    hasFlushed: boolean;
    origSetInterval: typeof globalThis.setInterval;
    origClearInterval: typeof globalThis.clearInterval;
    origConsoleLog: typeof console.log;
    origConsoleWarn: typeof console.warn;
    origConsoleError: typeof console.error;
}

let trialSeq = 0;

const cookieMgr = host<App, Act, Reply, Snap>({
    async open() {
        const dir = mkdtempSync(join(tmpdir(), "cobalt-cookie-tear-"));
        const filePath = join(dir, "cookies.json");
        const origSetInterval = globalThis.setInterval;
        const origClearInterval = globalThis.clearInterval;
        const origConsoleLog = console.log;
        const origConsoleWarn = console.warn;
        const origConsoleError = console.error;

        const app: App = {
            dir,
            filePath,
            mod: null as any,
            intervalCb: null,
            hasFlushed: false,
            origSetInterval,
            origClearInterval,
            origConsoleLog,
            origConsoleWarn,
            origConsoleError,
        };

        (globalThis as any).setInterval = (fn: () => void) => {
            app.intervalCb = fn;
            return 1;
        };
        (globalThis as any).clearInterval = () => {
            app.intervalCb = null;
        };
        console.log = () => {};
        console.warn = () => {};
        console.error = () => {};

        const modPath = `../src/processing/cookie/manager.js?trial=${++trialSeq}`;
        app.mod = await import(modPath);
        return app;
    },
    async act(app, a) {
        try {
            if (a.op === "load") {
                const payload =
                    a.kind === "valid"
                        ? { youtube: ["a=1; b=2"] }
                        : { youtube: "not-an-array" };
                writeFileSync(app.filePath, JSON.stringify(payload, null, 2));
                await app.mod.loadFromFile(app.filePath);
                app.hasFlushed = false;
                return { ok: true };
            }
            if (a.op === "update") {
                const c = app.mod.getCookie("youtube");
                if (!c) return { ok: true, changed: false };
                const headers = new Headers({ "set-cookie": a.header });
                app.mod.updateCookie(c, headers);
                app.hasFlushed = false;
                return { ok: true };
            }
            if (a.op === "flush") {
                if (app.intervalCb) {
                    app.intervalCb();
                    // Let fs/promises writeFile complete
                    await new Promise((r) => setTimeout(r, 15));
                    app.hasFlushed = true;
                }
                return { ok: true };
            }
            return { ok: false, error: "unknown-op" };
        } catch (err) {
            return { ok: false, error: err instanceof Error ? err.message : String(err) };
        }
    },
    observe(app) {
        const c = app.mod.getCookie("youtube");
        let onDisk: unknown = null;
        try {
            onDisk = JSON.parse(readFileSync(app.filePath, "utf8"));
        } catch {
            onDisk = null;
        }
        return {
            inMemory: c ? c.toString() : null,
            onDisk,
            hasFlushed: app.hasFlushed,
        };
    },
    close(app) {
        (globalThis as any).setInterval = app.origSetInterval;
        (globalThis as any).clearInterval = app.origClearInterval;
        console.log = app.origConsoleLog;
        console.warn = app.origConsoleWarn;
        console.error = app.origConsoleError;
        rmSync(app.dir, { recursive: true, force: true });
    },
});

export default test<Act, Record<string, never>, { cookieMgr: typeof cookieMgr }>({
    id: "cookie-manager-persistence",
    maxSteps: 10,
    hosts: { cookieMgr },
    choices(w): Choice<Act>[] {
        if (w.snapshots.cookieMgr.inMemory === null) {
            return [
                choice<Act>({ op: "load", kind: "valid" }, 2),
                choice<Act>({ op: "load", kind: "invalid-youtube" }, 1),
            ];
        }
        return [
            choice<Act>({ op: "update", header: "a=9" }),
            choice<Act>({ op: "update", header: "c=3" }),
            choice<Act>({ op: "update", header: "a=; Expires=Thu, 01 Jan 1970 00:00:00 GMT" }, 2),
            choice<Act>({ op: "load", kind: "valid" }),
            choice<Act>({ op: "load", kind: "invalid-youtube" }),
            choice<Act>({ op: "flush" }, 2),
        ];
    },
    act(w, a) {
        w.hosts.cookieMgr.send(a);
    },
    reply(_w, _sent, reply) {
        assert(reply.ok, "no-exception", !reply.ok ? reply.error : "");
    },
    check(w) {
        const snap = w.snapshots.cookieMgr;
        if (snap.hasFlushed && snap.inMemory !== null && snap.onDisk && typeof snap.onDisk === "object") {
            const diskYoutube = (snap.onDisk as Record<string, unknown>).youtube;
            assert(
                Array.isArray(diskYoutube),
                "disk-preserves-valid-service",
                `expected youtube on disk to be array, got ${JSON.stringify(diskYoutube)}`,
            );
            if (Array.isArray(diskYoutube)) {
                expect(diskYoutube[0], "disk-matches-memory-after-flush").toEqual(snap.inMemory);
            }
        }
    },
});
