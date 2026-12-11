import { assert, choice, host, test, type Choice } from "@anomaly/tear/mbt";
import { get } from "svelte/store";
import type { CobaltPipelineItem } from "../src/lib/types/workers";
import type { CobaltQueue } from "../src/lib/types/queue";
import type { CobaltCurrentTasks } from "../src/lib/types/task-manager";

const startedWorkers: { workerId: string; parentId: string }[] = [];

// Stub only the browser Web Worker launcher boundary and OPFS/env globals.
Bun.plugin({
    name: "task-queue-worker-boundary",
    setup(build) {
        build.module("$lib/task-manager/run-worker", () => ({
            exports: {
                startWorker(item: CobaltPipelineItem) {
                    startedWorkers.push({ workerId: item.workerId, parentId: item.parentId });
                },
            },
            loader: "object",
        }));
    },
});

type Act =
    | { op: "addSingle"; id: string }
    | { op: "addMerge"; id: string }
    | { op: "workerDone"; parentId: string; workerId: string }
    | { op: "workerError"; parentId: string; workerId: string }
    | { op: "workerProgress"; workerId: string }
    | { op: "removeItem"; id: string }
    | { op: "clearQueue" };

type Reply = { ok: true } | { ok: false; error: string };

interface Snap {
    items: Record<string, { state: string; workerIds: string[]; resultIds: string[]; progress: number }>;
    currentTaskIds: string[];
    currentTaskParents: Record<string, string>;
    launched: { workerId: string; parentId: string }[];
}

interface App {
    queueMod: typeof import("../src/lib/state/task-manager/queue");
    tasksMod: typeof import("../src/lib/state/task-manager/current-tasks");
    unsub: () => void;
    seq: number;
}

function getProgress(item: any, currentTasks: CobaltCurrentTasks): number {
    if (item.state === "done" || item.state === "error") return 1;
    if (item.state === "waiting") return 0;
    let sum = 0;
    for (const worker of item.pipeline) {
        if (item.pipelineResults[worker.workerId]) {
            sum += 1;
        } else {
            const task = currentTasks[worker.workerId];
            sum += (task?.progress?.percentage || 0) / 100;
        }
    }
    return sum / item.pipeline.length;
}

const taskQueueHost = host<App, Act, Reply, Snap>({
    async open() {
        startedWorkers.length = 0;
        const queueMod = await import("../src/lib/state/task-manager/queue");
        const tasksMod = await import("../src/lib/state/task-manager/current-tasks");
        const unsub = queueMod.queue.subscribe(() => {});
        queueMod.clearQueue();
        startedWorkers.length = 0;
        return { queueMod, tasksMod, unsub, seq: 0 };
    },
    act(app, a) {
        try {
            if (a.op === "addSingle") {
                const w1 = `${a.id}-w${++app.seq}`;
                app.queueMod.addItem({
                    id: a.id,
                    state: "waiting",
                    filename: `${a.id}.mp4`,
                    mediaType: "video",
                    pipeline: [
                        { worker: "fetch", workerId: w1, parentId: a.id, workerArgs: { url: "https://ex/1" } },
                    ],
                });
                return { ok: true };
            }
            if (a.op === "addMerge") {
                const w1 = `${a.id}-w${++app.seq}`;
                const w2 = `${a.id}-w${++app.seq}`;
                const w3 = `${a.id}-w${++app.seq}`;
                app.queueMod.addItem({
                    id: a.id,
                    state: "waiting",
                    filename: `${a.id}.mp4`,
                    mediaType: "video",
                    pipeline: [
                        { worker: "fetch", workerId: w1, parentId: a.id, workerArgs: { url: "https://ex/a" } },
                        { worker: "fetch", workerId: w2, parentId: a.id, workerArgs: { url: "https://ex/v" } },
                        {
                            worker: "remux",
                            workerId: w3,
                            parentId: a.id,
                            dependsOn: [w1, w2],
                            workerArgs: { files: [], ffargs: [], output: { type: "video/mp4", format: "mp4" } },
                        },
                    ],
                });
                return { ok: true };
            }
            if (a.op === "workerDone") {
                app.queueMod.pipelineTaskDone(a.parentId, a.workerId, new File(["ok"], `${a.workerId}.bin`));
                return { ok: true };
            }
            if (a.op === "workerError") {
                app.queueMod.itemError(a.parentId, a.workerId, "err.failed");
                return { ok: true };
            }
            if (a.op === "workerProgress") {
                app.tasksMod.updateWorkerProgress(a.workerId, { percentage: 50 });
                return { ok: true };
            }
            if (a.op === "removeItem") {
                app.queueMod.removeItem(a.id);
                return { ok: true };
            }
            if (a.op === "clearQueue") {
                app.queueMod.clearQueue();
                return { ok: true };
            }
            return { ok: false, error: "unknown-op" };
        } catch (err) {
            return { ok: false, error: err instanceof Error ? `${err.name}: ${err.message}` : String(err) };
        }
    },
    observe(app) {
        const q: CobaltQueue = get(app.queueMod.queue);
        const ct: CobaltCurrentTasks = get(app.tasksMod.currentTasks);
        const items: Snap["items"] = {};
        for (const [id, item] of Object.entries(q)) {
            items[id] = {
                state: item.state,
                workerIds: item.pipeline.map((p) => p.workerId),
                resultIds: item.state === "running" ? Object.keys(item.pipelineResults) : [],
                progress: getProgress(item, ct),
            };
        }
        const currentTaskParents: Record<string, string> = {};
        for (const [wid, task] of Object.entries(ct)) {
            currentTaskParents[wid] = task.parentId;
        }
        return {
            items,
            currentTaskIds: Object.keys(ct),
            currentTaskParents,
            launched: startedWorkers.slice(-6),
        };
    },
    close(app) {
        app.queueMod.clearQueue();
        app.unsub();
        startedWorkers.length = 0;
    },
});

