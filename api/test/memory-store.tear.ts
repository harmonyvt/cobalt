import { assert, choice, expect, host, test, type Choice } from "@anomaly/tear/mbt";
import MemoryStore from "../src/store/memory-store.js";

type Key = "a" | "b" | "c";
type Act =
    | { op: "set"; key: Key; val: number; expSec: number }
    | { op: "get"; key: Key }
    | { op: "has"; key: Key }
    | { op: "advance"; ms: number };

type Reply = { ok: true; val?: number | null; exists?: boolean };

interface Snap {
    now: number;
    values: Record<Key, number | null>;
    has: Record<Key, boolean>;
}

interface State {
    // Track expected value and expiry timestamp (ms, or null if no expiry)
    expected: Record<Key, { val: number; expiresAt: number | null } | null>;
}

interface Timer {
    id: number;
    at: number;
    fn: () => void;
    cleared: boolean;
}

class FakeClock {
    now = 1_000_000;
    private nextId = 1;
    private timers: Timer[] = [];
    private origDate = globalThis.Date;
    private origSetTimeout = globalThis.setTimeout;
    private origClearTimeout = globalThis.clearTimeout;

    install() {
        const clock = this;
        const OrigDate = this.origDate;

        class MockDate extends OrigDate {
            constructor(...args: any[]) {
                if (args.length === 0) {
                    super(clock.now);
                } else {
                    super(...(args as [any]));
                }
            }
            static override now() {
                return clock.now;
            }
        }

        (globalThis as any).Date = MockDate;
        (globalThis as any).setTimeout = ((fn: () => void, ms = 0) => {
            const id = clock.nextId++;
            const timer: Timer = {
                id,
                at: clock.now + Math.max(0, ms),
                fn,
                cleared: false,
            };
            clock.timers.push(timer);
            return {
                _id: id,
                unref() {
                    return this;
                },
            };
        }) as any;

        (globalThis as any).clearTimeout = ((handle: any) => {
            if (!handle) return;
            const t = clock.timers.find((x) => x.id === handle._id);
            if (t) t.cleared = true;
        }) as any;
    }

    advance(ms: number) {
        const target = this.now + ms;
        while (true) {
            const due = this.timers
                .filter((t) => !t.cleared && t.at <= target)
                .sort((a, b) => a.at - b.at || a.id - b.id)[0];
            if (!due) break;
            due.cleared = true;
            this.now = due.at;
            due.fn();
        }
        this.now = target;
        this.timers = this.timers.filter((t) => !t.cleared);
    }

    restore() {
        (globalThis as any).Date = this.origDate;
        (globalThis as any).setTimeout = this.origSetTimeout;
        (globalThis as any).clearTimeout = this.origClearTimeout;
    }
}

const KEYS: Key[] = ["a", "b", "c"];
let storeCounter = 0;

interface App {
    store: MemoryStore;
    clock: FakeClock;
}

const memStore = host<App, Act, Reply, Snap>({
    open() {
        const clock = new FakeClock();
        clock.install();
        const store = new MemoryStore(`mem_trial_${++storeCounter}`);
        return { store, clock };
    },
    async act(app, a) {
        switch (a.op) {
            case "set":
                await app.store.set(a.key, a.val, a.expSec);
                return { ok: true };
            case "get":
                return { ok: true, val: await app.store.get(a.key) };
            case "has":
                return { ok: true, exists: await app.store.has(a.key) };
            case "advance":
                app.clock.advance(a.ms);
                return { ok: true };
        }
    },
    async observe(app) {
        const values = {} as Record<Key, number | null>;
        const has = {} as Record<Key, boolean>;
        for (const k of KEYS) {
            values[k] = await app.store.get(k);
            has[k] = await app.store.has(k);
        }
        return { now: app.clock.now, values, has };
    },
    close(app) {
        app.clock.restore();
    },
});

export default test<Act, State, { memStore: typeof memStore }>({
    id: "memory-store-ttl",
    maxSteps: 12,
    hosts: { memStore },
    state: () => ({ expected: { a: null, b: null, c: null } }),
    choices(w): Choice<Act>[] {
        const out: Choice<Act>[] = [
            choice<Act>({ op: "advance", ms: 1000 }, 2),
            choice<Act>({ op: "advance", ms: 2500 }, 2),
            choice<Act>({ op: "advance", ms: 5000 }, 1),
        ];
        for (const key of KEYS) {
            out.push(
                choice<Act>({ op: "set", key, val: w.step + 1, expSec: -1 }),
                choice<Act>({ op: "set", key, val: w.step + 1, expSec: 1 }),
                choice<Act>({ op: "set", key, val: w.step + 1, expSec: 3 }),
                choice<Act>({ op: "set", key, val: w.step + 1, expSec: 0 }),
                choice<Act>({ op: "get", key }),
                choice<Act>({ op: "has", key }),
            );
        }
        return out;
    },
    act(w, a) {
        if (a.op === "set") {
            const now = w.snapshots.memStore.now;
            // BaseStore rounds exp_sec; exp_sec > 0 expires in exp_sec seconds,
            // exp_sec < 0 means no expiration.
            const expiresAt = a.expSec > 0 ? now + a.expSec * 1000 : null;
            w.state.expected[a.key] = { val: a.val, expiresAt };
        }
        w.hosts.memStore.send(a);
    },
    check(w) {
        const snap = w.snapshots.memStore;
        for (const k of KEYS) {
            expect(snap.has[k], "has-matches-get").toEqual(snap.values[k] !== null);
            const exp = w.state.expected[k];
            if (!exp) {
                expect(snap.values[k], "unset-key-null").toEqual(null);
            } else if (exp.expiresAt !== null && snap.now > exp.expiresAt) {
                assert(
                    snap.values[k] === null,
                    "expired-key-evicted",
                    `key ${k} expired at ${exp.expiresAt} but still returned ${snap.values[k]} at ${snap.now}`,
                );
            } else if (exp.expiresAt === null || snap.now < exp.expiresAt) {
                expect(snap.values[k], "live-key-value").toEqual(exp.val);
            }
        }
    },
});
