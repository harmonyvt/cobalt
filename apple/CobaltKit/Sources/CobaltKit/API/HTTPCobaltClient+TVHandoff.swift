import Foundation

// Optional server-backed pending Apple TV handoff (`PUT/GET/DELETE /tv/handoff`, 10-minute TTL).
// Used when Apple TV's app was closed during "Put on TV" so opening Capystore on Apple TV immediately
// picks up the queued multi-streams + merged chat. Gracefully degrades when the server returns 404.

extension HTTPCobaltClient {
    /// `PUT /tv/handoff` (keyed): queues a multi-stream handoff payload on the server for 10 minutes.
    /// Returns the server's expiration date.
    public func putTVHandoff(_ payload: TVHandoffPayload) async throws -> Date {
        guard let normalized = payload.normalized() else {
            throw TVHandoffError.invalidPayload("at least one stream channel is required")
        }
        let body = try normalized.encodeJSON()
        let req = try makeRequest("PUT", "/tv/handoff", keyed: true, timeout: 15)
        let (data, http) = try await send(req, body: body)
        if http.statusCode == 404 {
            throw PipelineFailure.unsupported
        }
        guard (200..<300).contains(http.statusCode) else {
            throw apiError(data, status: http.statusCode)
        }
        struct Wire: Decodable {
            let expires_at: Int64?
        }
        let wire = try? JSONDecoder().decode(Wire.self, from: data)
        if let ms = wire?.expires_at {
            return Date(timeIntervalSince1970: Double(ms) / 1000)
        }
        return Date().addingTimeInterval(TVHandoffConstants.defaultTTLSeconds)
    }

    /// `GET /tv/handoff` (keyed): fetches (and optionally atomically consumes) a pending handoff payload.
    /// Returns `nil` when none is queued or if the server has not enabled `/tv/handoff` yet (404).
    public func fetchPendingTVHandoff(consume: Bool = true) async throws -> TVHandoffPayload? {
        let query: [(String, String)] = consume ? [("consume", "1")] : []
        let req = try makeRequest("GET", "/tv/handoff", query: query, keyed: true, timeout: 15)
        let (data, http) = try await send(req)
        if http.statusCode == 404 {
            return nil
        }
        guard (200..<300).contains(http.statusCode) else {
            throw apiError(data, status: http.statusCode)
        }
        struct Wire: Decodable {
            let handoff: TVHandoffPayload?
        }
        let wire = try JSONDecoder().decode(Wire.self, from: data)
        return wire.handoff?.normalized()
    }

    /// `DELETE /tv/handoff` (keyed): clears any pending handoff on the server.
    public func clearPendingTVHandoff() async throws {
        let req = try makeRequest("DELETE", "/tv/handoff", keyed: true, timeout: 15)
        let (data, http) = try await send(req)
        if http.statusCode == 404 { return }
        guard (200..<300).contains(http.statusCode) else {
            throw apiError(data, status: http.statusCode)
        }
    }
}
