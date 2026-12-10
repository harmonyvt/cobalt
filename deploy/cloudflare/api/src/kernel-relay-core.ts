// Pure protocol, state, and routing logic for DeviceKernelRelay (Phase 3A).
// Free of `cloudflare:workers` imports so vitest runs it directly under Node.
// src/kernel-relay.ts is the thin Durable Object wrapper around KernelRelayCore.
import { KEY_ID_HEADER } from "./headers";
import type { KernelRelayStage } from "./posthog";

export const KERNEL_RELAY_NAME = "main";
export const CALL_DEFAULT_TIMEOUT_MS = 60_000;
export const CALL_MAX_TIMEOUT_MS = 125_000;
export const LAST_SEEN_MAX = 16;

export const KERNEL_OFFLINE_CODE = "error.kernel.offline";
export const KERNEL_OFFLINE_MESSAGE = "no device kernel attached — open capystore on iPhone/Mac to attach";
export const KERNEL_DISCONNECTED_CODE = "error.kernel.disconnected";
export const KERNEL_DISCONNECTED_MESSAGE = "device kernel disconnected mid-call";
export const KERNEL_TIMEOUT_CODE = "error.kernel.timeout";
export const KERNEL_TIMEOUT_MESSAGE = "device kernel timed out";
export const KERNEL_CANCELLED_CODE = "error.kernel.cancelled";

const LAST_SEEN_KEY = "kernel:last_seen";

// ---- Wire protocol (matches Phase 3B Swift KernelRelayClient) ---------------------------------------------------------

export type DeviceHelloFrame = {
    t: "hello";
    device_id: string;
    name: string;
    platform: string;
    vm_state: string;
    rootfs_profile: string;
    rootfs_ver: string;
    ram_mb: number;
    memory_cap_mb: number;
    capabilities: string[];
    allow_remote_box?: boolean;
};

export type DeviceStatusFrame = {
    t: "status";
    vm_state?: string;
    ram_mb?: number;
    active_ptys?: number;
    services?: string[];
    allow_remote_box?: boolean;
};

export type DeviceResFrame = {
    t: "res";
    id: string;
    ok: boolean;
    result?: unknown;
    error?: { code?: string; message?: string };
};

export type DeviceFrame = DeviceHelloFrame | DeviceStatusFrame | DeviceResFrame;

export type RelayReqFrame = {
    t: "req";
    id: string;
    op: string;
    args: Record<string, unknown>;
    timeout_ms: number;
    caller: string;
};

export type RelayCancelFrame = {
    t: "cancel";
    id: string;
};

export type RelayOutboundFrame = RelayReqFrame | RelayCancelFrame;

// ---- State shapes -----------------------------------------------------------------------------------------------------

export type DeviceKernelInfo = {
    device_id: string;
    name: string;
    platform: string;
    vm_state: string;
    rootfs_profile: string;
    rootfs_ver: string;
    ram_mb: number;
    memory_cap_mb: number;
    capabilities: string[];
    allow_remote_box: boolean;
    active_ptys: number;
    services: string[];
    connected: boolean;
    connected_at: number | null;
    last_seen_at: number;
};

export type SocketAttachment = {
    key_id: string | null;
    device_id: string | null;
    name: string;
    platform: string;
    vm_state: string;
    rootfs_profile: string;
    rootfs_ver: string;
    ram_mb: number;
    memory_cap_mb: number;
    capabilities: string[];
    allow_remote_box: boolean;
    active_ptys: number;
    services: string[];
    connected_at: number;
    last_seen_at: number;
};

type StoredLastSeen = Record<string, Omit<DeviceKernelInfo, "connected">>;

export type KernelCallRequest = {
    device_id?: string;
    op: string;
    args?: Record<string, unknown>;
    timeout_ms?: number;
    caller?: string;
    require_remote_box?: boolean;
};

export type KernelDevicesReply = {
    connected: boolean;
    devices: DeviceKernelInfo[];
};

export type KernelCallOutcome =
    | { status: 200; body: { ok: true; device_id: string; result: unknown } }
    | { status: number; body: { ok: false; device_id?: string; error: string; message: string } };

// ---- Core abstractions (testable under Node) --------------------------------------------------------------------------

export type RelaySocket = {
    send(message: string): void;
    close(code?: number, reason?: string): void;
    serializeAttachment(value: unknown): void;
    deserializeAttachment(): unknown;
};

