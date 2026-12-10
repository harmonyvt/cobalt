import CryptoKit
import Foundation

/// Errors mapped to POSIX errno names expected by Unkernel's 9P2000.L Fs interface.
public struct NinePError: Error, Sendable, Equatable {
    public let httpStatus: Int
    public let posixCode: String
    public let message: String

    public init(httpStatus: Int, posixCode: String, message: String) {
        self.httpStatus = httpStatus
        self.posixCode = posixCode
        self.message = message
    }

    public static func badPath(_ message: String) -> NinePError {
        NinePError(httpStatus: 403, posixCode: "EACCES", message: message)
    }

    public static func notFound(_ path: String) -> NinePError {
        NinePError(httpStatus: 404, posixCode: "ENOENT", message: "No such file or directory: \(path)")
    }

    public static func exists(_ path: String) -> NinePError {
        NinePError(httpStatus: 409, posixCode: "EEXIST", message: "File exists: \(path)")
    }

    public static func notEmpty(_ path: String) -> NinePError {
        NinePError(httpStatus: 409, posixCode: "ENOTEMPTY", message: "Directory not empty: \(path)")
    }

    public static func isDirectory(_ path: String) -> NinePError {
        NinePError(httpStatus: 400, posixCode: "EISDIR", message: "Is a directory: \(path)")
    }

    public static func notDirectory(_ path: String) -> NinePError {
        NinePError(httpStatus: 400, posixCode: "ENOTDIR", message: "Not a directory: \(path)")
    }
}

public struct NinePStatResponse: Codable, Sendable, Equatable {
    public let type: String // "file" | "dir" | "symlink"
    public let size: Int64
    public let mode: Int
    public let uid: Int
    public let gid: Int
    public let nlink: Int
    public let atimeMs: Double
    public let mtimeMs: Double
    public let ctimeMs: Double
    public let ino: UInt64
}

public struct NinePDirEntry: Codable, Sendable, Equatable {
    public let name: String
    public let type: String
    public let ino: UInt64
}

public struct NinePReadDirResponse: Codable, Sendable, Equatable {
    public let entries: [NinePDirEntry]
}

public struct NinePWriteResponse: Codable, Sendable, Equatable {
    public let written: Int
    public let size: Int64
}

public struct NinePSha256Response: Codable, Sendable, Equatable {
    public let path: String
    public let size: Int64
    public let sha256: String
}

