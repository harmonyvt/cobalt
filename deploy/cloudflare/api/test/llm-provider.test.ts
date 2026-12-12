import { describe, expect, it } from "vitest";
import {
    anthropicBaseUrlFrom,
    CLOUD_CHAT_MODEL_DEFAULT,
    cloudChatCapabilitiesMeta,
    cloudflareGatewayRoot,
    OPENROUTER_CHAT_URL_DEFAULT,
    openRouterChatUrlFrom,
    swarmModelIdFrom,
} from "../src/llm-provider";

describe("llm-provider unified gateway resolution", () => {
    it("normalizes Cloudflare AI Gateway root with or without provider suffix", () => {
        expect(cloudflareGatewayRoot("https://gateway.ai.cloudflare.com/v1/acct123/capystore/anthropic/")).toBe(
            "https://gateway.ai.cloudflare.com/v1/acct123/capystore",
        );
        expect(cloudflareGatewayRoot("https://gateway.ai.cloudflare.com/v1/acct123/capystore")).toBe(
            "https://gateway.ai.cloudflare.com/v1/acct123/capystore",
        );
        expect(cloudflareGatewayRoot("https://api.anthropic.com/v1")).toBeNull();
    });

    it("prefers AI_GATEWAY_BASE_URL over legacy ROAST_BASE_URL for Anthropic", () => {
        expect(
            anthropicBaseUrlFrom({
                AI_GATEWAY_BASE_URL: "https://gateway.ai.cloudflare.com/v1/acct/gw",
                ROAST_BASE_URL: "https://gateway.ai.cloudflare.com/v1/old/oldgw/anthropic",
            }),
        ).toBe("https://gateway.ai.cloudflare.com/v1/acct/gw/anthropic");

        expect(
            anthropicBaseUrlFrom({
                ROAST_BASE_URL: "https://gateway.ai.cloudflare.com/v1/old/oldgw/anthropic/",
            }),
        ).toBe("https://gateway.ai.cloudflare.com/v1/old/oldgw/anthropic");

        expect(anthropicBaseUrlFrom({})).toBeUndefined();
    });

    it("routes OpenRouter through Cloudflare AI Gateway when configured, else direct", () => {
        expect(openRouterChatUrlFrom({})).toBe(OPENROUTER_CHAT_URL_DEFAULT);
        expect(
            openRouterChatUrlFrom({
                AI_GATEWAY_BASE_URL: "https://gateway.ai.cloudflare.com/v1/acct/gw",
            }),
        ).toBe("https://gateway.ai.cloudflare.com/v1/acct/gw/openrouter/chat/completions");
        expect(
            openRouterChatUrlFrom({
                ROAST_BASE_URL: "https://gateway.ai.cloudflare.com/v1/acct/gw/anthropic",
            }),
        ).toBe("https://gateway.ai.cloudflare.com/v1/acct/gw/openrouter/chat/completions");
    });

    it("resolves SWARM_MODEL override while defaulting to Haiku 5.5", () => {
        expect(swarmModelIdFrom({})).toBe(CLOUD_CHAT_MODEL_DEFAULT);
        expect(swarmModelIdFrom({ SWARM_MODEL: "claude-sonnet-4-5" })).toBe("claude-sonnet-4-5");
    });

    it("advertises accurate Cloud Chat capabilities metadata", () => {
        expect(cloudChatCapabilitiesMeta({})).toEqual({
            provider: "anthropic",
            model: CLOUD_CHAT_MODEL_DEFAULT,
            gateway: false,
        });
        expect(
            cloudChatCapabilitiesMeta(
                {
                    AI_GATEWAY_BASE_URL: "https://gateway.ai.cloudflare.com/v1/acct/gw",
                    CHAT_MODEL: "claude-sonnet-4-5",
                },
                null,
            ),
        ).toEqual({
            provider: "cloudflare-ai-gateway",
            model: "claude-sonnet-4-5",
            gateway: true,
        });
    });
});