export type RelayStorage = {
    get<T>(key: string): Promise<T | undefined>;
    put(key: string, value: unknown): Promise<void>;
};

export type KernelRelayDeps = {
    storage: RelayStorage;
    getSockets: () => RelaySocket[];
    now: () => number;
    newId?: () => string;
    setTimer?: (fn: () => void, ms: number) => unknown;
    clearTimer?: (t: unknown) => void;
    onTelemetry?: (stage: KernelRelayStage, detail: Record<string, unknown>) => void;
};

type PendingCall = {
    id: string;
    ws: RelaySocket;
    deviceId: string;
    timer: unknown;
    resolve: (outcome: KernelCallOutcome, stage: KernelRelayStage, errorCode?: string) => void;
};

// ---- Helpers ----------------------------------------------------------------------------------------------------------

const isRecord = (v: unknown): v is Record<string, unknown> => !!v && typeof v === "object" && !Array.isArray(v);
const strOr = (v: unknown, fallback: string): string => (typeof v === "string" && v.trim() !== "" ? v : fallback);
const numOr = (v: unknown, fallback: number): number => (typeof v === "number" && Number.isFinite(v) ? v : fallback);
const strArr = (v: unknown): string[] => (Array.isArray(v) ? v.filter((x): x is string => typeof x === "string") : []);

export function clampTimeoutMs(timeoutMs?: number): number {
    if (typeof timeoutMs !== "number" || !Number.isFinite(timeoutMs)) return CALL_DEFAULT_TIMEOUT_MS;
    return Math.min(Math.max(1, Math.floor(timeoutMs)), CALL_MAX_TIMEOUT_MS);
}

function readAttachment(ws: RelaySocket): SocketAttachment | null {
    try {
        const raw = ws.deserializeAttachment();
        if (!isRecord(raw)) return null;
        return {
            key_id: typeof raw.key_id === "string" ? raw.key_id : null,
            device_id: typeof raw.device_id === "string" ? raw.device_id : null,
            name: typeof raw.name === "string" ? raw.name : "",
            platform: typeof raw.platform === "string" ? raw.platform : "unknown",
            vm_state: typeof raw.vm_state === "string" ? raw.vm_state : "unknown",
            rootfs_profile: typeof raw.rootfs_profile === "string" ? raw.rootfs_profile : "",
            rootfs_ver: typeof raw.rootfs_ver === "string" ? raw.rootfs_ver : "",
            ram_mb: numOr(raw.ram_mb, 0),
            memory_cap_mb: numOr(raw.memory_cap_mb, 0),
            capabilities: strArr(raw.capabilities),
            allow_remote_box: raw.allow_remote_box !== false,
            active_ptys: numOr(raw.active_ptys, 0),
            services: strArr(raw.services),
            connected_at: numOr(raw.connected_at, 0),
            last_seen_at: numOr(raw.last_seen_at, 0),
        };
    } catch {
        return null;
    }
}

function attachmentToInfo(att: SocketAttachment, connected: boolean): DeviceKernelInfo {
    return {
        device_id: att.device_id!,
        name: att.name,
        platform: att.platform,
        vm_state: att.vm_state,
        rootfs_profile: att.rootfs_profile,
        rootfs_ver: att.rootfs_ver,
        ram_mb: att.ram_mb,
        memory_cap_mb: att.memory_cap_mb,
        capabilities: att.capabilities,
        allow_remote_box: att.allow_remote_box,
        active_ptys: att.active_ptys,
        services: att.services,
        connected,
        connected_at: connected ? att.connected_at : null,
        last_seen_at: att.last_seen_at,
    };
}

function deviceErrorStatus(code: string): number {
    if (code.includes("not_found")) return 404;
    if (code.includes("bad_request") || code.includes("invalid")) return 400;
    if (code.includes("too_large")) return 413;
    if (code.includes("timeout")) return 504;
    if (code.includes("offline") || code.includes("unavailable") || code.includes("disconnected")) return 503;
    return 502;
}

function safeCloseCode(code?: number): number {
    if (typeof code === "number" && code >= 1000 && code < 5000 && code !== 1005 && code !== 1006) return code;
    return 1000;
}

// ---- KernelRelayCore --------------------------------------------------------------------------------------------------

export class KernelRelayCore {
    #d: KernelRelayDeps;
    #pending = new Map<string, PendingCall>();
    #connectedAt = new WeakMap<RelaySocket, number>();

