import Foundation

// Direct-from-device Twitch VOD resolver (off-main, Swift 6 strict concurrency).
//
// Pipeline:
//   1. GQL `videoPlaybackAccessToken` (raw GraphQL query so persisted-hash rotations don't break it)
//      with optional WebKit `auth-token` cookie (falls back to anonymous unless subscriber-only).
//   2. Usher `https://usher.ttvnw.net/vod/<vodID>.m3u8?allow_source=true&allow_audio_only=true&nauth=...&nauthsig=...`
//      returns the VOD master playlist parsed via `TwitchHLSParser.parseMaster`.
//   3. GQL `video(id:)` fetches title, duration, broadcastType, owner, game, `mutedSegments`, and `seekPreviewsURL`.
//   4. CloudFront `-info.json` storyboard metadata for scrub preview frames.
//   5. Anonymous GQL `ChannelVideos` fallback for browsing Past Broadcasts / Highlights / Uploads when signed out.

public enum TwitchVODError: Error, Sendable, Equatable, LocalizedError {
    case invalidVODID
    case unavailable
    case subscriberOnly
    case tokenFailed(String)
    case playlistFailed(Int)
    case noPlayableVariant

    public var errorDescription: String? {
        switch self {
        case .invalidVODID: return "invalid twitch vod link"
        case .unavailable: return "this vod is unavailable or deleted"
        case .subscriberOnly: return "subscriber-only vod — sign in to twitch in capystore to watch"
        case .tokenFailed(let msg): return msg.isEmpty ? "couldn't authorize vod playback" : msg
        case .playlistFailed(let code): return "couldn't load vod playlist (http \(code))"
        case .noPlayableVariant: return "no playable video quality found"
        }
    }
}

