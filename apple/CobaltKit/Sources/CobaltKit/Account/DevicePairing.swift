import CryptoKit
import Foundation

// Polled PKCE device pairing (APP-API-CONTRACT section 65):
// Used by Safari extensions and Apple TV (tvOS has no ASWebAuthenticationSession browser).
//
// Flow:
// 1. Device generates PKCE `verifier` + `challenge = S256(verifier)` + random `state`.
// 2. Calls `POST /auth/extension/begin` -> `{ device_code, user_code, expires_at, interval }`.
// 3. Shows QR code for `https://cobalt.capybaraharmony.com/connect/extension?user_code=<user_code>`
//    alongside the human-verifiable `XXXX-XXXX` match code (`DevicePairing.matchCode(for: userCode)`).
// 4. Owner scans QR on iPhone/Mac (behind Cloudflare Access), confirms the match code, taps Approve.
// 5. Device polls `POST /auth/extension/poll` -> receives a real `kind = 'session'` token, enabling
//    both `GET /stage` (Ambient Wallpaper) and `GET /stage/twitch/session` (Followed Live Channels).

public struct DevicePairingStart: Sendable, Equatable {
    public let deviceCode: String
    public let userCode: String
    public let verifier: String
    public let state: String
    public let matchCode: String
    public let approveURL: URL
    public let expiresAt: Date
    public let pollInterval: TimeInterval

    public init(
        deviceCode: String,
        userCode: String,
        verifier: String,
        state: String,
        matchCode: String,
        approveURL: URL,
        expiresAt: Date,
        pollInterval: TimeInterval
    ) {
        self.deviceCode = deviceCode
        self.userCode = userCode
        self.verifier = verifier
        self.state = state
        self.matchCode = matchCode
        self.approveURL = approveURL
        self.expiresAt = expiresAt
        self.pollInterval = pollInterval
    }
}

public enum DevicePairingPollResult: Sendable, Equatable {
    case pending(interval: TimeInterval)
    case approved(key: String, session: AccountSession?)
    case expired
}

public enum DevicePairingError: Error, Sendable, Equatable {
    case badServerURL
    case rejected(status: Int)
    case invalidResponse
    case network
}

public enum DevicePairing {
    private static let matchAlphabet = Array("ABCDEFGHJKLMNPQRSTUVWXYZ23456789")

    /// Byte-for-byte parity with `deploy/cloudflare/web/src/connect.ts` `matchCode(userCode)`:
    /// SHA-256 of UTF-8 `userCode`, first 8 bytes masked to 5 bits each into Crockford-like alphabet, formatted `XXXX-XXXX`.
    public static func matchCode(for userCode: String) -> String {
        let digest = Array(SHA256.hash(data: Data(userCode.utf8)))
        var chars: [Character] = []
        chars.reserveCapacity(9)
        for i in 0..<8 {
            if i == 4 { chars.append("-") }
            let idx = Int(digest[i] & 31)
            chars.append(matchAlphabet[idx])
        }
        return String(chars)
    }

    public static func approveURL(webBase: URL = AccountAuth.webBase, userCode: String) -> URL? {
        guard var comps = URLComponents(url: webBase, resolvingAgainstBaseURL: false) else { return nil }
        let basePath = comps.path.hasSuffix("/") ? String(comps.path.dropLast()) : comps.path
        comps.path = basePath + "/connect/extension"
        comps.queryItems = [URLQueryItem(name: "user_code", value: userCode)]
        return comps.url
    }
}

public actor DevicePairingClient {
    public typealias SendRequest = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

    private let apiBase: URL
    private let webBase: URL
    private let session: URLSession
    private let transport: SendRequest?

    public init(
        apiBase: URL,
        webBase: URL = AccountAuth.webBase,
        session: URLSession = .shared,
        transport: SendRequest? = nil
    ) {
        self.apiBase = apiBase
        self.webBase = webBase
        self.session = session
        self.transport = transport
    }

    public func begin() async throws -> DevicePairingStart {
        MainThreadGuard.assertOffMain()
        let verifier = AccountAuth.makeVerifier()
        let challenge = AccountAuth.challenge(for: verifier)
        let state = AccountAuth.makeVerifier()

        let url = try endpointURL("/auth/extension/begin")
        var req = URLRequest(url: url, timeoutInterval: 20)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONEncoder().encode(BeginBody(challenge: challenge, state: state))

        let (data, http) = try await perform(req)
        guard (200..<300).contains(http.statusCode) else {
            throw DevicePairingError.rejected(status: http.statusCode)
        }
        let decoder = CobaltJSON.decoder()
        guard let wire = try? decoder.decode(BeginResponse.self, from: data),
              let approveURL = DevicePairing.approveURL(webBase: webBase, userCode: wire.userCode)
        else {
            throw DevicePairingError.invalidResponse
        }

        return DevicePairingStart(
            deviceCode: wire.deviceCode,
            userCode: wire.userCode,
            verifier: verifier,
            state: state,
            matchCode: DevicePairing.matchCode(for: wire.userCode),
            approveURL: approveURL,
            expiresAt: Date(timeIntervalSince1970: Double(wire.expiresAt) / 1000.0),
            pollInterval: TimeInterval(max(2, wire.interval))
        )
    }

    public func poll(_ pairing: DevicePairingStart) async throws -> DevicePairingPollResult {
        MainThreadGuard.assertOffMain()
        let url = try endpointURL("/auth/extension/poll")
        var req = URLRequest(url: url, timeoutInterval: 20)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONEncoder().encode(
            PollBody(deviceCode: pairing.deviceCode, verifier: pairing.verifier, state: pairing.state)
        )

        let (data, http) = try await perform(req)
        if http.statusCode == 400 {
            return .expired
        }
        guard (200..<300).contains(http.statusCode) else {
            throw DevicePairingError.rejected(status: http.statusCode)
        }
        let decoder = CobaltJSON.decoder()
        guard let wire = try? decoder.decode(PollResponse.self, from: data) else {
            throw DevicePairingError.invalidResponse
        }
        if wire.status == "pending" {
            return .pending(interval: TimeInterval(max(2, wire.interval ?? 2)))
        }
        if wire.status == "success", let key = wire.key, !key.isEmpty {
            return .approved(key: key, session: wire.session)
        }
        throw DevicePairingError.invalidResponse
    }

    private func endpointURL(_ path: String) throws -> URL {
        guard var comps = URLComponents(url: apiBase, resolvingAgainstBaseURL: false) else {
            throw DevicePairingError.badServerURL
        }
        let basePath = comps.path.hasSuffix("/") ? String(comps.path.dropLast()) : comps.path
        comps.path = basePath + path
        guard let url = comps.url else { throw DevicePairingError.badServerURL }
        return url
    }

    private func perform(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        if let transport {
            return try await transport(request)
        }
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw DevicePairingError.invalidResponse
            }
            return (data, http)
        } catch let e as DevicePairingError {
            throw e
        } catch {
            throw DevicePairingError.network
        }
    }

    private struct BeginBody: Encodable {
        let challenge: String
        let state: String
    }

    private struct BeginResponse: Decodable {
        let status: String
        let deviceCode: String
        let userCode: String
        let expiresAt: Int64
        let interval: Int
    }

    private struct PollBody: Encodable {
        let deviceCode: String
        let verifier: String
        let state: String

        enum CodingKeys: String, CodingKey {
            case deviceCode = "device_code"
            case verifier
            case state
        }
    }

    private struct PollResponse: Decodable {
        let status: String
        let interval: Int?
        let key: String?
        let session: AccountSession?
    }
}