    constructor(deps: KernelRelayDeps) {
        this.#d = deps;
    }

    get pendingCount(): number {
        return this.#pending.size;
    }

    #emit(stage: KernelRelayStage, detail: Record<string, unknown>): void {
        try {
            this.#d.onTelemetry?.(stage, detail);
        } catch {
            // telemetry must never interrupt relay state transitions
        }
    }

    // Initialize attachment right after ctx.acceptWebSocket so the socket has metadata even before `hello`.
    onAccept(ws: RelaySocket, init: { keyId: string | null; deviceId: string | null }): void {
        const now = this.#d.now();
        this.#connectedAt.set(ws, now);
        const att: SocketAttachment = {
            key_id: init.keyId,
            device_id: init.deviceId,
            name: init.deviceId ?? "",
            platform: "unknown",
            vm_state: "connecting",
            rootfs_profile: "",
            rootfs_ver: "",
            ram_mb: 0,
            memory_cap_mb: 0,
            capabilities: [],
            allow_remote_box: true,
            active_ptys: 0,
            services: [],
            connected_at: now,
            last_seen_at: now,
        };
        ws.serializeAttachment(att);
    }

    async #loadLastSeen(): Promise<StoredLastSeen> {
        const stored = await this.#d.storage.get<StoredLastSeen>(LAST_SEEN_KEY);
        return stored && isRecord(stored) ? { ...stored } : {};
    }

    async #saveLastSeen(att: SocketAttachment): Promise<void> {
        if (!att.device_id) return;
        const map = await this.#loadLastSeen();
        const { connected: _c, ...rest } = attachmentToInfo(att, false);
        map[att.device_id] = rest;
        // Keep only the LAST_SEEN_MAX most recently seen devices.
        const entries = Object.entries(map).sort((a, b) => b[1].last_seen_at - a[1].last_seen_at);
        const trimmed: StoredLastSeen = Object.fromEntries(entries.slice(0, LAST_SEEN_MAX));
        await this.#d.storage.put(LAST_SEEN_KEY, trimmed);
    }

    #setTimer(fn: () => void, ms: number): unknown {
        return (this.#d.setTimer ?? ((cb, delay) => setTimeout(cb, delay)))(fn, ms);
    }

    #clearTimer(t: unknown): void {
        (this.#d.clearTimer ?? ((handle) => clearTimeout(handle as ReturnType<typeof setTimeout>)))(t);
    }

    #newId(): string {
        return this.#d.newId ? this.#d.newId() : crypto.randomUUID();
    }

    // Process one incoming WebSocket frame from a connected device.
    async onMessage(ws: RelaySocket, raw: string | ArrayBuffer): Promise<void> {
        const text = typeof raw === "string" ? raw : new TextDecoder().decode(raw);
        let frame: unknown;
        try {
            frame = JSON.parse(text);
        } catch {
            return;
        }
        if (!isRecord(frame) || typeof frame.t !== "string") return;

        const now = this.#d.now();
        const prev = readAttachment(ws);

        if (frame.t === "hello") {
            const deviceId = strOr(frame.device_id, prev?.device_id ?? "");
            if (!deviceId) return;
            const connectedAt = prev?.connected_at || this.#connectedAt.get(ws) || now;
            this.#connectedAt.set(ws, connectedAt);
            const next: SocketAttachment = {
                key_id: prev?.key_id ?? null,
                device_id: deviceId,
                name: strOr(frame.name, deviceId),
                platform: strOr(frame.platform, "unknown"),
                vm_state: strOr(frame.vm_state, "ready"),
                rootfs_profile: strOr(frame.rootfs_profile, ""),
                rootfs_ver: strOr(frame.rootfs_ver, ""),
                ram_mb: numOr(frame.ram_mb, 0),
                memory_cap_mb: numOr(frame.memory_cap_mb, 0),
                capabilities: strArr(frame.capabilities),
                allow_remote_box: frame.allow_remote_box !== false,
                active_ptys: prev?.active_ptys ?? 0,
                services: prev?.services ?? [],
                connected_at: connectedAt,
                last_seen_at: now,
            };
            ws.serializeAttachment(next);
            // If an older socket for the same device_id is still open, fail its in-flight calls and close it cleanly.
            let replacedStale = false;
            for (const other of this.#d.getSockets()) {
                if (other === ws) continue;
                const otherAtt = readAttachment(other);
                if (otherAtt?.device_id === deviceId) {
                    replacedStale = true;
                    this.#failSocketPending(other);
                    try {
                        other.close(1000, "replaced");
                    } catch {
                        // already closed
                    }
                }
            }
            await this.#saveLastSeen(next);
            this.#emit("connected", {
                platform: next.platform,
                rootfs_profile: next.rootfs_profile,
                memory_cap_mb: next.memory_cap_mb,
                allow_remote_box: next.allow_remote_box,
                replaced_stale: replacedStale,
            });
            return;
        }

        if (frame.t === "status") {
            if (!prev) return;
            const next: SocketAttachment = {
                ...prev,
                vm_state: typeof frame.vm_state === "string" ? frame.vm_state : prev.vm_state,
                ram_mb: typeof frame.ram_mb === "number" && Number.isFinite(frame.ram_mb) ? frame.ram_mb : prev.ram_mb,
                active_ptys: typeof frame.active_ptys === "number" && Number.isFinite(frame.active_ptys) ? frame.active_ptys : prev.active_ptys,
                services: Array.isArray(frame.services) ? strArr(frame.services) : prev.services,
                allow_remote_box: typeof frame.allow_remote_box === "boolean" ? frame.allow_remote_box : prev.allow_remote_box,
                last_seen_at: now,
            };
            ws.serializeAttachment(next);
            await this.#saveLastSeen(next);
            return;
        }

        if (frame.t === "res") {
            const id = typeof frame.id === "string" ? frame.id : "";
            if (!id) return;
            if (prev) {
                ws.serializeAttachment({ ...prev, last_seen_at: now });
            }
            const entry = this.#pending.get(id);
            if (!entry || entry.ws !== ws) return;
            this.#pending.delete(id);
            this.#clearTimer(entry.timer);
            if (frame.ok === true) {
                entry.resolve({ status: 200, body: { ok: true, device_id: entry.deviceId, result: frame.result ?? null } }, "rpc");
            } else {
                const errObj = isRecord(frame.error) ? frame.error : {};
                const code = strOr(errObj.code, "error.kernel.failed");
                const message = strOr(errObj.message, code);
                entry.resolve({ status: deviceErrorStatus(code), body: { ok: false, device_id: entry.deviceId, error: code, message } }, "rpc", code);
            }
        }
    }

    #failSocketPending(ws: RelaySocket): number {
        let cancelled = 0;
        for (const [id, entry] of this.#pending) {
            if (entry.ws !== ws) continue;
            cancelled++;
            this.#pending.delete(id);
            this.#clearTimer(entry.timer);
            entry.resolve(
                {
                    status: 503,
                    body: { ok: false, device_id: entry.deviceId, error: KERNEL_DISCONNECTED_CODE, message: KERNEL_DISCONNECTED_MESSAGE },
                },
                "rpc",
                KERNEL_DISCONNECTED_CODE,
            );
        }
        return cancelled;
    }

    async onClose(ws: RelaySocket, code?: number, wasClean?: boolean): Promise<void> {
        const inFlightCancelled = this.#failSocketPending(ws);
        const att = readAttachment(ws);
        const now = this.#d.now();
        const connectedAt = this.#connectedAt.get(ws) ?? att?.connected_at ?? now;
        this.#connectedAt.delete(ws);
        if (att?.device_id) {
            await this.#saveLastSeen({ ...att, last_seen_at: now }).catch(() => {});
        }
        try {
            ws.close(safeCloseCode(code));
        } catch {
            // already closed
        }
        const closeCode = typeof code === "number" ? code : 1000;
        const isClean = typeof wasClean === "boolean" ? wasClean : closeCode === 1000 || closeCode === 1001;
        this.#emit("disconnected", {
            code: closeCode,
            was_clean: isClean,
            in_flight_cancelled: inFlightCancelled,
            session_ms: Math.max(0, Math.round(now - connectedAt)),
        });
    }

    async onError(ws: RelaySocket): Promise<void> {
        await this.onClose(ws, 1011, false);
    }

    // List connected devices (from live hibernating sockets) plus last-seen offline metadata from storage.
    async devices(): Promise<KernelDevicesReply> {
        const liveById = new Map<string, DeviceKernelInfo>();
        for (const ws of this.#d.getSockets()) {
            const att = readAttachment(ws);
            if (!att?.device_id) continue;
            const info = attachmentToInfo(att, true);
            const prev = liveById.get(info.device_id);
            if (!prev || info.last_seen_at >= prev.last_seen_at) {
                liveById.set(info.device_id, info);
            }
        }
        const live = [...liveById.values()].sort((a, b) => b.last_seen_at - a.last_seen_at);
        const stored = await this.#loadLastSeen();
        const offline: DeviceKernelInfo[] = Object.values(stored)
            .filter((d) => !liveById.has(d.device_id))
            .map((d) => ({ ...d, connected: false, connected_at: null }))
            .sort((a, b) => b.last_seen_at - a.last_seen_at);
        return { connected: live.length > 0, devices: [...live, ...offline] };
    }

    // Pick a live socket matching explicit device_id or most recently active connected device.
    #pickSocket(deviceId?: string, requireRemoteBox = false): { ws: RelaySocket; att: SocketAttachment } | null {
        const candidates: { ws: RelaySocket; att: SocketAttachment }[] = [];
        for (const ws of this.#d.getSockets()) {
            const att = readAttachment(ws);
            if (!att?.device_id) continue;
            if (deviceId && att.device_id !== deviceId) continue;
            if (requireRemoteBox && att.allow_remote_box === false) continue;
            candidates.push({ ws, att });
        }
        if (candidates.length === 0) return null;
        candidates.sort((a, b) => b.att.last_seen_at - a.att.last_seen_at);
        return candidates[0]!;
    }

    // Dispatch one RPC call over WebSocket and await its matching `res` frame.
    async call(req: KernelCallRequest, signal?: AbortSignal): Promise<KernelCallOutcome> {
        const target = this.#pickSocket(req.device_id, req.require_remote_box === true);
        if (!target) {
            this.#emit("offline", { op: req.op });
            return { status: 503, body: { ok: false, error: KERNEL_OFFLINE_CODE, message: KERNEL_OFFLINE_MESSAGE } };
        }
        const id = this.#newId();
        const timeoutMs = clampTimeoutMs(req.timeout_ms);
        const deviceId = target.att.device_id!;
        const startedAt = this.#d.now();
        const frame: RelayReqFrame = {
            t: "req",
            id,
            op: req.op,
            args: req.args ?? {},
            timeout_ms: timeoutMs,
            caller: req.caller ?? "mcp",
        };

        const sendCancel = () => {
            try {
                const cancel: RelayCancelFrame = { t: "cancel", id };
                target.ws.send(JSON.stringify(cancel));
            } catch {
                // socket already closed
            }
        };

        return await new Promise<KernelCallOutcome>((resolve) => {
            let settled = false;
            const finish = (outcome: KernelCallOutcome, stage: KernelRelayStage, errorCode?: string) => {
                if (settled) return;
                settled = true;
                this.#pending.delete(id);
                this.#clearTimer(timer);
                signal?.removeEventListener("abort", onAbort);
                const ms = Math.max(0, Math.round(this.#d.now() - startedAt));
                this.#emit(stage, {
                    op: req.op,
                    ok: outcome.body.ok,
                    ms,
                    ...(errorCode ? { error_code: errorCode } : {}),
                });
                resolve(outcome);
            };

            const onAbort = () => {
                sendCancel();
                finish(
                    {
                        status: 504,
                        body: { ok: false, device_id: deviceId, error: KERNEL_TIMEOUT_CODE, message: "device kernel call aborted" },
                    },
                    "rpc_cancelled",
                    KERNEL_CANCELLED_CODE,
                );
            };

            const timer = this.#setTimer(() => {
                sendCancel();
                finish(
                    {
                        status: 504,
                        body: { ok: false, device_id: deviceId, error: KERNEL_TIMEOUT_CODE, message: KERNEL_TIMEOUT_MESSAGE },
                    },
                    "rpc_timeout",
                    KERNEL_TIMEOUT_CODE,
                );
            }, timeoutMs);

            if (signal) {
                if (signal.aborted) {
                    onAbort();
                    return;
                }
                signal.addEventListener("abort", onAbort, { once: true });
            }

            this.#pending.set(id, { id, ws: target.ws, deviceId, timer, resolve: finish });

            try {
                target.ws.send(JSON.stringify(frame));
            } catch {
                finish(
                    {
                        status: 503,
                        body: { ok: false, device_id: deviceId, error: KERNEL_DISCONNECTED_CODE, message: KERNEL_DISCONNECTED_MESSAGE },
                    },
                    "rpc",
                    KERNEL_DISCONNECTED_CODE,
                );
            }
        });
    }

    // Handle internal HTTP requests routed into the DO (/devices, /call).
    async handleHttp(request: Request): Promise<Response> {
        const { pathname } = new URL(request.url);
        if (pathname === "/devices" && request.method === "GET") {
            return new Response(JSON.stringify(await this.devices()), {
                status: 200,
                headers: { "content-type": "application/json" },
            });
        }
        if (pathname === "/call" && request.method === "POST") {
            let body: unknown;
            try {
                body = await request.json();
            } catch {
                return new Response(JSON.stringify({ ok: false, error: "error.api.bad_request", message: "invalid JSON body" }), {
                    status: 400,
                    headers: { "content-type": "application/json" },
                });
            }
            if (!isRecord(body) || typeof body.op !== "string" || body.op.trim() === "") {
                return new Response(JSON.stringify({ ok: false, error: "error.api.bad_request", message: "missing op" }), {
                    status: 400,
                    headers: { "content-type": "application/json" },
                });
            }
            const req: KernelCallRequest = {
                ...(typeof body.device_id === "string" && body.device_id.trim() !== "" ? { device_id: body.device_id.trim() } : {}),
                op: body.op.trim(),
                args: isRecord(body.args) ? body.args : {},
                ...(typeof body.timeout_ms === "number" ? { timeout_ms: body.timeout_ms } : {}),
                ...(typeof body.caller === "string" ? { caller: body.caller } : {}),
                ...(body.require_remote_box === true ? { require_remote_box: true } : {}),
            };
            const out = await this.call(req, request.signal);
            return new Response(JSON.stringify(out.body), {
                status: out.status,
                headers: { "content-type": "application/json" },
            });
        }
        return new Response("not found", { status: 404 });
    }
}