/// Streaming 9P disk backend jailed strictly inside a host directory
/// (default: Application Support/UnkernelSpike/io/).
/// All file I/O runs inside this actor, never on the main thread.
public actor NinePBridge {
    public let rootURL: URL
    private let canonicalRootPath: String

    public init(rootURL: URL? = nil) throws {
        let fm = FileManager.default
        let baseURL: URL
        if let rootURL {
            baseURL = rootURL
        } else {
            let appSupport = try fm.url(
                for: .applicationSupportDirectory,
                in: .userDomainMask,
                appropriateFor: nil,
                create: true
            )
            baseURL = appSupport
                .appendingPathComponent("UnkernelSpike", isDirectory: true)
                .appendingPathComponent("io", isDirectory: true)
        }
        try fm.createDirectory(at: baseURL, withIntermediateDirectories: true)
        let resolved = baseURL.resolvingSymlinksInPath().standardizedFileURL
        self.rootURL = resolved
        self.canonicalRootPath = resolved.path.hasSuffix("/") ? String(resolved.path.dropLast()) : resolved.path
    }

    // MARK: - Strict Path-Traversal Jail

    /// Resolves a virtual guest 9P path (e.g. "/", "/test.bin", "/a/b") to a host URL
    /// strictly inside `rootURL`. Rejects traversal (`..`), null bytes, backslashes,
    /// and symlinks escaping the jail.
    public nonisolated func resolveJailedURL(for virtualPath: String) throws -> URL {
        if virtualPath.isEmpty || virtualPath.contains("\0") || virtualPath.contains("\\") {
            throw NinePError.badPath("Invalid path characters")
        }

        // Split and reject "." / ".." traversal segments explicitly.
        let rawComponents = virtualPath.split(separator: "/", omittingEmptySubsequences: false)
        var cleanSegments: [String] = []
        for part in rawComponents {
            if part.isEmpty { continue }
            if part == "." || part == ".." {
                throw NinePError.badPath("Path traversal rejected: \(virtualPath)")
            }
            cleanSegments.append(String(part))
        }

        var candidate = rootURL
        for segment in cleanSegments {
            candidate.appendPathComponent(segment, isDirectory: false)
        }

        // Canonicalize parent chain (even if leaf does not yet exist) so symlinks cannot escape.
        let canonicalCandidate = canonicalizePotentiallyMissing(candidate)
        guard isInsideJail(canonicalPath: canonicalCandidate) else {
            throw NinePError.badPath("Resolved path escapes 9P jail")
        }
        return URL(fileURLWithPath: canonicalCandidate)
    }

    private nonisolated func canonicalizePotentiallyMissing(_ url: URL) -> String {
        let fm = FileManager.default
        var current = url.standardizedFileURL
        var trailing: [String] = []

        while !fm.fileExists(atPath: current.path) {
            let name = current.lastPathComponent
            let parent = current.deletingLastPathComponent()
            if parent.path == current.path {
                break
            }
            trailing.append(name)
            current = parent
        }

        var resolved = current.resolvingSymlinksInPath().standardizedFileURL
        for name in trailing.reversed() {
            resolved.appendPathComponent(name, isDirectory: false)
        }
        let path = resolved.path
        return path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
    }

    private nonisolated func isInsideJail(canonicalPath: String) -> Bool {
        if canonicalPath == canonicalRootPath {
            return true
        }
        return canonicalPath.hasPrefix(canonicalRootPath + "/")
    }

    // MARK: - Filesystem Operations

    public func stat(virtualPath: String) throws -> NinePStatResponse {
        let url = try resolveJailedURL(for: virtualPath)
        return try statFile(at: url, virtualPath: virtualPath)
    }

    public func readdir(virtualPath: String) throws -> NinePReadDirResponse {
        let url = try resolveJailedURL(for: virtualPath)
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else {
            throw NinePError.notFound(virtualPath)
        }
        guard isDir.boolValue else {
            throw NinePError.notDirectory(virtualPath)
        }

        let names = try fm.contentsOfDirectory(atPath: url.path).sorted()
        var entries: [NinePDirEntry] = []
        entries.reserveCapacity(names.count)
        for name in names {
            let childURL = url.appendingPathComponent(name)
            if let st = try? statFile(at: childURL, virtualPath: virtualPath + "/" + name) {
                entries.append(NinePDirEntry(name: name, type: st.type, ino: st.ino))
            }
        }
        return NinePReadDirResponse(entries: entries)
    }

    public func mkdir(virtualPath: String, mode: Int = 0o755) throws {
        let url = try resolveJailedURL(for: virtualPath)
        let fm = FileManager.default
        if fm.fileExists(atPath: url.path) {
            throw NinePError.exists(virtualPath)
        }
        let parent = url.deletingLastPathComponent()
        var parentIsDir: ObjCBool = false
        guard fm.fileExists(atPath: parent.path, isDirectory: &parentIsDir) else {
            throw NinePError.notFound(virtualPath)
        }
        guard parentIsDir.boolValue else {
            throw NinePError.notDirectory(virtualPath)
        }
        try fm.createDirectory(
            at: url,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: NSNumber(value: mode & 0o777)]
        )
    }

    public func createFile(virtualPath: String, mode: Int = 0o644) throws -> NinePStatResponse {
        let url = try resolveJailedURL(for: virtualPath)
        let fm = FileManager.default
        if fm.fileExists(atPath: url.path) {
            throw NinePError.exists(virtualPath)
        }
        let parent = url.deletingLastPathComponent()
        var parentIsDir: ObjCBool = false
        guard fm.fileExists(atPath: parent.path, isDirectory: &parentIsDir) else {
            throw NinePError.notFound(virtualPath)
        }
        guard parentIsDir.boolValue else {
            throw NinePError.notDirectory(virtualPath)
        }
        let created = fm.createFile(
            atPath: url.path,
            contents: Data(),
            attributes: [.posixPermissions: NSNumber(value: mode & 0o777)]
        )
        guard created else {
            throw NinePError(httpStatus: 500, posixCode: "EIO", message: "Failed to create file")
        }
        return try statFile(at: url, virtualPath: virtualPath)
    }

    public func truncate(virtualPath: String, size: UInt64) throws -> NinePStatResponse {
        let url = try resolveJailedURL(for: virtualPath)
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else {
            throw NinePError.notFound(virtualPath)
        }
        guard !isDir.boolValue else {
            throw NinePError.isDirectory(virtualPath)
        }
        let handle = try FileHandle(forUpdating: url)
        defer { try? handle.close() }
        try handle.truncate(atOffset: size)
        return try statFile(at: url, virtualPath: virtualPath)
    }

    public func setAttributes(virtualPath: String, mode: Int?, size: UInt64?, mtimeMs: Double?) throws {
        let url = try resolveJailedURL(for: virtualPath)
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else {
            throw NinePError.notFound(virtualPath)
        }
        if let size {
            guard !isDir.boolValue else { throw NinePError.isDirectory(virtualPath) }
            let handle = try FileHandle(forUpdating: url)
            defer { try? handle.close() }
            try handle.truncate(atOffset: size)
        }
        var attrs: [FileAttributeKey: Any] = [:]
        if let mode {
            attrs[.posixPermissions] = NSNumber(value: mode & 0o777)
        }
        if let mtimeMs {
            attrs[.modificationDate] = Date(timeIntervalSince1970: mtimeMs / 1000.0)
        }
        if !attrs.isEmpty {
            try fm.setAttributes(attrs, ofItemAtPath: url.path)
        }
    }

    public func remove(virtualPath: String, isDir expectedDir: Bool) throws {
        let url = try resolveJailedURL(for: virtualPath)
        if url.path == canonicalRootPath {
            throw NinePError(httpStatus: 403, posixCode: "EBUSY", message: "Cannot remove mount root")
        }
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else {
            throw NinePError.notFound(virtualPath)
        }
        if expectedDir {
            guard isDir.boolValue else { throw NinePError.notDirectory(virtualPath) }
            let children = try fm.contentsOfDirectory(atPath: url.path)
            if !children.isEmpty {
                throw NinePError.notEmpty(virtualPath)
            }
        } else if isDir.boolValue {
            throw NinePError.isDirectory(virtualPath)
        }
        try fm.removeItem(at: url)
    }

    public func rename(from oldVirtualPath: String, to newVirtualPath: String) throws {
        let fromURL = try resolveJailedURL(for: oldVirtualPath)
        let toURL = try resolveJailedURL(for: newVirtualPath)
        let fm = FileManager.default
        guard fm.fileExists(atPath: fromURL.path) else {
            throw NinePError.notFound(oldVirtualPath)
        }
        if fromURL.path == toURL.path { return }
        if fm.fileExists(atPath: toURL.path) {
            try fm.removeItem(at: toURL)
        }
        try fm.moveItem(at: fromURL, to: toURL)
    }

    /// Streams a byte range from a file using FileHandle seek + read (zero whole-file load).
    public func readSlice(virtualPath: String, offset: UInt64, length: Int?) throws -> (data: Data, totalSize: UInt64, start: UInt64) {
        let url = try resolveJailedURL(for: virtualPath)
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else {
            throw NinePError.notFound(virtualPath)
        }
        guard !isDir.boolValue else {
            throw NinePError.isDirectory(virtualPath)
        }
        let attrs = try fm.attributesOfItem(atPath: url.path)
        let totalSize = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
        if offset >= totalSize {
            return (Data(), totalSize, offset)
        }

        let remaining = totalSize - offset
        let toRead: Int
        if let length {
            toRead = Int(min(UInt64(max(0, length)), remaining))
        } else {
            toRead = Int(min(remaining, 16 * 1024 * 1024))
        }
        if toRead == 0 {
            return (Data(), totalSize, offset)
        }

        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        try handle.seek(toOffset: offset)
        let chunk = try handle.read(upToCount: toRead) ?? Data()
        return (chunk, totalSize, offset)
    }

    /// Streams bytes into a file at an arbitrary byte offset using FileHandle.
    public func writeSlice(virtualPath: String, offset: UInt64, data: Data, truncate: Bool) throws -> NinePWriteResponse {
        let url = try resolveJailedURL(for: virtualPath)
        let fm = FileManager.default
        var isDir: ObjCBool = false
        if fm.fileExists(atPath: url.path, isDirectory: &isDir) {
            if isDir.boolValue {
                throw NinePError.isDirectory(virtualPath)
            }
        } else {
            let parent = url.deletingLastPathComponent()
            var parentIsDir: ObjCBool = false
            guard fm.fileExists(atPath: parent.path, isDirectory: &parentIsDir), parentIsDir.boolValue else {
                throw NinePError.notFound(virtualPath)
            }
            guard fm.createFile(atPath: url.path, contents: Data()) else {
                throw NinePError(httpStatus: 500, posixCode: "EIO", message: "Failed to create file")
            }
        }

        let handle = try FileHandle(forUpdating: url)
        defer { try? handle.close() }
        if truncate {
            try handle.truncate(atOffset: 0)
        }
        try handle.seek(toOffset: offset)
        if !data.isEmpty {
            try handle.write(contentsOf: data)
        }
        let endOffset = try handle.seekToEnd()
        return NinePWriteResponse(written: data.count, size: Int64(endOffset))
    }

    /// Streams file in 256 KiB chunks through CryptoKit SHA-256 directly on the host FileHandle.
    public func sha256(virtualPath: String) throws -> NinePSha256Response {
        let url = try resolveJailedURL(for: virtualPath)
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else {
            throw NinePError.notFound(virtualPath)
        }
        guard !isDir.boolValue else {
            throw NinePError.isDirectory(virtualPath)
        }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }

        var hasher = SHA256()
        var total: Int64 = 0
        while let chunk = try handle.read(upToCount: 256 * 1024), !chunk.isEmpty {
            hasher.update(data: chunk)
            total += Int64(chunk.count)
        }
        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        return NinePSha256Response(path: virtualPath, size: total, sha256: digest)
    }

    public func clearAll() throws {
        let fm = FileManager.default
        let items = try fm.contentsOfDirectory(at: rootURL, includingPropertiesForKeys: nil)
        for item in items {
            try fm.removeItem(at: item)
        }
    }

    private func statFile(at url: URL, virtualPath: String) throws -> NinePStatResponse {
        var st = Darwin.stat()
        guard Darwin.lstat(url.path, &st) == 0 else {
            throw NinePError.notFound(virtualPath)
        }
        let fileTypeBits = st.st_mode & S_IFMT
        let type: String
        switch fileTypeBits {
        case S_IFDIR:
            type = "dir"
        case S_IFLNK:
            type = "symlink"
        default:
            type = "file"
        }
        let perms = Int(st.st_mode & 0o777)
        let atimeMs = Double(st.st_atimespec.tv_sec) * 1000.0 + Double(st.st_atimespec.tv_nsec) / 1_000_000.0
        let mtimeMs = Double(st.st_mtimespec.tv_sec) * 1000.0 + Double(st.st_mtimespec.tv_nsec) / 1_000_000.0
        let ctimeMs = Double(st.st_ctimespec.tv_sec) * 1000.0 + Double(st.st_ctimespec.tv_nsec) / 1_000_000.0

        return NinePStatResponse(
            type: type,
            size: Int64(st.st_size),
            mode: perms,
            uid: 1000,
            gid: 1000,
            nlink: Int(st.st_nlink),
            atimeMs: atimeMs,
            mtimeMs: mtimeMs,
            ctimeMs: ctimeMs,
            ino: UInt64(st.st_ino)
        )
    }
}
