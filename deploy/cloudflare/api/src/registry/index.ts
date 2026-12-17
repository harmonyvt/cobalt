// The registry every request and chat call goes through (APP-API-CONTRACT.md section 33). Add an area's ops here; each
// area keeps its ops in ops/<area>.ts.
import { AGENT_OPS } from "./ops/agents";
import { AUDIO_OPS } from "./ops/audio";
import { AUTH_OPS } from "./ops/auth";
import { BOX_OPS } from "./ops/box";
import { KERNEL_OPS } from "./ops/kernel";
import { BOORU_OPS } from "./ops/booru";
import { YTDLP_OPS } from "./ops/ytdlp";
import { CHAT_OPS } from "./ops/chat";
import { CHAT_VIDEO_OPS } from "./ops/chat-video";
import { CHAT_SHARE_OPS } from "./ops/chat-share";
import { EDITOR_OPS } from "./ops/editor";
import { FRAME_OPS } from "./ops/frames";
import { COMPARE_OPS } from "./ops/compare";
import { EXPORT_OPS } from "./ops/export";
import { POST_FRAME_OPS } from "./ops/post-frame";
import { HIDDEN_OPS } from "./ops/hidden";
import { HOST_OPS } from "./ops/hosts";
import { LIBRARY_OPS } from "./ops/library";
import { SYNC_OPS } from "./ops/sync";
import { LIBRARY_ADMIN_OPS } from "./ops/library-admin";
import { LIVE_OPS } from "./ops/live";
import { LIBRARY_WRITE_OPS } from "./ops/library-writes";
import { MAKE_OPS } from "./ops/make";
import { RMBG_OPS } from "./ops/rmbg";
import { MCP_OPS } from "./ops/mcp";
import { NAMES_OPS } from "./ops/names";
import { PRIVATE_OPS } from "./ops/private";
import { SHARE_OPS } from "./ops/share";
import { SEVENTV_OPS } from "./ops/seventv";
import { STAGE_OPS } from "./ops/stage";
import { SWARM_OPS } from "./ops/swarm";
import { SYSTEM_OPS } from "./ops/system";
import { TV_OPS } from "./ops/tv";
import { TWITCH_OPS } from "./ops/twitch";
import { Registry } from "./registry";
import { toolTypesFor } from "./typescript";
import type { AiFlags } from "./op";

export const REGISTRY = new Registry([
    ...LIBRARY_OPS,
    ...SYNC_OPS,
    ...LIBRARY_WRITE_OPS,
    ...LIBRARY_ADMIN_OPS,
    ...AUDIO_OPS,
    ...CHAT_OPS,
    ...CHAT_SHARE_OPS,
    ...MAKE_OPS,
    ...RMBG_OPS,
    ...CHAT_VIDEO_OPS,
    ...AGENT_OPS,
    ...SWARM_OPS,
    ...EDITOR_OPS,
    ...POST_FRAME_OPS,
    ...SHARE_OPS,
    ...PRIVATE_OPS,
    ...HIDDEN_OPS,
    ...NAMES_OPS,
    ...STAGE_OPS,
    ...SEVENTV_OPS,
    ...BOORU_OPS,
    ...BOX_OPS,
    ...KERNEL_OPS,
    ...YTDLP_OPS,
    ...FRAME_OPS,
    ...COMPARE_OPS,
    ...EXPORT_OPS,
    ...LIVE_OPS,
    ...TV_OPS,
    ...TWITCH_OPS,
    ...SYSTEM_OPS,
    ...MCP_OPS,
    ...AUTH_OPS,
    ...HOST_OPS,
]);

// The model's cheat sheet for the sandbox API, generated from the ops (`search` only while meaning search is on, `box`
// only while the workbench is on).
export const toolTypes = (search: boolean, registry: Registry = REGISTRY, box = false, extra: Partial<AiFlags> = {}): string =>
    toolTypesFor(registry, { ...extra, search, box });
export const TOOL_TYPES = toolTypes(true);

export { defineOp, ok, OpError, type Op, type OpContext, type OpReply } from "./op";
export { Registry } from "./registry";
export { handleOp } from "./http";
export { opBase, forCall, type OpBase } from "./context";
export { chatToolbox, runOp } from "./ai";
