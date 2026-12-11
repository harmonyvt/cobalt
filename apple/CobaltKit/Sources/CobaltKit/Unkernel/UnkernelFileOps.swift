import Foundation

/// Off-main file operations extending `UnkernelNinePBridge` for `TerminalFilesView` and `UnkernelStore`
/// (ARCHITECTURE.md Rule 1 — kept outside any `@MainActor` / `View` file).
public extension UnkernelNinePBridge {
    /// Lists directory entries and resolves host file URLs in a single actor hop.
    ///
    /// Regular files are validated directly against the canonical mount root without re-walking ancestor
    /// directories per file; symlinks are resolved through `resolveJailedURL` and omitted when they escape the jail.
    func listFilesWithHostURLs(
        mount: UnkernelMount = .io,
        path: String = "/"
    ) throws -> (entries: [UnkernelFileEntry], hostURLs: [String: URL]) {
        MainThreadGuard.assertOffMain()
        let parentURL = try resolveJailedURL(mount: mount, for: path)
        let entries = try listFiles(mount: mount, path: path)

        let rawRoot = (mount == .io ? ioRootURL : libraryRootURL).path
        let jailRoot = rawRoot.count > 1 && rawRoot.hasSuffix("/") ? String(rawRoot.dropLast()) : rawRoot
        let jailPrefix = jailRoot + "/"

        var hostURLs: [String: URL] = [:]
        hostURLs.reserveCapacity(entries.count)

        for entry in entries where !entry.isDirectory {
            if entry.isSymlink {
                if let resolved = try? resolveJailedURL(mount: mount, for: entry.path) {
                    hostURLs[entry.path] = resolved
                }
                continue
            }

            guard !entry.name.isEmpty,
                  entry.name != ".",
                  entry.name != "..",
                  !entry.name.contains("/"),
                  !entry.name.contains("\\"),
                  !entry.name.contains("\0")
            else {
                continue
            }

            let childURL = parentURL.appendingPathComponent(entry.name)
            let normalizedChild = childURL.standardizedFileURL.path
            let trimmedChild = normalizedChild.count > 1 && normalizedChild.hasSuffix("/")
                ? String(normalizedChild.dropLast())
                : normalizedChild
            if trimmedChild.hasPrefix(jailPrefix) {
                hostURLs[entry.path] = childURL
            }
        }

        return (entries, hostURLs)
    }

    /// Streams a security-scoped host file into `/mnt/io` via a sibling temporary file in 256 KiB chunks
    /// and atomically moves/replaces it into place without loading the whole file into memory.
    func importFile(from securityScopedURL: URL, to virtualPath: String) throws -> Int64 {
        MainThreadGuard.assertOffMain()
        let accessed = securityScopedURL.startAccessingSecurityScopedResource()
        defer {
            if accessed {
                securityScopedURL.stopAccessingSecurityScopedResource()
            }
        }

        let destURL = try resolveJailedURL(mount: .io, for: virtualPath)
        let rawRoot = ioRootURL.path
        let jailRoot = rawRoot.count > 1 && rawRoot.hasSuffix("/") ? String(rawRoot.dropLast()) : rawRoot
        if destURL.path == jailRoot {
            throw UnkernelNinePError.isDirectory(virtualPath)
        }

        let fm = FileManager.default
        var isDir: ObjCBool = false
        if fm.fileExists(atPath: destURL.path, isDirectory: &isDir), isDir.boolValue {
            throw UnkernelNinePError.isDirectory(virtualPath)
        }

        let parentDir = destURL.deletingLastPathComponent()
        if !fm.fileExists(atPath: parentDir.path) {
            try fm.createDirectory(at: parentDir, withIntermediateDirectories: true)
        }

        let tempURL = parentDir.appendingPathComponent(".import-\(UUID().uuidString).tmp")
        defer { try? fm.removeItem(at: tempURL) }

        guard fm.createFile(atPath: tempURL.path, contents: Data()) else {
            throw UnkernelNinePError(httpStatus: 500, posixCode: "EIO", message: "Failed to create temporary import file")
        }

        let reader = try FileHandle(forReadingFrom: securityScopedURL)
        defer { try? reader.close() }

        let writer = try FileHandle(forWritingTo: tempURL)
        var writerClosed = false
        defer {
            if !writerClosed {
                try? writer.close()
            }
        }

        var totalBytes: Int64 = 0
        while let chunk = try reader.read(upToCount: 256 * 1024), !chunk.isEmpty {
            try writer.write(contentsOf: chunk)
            totalBytes += Int64(chunk.count)
        }
        try writer.synchronize()
        try writer.close()
        writerClosed = true

        if fm.fileExists(atPath: destURL.path) {
            _ = try fm.replaceItemAt(destURL, withItemAt: tempURL)
        } else {
            try fm.moveItem(at: tempURL, to: destURL)
        }

        return totalBytes
    }
}

/// Binary-safe UTF-8 text preview decoder for partial 9P file reads.
public enum UnkernelTextPreview {
    /// Decodes a file slice as strict UTF-8 text, rejecting slices containing NUL (`0x00`) bytes as binary.
    /// When `eof == false`, trims at most 3 trailing incomplete UTF-8 boundary bytes so multi-byte characters
    /// split at the read window still decode cleanly while genuine binary files return `nil`.
    public static func decodeUTF8(_ data: Data, eof: Bool) -> String? {
        if data.contains(0x00) {
            return nil
        }
        if data.isEmpty {
            return ""
        }
        if eof {
            return String(data: data, encoding: .utf8)
        }

        let count = data.count
        var contCount = 0
        var idx = data.index(before: data.endIndex)
        while contCount < 3 {
            let byte = data[idx]
            if (byte & 0xC0) == 0x80 {
                contCount += 1
                if idx == data.startIndex {
                    break
                }
                idx = data.index(before: idx)
            } else {
                break
            }
        }

        var trimBytes = 0
        if contCount == 0 {
            let last = data[data.index(before: data.endIndex)]
            if last >= 0xC0 {
                trimBytes = 1
            }
        } else if contCount < count {
            // `idx` now points to the byte immediately preceding the trailing continuation bytes.
            let lead = data[idx]
            let expectedLength: Int?
            if (lead & 0xE0) == 0xC0 {
                expectedLength = 2
            } else if (lead & 0xF0) == 0xE0 {
                expectedLength = 3
            } else if (lead & 0xF8) == 0xF0 {
                expectedLength = 4
            } else {
                expectedLength = nil
            }
            if let expectedLength, (1 + contCount) < expectedLength {
                trimBytes = 1 + contCount
            }
        }

        let trimmed: Data
        if trimBytes > 0 && trimBytes <= 3 && trimBytes <= count {
            trimmed = data.dropLast(trimBytes)
        } else {
            trimmed = data
        }
        return String(data: trimmed, encoding: .utf8)
    }
}