public actor TwitchVODResolver {
    public typealias Fetch = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

    private static let gqlURL = URL(string: "https://gql.twitch.tv/gql")!

    private static let vodTokenQuery = """
    query PlaybackAccessToken($vodID: ID!, $playerType: String!, $platform: String!) { \
    videoPlaybackAccessToken(id: $vodID, params: {platform: $platform, playerBackend: "mediaplayer", playerType: $playerType}) { \
    value signature } }
    """

    private static let vodInfoQuery = """
    query VideoMetadata($vodID: ID!) { \
    video(id: $vodID) { \
      id title description lengthSeconds broadcastType createdAt viewCount seekPreviewsURL \
      previewThumbnailURL(width: 640, height: 360) \
      muteInfo { mutedSegmentConnection { nodes { offset duration } } } \
      game { name } \
      owner { id login displayName profileImageURL(width: 150) } \
    } }
    """

    private static let vodInfoMinimalQuery = """
    query VideoMetadataMinimal($vodID: ID!) { \
    video(id: $vodID) { \
      id title description lengthSeconds broadcastType createdAt viewCount seekPreviewsURL \
      previewThumbnailURL(width: 640, height: 360) \
      game { name } \
      owner { id login displayName profileImageURL(width: 150) } \
    } }
    """

    private static let channelVideosQuery = """
    query ChannelVideos($login: String!, $type: BroadcastType, $first: Int!) { \
    user(login: $login) { \
      id login displayName profileImageURL(width: 150) \
      videos(first: $first, type: $type, sort: TIME) { \
        edges { \
          node { \
            id title lengthSeconds broadcastType createdAt viewCount seekPreviewsURL \
            previewThumbnailURL(width: 640, height: 360) \
            game { name } \
          } \
        } \
      } \
    } }
    """

    private let fetch: Fetch

    public init(session: URLSession = TwitchStreamResolver.defaultSession) {
        self.fetch = { request in
            MainThreadGuard.assertOffMain("TwitchVODResolver.fetch")
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw TwitchVODError.playlistFailed(0)
            }
            return (data, http)
        }
    }

    public init(fetch: @escaping Fetch) {
        self.fetch = fetch
    }

    // MARK: - Playback Token & Master Playlist

    /// Requests a VOD playback access token. Retries anonymously if a signed-in cookie fails
    /// (unless Twitch explicitly returned a subscriber-only restriction).
    public func fetchPlaybackToken(vodID: String, authToken: String? = nil) async throws -> TwitchPlaybackToken {
        MainThreadGuard.assertOffMain("TwitchVODResolver.fetchPlaybackToken")
        let clean = vodID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard TwitchVODAddress.isValidVideoID(clean) else { throw TwitchVODError.invalidVODID }

        if let auth = authToken?.trimmingCharacters(in: .whitespacesAndNewlines), !auth.isEmpty {
            do {
                return try await requestVODToken(vodID: clean, authToken: auth)
            } catch TwitchVODError.unavailable {
                throw TwitchVODError.unavailable
            } catch TwitchVODError.subscriberOnly {
                throw TwitchVODError.subscriberOnly
            } catch {
                // Retry anonymously if cookie expired or was rejected.
            }
        }
        return try await requestVODToken(vodID: clean, authToken: nil)
    }

    /// Fetches and parses the Usher VOD master playlist (`usher.ttvnw.net/vod/<vodID>.m3u8`).
    public func fetchMasterStream(vodID: String, token: TwitchPlaybackToken) async throws -> TwitchResolvedStream {
        MainThreadGuard.assertOffMain("TwitchVODResolver.fetchMasterStream")
        let clean = vodID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard TwitchVODAddress.isValidVideoID(clean) else { throw TwitchVODError.invalidVODID }

        var comps = URLComponents(string: "https://usher.ttvnw.net/vod/\(clean).m3u8")!
        let nonce = Int.random(in: 100_000...9_999_999)
        comps.queryItems = [
            URLQueryItem(name: "allow_source", value: "true"),
            URLQueryItem(name: "allow_audio_only", value: "true"),
            URLQueryItem(name: "allow_spectre", value: "true"),
            URLQueryItem(name: "nauth", value: token.value),
            URLQueryItem(name: "nauthsig", value: token.signature),
            URLQueryItem(name: "p", value: "\(nonce)"),
            URLQueryItem(name: "platform", value: "web"),
            URLQueryItem(name: "player_backend", value: "mediaplayer"),
            URLQueryItem(name: "playlist_include_framerate", value: "true"),
            URLQueryItem(name: "supported_codecs", value: "avc1,hvc1"),
        ]
        guard let url = comps.url else { throw TwitchVODError.invalidVODID }
        var req = URLRequest(url: url, timeoutInterval: 12)
        req.setValue("application/vnd.apple.mpegurl, */*", forHTTPHeaderField: "Accept")
        let (data, http) = try await fetch(req)
        if http.statusCode == 403 {
            throw TwitchVODError.subscriberOnly
        }
        if http.statusCode == 404 {
            throw TwitchVODError.unavailable
        }
        guard (200..<300).contains(http.statusCode), let text = String(data: data, encoding: .utf8) else {
            throw TwitchVODError.playlistFailed(http.statusCode)
        }
        let variants = TwitchHLSParser.parseMaster(text, baseURL: url)
        guard !variants.isEmpty else { throw TwitchVODError.noPlayableVariant }
        return TwitchResolvedStream(masterURL: url, variants: variants)
    }

    // MARK: - Metadata & Storyboards

    /// Fetches VOD metadata (`title`, `lengthSeconds`, `owner`, `muteInfo`, `seekPreviewsURL`).
    /// Falls back to a minimal query if Twitch rejects optional fields (e.g. `muteInfo` schema drift),
    /// and retries anonymously if a stale OAuth token is rejected.
    public func fetchVODInfo(vodID: String, authToken: String? = nil) async throws -> TwitchVODInfo {
        MainThreadGuard.assertOffMain("TwitchVODResolver.fetchVODInfo")
        let clean = vodID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard TwitchVODAddress.isValidVideoID(clean) else { throw TwitchVODError.invalidVODID }

        let trimmedAuth = authToken?.trimmingCharacters(in: .whitespacesAndNewlines)
        let authToUse = (trimmedAuth?.isEmpty == false) ? trimmedAuth : nil

        do {
            return try await requestVODInfo(
                vodID: clean,
                operationName: "VideoMetadata",
                query: Self.vodInfoQuery,
                authToken: authToUse
            )
        } catch TwitchVODError.unavailable {
            throw TwitchVODError.unavailable
        } catch {
            // If Twitch rejected an optional field (schema drift) or stale auth, fall back to minimal anonymous query.
            return try await requestVODInfo(
                vodID: clean,
                operationName: "VideoMetadataMinimal",
                query: Self.vodInfoMinimalQuery,
                authToken: nil
            )
        }
    }

    private func requestVODInfo(
        vodID: String,
        operationName: String,
        query: String,
        authToken: String?
    ) async throws -> TwitchVODInfo {
        let payload = InfoRequest(
            operationName: operationName,
            query: query,
            variables: .init(vodID: vodID)
        )
        var req = URLRequest(url: Self.gqlURL, timeoutInterval: 12)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(TwitchStreamResolver.webClientID, forHTTPHeaderField: "Client-ID")
        if let authToken {
            req.setValue("OAuth \(authToken)", forHTTPHeaderField: "Authorization")
        }
        req.httpBody = try JSONEncoder().encode(payload)
        let (data, http) = try await fetch(req)
        guard (200..<300).contains(http.statusCode) else {
            throw TwitchVODError.playlistFailed(http.statusCode)
        }
        let decoded = try JSONDecoder().decode(InfoResponse.self, from: data)
        if let v = decoded.data?.video {
            let login = v.owner?.login ?? ""
            let rawMuted = v.muteInfo?.mutedSegmentConnection?.nodes ?? v.mutedSegments ?? []
            let muted = rawMuted.compactMap { seg -> TwitchVODMutedSegment? in
                guard let off = seg.offset, let dur = seg.duration, dur > 0 else { return nil }
                return TwitchVODMutedSegment(offset: off, duration: dur)
            }
            return TwitchVODInfo(
                id: v.id ?? vodID,
                title: v.title ?? "vod #\(vodID)",
                description: v.description,
                channelID: v.owner?.id,
                channelLogin: login,
                channelDisplayName: v.owner?.displayName ?? login,
                channelAvatarURL: v.owner?.profileImageURL.flatMap(URL.init(string:)),
                gameName: v.game?.name,
                broadcastType: TwitchVODBroadcastType(wireValue: v.broadcastType),
                durationSeconds: Double(v.lengthSeconds ?? 0),
                viewCount: v.viewCount ?? 0,
                createdAt: v.createdAt.flatMap(TwitchHLSParser.parseISO8601),
                thumbnailURL: v.previewThumbnailURL.flatMap(URL.init(string:)),
                mutedSegments: TwitchVODMutedSegment.merged(muted),
                seekPreviewsURL: v.seekPreviewsURL.flatMap(URL.init(string:))
            )
        }
        if let errors = decoded.errors, !errors.isEmpty {
            let msg = errors.compactMap(\.message).joined(separator: "; ")
            throw TwitchVODError.tokenFailed(msg.isEmpty ? "couldn't load vod metadata" : msg)
        }
        throw TwitchVODError.unavailable
    }

    /// Fetches and parses CloudFront storyboard metadata from `seekPreviewsURL` (`*-info.json`).
    public func fetchStoryboard(from seekPreviewsURL: URL) async -> TwitchVODStoryboard? {
        MainThreadGuard.assertOffMain("TwitchVODResolver.fetchStoryboard")
        var req = URLRequest(url: seekPreviewsURL, timeoutInterval: 10)
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        guard let (data, http) = try? await fetch(req), (200..<300).contains(http.statusCode) else {
            return nil
        }
        return TwitchVODStoryboard.parse(data: data, infoURL: seekPreviewsURL)
    }

    /// Full VOD resolution: metadata + playback token + Usher master variants + optional storyboard.
    public func resolveVOD(id vodID: String, authToken: String? = nil) async throws -> TwitchResolvedVOD {
        try await EngineClock.measure("twitch.vod.resolve") {
            let clean = vodID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard TwitchVODAddress.isValidVideoID(clean) else { throw TwitchVODError.invalidVODID }

            async let infoTask = fetchVODInfo(vodID: clean, authToken: authToken)
            async let tokenTask = fetchPlaybackToken(vodID: clean, authToken: authToken)
            let (info, token) = try await (infoTask, tokenTask)

            async let masterTask = fetchMasterStream(vodID: clean, token: token)
            async let storyboardTask: TwitchVODStoryboard? = {
                guard let sbURL = info.seekPreviewsURL else { return nil }
                return await fetchStoryboard(from: sbURL)
            }()
            let master = try await masterTask
            let storyboard = await storyboardTask
            return TwitchResolvedVOD(
                info: info,
                masterURL: master.masterURL,
                variants: master.variants,
                storyboard: storyboard
            )
        }
    }

    /// Fetches and parses a VOD variant's media `.m3u8` playlist (for clip extraction or muted-segment detection).
    public func fetchMediaPlaylist(url: URL) async throws -> TwitchMediaPlaylist {
        MainThreadGuard.assertOffMain("TwitchVODResolver.fetchMediaPlaylist")
        var req = URLRequest(url: url, timeoutInterval: 12)
        req.setValue("application/vnd.apple.mpegurl, */*", forHTTPHeaderField: "Accept")
        let (data, http) = try await fetch(req)
        if http.statusCode == 403 { throw TwitchVODError.subscriberOnly }
        if http.statusCode == 404 { throw TwitchVODError.unavailable }
        guard (200..<300).contains(http.statusCode), let text = String(data: data, encoding: .utf8) else {
            throw TwitchVODError.playlistFailed(http.statusCode)
        }
        return TwitchHLSParser.parseMedia(text, baseURL: url)
    }

    /// Secondary mute detection inspecting media `.m3u8` segment filenames for `*-muted.ts` / `*-muted.mp4`.
    public static func detectMutedSegments(from playlist: TwitchMediaPlaylist) -> [TwitchVODMutedSegment] {
        var out: [TwitchVODMutedSegment] = []
        var cursor: Double = 0
        for seg in playlist.segments {
            let name = seg.url.lastPathComponent.lowercased()
            if name.contains("-muted.") || name.contains("_muted.") {
                out.append(TwitchVODMutedSegment(offset: cursor, duration: seg.duration))
            }
            cursor += max(0, seg.duration)
        }
        return TwitchVODMutedSegment.merged(out)
    }

    // MARK: - Channel Videos GQL Fallback (Works Signed-Out)

    /// Lists a channel's VODs (`archive`, `highlight`, or `upload`) directly via Twitch GQL (no OAuth required).
    public func fetchChannelVideos(
        login: String,
        type: TwitchVODBroadcastType = .archive,
        limit: Int = 24
    ) async -> [TwitchVODInfo] {
        MainThreadGuard.assertOffMain("TwitchVODResolver.fetchChannelVideos")
        let clean = login.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard StreamAddress.isValidTwitchLogin(clean) else { return [] }

        let payload = ChannelVideosRequest(
            operationName: "ChannelVideos",
            query: Self.channelVideosQuery,
            variables: .init(login: clean, type: type.gqlValue, first: max(1, min(50, limit)))
        )
        var req = URLRequest(url: Self.gqlURL, timeoutInterval: 12)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(TwitchStreamResolver.webClientID, forHTTPHeaderField: "Client-ID")
        guard let body = try? JSONEncoder().encode(payload) else { return [] }
        req.httpBody = body

        guard let (data, http) = try? await fetch(req),
              (200..<300).contains(http.statusCode),
              let decoded = try? JSONDecoder().decode(ChannelVideosResponse.self, from: data),
              let user = decoded.data?.user
        else { return [] }

        let avatar = user.profileImageURL.flatMap(URL.init(string:))
        let displayName = user.displayName ?? user.login ?? clean
        let channelLogin = (user.login ?? clean).lowercased()

        return (user.videos?.edges ?? []).compactMap { edge -> TwitchVODInfo? in
            guard let node = edge.node, let id = node.id, !id.isEmpty else { return nil }
            return TwitchVODInfo(
                id: id,
                title: node.title ?? "vod #\(id)",
                channelID: user.id,
                channelLogin: channelLogin,
                channelDisplayName: displayName,
                channelAvatarURL: avatar,
                gameName: node.game?.name,
                broadcastType: TwitchVODBroadcastType(wireValue: node.broadcastType ?? type.rawValue),
                durationSeconds: Double(node.lengthSeconds ?? 0),
                viewCount: node.viewCount ?? 0,
                createdAt: node.createdAt.flatMap(TwitchHLSParser.parseISO8601),
                thumbnailURL: node.previewThumbnailURL.flatMap(URL.init(string:)),
                mutedSegments: [],
                seekPreviewsURL: node.seekPreviewsURL.flatMap(URL.init(string:))
            )
        }
    }

    // MARK: - Internal Token Request

    private func requestVODToken(vodID: String, authToken: String?) async throws -> TwitchPlaybackToken {
        let payload = TokenRequest(
            operationName: "PlaybackAccessToken",
            query: Self.vodTokenQuery,
            variables: .init(vodID: vodID, playerType: "embed", platform: "web")
        )
        var req = URLRequest(url: Self.gqlURL, timeoutInterval: 12)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(TwitchStreamResolver.webClientID, forHTTPHeaderField: "Client-ID")
        if let authToken {
            req.setValue("OAuth \(authToken)", forHTTPHeaderField: "Authorization")
        }
        req.httpBody = try JSONEncoder().encode(payload)
        let (data, http) = try await fetch(req)
        guard (200..<300).contains(http.statusCode) else {
            throw TwitchVODError.tokenFailed("http \(http.statusCode)")
        }
        let decoded = try JSONDecoder().decode(TokenResponse.self, from: data)
        if let errors = decoded.errors, !errors.isEmpty {
            let msg = errors.compactMap(\.message).joined(separator: "; ")
            if msg.localizedCaseInsensitiveContains("sub") && msg.localizedCaseInsensitiveContains("only") {
                throw TwitchVODError.subscriberOnly
            }
            if decoded.data?.videoPlaybackAccessToken == nil {
                throw TwitchVODError.tokenFailed(msg)
            }
        }
        guard let tok = decoded.data?.videoPlaybackAccessToken, !tok.value.isEmpty, !tok.signature.isEmpty else {
            throw TwitchVODError.unavailable
        }
        // Check token payload JSON for explicit subscriber-only restriction when unprivileged.
        if let tokenData = tok.value.data(using: .utf8),
           let tokenMeta = try? JSONDecoder().decode(TokenPrivilegeHint.self, from: tokenData),
           tokenMeta.chansub?.restrictedBitrates?.contains("chunked") == true,
           tokenMeta.privileged != true {
            throw TwitchVODError.subscriberOnly
        }
        return TwitchPlaybackToken(value: tok.value, signature: tok.signature)
    }

    // MARK: - Wire Structs

    private struct TokenRequest: Encodable {
        let operationName: String
        let query: String
        let variables: Variables
        struct Variables: Encodable {
            let vodID: String
            let playerType: String
            let platform: String
        }
    }

    private struct TokenResponse: Decodable {
        let data: Payload?
        let errors: [GQLError]?
        struct Payload: Decodable {
            let videoPlaybackAccessToken: RawToken?
        }
        struct RawToken: Decodable {
            let value: String
            let signature: String
        }
        struct GQLError: Decodable {
            let message: String?
        }
    }

    private struct TokenPrivilegeHint: Decodable {
        struct ChanSub: Decodable {
            let restrictedBitrates: [String]?
            private enum CodingKeys: String, CodingKey {
                case restrictedBitrates = "restricted_bitrates"
            }
        }
        let privileged: Bool?
        let chansub: ChanSub?
    }

    private struct InfoRequest: Encodable {
        let operationName: String
        let query: String
        let variables: Variables
        struct Variables: Encodable {
            let vodID: String
        }
    }

    private struct InfoResponse: Decodable {
        let data: Payload?
        let errors: [TokenResponse.GQLError]?
        struct Payload: Decodable {
            let video: RawVideo?
        }
        struct RawVideo: Decodable {
            let id: String?
            let title: String?
            let description: String?
            let lengthSeconds: Int?
            let broadcastType: String?
            let createdAt: String?
            let viewCount: Int?
            let previewThumbnailURL: String?
            let seekPreviewsURL: String?
            let muteInfo: RawMuteInfo?
            let mutedSegments: [RawMuted]?
            let game: RawGame?
            let owner: RawOwner?
        }
        struct RawMuteInfo: Decodable {
            let mutedSegmentConnection: RawMutedConnection?
        }
        struct RawMutedConnection: Decodable {
            let nodes: [RawMuted]?
        }
        struct RawMuted: Decodable {
            let offset: Double?
            let duration: Double?
        }
        struct RawGame: Decodable {
            let name: String?
        }
        struct RawOwner: Decodable {
            let id: String?
            let login: String?
            let displayName: String?
            let profileImageURL: String?
        }
    }

    private struct ChannelVideosRequest: Encodable {
        let operationName: String
        let query: String
        let variables: Variables
        struct Variables: Encodable {
            let login: String
            let type: String
            let first: Int
        }
    }

    private struct ChannelVideosResponse: Decodable {
        let data: Payload?
        struct Payload: Decodable {
            let user: RawUser?
        }
        struct RawUser: Decodable {
            let id: String?
            let login: String?
            let displayName: String?
            let profileImageURL: String?
            let videos: VideoConnection?
        }
        struct VideoConnection: Decodable {
            let edges: [VideoEdge]?
        }
        struct VideoEdge: Decodable {
            let node: InfoResponse.RawVideo?
        }
    }
}
