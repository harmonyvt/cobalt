import CryptoKit
import Darwin
import Foundation

/// Errors mapped to POSIX errno names expected by Unkernel's 9P2000.L Fs interface.
public struct UnkernelNinePError: Error, LocalizedError, Sendable, Equatable {
    public let httpStatus: Int
    public let posixCode: String
    public let message: String

    public init(httpStatus: Int, posixCode: String, message: String) {
        self.httpStatus = httpStatus
        self.posixCode = posixCode
        self.message = message
    }

    public var errorDescription: String? {
        "[\(posixCode)] \(message)"
    }

    public static func badPath(_ message: String) -> UnkernelNinePError {
        UnkernelNinePError(httpStatus: 403, posixCode: "EACCES", message: message)
    }

    public static func readOnly(_ path: String) -> UnkernelNinePError {
        UnkernelNinePError(httpStatus: 403, posixCode: "EROFS", message: "Read-only file system: \(path)")
    }

    public static func notFound(_ path: String) -> UnkernelNinePError {
        UnkernelNinePError(httpStatus: 404, posixCode: "ENOENT", message: "No such file or directory: \(path)")
    }

    public static func exists(_ path: String) -> UnkernelNinePError {
        UnkernelNinePError(httpStatus: 409, posixCode: "EEXIST", message: "File exists: \(path)")
    }

    public static func notEmpty(_ path: String) -> UnkernelNinePError {
        UnkernelNinePError(httpStatus: 409, posixCode: "ENOTEMPTY", message: "Directory not empty: \(path)")
    }

    public static func isDirectory(_ path: String) -> UnkernelNinePError {
        UnkernelNinePError(httpStatus: 400, posixCode: "EISDIR", message: "Is a directory: \(path)")
    }

    public static func notDirectory(_ path: String) -> UnkernelNinePError {
        UnkernelNinePError(httpStatus: 400, posixCode: "ENOTDIR", message: "Not a directory: \(path)")
    }

    /// Returns `true` ONLY for unexpected 9P failures (`httpStatus >= 500`, `EACCES`, `EROFS`),
    /// explicitly excluding routine POSIX probes (`ENOENT`, `EEXIST`, `ENOTDIR`, `EISDIR`, `ENOTEMPTY`).
    public var isUnexpectedFailure: Bool {
        if httpStatus >= 500 { return true }
        return posixCode == "EACCES" || posixCode == "EROFS"
    }
}

public struct UnkernelNinePStatResponse: Codable, Sendable, Equatable {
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

    public init(
        type: String,
        size: Int64,
        mode: Int,
        uid: Int,
        gid: Int,
        nlink: Int,
        atimeMs: Double,
        mtimeMs: Double,
        ctimeMs: Double,
        ino: UInt64
    ) {
        self.type = type
        self.size = size
        self.mode = mode
        self.uid = uid
        self.gid = gid
        self.nlink = nlink
        self.atimeMs = atimeMs
        self.mtimeMs = mtimeMs
        self.ctimeMs = ctimeMs
        self.ino = ino
    }
}

public struct UnkernelNinePDirEntry: Codable, Sendable, Equatable {
    public let name: String
    public let type: String
    public let ino: UInt64

    public init(name: String, type: String, ino: UInt64) {
        self.name = name
        self.type = type
        self.ino = ino
    }
}

public struct UnkernelNinePReadDirResponse: Codable, Sendable, Equatable {
    public let entries: [UnkernelNinePDirEntry]

    public init(entries: [UnkernelNinePDirEntry]) {
        self.entries = entries
    }
}

public struct UnkernelNinePWriteResponse: Codable, Sendable, Equatable {
    public let written: Int
    public let size: Int64

    public init(written: Int, size: Int64) {
        self.written = written
        self.size = size
    }
}

public struct UnkernelNinePSha256Response: Codable, Sendable, Equatable {
    public let path: String
    public let size: Int64
    public let sha256: String

    public init(path: String, size: Int64, sha256: String) {
        self.path = path
        self.size = size
        self.sha256 = sha256
    }
}