// ---- Worker-side port (same pattern as roomPort in src/stage.ts) ------------------------------------------------------

export type KernelRelayNamespace = {
    idFromName(name: string): unknown;
    get(id: any): { fetch(request: Request): Promise<Response> };
};

export type KernelCallReply =
    | { ok: true; device_id: string; result: unknown }
    | { ok: false; status: number; code: string; message: string; device_id?: string };

export interface KernelRelayPort {
    devices(): Promise<KernelDevicesReply>;
    call(req: KernelCallRequest, signal?: AbortSignal): Promise<KernelCallReply>;
    bridge(request: Request, keyId: string): Promise<Response>;
}

export function kernelRelayPort(ns: KernelRelayNamespace): KernelRelayPort {
    const stub = () => ns.get(ns.idFromName(KERNEL_RELAY_NAME));
    return {
        async devices(): Promise<KernelDevicesReply> {
            const res = await stub().fetch(new Request("https://kernel-relay.internal/devices", { method: "GET" }));
            if (!res.ok) return { connected: false, devices: [] };
            const body = (await res.json().catch(() => null)) as Partial<KernelDevicesReply> | null;
            return {
                connected: body?.connected === true,
                devices: Array.isArray(body?.devices) ? body.devices : [],
            };
        },
        async call(req: KernelCallRequest, signal?: AbortSignal): Promise<KernelCallReply> {
            const res = await stub().fetch(
                new Request("https://kernel-relay.internal/call", {
                    method: "POST",
                    headers: { "content-type": "application/json" },
                    body: JSON.stringify(req),
                    ...(signal ? { signal } : {}),
                }),
            );
            const body = (await res.json().catch(() => null)) as Record<string, unknown> | null;
            if (res.ok && body?.ok === true) {
                return {
                    ok: true,
                    device_id: typeof body.device_id === "string" ? body.device_id : "",
                    result: body.result ?? null,
                };
            }
            const code = typeof body?.error === "string" ? body.error : res.status === 504 ? KERNEL_TIMEOUT_CODE : KERNEL_OFFLINE_CODE;
            const message = typeof body?.message === "string" ? body.message : code;
            return {
                ok: false,
                status: res.status || 503,
                code,
                message,
                ...(typeof body?.device_id === "string" ? { device_id: body.device_id } : {}),
            };
        },
        bridge(request: Request, keyId: string): Promise<Response> {
            const u = new URL(request.url);
            const headers = new Headers(request.headers);
            headers.delete("Authorization");
            headers.set(KEY_ID_HEADER, keyId);
            return stub().fetch(new Request(`https://kernel-relay.internal/bridge${u.search}`, { method: "GET", headers }));
        },
    };
}
