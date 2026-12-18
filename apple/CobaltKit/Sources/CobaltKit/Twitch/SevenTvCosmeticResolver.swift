import Foundation

// Shared off-main 7TV GraphQL batch user cosmetic resolver (`7tv.io/v3/gql` `userByConnection`)
// backed by `TwitchChatAssetCache` (10m TTL + negative-hit caching).
//
// Reused by live `TwitchChatEngine`, synchronized `TwitchVODChatEngine`, and `TwitchVODClipExtractor`
// so all three share one batching, decoding, and caching implementation (apple/ARCHITECTURE.md rule 1).

public enum SevenTvCosmeticResolver {
    public typealias Post = @Sendable (URL, Data) async -> Data?

    /// Maximum Twitch user IDs per 7TV GraphQL request (stays comfortably below 7TV's complexity cap).
    public static let defaultBatchSize = 8

    /// Resolves 7TV paints and badges for `userIDs`, returning fresh cache hits immediately and fetching
    /// any missing numeric Twitch user IDs in batches of `batchSize` via `7tv.io/v3/gql`.
    public static func resolve(
        userIDs: [String],
        assetCache: TwitchChatAssetCache = .shared,
        batchSize: Int = defaultBatchSize,
        post: Post? = nil,
        session: URLSession = .shared
    ) async -> [String: TwitchCachedCosmetics] {
        MainThreadGuard.assertOffMain("SevenTvCosmeticResolver.resolve")
        var unique: [String] = []
        var seen = Set<String>()
        for raw in userIDs {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  trimmed.allSatisfy({ $0.isASCII && $0.isNumber }),
                  seen.insert(trimmed).inserted
            else { continue }
            unique.append(trimmed)
        }
        guard !unique.isEmpty else { return [:] }

        let (cachedHits, missingIDs) = await assetCache.cachedCosmetics(for: unique)
        var resolved = cachedHits
        guard !missingIDs.isEmpty else { return resolved }

        let sender: Post = post ?? { url, body in
            var req = URLRequest(url: url, timeoutInterval: 10)
            req.httpMethod = "POST"
            req.httpBody = body
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            guard let (data, response) = try? await session.data(for: req),
                  let http = response as? HTTPURLResponse,
                  (200..<300).contains(http.statusCode)
            else { return nil }
            return data
        }

        let decoder = SevenTvChatWire.decoder()
        let step = max(1, min(defaultBatchSize, batchSize))
        var idx = 0
        while idx < missingIDs.count {
            if Task.isCancelled { break }
            let end = min(idx + step, missingIDs.count)
            let chunk = Array(missingIDs[idx..<end])
            idx = end

            guard let body = SevenTvChatWire.cosmeticsQueryBody(userIDs: chunk),
                  let data = await sender(SevenTvChatWire.gqlURL, body),
                  let response = try? decoder.decode(SevenTvChatWire.GQLCosmeticsResponse.self, from: data),
                  let users = response.data
            else { continue }

            var toCache: [String: TwitchCachedCosmetics] = [:]
            for (offset, userID) in chunk.enumerated() {
                let style = users["u\(offset)"]??.style
                let paint: SevenTvPaint? = style?.paint.flatMap { pData in
                    guard let pid = pData.id, !pid.isEmpty else { return nil }
                    return SevenTvChatWire.paint(pData, id: pid)
                }
                let badge: ChatBadge? = style?.badge.flatMap { bData in
                    guard let bid = bData.id, !bid.isEmpty else { return nil }
                    return SevenTvChatWire.badge(bData, id: bid)
                }
                let entry = TwitchCachedCosmetics(paint: paint, badge: badge)
                toCache[userID] = entry
                resolved[userID] = entry
            }
            if !toCache.isEmpty {
                await assetCache.storeCosmetics(toCache)
            }
        }

        return resolved
    }
}
