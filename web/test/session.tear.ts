import { assert, choice, expect, host, test, type Choice } from "@anomaly/tear/mbt";
import { readable } from "svelte/store";

// Register SvelteKit/Vite build-time virtual modules so Bun can import web/src/lib/api/session.ts directly.
Bun.plugin({
    name: "sveltekit-virtual-env",
    setup(build) {
        build.module("$env/static/public", () => ({
            exports: { WEB_DEFAULT_API: "https://api.test" },
            loader: "object",
        }));
        build.module("$app/environment", () => ({
            exports: { browser: false },
            loader: "object",
        }));
        build.module("$lib/i18n/translations", () => ({
            exports: { t: readable((k: string) => k), defaultLocale: "en", locales: readable(["en"]) },
            loader: "object",
        }));
    },
});

type Act =
    | { op: "getSession"; caller: "c1" | "c2" }
    | { op: "resetSession" };

type Reply =
    | { ok: true; token?: string; errorCode?: string }
    | { ok: false; error: string };

interface Snap {
    fetchCount: number;
    turnstileUsed: string[];
    turnstileResets: number;
}

interface App {
    mod: typeof import("../src/lib/api/session");
    fetchCount: number;
    turnstileToken: string | null;
    turnstileUsed: string[];
    turnstileResets: number;
    tokenSeq: number;
    resetEpoch: number;
    origFetch: typeof globalThis.fetch;
    origDoc: any;
    origWin: any;
}

let trialSeq = 0;

const sessionHost = host<App, Act, Reply, Snap>({
    async open() {
        const origFetch = globalThis.fetch;
        const origDoc = (globalThis as any).document;
        const origWin = (globalThis as any).window;

        const app: App = {
            mod: null as any,
            fetchCount: 0,
            turnstileToken: "cf-tok-1",
            turnstileUsed: [],
            turnstileResets: 0,
            tokenSeq: 1,
            resetEpoch: 0,
            origFetch,
            origDoc,
            origWin,
        };

        (globalThis as any).document = {
            getElementById: (id: string) => (id === "turnstile-widget" ? { id } : null),
        };
        (globalThis as any).window = {
            turnstile: {
                getResponse: () => app.turnstileToken,
                reset: () => {
                    app.turnstileResets += 1;
                    app.turnstileToken = `cf-tok-${++app.tokenSeq}`;
                },
            },
        };

        (globalThis as any).fetch = async (_url: string, init?: RequestInit) => {
            app.fetchCount += 1;
            const reqNum = app.fetchCount;
            const epochAtStart = app.resetEpoch;
            const hdrs = (init?.headers ?? {}) as Record<string, string>;
            const cf = hdrs["cf-turnstile-response"] ?? "none";
            app.turnstileUsed.push(cf);
            // Yield across a microtask boundary so concurrent calls in a round overlap
            await Promise.resolve();
            return {
                json: async () => ({
                    token: `sess-${reqNum}-epoch-${epochAtStart}`,
                    exp: 120,
                }),
            } as any;
        };

        app.mod = await import(`../src/lib/api/session.ts?trial=${++trialSeq}`);
        app.mod.resetSession();
        return app;
    },
    async act(app, a) {
        try {
            if (a.op === "getSession") {
                const res = await app.mod.getSession();
                if ("token" in res) {
                    return { ok: true, token: res.token };
                }
                return { ok: true, errorCode: res.error?.code };
            }
            if (a.op === "resetSession") {
                app.resetEpoch += 1;
                app.mod.resetSession();
                return { ok: true };
            }
            return { ok: false, error: "unknown-op" };
        } catch (err) {
            return { ok: false, error: err instanceof Error ? err.message : String(err) };
        }
    },
    observe(app) {
        return {
            fetchCount: app.fetchCount,
            turnstileUsed: [...app.turnstileUsed],
            turnstileResets: app.turnstileResets,
        };
    },
    close(app) {
        globalThis.fetch = app.origFetch;
        (globalThis as any).document = app.origDoc;
        (globalThis as any).window = app.origWin;
    },
});

export default test<Act, Record<string, never>, { sessionHost: typeof sessionHost }>({
    id: "web-session-concurrency",
    maxSteps: 8,
    concurrency: 2,
    hosts: { sessionHost },
    choices(): Choice<Act>[] {
        return [
            choice<Act>({ op: "getSession", caller: "c1" }, 2),
            choice<Act>({ op: "getSession", caller: "c2" }, 2),
            choice<Act>({ op: "resetSession" }, 1),
        ];
    },
    act(w, a) {
        w.hosts.sessionHost.send(a);
    },
    reply(_w, _sent, reply) {
        assert(reply.ok, "no-exception", !reply.ok ? reply.error : "");
    },
    check(w) {
        const snap = w.snapshots.sessionHost;
        // A Turnstile challenge response is single-use: two concurrent getSession()
        // calls must not submit the same cf-turnstile-response token twice.
        const uniqueTurnstile = new Set(snap.turnstileUsed);
        expect(uniqueTurnstile.size, "no-duplicate-turnstile-token").toEqual(snap.turnstileUsed.length);
    },
});
