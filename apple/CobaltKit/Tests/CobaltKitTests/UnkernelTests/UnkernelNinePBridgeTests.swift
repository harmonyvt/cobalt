import CryptoKit
import Foundation
import Testing
@testable import CobaltKit

@Suite struct UnkernelNinePBridgeTests {
    private func makeTempBridge() throws -> (bridge: UnkernelNinePBridge, baseDir: URL, ioDir: URL, libDir: URL) {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("unkernel-9p-test-\(UUID().uuidString)", isDirectory: true)
        let ioDir = base.appendingPathComponent("io", isDirectory: true)
        let libDir = base.appendingPathComponent("library", isDirectory: true)
        let bridge = try UnkernelNinePBridge(ioRootURL: ioDir, libraryRootURL: libDir)
        return (bridge, base, ioDir, libDir)
    }

    @Test func rejectsPathTraversalAndInvalidCharacters() throws {
        let (bridge, base, _, _) = try makeTempBridge()
        defer { try? FileManager.default.removeItem(at: base) }

        let badPaths = [
            "",
            "/../etc/passwd",
            "../outside",
            "/dir/../../secret",
            "/./hidden",
            "/foo\\bar",
            "/null\0byte",
        ]
        for path in badPaths {
            #expect(throws: UnkernelNinePError.self) {
                _ = try bridge.resolveJailedURL(mount: .io, for: path)
            }
            #expect(throws: UnkernelNinePError.self) {
                _ = try bridge.resolveJailedURL(mount: .library, for: path)
            }
        }
    }

    @Test func rejectsLiveAndDanglingSymlinkEscapes() async throws {
        let (bridge, base, ioDir, _) = try makeTempBridge()
        defer { try? FileManager.default.removeItem(at: base) }

        let outsideSecret = base.appendingPathComponent("outside-secret.txt")
        try Data("top-secret".utf8).write(to: outsideSecret)

        // 1. Live symlink pointing outside jail
        let liveEscapeLink = ioDir.appendingPathComponent("escape-live")
        try FileManager.default.createSymbolicLink(at: liveEscapeLink, withDestinationURL: outsideSecret)
        #expect(throws: UnkernelNinePError.self) {
            _ = try bridge.resolveJailedURL(mount: .io, for: "/escape-live")
        }

        // 2. Dangling symlink pointing to nonexistent file outside jail
        let outsideNonexistent = base.appendingPathComponent("dangling-target.txt")
        let danglingEscapeLink = ioDir.appendingPathComponent("escape-dangling")
        try FileManager.default.createSymbolicLink(at: danglingEscapeLink, withDestinationURL: outsideNonexistent)
        #expect(throws: UnkernelNinePError.self) {
            _ = try bridge.resolveJailedURL(mount: .io, for: "/escape-dangling")
        }

        // 3. Relative symlink staying INSIDE jail is allowed
        _ = try await bridge.writeFile(path: "/inside.txt", data: Data("safe".utf8))
        let safeLink = ioDir.appendingPathComponent("safe-link")
        try FileManager.default.createSymbolicLink(atPath: safeLink.path, withDestinationPath: "inside.txt")
        let readBack = try await bridge.readFile(mount: .io, path: "/safe-link")
        #expect(String(decoding: readBack.data, as: UTF8.self) == "safe")
    }

    @Test func libraryMountIsStrictlyReadOnly() async throws {
        let (bridge, base, _, libDir) = try makeTempBridge()
        defer { try? FileManager.default.removeItem(at: base) }

        let sampleData = Data("library video bytes".utf8)
        try sampleData.write(to: libDir.appendingPathComponent("clip.mp4"))

        // Reads on .library succeed
        let entries = try await bridge.listFiles(mount: .library, path: "/")
        #expect(entries.map(\.name) == ["clip.mp4"])

        let read = try await bridge.readFile(mount: .library, path: "/clip.mp4", offset: 8, maxBytes: 5)
        #expect(String(decoding: read.data, as: UTF8.self) == "video")
        #expect(read.totalSize == UInt64(sampleData.count))
        #expect(!read.eof)

        // Every write operation on .library fails with EROFS / 403
        do {
            try await bridge.mkdir(mount: .library, virtualPath: "/newdir")
            Issue.record("Expected EROFS on mkdir")
        } catch let error as UnkernelNinePError {
            #expect(error.posixCode == "EROFS")
            #expect(error.httpStatus == 403)
        }

        do {
            _ = try await bridge.createFile(mount: .library, virtualPath: "/new.txt")
            Issue.record("Expected EROFS on createFile")
        } catch let error as UnkernelNinePError {
            #expect(error.posixCode == "EROFS")
        }

        do {
            _ = try await bridge.writeSlice(mount: .library, virtualPath: "/clip.mp4", offset: 0, data: Data("x".utf8), truncate: false)
            Issue.record("Expected EROFS on writeSlice")
        } catch let error as UnkernelNinePError {
            #expect(error.posixCode == "EROFS")
        }

        do {
            try await bridge.remove(mount: .library, virtualPath: "/clip.mp4", isDir: false)
            Issue.record("Expected EROFS on remove")
        } catch let error as UnkernelNinePError {
            #expect(error.posixCode == "EROFS")
        }
    }

    @Test func chunkedReadWriteAppendAndSha256() async throws {
        let (bridge, base, _, _) = try makeTempBridge()
        defer { try? FileManager.default.removeItem(at: base) }

        let first = try await bridge.writeFile(path: "/nested/dir/data.bin", data: Data("Hello, ".utf8), append: false, mode: 0o640)
        #expect(first.written == 7)
        #expect(first.size == 7)

        let second = try await bridge.writeFile(path: "/nested/dir/data.bin", data: Data("Unkernel!".utf8), append: true)
        #expect(second.written == 9)
        #expect(second.size == 16)

        // Chunked read
        let part1 = try await bridge.readFile(mount: .io, path: "/nested/dir/data.bin", offset: 0, maxBytes: 7)
        #expect(String(decoding: part1.data, as: UTF8.self) == "Hello, ")
        #expect(!part1.eof)

        let part2 = try await bridge.readFile(mount: .io, path: "/nested/dir/data.bin", offset: 7, maxBytes: 64)
        #expect(String(decoding: part2.data, as: UTF8.self) == "Unkernel!")
        #expect(part2.eof)

        // SHA-256 matches CryptoKit
        let expectedHash = SHA256.hash(data: Data("Hello, Unkernel!".utf8))
            .map { String(format: "%02x", $0) }
            .joined()
        let digest = try await bridge.sha256(mount: .io, virtualPath: "/nested/dir/data.bin")
        #expect(digest.size == 16)
        #expect(digest.sha256 == expectedHash)
    }

    @Test func supportsWriteToReadOnlyCreatedFileAndHardLink() async throws {
        let (bridge, base, _, _) = try makeTempBridge()
        defer { try? FileManager.default.removeItem(at: base) }

        try await bridge.mkdir(mount: .io, virtualPath: "/blobs", mode: 0o755)
        // Simulate POSIX open(O_CREAT | O_WRONLY, 0o400) used by fx's content-addressed BlobStore
        _ = try await bridge.createFile(mount: .io, virtualPath: "/blobs/.pending.tmp", mode: 0o400)

        let payload = Data("immutable-blob-content".utf8)
        let writeRes = try await bridge.writeSlice(
            mount: .io,
            virtualPath: "/blobs/.pending.tmp",
            offset: 0,
            data: payload,
            truncate: false
        )
        #expect(writeRes.written == payload.count)

        let st = try await bridge.stat(mount: .io, virtualPath: "/blobs/.pending.tmp")
        #expect(st.mode == 0o400)

        // Hard-link to final content-addressed path succeeds once, then returns EEXIST on duplicate
        try await bridge.link(mount: .io, from: "/blobs/.pending.tmp", to: "/blobs/abc123")
        do {
            try await bridge.link(mount: .io, from: "/blobs/.pending.tmp", to: "/blobs/abc123")
            Issue.record("Expected EEXIST when hard-linking onto existing target")
        } catch let error as UnkernelNinePError {
            #expect(error.posixCode == "EEXIST")
            #expect(error.httpStatus == 409)
        }

        try await bridge.remove(mount: .io, virtualPath: "/blobs/.pending.tmp", isDir: false)
        let readBack = try await bridge.readFile(mount: .io, path: "/blobs/abc123")
        #expect(readBack.data == payload)
    }
}
