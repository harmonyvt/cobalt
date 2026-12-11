import { assert, choice, expect, host, test, type Choice } from "@anomaly/tear/mbt";
import { MemoryStorage } from "../src/lib/storage/memory";

type Act =
    | { op: "init"; expectedSize: number }
    | { op: "write"; pos: number; len: number; fill: number }
    | { op: "res" };

type Reply =
    | { ok: true; written?: number; bytes?: number[] }
    | { ok: false; error: string };

interface Snap {
    initialized: boolean;
}

interface State {
    initialized: boolean;
    bytes: number[];
}

interface App {
    storage: MemoryStorage | null;
}

const memStorage = host<App, Act, Reply, Snap>({
    open() {
        return { storage: null };
    },
    async act(app, a) {
        try {
            if (a.op === "init") {
                app.storage = await MemoryStorage.init(a.expectedSize);
                return { ok: true };
            }
            if (!app.storage) {
                return { ok: false, error: "not-initialized" };
            }
            if (a.op === "write") {
                const buf = new Uint8Array(a.len).fill(a.fill);
                const written = await app.storage.write(buf, a.pos);
                return { ok: true, written };
            }
            if (a.op === "res") {
                const file = await app.storage.res();
                const arr = Array.from(new Uint8Array(await file.arrayBuffer()));
                return { ok: true, bytes: arr };
            }
            return { ok: false, error: "unknown-op" };
        } catch (err) {
            return { ok: false, error: err instanceof Error ? `${err.name}: ${err.message}` : String(err) };
        }
    },
    observe(app) {
        return { initialized: app.storage !== null };
    },
});

export default test<Act, State, { memStorage: typeof memStorage }>({
    id: "memory-storage",
    maxSteps: 10,
    hosts: { memStorage },
    state: () => ({ initialized: false, bytes: [] }),
    choices(w): Choice<Act>[] {
        if (!w.state.initialized) {
            return [
                choice<Act>({ op: "init", expectedSize: 4 }, 2),
                choice<Act>({ op: "init", expectedSize: 8 }, 2),
            ];
        }
        return [
            choice<Act>({ op: "write", pos: 0, len: 2, fill: (w.step % 200) + 1 }),
            choice<Act>({ op: "write", pos: 2, len: 4, fill: (w.step % 200) + 1 }),
            choice<Act>({ op: "write", pos: 3, len: 6, fill: (w.step % 200) + 1 }),
            choice<Act>({ op: "write", pos: 0, len: 9, fill: (w.step % 200) + 1 }),
            choice<Act>({ op: "write", pos: 6, len: 3, fill: (w.step % 200) + 1 }),
            choice<Act>({ op: "res" }, 2),
        ];
    },
    act(w, a) {
        if (a.op === "init") {
            w.state.initialized = true;
            w.state.bytes = [];
        } else if (a.op === "write") {
            const end = a.pos + a.len;
            while (w.state.bytes.length < end) {
                w.state.bytes.push(0);
            }
            for (let i = 0; i < a.len; i++) {
                w.state.bytes[a.pos + i] = a.fill;
            }
        }
        w.hosts.memStorage.send(a);
    },
    reply(w, sent, reply) {
        assert(reply.ok, "no-exception", `action ${sent.action.op} threw: ${!reply.ok ? reply.error : ""}`);
        if (sent.action.op === "write" && reply.ok) {
            expect(reply.written, "written-length").toEqual(sent.action.len);
        }
        if (sent.action.op === "res" && reply.ok) {
            expect(reply.bytes, "res-matches-written").toEqual(w.state.bytes);
        }
    },
    check() {},
});

export const resIdempotent = test<Act, State, { memStorage: typeof memStorage }>({
    id: "memory-storage-res-idempotent",
    maxSteps: 8,
    hosts: { memStorage },
    state: () => ({ initialized: false, bytes: [] }),
    choices(w): Choice<Act>[] {
        if (!w.state.initialized) {
            return [choice<Act>({ op: "init", expectedSize: 8 })];
        }
        return [
            choice<Act>({ op: "write", pos: 0, len: 3, fill: (w.step % 200) + 1 }),
            choice<Act>({ op: "write", pos: 3, len: 4, fill: (w.step % 200) + 1 }),
            choice<Act>({ op: "res" }, 2),
        ];
    },
    act(w, a) {
        if (a.op === "init") {
            w.state.initialized = true;
            w.state.bytes = [];
        } else if (a.op === "write") {
            const end = a.pos + a.len;
            while (w.state.bytes.length < end) {
                w.state.bytes.push(0);
            }
            for (let i = 0; i < a.len; i++) {
                w.state.bytes[a.pos + i] = a.fill;
            }
        }
        w.hosts.memStorage.send(a);
    },
    reply(w, sent, reply) {
        assert(reply.ok, "no-exception", `action ${sent.action.op} threw: ${!reply.ok ? reply.error : ""}`);
        if (sent.action.op === "res" && reply.ok) {
            expect(reply.bytes, "res-matches-written").toEqual(w.state.bytes);
        }
    },
    check() {},
});
