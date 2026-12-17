import Foundation

// Cross-device favourite live streams sync (`GET/PUT /twitch/favorites`).
// Stored in the Durable Object's KV storage (never wakes the container) so favouriting or unfavouriting a stream on
// iPhone, iPad, Mac, or Apple TV syncs across all devices and triggers offline 7TV emote pinning everywhere.
// Gracefully degrades to `nil` when talking to an older server that returns 404.

/// Separate protocol (like `TwitchSessionClient`) so existing `CobaltClient` test fakes do not need changes.
public protocol TwitchFavoritesClient: Sendable {
    /// `GET /twitch/favorites`: reads all synced active favourites + recent tombstones (`nil` on 404).
    func fetchTwitchFavorites() async throws -> [SyncedTwitchFavorite]?
    /// `PUT /twitch/favorites`: merges local active favourites + tombstones on the server and returns the merged list (`nil` on 404).
    func syncTwitchFavorites(_ items: [SyncedTwitchFavorite]) async throws -> [SyncedTwitchFavorite]?
}

extension HTTPCobaltClient: TwitchFavoritesClient {
    private struct FavoritesWireResponse: Decodable {
        let items: [SyncedTwitchFavorite]?
        let favorites: [SyncedTwitchFavorite]?
    }

    private struct FavoritesWireRequest: Encodable {
        let items: [SyncedTwitchFavorite]
    }

    public func fetchTwitchFavorites() async throws -> [SyncedTwitchFavorite]? {
        let req = try makeRequest(Endpoints.twitchFavoritesGet(), timeout: 15)
        let (data, http) = try await send(req)
        if http.statusCode == 404 {
            return nil
        }
        guard (200..<300).contains(http.statusCode) else {
            throw apiError(data, status: http.statusCode)
        }
        do {
            let wire = try JSONDecoder().decode(FavoritesWireResponse.self, from: data)
            return wire.items ?? wire.favorites ?? []
        } catch {
            throw CobaltError.invalidResponse(httpStatus: http.statusCode)
        }
    }

    public func syncTwitchFavorites(_ items: [SyncedTwitchFavorite]) async throws -> [SyncedTwitchFavorite]? {
        let body = try JSONEncoder().encode(FavoritesWireRequest(items: items))
        let req = try makeRequest(Endpoints.twitchFavoritesPut(), timeout: 15)
        let (data, http) = try await send(req, body: body)
        if http.statusCode == 404 {
            return nil
        }
        guard (200..<300).contains(http.statusCode) else {
            throw apiError(data, status: http.statusCode)
        }
        do {
            let wire = try JSONDecoder().decode(FavoritesWireResponse.self, from: data)
            return wire.items ?? wire.favorites ?? []
        } catch {
            throw CobaltError.invalidResponse(httpStatus: http.statusCode)
        }
    }
}
