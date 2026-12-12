import Foundation
import Synchronization

/// Records that were deleted for good (e.g. `delete everything`, single-file delete, or a remote delete synced from
/// another device) while the visible folder was unreachable (an unplugged external drive or stale bookmark), persisted
/// in `<hidden root>/pending-purges.json`.
///
/// The record and its hidden cache/poster/flipbook leave `index.json` immediately and its id is tombstoned, while the
/// Finder file waits here until the visible root becomes `.ready` again. The next `reload()` or `scanVisibleRoot()`
/// drains this list inside `OfflineFolderGate` before scanning, matching by `OfflineTag` identity (never blindly by
/// path) and moving the file to the Trash on macOS (or removing it on iOS).
enum OfflinePendingPurges {
    static let limit = 1000
    static let fileName = "pending-purges.json"

    struct Entry: Codable, Equatable, Sendable {
        var id: String
        var mediaID: String?
        var visiblePath: String?
        var at: Double
    }

    private static let lock = Mutex(())

    static func url(root: URL) -> URL { root.appendingPathComponent(fileName) }

    private static func read(_ url: URL) -> [Entry] {
        guard let data = try? Data(contentsOf: url), !data.isEmpty else { return [] }
        return (try? JSONDecoder().decode([Entry].self, from: data)) ?? []
    }

    static func all(root: URL) -> [Entry] {
        lock.withLock { _ in read(url(root: root)) }
    }

    static func add(_ entries: [Entry], root: URL) {
        guard !entries.isEmpty else { return }
        lock.withLock { _ in
            var current = read(url(root: root))
            var byID: [String: Int] = [:]
            for (i, e) in current.enumerated() { byID[e.id] = i }
            for entry in entries {
                if let i = byID[entry.id] {
                    current[i] = entry
                } else {
                    byID[entry.id] = current.count
                    current.append(entry)
                }
            }
            if current.count > limit {
                current = Array(current.enumerated()
                    .sorted { ($0.element.at, $0.offset) > ($1.element.at, $1.offset) }
                    .prefix(limit).sorted { $0.offset < $1.offset }.map(\.element))
            }
            write(current, root: root)
        }
    }

    static func remove(_ ids: Set<String>, root: URL) {
        guard !ids.isEmpty else { return }
        lock.withLock { _ in
            let current = read(url(root: root))
            let left = current.filter { !ids.contains($0.id) }
            if left.count != current.count { write(left, root: root) }
        }
    }

    private static func write(_ entries: [Entry], root: URL) {
        let target = url(root: root)
        if entries.isEmpty {
            try? FileManager.default.removeItem(at: target)
            return
        }
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(entries) {
            try? data.write(to: target, options: .atomic)
        }
    }
}
