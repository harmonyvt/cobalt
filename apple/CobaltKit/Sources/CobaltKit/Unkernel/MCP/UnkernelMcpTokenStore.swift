import CryptoKit
import Foundation
import Synchronization

/// Storage abstraction for the local device MCP bearer token so production uses Keychain
/// while unit tests and SwiftUI previews stay isolated in memory.
public protocol UnkernelMcpSecretStorage: Sendable {
    func read(account: String) -> String?
    func write(_ value: String?, account: String) throws
}

/// Keychain-backed storage delegating to CobaltKit's `Keychain` helper.
public struct UnkernelMcpKeychainStorage: UnkernelMcpSecretStorage, Sendable {
    private let keychain: Keychain

    public init(keychain: Keychain = .shared) {
        self.keychain = keychain
    }

    public func read(account: String) -> String? {
        keychain.string(for: account)
    }

    public func write(_ value: String?, account: String) throws {
        try keychain.set(value, for: account)
    }
}

/// Thread-safe in-memory token storage for deterministic unit tests and previews.
public final class UnkernelMcpInMemoryTokenStorage: UnkernelMcpSecretStorage, Sendable {
    private let values: Mutex<[String: String]>

    public init(initialValues: [String: String] = [:]) {
        self.values = Mutex(initialValues)
    }

    public func read(account: String) -> String? {
        values.withLock { $0[account] }
    }

    public func write(_ value: String?, account: String) throws {
        values.withLock { store in
            store[account] = value
        }
    }
}

/// Ready-to-copy local MCP client configuration snippets for `McpSettingsSection` and `TerminalScreen`.
public struct UnkernelMcpClientSnippets: Sendable, Equatable {
    public let serverName: String
    public let endpointURL: String
    public let claudeCodeCLI: String
    public let mcpServersJSON: String

    public init(
        serverName: String,
        endpointURL: String,
        claudeCodeCLI: String,
        mcpServersJSON: String
    ) {
        self.serverName = serverName
        self.endpointURL = endpointURL
        self.claudeCodeCLI = claudeCodeCLI
        self.mcpServersJSON = mcpServersJSON
    }
}

