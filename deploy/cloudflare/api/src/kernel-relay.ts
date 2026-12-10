// The DeviceKernelRelay Durable Object (Phase 3A): holds persistent WebSocket Hibernation bridges from the
// owner's iPhone/Mac capystore Unkernel Linux VM and relays remote MCP/box RPC calls to the attached device.
// Singleton: idFromName("main"). Imported only by src/index.ts (`cloudflare:workers` does not exist under Node).
// Pure protocol, state, and routing rules live in src/kernel-relay-core.ts and are tested under Node there.

import { DurableObject } from "cloudflare:workers";
import { KEY_ID_HEADER } from "./headers";
import { KernelRelayCore, type RelaySocket } from "./kernel-relay-core";
import { capture, kernelRelayEvent, type PostHogEnv } from "./posthog";

export type KernelRelayEnv = Cloudflare.Env & PostHogEnv;

export class DeviceKernelRelay extends DurableObject<KernelRelayEnv> {
    private readonly core: KernelRelayCore;

    constructor(ctx: DurableObjectState, env: KernelRelayEnv) {
        super(ctx, env);
        // Idle iPhone/Mac bridge sockets keep alive with ping/pong without waking the Durable Object ($0 idle billing).
        ctx.setWebSocketAutoResponse(new WebSocketRequestResponsePair("ping", "pong"));
        this.core = new KernelRelayCore({
            storage: ctx.storage,
            getSockets: () => ctx.getWebSockets() as unknown as RelaySocket[],
            now: () => Date.now(),
            onTelemetry: (stage, detail) => {
                void capture(this.env, (p) => this.ctx.waitUntil(p), [kernelRelayEvent(stage, Date.now(), detail)]);
            },
        });
    }

    async fetch(request: Request): Promise<Response> {
        const url = new URL(request.url);
        if (url.pathname === "/bridge" || url.pathname === "/ws") {
            if (request.headers.get("upgrade")?.toLowerCase() !== "websocket") {
                return new Response("expected a websocket", { status: 426 });
            }
            const pair = new WebSocketPair();
            const deviceId = url.searchParams.get("device_id")?.trim() || request.headers.get("x-device-id")?.trim() || null;
            const keyId = request.headers.get(KEY_ID_HEADER);
            const tags = deviceId ? [`device:${deviceId}`] : [];
            this.ctx.acceptWebSocket(pair[1], tags);
            this.core.onAccept(pair[1] as unknown as RelaySocket, { keyId, deviceId });
            return new Response(null, { status: 101, webSocket: pair[0] });
        }
        return this.core.handleHttp(request);
    }

    async webSocketMessage(ws: WebSocket, message: string | ArrayBuffer): Promise<void> {
        await this.core.onMessage(ws as unknown as RelaySocket, message);
    }

    async webSocketClose(ws: WebSocket, code: number, _reason: string, wasClean: boolean): Promise<void> {
        await this.core.onClose(ws as unknown as RelaySocket, code, wasClean);
    }

    async webSocketError(ws: WebSocket): Promise<void> {
        await this.core.onError(ws as unknown as RelaySocket);
    }
}
