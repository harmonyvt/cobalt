// Apple TV multi-stream handoff routes: optional cloud fallback when Apple TV's app was closed (10-minute TTL in
// the main Durable Object's storage; never wakes the container). Keyed, CORS-enabled, no-store, hidden from chat AI.
import * as z from "zod";
import { defineOp, type HttpMethod } from "../op";

const tvHandoffOp = (name: string, method: HttpMethod, summary: string) =>
    defineOp({
        name,
        route: { method, path: "/tv/handoff" },
        auth: "key",
        runs: "durable_object",
        cors: true,
        noStore: true,
        input: z.object({}),
        ai: { tier: "hidden", summary },
    });

export const TV_OPS = [
    tvHandoffOp("tv.handoff.put", "PUT", "Queue a multi-stream handoff payload for Apple TV (10-minute TTL)."),
    tvHandoffOp("tv.handoff.get", "GET", "Read (and optionally consume) a pending Apple TV multi-stream handoff."),
    tvHandoffOp("tv.handoff.delete", "DELETE", "Clear any pending Apple TV multi-stream handoff."),
];
