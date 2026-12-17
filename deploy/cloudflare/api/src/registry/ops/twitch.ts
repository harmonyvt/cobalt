// Cross-device favourite live streams sync routes: stored in the main Durable Object's storage (`twitch:favorites:v1`);
// never wakes the container. Keyed, CORS-enabled, no-store, hidden from chat AI.
import * as z from "zod";
import { defineOp, type HttpMethod } from "../op";

const twitchFavoritesOp = (name: string, method: HttpMethod, summary: string) =>
    defineOp({
        name,
        route: { method, path: "/twitch/favorites" },
        auth: "key",
        runs: "durable_object",
        cors: true,
        noStore: true,
        input: z.object({}),
        ai: { tier: "hidden", summary },
    });

export const TWITCH_OPS = [
    twitchFavoritesOp(
        "twitch.favorites.get",
        "GET",
        "Read synced favourite live channels (and recent removal tombstones) for cross-device sync.",
    ),
    twitchFavoritesOp(
        "twitch.favorites.put",
        "PUT",
        "Merge local favourite live channels and tombstones into cross-device synced favourites.",
    ),
];