export default test<Act, Record<string, never>, { taskQueueHost: typeof taskQueueHost }>({
    id: "task-queue-scheduler",
    maxSteps: 12,
    hosts: { taskQueueHost },
    choices(w): Choice<Act>[] {
        const snap = w.snapshots.taskQueueHost;
        const out: Choice<Act>[] = [choice<Act>({ op: "clearQueue" })];

        for (const id of ["t1", "t2"]) {
            const existing = snap.items[id];
            // Only add fresh tasks or retry errored tasks (matching real UI / createSavePipeline)
            if (!existing || existing.state === "error") {
                out.push(
                    choice<Act>({ op: "addSingle", id }),
                    choice<Act>({ op: "addMerge", id }, 2),
                );
            }
        }

        for (const id of Object.keys(snap.items)) {
            out.push(choice<Act>({ op: "removeItem", id }));
        }

        // Active workers (in currentTasks) can report progress, complete, or error
        for (const wid of snap.currentTaskIds) {
            const parentId = snap.currentTaskParents[wid];
            out.push(
                choice<Act>({ op: "workerDone", parentId, workerId: wid }, 2),
                choice<Act>({ op: "workerError", parentId, workerId: wid }, 2),
                choice<Act>({ op: "workerProgress", workerId: wid }),
            );
        }

        return out;
    },
    act(w, a) {
        w.hosts.taskQueueHost.send(a);
    },
    reply(_w, sent, reply) {
        assert(reply.ok, "no-exception", `action ${sent.action.op} threw: ${!reply.ok ? reply.error : ""}`);
    },
    check(w) {
        const snap = w.snapshots.taskQueueHost;
        const allItems = Object.entries(snap.items);
        const running = allItems.filter(([, it]) => it.state === "running");
        const waiting = allItems.filter(([, it]) => it.state === "waiting");

        assert(
            running.length <= 1,
            "at-most-one-running",
            `expected <= 1 running task, got ${running.map(([id]) => id).join(", ")}`,
        );

        for (const [wid, parentId] of Object.entries(snap.currentTaskParents)) {
            const parent = snap.items[parentId];
            assert(
                parent !== undefined && parent.state === "running",
                "no-orphaned-current-task",
                `worker ${wid} still in currentTasks for ${parentId} (state=${parent?.state ?? "deleted"})`,
            );
        }

        if (running.length === 0 && waiting.length > 0) {
            assert(
                false,
                "waiting-task-started-when-idle",
                `queue has waiting tasks (${waiting.map(([id]) => id).join(", ")}) but nothing is running (currentTasks=${JSON.stringify(snap.currentTaskIds)})`,
            );
        }

        for (const [id, item] of allItems) {
            assert(
                Number.isFinite(item.progress) && item.progress >= 0 && item.progress <= 1,
                "progress-in-bounds",
                `task ${id} progress out of bounds: ${item.progress}`,
            );
        }
    },
});
