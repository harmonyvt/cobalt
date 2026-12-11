import { assert, choice, expect, host, test, type Choice } from "@anomaly/tear/mbt";

const KEY_ID = "11111111-1111-4111-8111-111111111111";

type PayloadKind =
    | "valid-ua-wildcard"
    | "valid-limit-5"
    | "invalid-limit-zero"
    | "invalid-empty-ip"
    | "invalid-nonstring-ua";

type Act =
    | { op: "load"; payload: PayloadKind }
    | { op: "auth"; ip: string; userAgent: string | undefined };

type Reply =
    | { ok: true; loaded?: boolean; auth?: { success: boolean; error?: string; rateLimitMax?: number } }
    | { ok: false; error: string };

interface Snap {
    lastLoadOk: boolean | null;
    lastPayload: PayloadKind | null;
    activeConfigValid: boolean;
}

interface App {
    mod: typeof import("../src/security/api-keys.js");
    nextPayload: unknown;
    reloadCb: (() => void) | null;
    lastLoadOk: boolean | null;
    lastPayload: PayloadKind | null;
    loadError: string | null;
    origFetch: typeof globalThis.fetch;
    origSetInterval: typeof globalThis.setInterval;
    origConsoleLog: typeof console.log;
    origConsoleError: typeof console.error;
}

const PAYLOADS: Record<PayloadKind, unknown> = {
    "valid-ua-wildcard": {
        [KEY_ID]: { name: "ok", userAgents: ["*"], limit: 10 },
    },
    "valid-limit-5": {
        [KEY_ID]: { name: "ok5", limit: 5, ips: ["127.0.0.1"] },
    },
    "invalid-limit-zero": {
        [KEY_ID]: { name: "zero", limit: 0 },
    },
    "invalid-empty-ip": {
        [KEY_ID]: { name: "empty-ip", ips: [""] },
    },
    "invalid-nonstring-ua": {
        [KEY_ID]: { name: "bad-ua", userAgents: [0] },
    },
};

let trialSeq = 0;

const apiKeysHost = host<App, Act, Reply, Snap>({
    async open() {
        const app: App = {
            mod: null as any,
            nextPayload: PAYLOADS["valid-limit-5"],
            reloadCb: null,
            lastLoadOk: null,
            lastPayload: null,
            loadError: null,
            origFetch: globalThis.fetch,
            origSetInterval: globalThis.setInterval,
            origConsoleLog: console.log,
            origConsoleError: console.error,
        };

        (globalThis as any).fetch = async () => ({
            json: async () => structuredClone(app.nextPayload),
        });
        (globalThis as any).setInterval = (fn: () => void) => {
            app.reloadCb = fn;
            return 1;
        };
        console.log = () => {};
        console.error = (...args: unknown[]) => {
            if (args[0] === "Error:") {
                app.loadError = String(args[1]);
            }
        };

        app.mod = await import(`../src/security/api-keys.js?trial=${++trialSeq}`);
        return app;
    },
    async act(app, a) {
        try {
            if (a.op === "load") {
                app.nextPayload = PAYLOADS[a.payload];
                app.loadError = null;
                if (!app.reloadCb) {
                    app.mod.setup(new URL("https://keys.test/keys.json"));
                } else {
                    app.reloadCb();
                }
                // Let wrapLoad promise settle
                await new Promise((r) => setTimeout(r, 10));
                app.lastLoadOk = app.loadError === null;
                app.lastPayload = a.payload;
                return { ok: true, loaded: app.lastLoadOk };
            }
            if (a.op === "auth") {
                const req: any = {
                    ip: a.ip,
                    get(h: string) {
                        const low = h.toLowerCase();
                        if (low === "authorization") return `Api-Key ${KEY_ID}`;
                        if (low === "user-agent") return a.userAgent;
                        return undefined;
                    },
                };
                const res = app.mod.validateAuthorization(req);
                return {
                    ok: true,
                    auth: {
                        success: res.success,
                        error: res.error,
                        rateLimitMax: req.rateLimitMax,
                    },
                };
            }
            return { ok: false, error: "unknown-op" };
        } catch (err) {
            return { ok: false, error: err instanceof Error ? err.message : String(err) };
        }
    },
    observe(app) {
        return {
            lastLoadOk: app.lastLoadOk,
            lastPayload: app.lastPayload,
            activeConfigValid: app.lastPayload !== null && !app.lastPayload.startsWith("invalid-"),
        };
    },
    close(app) {
        globalThis.fetch = app.origFetch;
        (globalThis as any).setInterval = app.origSetInterval;
        console.log = app.origConsoleLog;
        console.error = app.origConsoleError;
    },
});

export default test<Act, Record<string, never>, { apiKeysHost: typeof apiKeysHost }>({
    id: "api-keys-validation",
    maxSteps: 8,
    hosts: { apiKeysHost },
    choices(w): Choice<Act>[] {
        if (w.snapshots.apiKeysHost.lastPayload === null) {
            return [
                choice<Act>({ op: "load", payload: "valid-ua-wildcard" }, 2),
                choice<Act>({ op: "load", payload: "valid-limit-5" }, 2),
            ];
        }
        return [
            choice<Act>({ op: "load", payload: "valid-ua-wildcard" }),
            choice<Act>({ op: "load", payload: "valid-limit-5" }),
            choice<Act>({ op: "load", payload: "invalid-limit-zero" }, 2),
            choice<Act>({ op: "load", payload: "invalid-empty-ip" }),
            choice<Act>({ op: "load", payload: "invalid-nonstring-ua" }),
            choice<Act>({ op: "auth", ip: "127.0.0.1", userAgent: "Mozilla/5.0" }),
            choice<Act>({ op: "auth", ip: "127.0.0.1", userAgent: undefined }, 2),
        ];
    },
    act(w, a) {
        w.hosts.apiKeysHost.send(a);
    },
    reply(w, sent, reply) {
        assert(reply.ok, "no-exception", !reply.ok ? reply.error : "");
        if (sent.action.op === "load" && sent.action.payload.startsWith("invalid-") && reply.ok) {
            assert(
                reply.loaded === false,
                "invalid-key-config-rejected",
                `invalid payload ${sent.action.payload} was accepted by validateKeys`,
            );
        }
        if (
            sent.action.op === "auth" &&
            sent.action.userAgent === undefined &&
            w.snapshots.apiKeysHost.lastPayload === "valid-ua-wildcard" &&
            reply.ok &&
            reply.auth
        ) {
            expect(reply.auth.success, "missing-ua-rejected-when-allowlist-set").toEqual(false);
        }
    },
    check() {},
});