/// Off-main actor managing the 256-bit URL-safe base64 bearer token for `UnkernelMcpServer`
/// and formatting ready-to-copy client config snippets.
public actor UnkernelMcpTokenStore {
    public static let defaultAccount = "unkernel.local_mcp.bearer_token"
    public static let defaultServerName = "capystore-kernel"

    private let storage: any UnkernelMcpSecretStorage
    private let account: String
    private var cachedToken: String?

    public init(
        storage: any UnkernelMcpSecretStorage = UnkernelMcpKeychainStorage(),
        account: String = UnkernelMcpTokenStore.defaultAccount
    ) {
        self.storage = storage
        self.account = account
    }

    /// Convenience factory using an isolated in-memory store (never touches the system Keychain).
    public static func inMemory(
        initialToken: String? = nil,
        account: String = UnkernelMcpTokenStore.defaultAccount
    ) -> UnkernelMcpTokenStore {
        let initial: [String: String] = initialToken.map { [account: $0] } ?? [:]
        return UnkernelMcpTokenStore(
            storage: UnkernelMcpInMemoryTokenStorage(initialValues: initial),
            account: account
        )
    }

    /// Generates a cryptographically random 32-byte (256-bit) URL-safe base64 token without padding.
    public nonisolated static func generateToken() -> String {
        let key = SymmetricKey(size: .bits256)
        let raw = key.withUnsafeBytes { Data($0) }
        return base64URLEncode(raw)
    }

    /// Encodes raw bytes into RFC 4648 base64url without trailing `=` padding.
    public nonisolated static func base64URLEncode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// Constant-time UTF-8 equality check preventing timing side-channels on bearer token verification.
    public nonisolated static func constantTimeEqual(_ lhs: String, _ rhs: String) -> Bool {
        let a = Array(lhs.utf8)
        let b = Array(rhs.utf8)
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for idx in 0..<a.count {
            diff |= a[idx] ^ b[idx]
        }
        return diff == 0
    }

    /// Extracts the bearer token from an HTTP `Authorization: Bearer <token>` header (case-insensitive scheme).
    public nonisolated static func extractBearerToken(from authorizationHeader: String?) -> String? {
        guard let raw = authorizationHeader?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        let parts = raw.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
        guard parts.count == 2, parts[0].lowercased() == "bearer" else {
            return nil
        }
        let token = parts[1].trimmingCharacters(in: .whitespacesAndNewlines)
        return token.isEmpty ? nil : token
    }

    /// Returns the existing token or generates and persists a new 32-byte URL-safe base64 token.
    public func currentToken() throws -> String {
        MainThreadGuard.assertOffMain()
        if let cachedToken, !cachedToken.isEmpty {
            return cachedToken
        }
        if let existing = storage.read(account: account), !existing.isEmpty {
            cachedToken = existing
            return existing
        }
        let fresh = Self.generateToken()
        try storage.write(fresh, account: account)
        cachedToken = fresh
        return fresh
    }

    /// Reads the stored token without generating a new one if absent.
    public func peekToken() -> String? {
        MainThreadGuard.assertOffMain()
        if let cachedToken, !cachedToken.isEmpty {
            return cachedToken
        }
        if let existing = storage.read(account: account), !existing.isEmpty {
            cachedToken = existing
            return existing
        }
        return nil
    }

    /// Generates a brand-new 32-byte URL-safe base64 token, persists it, and returns it.
    @discardableResult
    public func rotateToken() throws -> String {
        MainThreadGuard.assertOffMain()
        let fresh = Self.generateToken()
        try storage.write(fresh, account: account)
        cachedToken = fresh
        return fresh
    }

    /// Removes the stored bearer token.
    public func clearToken() throws {
        MainThreadGuard.assertOffMain()
        try storage.write(nil, account: account)
        cachedToken = nil
    }

    /// Verifies an incoming `Authorization` header against the stored token in constant time.
    public func verify(authorizationHeader: String?) -> Bool {
        MainThreadGuard.assertOffMain()
        guard let expected = peekToken(), !expected.isEmpty else {
            return false
        }
        guard let supplied = Self.extractBearerToken(from: authorizationHeader) else {
            return false
        }
        return Self.constantTimeEqual(supplied, expected)
    }

    /// Formats ready-to-copy client config snippets using the current token.
    public func clientSnippets(
        endpointURL: URL,
        serverName: String = UnkernelMcpTokenStore.defaultServerName
    ) throws -> UnkernelMcpClientSnippets {
        let token = try currentToken()
        return Self.formatClientSnippets(endpointURL: endpointURL, token: token, serverName: serverName)
    }

    /// Formats `claude mcp add` CLI command and generic JSON MCP config for a given endpoint URL and token.
    public nonisolated static func formatClientSnippets(
        endpointURL: URL,
        token: String,
        serverName: String = UnkernelMcpTokenStore.defaultServerName
    ) -> UnkernelMcpClientSnippets {
        let urlString = endpointURL.absoluteString
        let safeName = serverName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? defaultServerName
            : serverName.trimmingCharacters(in: .whitespacesAndNewlines)

        let cli = "claude mcp add --transport http \(shellQuote(safeName)) \(shellQuote(urlString)) --header \"Authorization: Bearer \(token)\""

        let json = """
            {
              "mcpServers": {
                "\(jsonEscape(safeName))": {
                  "type": "http",
                  "url": "\(jsonEscape(urlString))",
                  "headers": {
                    "Authorization": "Bearer \(jsonEscape(token))"
                  }
                }
              }
            }
            """

        return UnkernelMcpClientSnippets(
            serverName: safeName,
            endpointURL: urlString,
            claudeCodeCLI: cli,
            mcpServersJSON: json
        )
    }

    private nonisolated static func shellQuote(_ value: String) -> String {
        let safe = value.allSatisfy { ch in
            ch.isASCII && (ch.isLetter || ch.isNumber || "-._/:~".contains(ch))
        }
        if safe && !value.isEmpty {
            return value
        }
        return "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private nonisolated static func jsonEscape(_ value: String) -> String {
        var out = ""
        out.reserveCapacity(value.count)
        for ch in value {
            switch ch {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            default: out.append(ch)
            }
        }
        return out
    }
}
