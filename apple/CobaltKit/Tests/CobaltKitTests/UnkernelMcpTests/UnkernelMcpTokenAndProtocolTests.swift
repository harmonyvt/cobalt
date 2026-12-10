import Foundation
import Network
import Testing
@testable import CobaltKit

@Suite struct UnkernelMcpTokenAndProtocolTests {
    @Test func tokenStoreGeneratesPersistsRotatesAndVerifiesInConstantTime() async throws {
        let store = UnkernelMcpTokenStore.inMemory()

        // Initially absent until requested
        #expect(await store.peekToken() == nil)
        #expect(await store.verify(authorizationHeader: "Bearer anything") == false)

        let first = try await store.currentToken()
        // 32 random bytes base64url without padding == 43 URL-safe chars
        #expect(first.count == 43)
        #expect(!first.contains("+"))
        #expect(!first.contains("/"))
        #expect(!first.contains("="))

        // Subsequent reads return the same persisted token
        #expect(try await store.currentToken() == first)
        #expect(await store.peekToken() == first)

        // Verification checks Bearer scheme (case-insensitive) in constant time
        #expect(await store.verify(authorizationHeader: "Bearer \(first)"))
        #expect(await store.verify(authorizationHeader: "bearer \(first)"))
        #expect(await store.verify(authorizationHeader: "Basic \(first)") == false)
        #expect(await store.verify(authorizationHeader: "Bearer \(first)x") == false)
        #expect(await store.verify(authorizationHeader: nil) == false)

        // Rotation replaces token immediately
        let rotated = try await store.rotateToken()
        #expect(rotated.count == 43)
        #expect(rotated != first)
        #expect(await store.verify(authorizationHeader: "Bearer \(first)") == false)
        #expect(await store.verify(authorizationHeader: "Bearer \(rotated)"))

        // Clearing removes token
        try await store.clearToken()
        #expect(await store.peekToken() == nil)
        #expect(await store.verify(authorizationHeader: "Bearer \(rotated)") == false)
    }

    @Test func clientSnippetsFormatValidCLIAndJSONConfigs() async throws {
        let store = UnkernelMcpTokenStore.inMemory(initialToken: "abc123_XYZ-token")
        let endpoint = URL(string: "http://127.0.0.1:9417/mcp")!
        let snippets = try await store.clientSnippets(endpointURL: endpoint)

        #expect(snippets.serverName == "capystore-kernel")
        #expect(snippets.endpointURL == "http://127.0.0.1:9417/mcp")
        #expect(snippets.claudeCodeCLI.contains("claude mcp add --transport http"))
        #expect(snippets.claudeCodeCLI.contains("http://127.0.0.1:9417/mcp"))
        #expect(snippets.claudeCodeCLI.contains("Authorization: Bearer abc123_XYZ-token"))

        // JSON snippet must be valid JSON matching standard mcpServers layout
        let data = Data(snippets.mcpServersJSON.utf8)
        let parsed = try JSONDecoder().decode(UnkernelMcpJSONValue.self, from: data)
        let entry = parsed["mcpServers"]?["capystore-kernel"]
        #expect(entry?["type"]?.stringValue == "http")
        #expect(entry?["url"]?.stringValue == "http://127.0.0.1:9417/mcp")
        #expect(entry?["headers"]?["Authorization"]?.stringValue == "Bearer abc123_XYZ-token")
    }

    @Test func bonjourTXTRecordPublishesOnlyVersionAndNameNeverToken() {
        let txt = UnkernelMcpServer.makeBonjourTXTRecord(deviceName: "Harmony iPhone")
        #expect(txt["v"] == "1")
        #expect(txt["name"] == "Harmony iPhone")
        #expect(txt["token"] == nil)
        #expect(txt["auth"] == nil)
        #expect(txt["bearer"] == nil)
        #expect(txt.dictionary.count == 2)
    }

    @Test func protocolCatalogExposesExactTwelveToolsAndVersions() {
        let names = UnkernelMcpProtocol.toolDefinitions.map(\.name)
        #expect(names == [
            "kernel_status",
            "kernel_boot",
            "kernel_exec",
            "kernel_pty_open",
            "kernel_pty_write",
            "kernel_pty_read",
            "kernel_pty_close",
            "kernel_fs_list",
            "kernel_fs_read",
            "kernel_fs_write",
            "kernel_media_fetch",
            "kernel_smokeTest",
        ])

        // Read-only annotations match contract
        let readOnlyByName = Dictionary(uniqueKeysWithValues: UnkernelMcpProtocol.toolDefinitions.map {
            ($0.name, $0.annotations?.readOnlyHint)
        })
        #expect(readOnlyByName["kernel_status"] == true)
        #expect(readOnlyByName["kernel_pty_read"] == true)
        #expect(readOnlyByName["kernel_fs_list"] == true)
        #expect(readOnlyByName["kernel_fs_read"] == true)
        #expect(readOnlyByName["kernel_smokeTest"] == true)
        #expect(readOnlyByName["kernel_exec"] == false)
        #expect(readOnlyByName["kernel_fs_write"] == false)

        // Protocol version negotiation
        for v in ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"] {
            #expect(UnkernelMcpProtocol.negotiateProtocolVersion(v) == v)
        }
        #expect(UnkernelMcpProtocol.negotiateProtocolVersion("1999-01-01") == "2025-11-25")
        #expect(UnkernelMcpProtocol.negotiateProtocolVersion(nil) == "2025-11-25")
    }

    @Test func pathJailEnforcesIOMountAndReadOnlyLibraryAndRejectsTraversal() throws {
        let ioRoot = try UnkernelMcpDispatcher.resolveJailedPath("/mnt/io", allowReadOnly: false)
        #expect(ioRoot == UnkernelMcpJailedPath(mount: .io, relativePath: "/", canonicalGuestPath: "/mnt/io"))

        let ioSub = try UnkernelMcpDispatcher.resolveJailedPath("/mnt/io/dir/file.txt", allowReadOnly: false)
        #expect(ioSub == UnkernelMcpJailedPath(mount: .io, relativePath: "/dir/file.txt", canonicalGuestPath: "/mnt/io/dir/file.txt"))

        let workspaceAlias = try UnkernelMcpDispatcher.resolveJailedPath("/workspace/a.txt", allowReadOnly: false)
        #expect(workspaceAlias == UnkernelMcpJailedPath(mount: .io, relativePath: "/a.txt", canonicalGuestPath: "/mnt/io/a.txt"))

        let libRead = try UnkernelMcpDispatcher.resolveJailedPath("/mnt/library/clip.mp4", allowReadOnly: true)
        #expect(libRead == UnkernelMcpJailedPath(mount: .library, relativePath: "/clip.mp4", canonicalGuestPath: "/mnt/library/clip.mp4"))

        // Writing to /mnt/library is strictly rejected
        #expect(throws: UnkernelError.readOnlyMount("/mnt/library/clip.mp4")) {
            _ = try UnkernelMcpDispatcher.resolveJailedPath("/mnt/library/clip.mp4", allowReadOnly: false)
        }

        // Unjailed paths and traversal attempts are strictly rejected
        for badPath in [
            "/etc/passwd",
            "/",
            "/mnt/io/../etc/passwd",
            "/mnt/io/./secret",
            "/mnt/library/../io/a",
            "relative/path.txt",
            "/mnt/io/a\\b",
            "/mnt/io/a\0b",
        ] {
            #expect(throws: UnkernelError.pathTraversal(badPath)) {
                _ = try UnkernelMcpDispatcher.resolveJailedPath(badPath, allowReadOnly: true)
            }
        }
    }
}
