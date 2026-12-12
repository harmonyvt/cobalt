// Unified cloud LLM provider & gateway resolution for the Cloudflare Worker.
// Keeps all Anthropic and OpenRouter calls aligned on a single Cloudflare AI Gateway configuration
// (`AI_GATEWAY_BASE_URL`, with legacy `ROAST_BASE_URL` supported as a backwards-compatible fallback)
// and exposes server chat model metadata for `GET /capabilities`.
// Free of Cloudflare runtime imports so node tests load it directly.

export const CLOUD_CHAT_MODEL_DEFAULT = "claude-haiku-5-5";
export const OPENROUTER_CHAT_URL_DEFAULT = "https://openrouter.ai/api/v1/chat/completions";

export type CloudLLMProviderEnv = {
    ANTHROPIC_API_KEY?: string;
    AI_GATEWAY_BASE_URL?: string;
    ROAST_BASE_URL?: string;
    CHAT_MODEL?: string;
    SWARM_MODEL?: string;
    ROAST_MODEL?: string;
    ABOUT_MODEL?: string;
    OPENROUTER_API_KEY?: string;
    AI_TITLE_MODEL?: string;
    AI_TITLES?: string;
};

export type CloudChatCapabilitiesMeta = {
    provider: "anthropic" | "cloudflare-ai-gateway";
    model: string;
    gateway: boolean;
};

const trimSlash = (s: string): string => s.replace(/\/+$/, "");

const isCloudflareGateway = (url: string): boolean => {
    try {
        return new URL(url).hostname === "gateway.ai.cloudflare.com";
    } catch {
        return false;
    }
};

/**
 * Normalizes a Cloudflare AI Gateway base URL to its gateway root
 * (`https://gateway.ai.cloudflare.com/v1/<account>/<gateway>`), stripping any trailing provider slug
 * such as `/anthropic`, `/openrouter`, or `/compat`.
 */
export function cloudflareGatewayRoot(rawUrl: string | undefined): string | null {
    const trimmed = rawUrl?.trim();
    if (!trimmed || !isCloudflareGateway(trimmed)) return null;
    try {
        const u = new URL(trimmed);
        const parts = u.pathname.split("/").filter(Boolean);
        // Expected shape: /v1/<account>/<gateway>[/<provider>...]
        if (parts.length >= 3 && parts[0] === "v1") {
            return `${u.origin}/${parts.slice(0, 3).join("/")}`;
        }
        return trimSlash(trimmed);
    } catch {
        return null;
    }
}

/**
 * Resolves the Anthropic SDK `baseURL`:
 * 1. `AI_GATEWAY_BASE_URL` (if a Cloudflare AI Gateway root, appends `/anthropic`).
 * 2. Legacy `ROAST_BASE_URL` (preserved for backwards compatibility).
 * 3. `undefined` (direct `https://api.anthropic.com`).
 */
export function anthropicBaseUrlFrom(env: Pick<CloudLLMProviderEnv, "AI_GATEWAY_BASE_URL" | "ROAST_BASE_URL">): string | undefined {
    const explicit = env.AI_GATEWAY_BASE_URL?.trim();
    if (explicit) {
        const root = cloudflareGatewayRoot(explicit);
        return root ? `${root}/anthropic` : trimSlash(explicit);
    }
    const legacy = env.ROAST_BASE_URL?.trim();
    if (legacy) {
        const root = cloudflareGatewayRoot(legacy);
        return root ? `${root}/anthropic` : trimSlash(legacy);
    }
    return undefined;
}

/**
 * Resolves the OpenRouter chat completions URL:
 * Routes through Cloudflare AI Gateway (`/openrouter/chat/completions`) whenever a Cloudflare
 * AI Gateway URL is configured via `AI_GATEWAY_BASE_URL` (or legacy `ROAST_BASE_URL`), otherwise
 * falls back to direct `https://openrouter.ai/api/v1/chat/completions`.
 */
export function openRouterChatUrlFrom(env: Pick<CloudLLMProviderEnv, "AI_GATEWAY_BASE_URL" | "ROAST_BASE_URL">): string {
    const root = cloudflareGatewayRoot(env.AI_GATEWAY_BASE_URL) ?? cloudflareGatewayRoot(env.ROAST_BASE_URL);
    if (root) return `${root}/openrouter/chat/completions`;
    return OPENROUTER_CHAT_URL_DEFAULT;
}

/**
 * Resolves the Swarm runner model id: honors `SWARM_MODEL` when set, otherwise defaults to Haiku 5.5
 * so changing `CHAT_MODEL` does not silently change swarm economics.
 */
export function swarmModelIdFrom(env: Pick<CloudLLMProviderEnv, "SWARM_MODEL">): string {
    return env.SWARM_MODEL?.trim() || CLOUD_CHAT_MODEL_DEFAULT;
}

/**
 * Public metadata advertised by `GET /capabilities` when Cloud Library Chat is enabled,
 * letting Apple clients show an unambiguous Cloud provider + model identity pill.
 */
export function cloudChatCapabilitiesMeta(
    env: Pick<CloudLLMProviderEnv, "AI_GATEWAY_BASE_URL" | "ROAST_BASE_URL" | "CHAT_MODEL">,
    activeModel?: string | null,
): CloudChatCapabilitiesMeta {
    const baseURL = anthropicBaseUrlFrom(env);
    const gateway = !!baseURL && isCloudflareGateway(baseURL);
    const model = activeModel?.trim() || env.CHAT_MODEL?.trim() || CLOUD_CHAT_MODEL_DEFAULT;
    return {
        provider: gateway ? "cloudflare-ai-gateway" : "anthropic",
        model,
        gateway,
    };
}
