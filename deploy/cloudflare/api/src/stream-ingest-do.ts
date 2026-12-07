// The StreamIngest Durable Object: one instance per large-file studio session. Copies a Range-capable remote video
// directly into R2 `cobalt-originals` via multipart upload in its alarm loop, pushing Live Activity progress through
// CobaltContainer's container-free /live/internal/* routes. Pure logic lives in stream-ingest.ts (tested under node).
import { getContainer } from "@cloudflare/containers";
import { DurableObject } from "cloudflare:workers";
import { shareBaseFrom } from "./deps";
import type { LiveSaveEvent } from "./live";
import { handleStreamIngestRoute, StreamIngestCore } from "./stream-ingest";
import { purgeFrom } from "./visibility";
import type { WorkerEnv } from "./worker";

type Env = WorkerEnv & { COBALT: DurableObjectNamespace<any> };

function fixedLengthCopy(stream: ReadableStream, length: number): ReadableStream {
    const fls = new FixedLengthStream(length);
    // Copy chunk by chunk: ReadableStream.pipeTo() between streams is not implemented in Workers runtime.
    void (async () => {
        const reader = stream.getReader();
        const writer = fls.writable.getWriter();
        try {
            for (;;) {
                const { done, value } = await reader.read();
                if (done) break;
                await writer.write(value);
            }
            await writer.close();
        } catch (e) {
            console.error("[stream-ingest] fixedLength copy failed", String(e));
            await writer.abort(e).catch(() => {});
            await reader.cancel(e).catch(() => {});
        }
    })();
    return fls.readable;
}

export class StreamIngest extends DurableObject<Env> {
    private core: StreamIngestCore;

    constructor(ctx: DurableObjectState, env: Env) {
        super(ctx, env);
        const storage = ctx.storage;
        const internalKey = env.COBALT_API_KEY;
        const mainLive = () => getContainer(env.COBALT as any, "main");
        this.core = new StreamIngestCore({
            storage: {
                get: (k) => storage.get(k),
                put: (k, v) => storage.put(k, v),
                delete: (k) => storage.delete(k),
                list: (o) => storage.list(o),
            },
            db: env.DB,
            originals: env.ORIGINALS,
            media: env.MEDIA,
            mediaBaseUrl: env.MEDIA_BASE_URL,
            shareBaseUrl: shareBaseFrom(env),
            purge: purgeFrom(env),
            now: () => Date.now(),
            sleep: (ms) => new Promise((r) => setTimeout(r, ms)),
            fixedLength: fixedLengthCopy,
            setAlarm: async (inMs) => {
                await storage.setAlarm(Date.now() + Math.max(0, inMs));
            },
            live: {
                onSave: async (sid: string, event: LiveSaveEvent) => {
                    const res = await mainLive().fetch(
                        new Request("https://do.internal/live/internal/save", {
                            method: "POST",
                            headers: {
                                "content-type": "application/json",
                                "x-internal-key": internalKey,
                            },
                            body: JSON.stringify({ sid, event }),
                        }),
                    );
                    await res.body?.cancel().catch(() => {});
                },
            },
        });
    }

    override async fetch(request: Request): Promise<Response> {
        return handleStreamIngestRoute(this.core, request, this.env.COBALT_API_KEY);
    }

    override async alarm(): Promise<void> {
        try {
            await this.core.tick();
        } catch (e) {
            console.error("[stream-ingest] alarm tick failed", String(e));
            await this.ctx.storage.setAlarm(Date.now() + 5_000);
        }
    }
}