/// Hardened dual-mount streaming 9P disk backend:
/// - `.io` (`/mnt/io`, HTTP `/io/io/*`): Read-write workspace jailed inside `AppGroup/Unkernel/workspace/`.
/// - `.library` (`/mnt/library`, HTTP `/io/library/*`): Read-only mount jailed inside `OfflineStore` files directory.
///
/// All file I/O runs inside this actor, never on the main thread (ARCHITECTURE.md Rule 1).
public actor UnkernelNinePBridge {
    private static let maxSymlinkDepth = 16

    public nonisolated let ioRootURL: URL
    public nonisolated let libraryRootURL: URL

    private let canonicalIORootPath: String
    private let canonicalLibraryRootPath: String

    public init(ioRootURL: URL? = nil, libraryRootURL: URL? = nil) throws {
        let fm = FileManager.default

        let resolvedIOBase: URL
        if let ioRootURL {
            resolvedIOBase = ioRootURL
        } else if RunningTests.now {
            resolvedIOBase = fm.temporaryDirectory
                .appendingPathComponent("cobalt-unkernel-io-\(UUID().uuidString)", isDirectory: true)
        } else {
            resolvedIOBase = AppGroup.directory("Unkernel")
                .appendingPathComponent("workspace", isDirectory: true)
        }

        let resolvedLibraryBase: URL
        if let libraryRootURL {
            resolvedLibraryBase = libraryRootURL
        } else if RunningTests.now {
            resolvedLibraryBase = fm.temporaryDirectory
                .appendingPathComponent("cobalt-unkernel-library-\(UUID().uuidString)", isDirectory: true)
        } else {
            resolvedLibraryBase = AppGroup.directory("Videos")
                .appendingPathComponent("files", isDirectory: true)
        }

        try fm.createDirectory(at: resolvedIOBase, withIntermediateDirectories: true)
        try fm.createDirectory(at: resolvedLibraryBase, withIntermediateDirectories: true)

        let ioCanon = resolvedIOBase.resolvingSymlinksInPath().standardizedFileURL
        let libCanon = resolvedLibraryBase.resolvingSymlinksInPath().standardizedFileURL

        self.ioRootURL = ioCanon
        self.libraryRootURL = libCanon
        self.canonicalIORootPath = Self.trimTrailingSlash(ioCanon.path)
        self.canonicalLibraryRootPath = Self.trimTrailingSlash(libCanon.path)
    }

    // MARK: - Strict Path-Traversal & Symlink Jail

    /// Resolves a virtual guest 9P path (e.g. `"/"`, `"/test.bin"`, `"/a/b"`) to a host URL strictly
    /// inside the target mount root. Rejects traversal (`..`), null bytes, backslashes, and both
    /// live and dangling symlinks that escape the mount jail.
    public nonisolated func resolveJailedURL(mount: UnkernelMount = .io, for virtualPath: String) throws -> URL {
        if virtualPath.isEmpty || virtualPath.contains("\0") || virtualPath.contains("\\") {
            throw UnkernelNinePError.badPath("Invalid path characters")
        }

        let rawComponents = virtualPath.split(separator: "/", omittingEmptySubsequences: false)
        var cleanSegments: [String] = []
        for part in rawComponents {
            if part.isEmpty { continue }
            if part == "." || part == ".." {
                throw UnkernelNinePError.badPath("Path traversal rejected: \(virtualPath)")
            }
            cleanSegments.append(String(part))
        }

        let rootPath = canonicalRoot(for: mount)
        let resolvedPath = try walkAndValidateSegments(
            cleanSegments,
            basePath: rootPath,
            jailRoot: rootPath,
            depth: 0
        )
        return URL(fileURLWithPath: resolvedPath)
    }

    private nonisolated func walkAndValidateSegments(
        _ segments: [String],
        basePath: String,
        jailRoot: String,
        depth: Int
    ) throws -> String {
        guard depth <= Self.maxSymlinkDepth else {
            throw UnkernelNinePError.badPath("Symlink nesting depth exceeded")
        }

        var current = basePath
        let fm = FileManager.default

        for (idx, seg) in segments.enumerated() {
            if seg.isEmpty { continue }
            if seg == "." || seg == ".." || seg.contains("/") || seg.contains("\0") || seg.contains("\\") {
                throw UnkernelNinePError.badPath("Invalid segment: \(seg)")
            }

            let nextPath = current == "/" ? "/\(seg)" : "\(current)/\(seg)"
            guard isInsideJail(canonicalPath: nextPath, jailRoot: jailRoot) else {
                throw UnkernelNinePError.badPath("Resolved path escapes 9P jail")
            }

            // Use lstat so dangling symlinks are detected instead of treated as nonexistent.
            var st = Darwin.stat()
            if Darwin.lstat(nextPath, &st) == 0 {
                if (st.st_mode & S_IFMT) == S_IFLNK {
                    let destination = try fm.destinationOfSymbolicLink(atPath: nextPath)
                    let targetResolved: String
                    if destination.hasPrefix("/") {
                        // Absolute symlink target: must stay inside jailRoot
                        targetResolved = Self.normalizeLexicalPath(destination)
                    } else {
                        targetResolved = Self.normalizeLexicalPath("\(current)/\(destination)")
                    }
                    guard isInsideJail(canonicalPath: targetResolved, jailRoot: jailRoot) else {
                        throw UnkernelNinePError.badPath("Symlink target escapes 9P jail")
                    }
                    let relativeToJail: String
                    if targetResolved == jailRoot {
                        relativeToJail = ""
                    } else {
                        relativeToJail = String(targetResolved.dropFirst(jailRoot.count + 1))
                    }
                    let targetSegments = relativeToJail.split(separator: "/").map(String.init)
                    let remaining = Array(segments[(idx + 1)...])
                    return try walkAndValidateSegments(
                        targetSegments + remaining,
                        basePath: jailRoot,
                        jailRoot: jailRoot,
                        depth: depth + 1
                    )
                }

                // Real existing file/dir: verify OS realpath stays inside jail too.
                let real = Self.trimTrailingSlash(URL(fileURLWithPath: nextPath).resolvingSymlinksInPath().standardizedFileURL.path)
                guard isInsideJail(canonicalPath: real, jailRoot: jailRoot) else {
                    throw UnkernelNinePError.badPath("Canonical path escapes 9P jail")
                }
                current = real
            } else {
                // Nonexistent leaf or parent chain: no symlink exists here, append lexically and keep checking.
                current = nextPath
            }
        }

        guard isInsideJail(canonicalPath: current, jailRoot: jailRoot) else {
            throw UnkernelNinePError.badPath("Resolved path escapes 9P jail")
        }
        return current
    }

    private nonisolated func canonicalRoot(for mount: UnkernelMount) -> String {
        switch mount {
        case .io: canonicalIORootPath
        case .library: canonicalLibraryRootPath
        }
    }

    private nonisolated func isInsideJail(canonicalPath: String, jailRoot: String) -> Bool {
        let normalized = Self.trimTrailingSlash(canonicalPath)
        if normalized == jailRoot { return true }
        return normalized.hasPrefix(jailRoot + "/")
    }

    private nonisolated static func trimTrailingSlash(_ path: String) -> String {
        path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
    }

    private nonisolated static func normalizeLexicalPath(_ path: String) -> String {
        var stack: [String] = []
        for part in path.split(separator: "/") {
            if part == "." || part.isEmpty { continue }
            if part == ".." {
                if !stack.isEmpty { stack.removeLast() }
            } else {
                stack.append(String(part))
            }
        }
        return "/" + stack.joined(separator: "/")
    }

    private func requireWritable(_ mount: UnkernelMount, virtualPath: String) throws {
        if mount.isReadOnly {
            throw UnkernelNinePError.readOnly(virtualPath)
        }
    }

    // MARK: - Direct Swift File API (UnkernelEngine & Phase 2B MCP)

    /// Lists files and directories under `path` on the given mount, sorted directories-first then alphabetically.
    public func listFiles(mount: UnkernelMount = .io, path: String = "/") throws -> [UnkernelFileEntry] {
        MainThreadGuard.assertOffMain()
        let url = try resolveJailedURL(mount: mount, for: path)
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else {
            throw UnkernelNinePError.notFound(path)
        }
        guard isDir.boolValue else {
            throw UnkernelNinePError.notDirectory(path)
        }

        let normalizedBase = path == "/" ? "" : (path.hasSuffix("/") ? String(path.dropLast()) : path)
        let names = try fm.contentsOfDirectory(atPath: url.path).sorted()
        var entries: [UnkernelFileEntry] = []
        entries.reserveCapacity(names.count)

        for name in names {
            let childVirtual = normalizedBase.isEmpty ? "/\(name)" : "\(normalizedBase)/\(name)"
            let childURL = url.appendingPathComponent(name)
            if let st = try? statFile(at: childURL, virtualPath: childVirtual) {
                entries.append(UnkernelFileEntry(
                    name: name,
                    path: childVirtual,
                    isDirectory: st.type == "dir",
                    isSymlink: st.type == "symlink",
                    size: st.size,
                    mode: st.mode,
                    modifiedAt: Date(timeIntervalSince1970: st.mtimeMs / 1000.0)
                ))
            }
        }
        return entries.sorted { lhs, rhs in
            if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
    }

    /// Reads up to `maxBytes` starting at `offset` from a file on `.io` or `.library`.
    public func readFile(
        mount: UnkernelMount = .io,
        path: String,
        offset: UInt64 = 0,
        maxBytes: Int = 256 * 1024
    ) throws -> (data: Data, totalSize: UInt64, eof: Bool) {
        MainThreadGuard.assertOffMain()
        let slice = try readSlice(mount: mount, virtualPath: path, offset: offset, length: max(0, maxBytes))
        let eof = (slice.start + UInt64(slice.data.count)) >= slice.totalSize
        return (slice.data, slice.totalSize, eof)
    }

    /// Writes `data` to a file on the writable `.io` mount (creating parent directories inside the jail as needed).
    public func writeFile(
        path: String,
        data: Data,
        append: Bool = false,
        mode: Int? = nil
    ) throws -> UnkernelNinePWriteResponse {
        MainThreadGuard.assertOffMain()
        let url = try resolveJailedURL(mount: .io, for: path)
        let fm = FileManager.default
        let parent = url.deletingLastPathComponent()
        if !fm.fileExists(atPath: parent.path) {
            try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        }
        let offset: UInt64
        if append, let attrs = try? fm.attributesOfItem(atPath: url.path),
           let size = (attrs[.size] as? NSNumber)?.uint64Value
        {
            offset = size
        } else {
            offset = 0
        }
        let response = try writeSlice(
            mount: .io,
            virtualPath: path,
            offset: offset,
            data: data,
            truncate: !append
        )
        if let mode {
            try fm.setAttributes([.posixPermissions: NSNumber(value: mode & 0o777)], ofItemAtPath: url.path)
        }
        return response
    }

    // MARK: - 9P Filesystem Operations

    public func stat(mount: UnkernelMount = .io, virtualPath: String) throws -> UnkernelNinePStatResponse {
        MainThreadGuard.assertOffMain()
        let url = try resolveJailedURL(mount: mount, for: virtualPath)
        return try statFile(at: url, virtualPath: virtualPath)
    }

    public func readdir(mount: UnkernelMount = .io, virtualPath: String) throws -> UnkernelNinePReadDirResponse {
        MainThreadGuard.assertOffMain()
        let url = try resolveJailedURL(mount: mount, for: virtualPath)
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else {
            throw UnkernelNinePError.notFound(virtualPath)
        }
        guard isDir.boolValue else {
            throw UnkernelNinePError.notDirectory(virtualPath)
        }

        let names = try fm.contentsOfDirectory(atPath: url.path).sorted()
        var entries: [UnkernelNinePDirEntry] = []
        entries.reserveCapacity(names.count)
        for name in names {
            let childURL = url.appendingPathComponent(name)
            if let st = try? statFile(at: childURL, virtualPath: virtualPath + "/" + name) {
                entries.append(UnkernelNinePDirEntry(name: name, type: st.type, ino: st.ino))
            }
        }
        return UnkernelNinePReadDirResponse(entries: entries)
    }

    public func mkdir(mount: UnkernelMount = .io, virtualPath: String, mode: Int = 0o755) throws {
        MainThreadGuard.assertOffMain()
        try requireWritable(mount, virtualPath: virtualPath)
        let url = try resolveJailedURL(mount: mount, for: virtualPath)
        let fm = FileManager.default
        if fm.fileExists(atPath: url.path) {
            throw UnkernelNinePError.exists(virtualPath)
        }
        let parent = url.deletingLastPathComponent()
        var parentIsDir: ObjCBool = false
        guard fm.fileExists(atPath: parent.path, isDirectory: &parentIsDir) else {
            throw UnkernelNinePError.notFound(virtualPath)
        }
        guard parentIsDir.boolValue else {
            throw UnkernelNinePError.notDirectory(virtualPath)
        }
        try fm.createDirectory(
            at: url,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: NSNumber(value: mode & 0o777)]
        )
    }

    public func createFile(mount: UnkernelMount = .io, virtualPath: String, mode: Int = 0o644) throws -> UnkernelNinePStatResponse {
        MainThreadGuard.assertOffMain()
        try requireWritable(mount, virtualPath: virtualPath)
        let url = try resolveJailedURL(mount: mount, for: virtualPath)
        let fm = FileManager.default
        if fm.fileExists(atPath: url.path) {
            throw UnkernelNinePError.exists(virtualPath)
        }
        let parent = url.deletingLastPathComponent()
        var parentIsDir: ObjCBool = false
        guard fm.fileExists(atPath: parent.path, isDirectory: &parentIsDir) else {
            throw UnkernelNinePError.notFound(virtualPath)
        }
        guard parentIsDir.boolValue else {
            throw UnkernelNinePError.notDirectory(virtualPath)
        }
        let created = fm.createFile(
            atPath: url.path,
            contents: Data(),
            attributes: [.posixPermissions: NSNumber(value: mode & 0o777)]
        )
        guard created else {
            throw UnkernelNinePError(httpStatus: 500, posixCode: "EIO", message: "Failed to create file")
        }
        return try statFile(at: url, virtualPath: virtualPath)
    }

    public func truncate(mount: UnkernelMount = .io, virtualPath: String, size: UInt64) throws -> UnkernelNinePStatResponse {
        MainThreadGuard.assertOffMain()
        try requireWritable(mount, virtualPath: virtualPath)
        let url = try resolveJailedURL(mount: mount, for: virtualPath)
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else {
            throw UnkernelNinePError.notFound(virtualPath)
        }
        guard !isDir.boolValue else {
            throw UnkernelNinePError.isDirectory(virtualPath)
        }
        let handle = try openForUpdatingAllowingOwnerReadOnly(at: url)
        defer { handle.closeAndRestorePermissions() }
        try handle.fileHandle.truncate(atOffset: size)
        return try statFile(at: url, virtualPath: virtualPath)
    }

    public func setAttributes(
        mount: UnkernelMount = .io,
        virtualPath: String,
        mode: Int?,
        size: UInt64?,
        mtimeMs: Double?
    ) throws {
        MainThreadGuard.assertOffMain()
        try requireWritable(mount, virtualPath: virtualPath)
        let url = try resolveJailedURL(mount: mount, for: virtualPath)
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else {
            throw UnkernelNinePError.notFound(virtualPath)
        }
        if let size {
            guard !isDir.boolValue else { throw UnkernelNinePError.isDirectory(virtualPath) }
            let handle = try openForUpdatingAllowingOwnerReadOnly(at: url)
            defer { handle.closeAndRestorePermissions() }
            try handle.fileHandle.truncate(atOffset: size)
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

    public func remove(mount: UnkernelMount = .io, virtualPath: String, isDir expectedDir: Bool) throws {
        MainThreadGuard.assertOffMain()
        try requireWritable(mount, virtualPath: virtualPath)
        let url = try resolveJailedURL(mount: mount, for: virtualPath)
        if url.path == canonicalRoot(for: mount) {
            throw UnkernelNinePError(httpStatus: 403, posixCode: "EBUSY", message: "Cannot remove mount root")
        }
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else {
            throw UnkernelNinePError.notFound(virtualPath)
        }
        if expectedDir {
            guard isDir.boolValue else { throw UnkernelNinePError.notDirectory(virtualPath) }
            let children = try fm.contentsOfDirectory(atPath: url.path)
            if !children.isEmpty {
                throw UnkernelNinePError.notEmpty(virtualPath)
            }
        } else if isDir.boolValue {
            throw UnkernelNinePError.isDirectory(virtualPath)
        }
        try fm.removeItem(at: url)
    }

    public func rename(mount: UnkernelMount = .io, from oldVirtualPath: String, to newVirtualPath: String) throws {
        MainThreadGuard.assertOffMain()
        try requireWritable(mount, virtualPath: newVirtualPath)
        let fromURL = try resolveJailedURL(mount: mount, for: oldVirtualPath)
        let toURL = try resolveJailedURL(mount: mount, for: newVirtualPath)
        let fm = FileManager.default
        guard fm.fileExists(atPath: fromURL.path) else {
            throw UnkernelNinePError.notFound(oldVirtualPath)
        }
        if fromURL.path == toURL.path { return }
        if fm.fileExists(atPath: toURL.path) {
            try fm.removeItem(at: toURL)
        }
        try fm.moveItem(at: fromURL, to: toURL)
    }

    public func link(mount: UnkernelMount = .io, from existingVirtualPath: String, to newVirtualPath: String) throws {
        MainThreadGuard.assertOffMain()
        try requireWritable(mount, virtualPath: newVirtualPath)
        let fromURL = try resolveJailedURL(mount: mount, for: existingVirtualPath)
        let toURL = try resolveJailedURL(mount: mount, for: newVirtualPath)
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: fromURL.path, isDirectory: &isDir) else {
            throw UnkernelNinePError.notFound(existingVirtualPath)
        }
        guard !isDir.boolValue else {
            throw UnkernelNinePError.isDirectory(existingVirtualPath)
        }
        if fm.fileExists(atPath: toURL.path) {
            throw UnkernelNinePError.exists(newVirtualPath)
        }
        let parent = toURL.deletingLastPathComponent()
        var parentIsDir: ObjCBool = false
        guard fm.fileExists(atPath: parent.path, isDirectory: &parentIsDir) else {
            throw UnkernelNinePError.notFound(newVirtualPath)
        }
        guard parentIsDir.boolValue else {
            throw UnkernelNinePError.notDirectory(newVirtualPath)
        }
        try fm.linkItem(at: fromURL, to: toURL)
    }

    /// Streams a byte range from a file using FileHandle seek + read (zero whole-file load).
    public func readSlice(
        mount: UnkernelMount = .io,
        virtualPath: String,
        offset: UInt64,
        length: Int?
    ) throws -> (data: Data, totalSize: UInt64, start: UInt64) {
        MainThreadGuard.assertOffMain()
        let url = try resolveJailedURL(mount: mount, for: virtualPath)
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else {
            throw UnkernelNinePError.notFound(virtualPath)
        }
        guard !isDir.boolValue else {
            throw UnkernelNinePError.isDirectory(virtualPath)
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
    public func writeSlice(
        mount: UnkernelMount = .io,
        virtualPath: String,
        offset: UInt64,
        data: Data,
        truncate: Bool
    ) throws -> UnkernelNinePWriteResponse {
        MainThreadGuard.assertOffMain()
        try requireWritable(mount, virtualPath: virtualPath)
        let url = try resolveJailedURL(mount: mount, for: virtualPath)
        let fm = FileManager.default
        var isDir: ObjCBool = false
        if fm.fileExists(atPath: url.path, isDirectory: &isDir) {
            if isDir.boolValue {
                throw UnkernelNinePError.isDirectory(virtualPath)
            }
        } else {
            let parent = url.deletingLastPathComponent()
            var parentIsDir: ObjCBool = false
            guard fm.fileExists(atPath: parent.path, isDirectory: &parentIsDir), parentIsDir.boolValue else {
                throw UnkernelNinePError.notFound(virtualPath)
            }
            guard fm.createFile(atPath: url.path, contents: Data()) else {
                throw UnkernelNinePError(httpStatus: 500, posixCode: "EIO", message: "Failed to create file")
            }
        }

        let handle = try openForUpdatingAllowingOwnerReadOnly(at: url)
        defer { handle.closeAndRestorePermissions() }
        if truncate {
            try handle.fileHandle.truncate(atOffset: 0)
        }
        try handle.fileHandle.seek(toOffset: offset)
        if !data.isEmpty {
            try handle.fileHandle.write(contentsOf: data)
        }
        let endOffset = try handle.fileHandle.seekToEnd()
        return UnkernelNinePWriteResponse(written: data.count, size: Int64(endOffset))
    }

    private struct ScopedWritableHandle {
        let fileHandle: FileHandle
        let url: URL
        let restorePermissions: Int?

        func closeAndRestorePermissions() {
            try? fileHandle.close()
            if let restorePermissions {
                try? FileManager.default.setAttributes(
                    [.posixPermissions: NSNumber(value: restorePermissions)],
                    ofItemAtPath: url.path
                )
            }
        }
    }

    /// Opens `url` for updating even when a guest created it with read-only permissions (e.g. POSIX
    /// `open(path, O_CREAT | O_WRONLY, 0o400)` used by `fx`'s content-addressed `BlobStore`), restoring
    /// the original mode bits once the write/truncate finishes.
    private func openForUpdatingAllowingOwnerReadOnly(at url: URL) throws -> ScopedWritableHandle {
        var st = Darwin.stat()
        var restorePerms: Int?
        if Darwin.lstat(url.path, &st) == 0 {
            let perms = Int(st.st_mode & 0o777)
            if (perms & 0o200) == 0 {
                try FileManager.default.setAttributes(
                    [.posixPermissions: NSNumber(value: perms | 0o200)],
                    ofItemAtPath: url.path
                )
                restorePerms = perms
            }
        }
        do {
            let fh = try FileHandle(forUpdating: url)
            return ScopedWritableHandle(fileHandle: fh, url: url, restorePermissions: restorePerms)
        } catch {
            if let restorePerms {
                try? FileManager.default.setAttributes(
                    [.posixPermissions: NSNumber(value: restorePerms)],
                    ofItemAtPath: url.path
                )
            }
            throw error
        }
    }

    /// Streams file in 256 KiB chunks through CryptoKit SHA-256 directly on the host FileHandle.
    public func sha256(mount: UnkernelMount = .io, virtualPath: String) throws -> UnkernelNinePSha256Response {
        MainThreadGuard.assertOffMain()
        let url = try resolveJailedURL(mount: mount, for: virtualPath)
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else {
            throw UnkernelNinePError.notFound(virtualPath)
        }
        guard !isDir.boolValue else {
            throw UnkernelNinePError.isDirectory(virtualPath)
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
        return UnkernelNinePSha256Response(path: virtualPath, size: total, sha256: digest)
    }

    /// Clears the writable `.io` workspace (never touches `.library`).
    public func clearWorkspace() throws {
        MainThreadGuard.assertOffMain()
        let fm = FileManager.default
        let items = try fm.contentsOfDirectory(at: ioRootURL, includingPropertiesForKeys: nil)
        for item in items {
            try fm.removeItem(at: item)
        }
    }

    private func statFile(at url: URL, virtualPath: String) throws -> UnkernelNinePStatResponse {
        var st = Darwin.stat()
        guard Darwin.lstat(url.path, &st) == 0 else {
            throw UnkernelNinePError.notFound(virtualPath)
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

        return UnkernelNinePStatResponse(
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
