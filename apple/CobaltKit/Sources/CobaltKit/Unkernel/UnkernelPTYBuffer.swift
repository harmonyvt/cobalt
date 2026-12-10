import Foundation
import Synchronization

/// Snapshot of a cursor-based read from `UnkernelPTYBuffer`.
public struct UnkernelPTYBufferRead: Sendable, Equatable {
    public let data: Data
    public let startSeq: UInt64
    public let nextSeq: UInt64
    public let droppedBytes: Int

    public init(data: Data, startSeq: UInt64, nextSeq: UInt64, droppedBytes: Int) {
        self.data = data
        self.startSeq = startSeq
        self.nextSeq = nextSeq
        self.droppedBytes = droppedBytes
    }
}

/// Thread-safe 64 KiB circular byte ring buffer with a monotonic byte sequence counter (`seq: UInt64`).
///
/// Supports two concurrent consumers:
/// - **Terminal UI (`WS /pty/<sessionId>`)**: calls `snapshot()` on connect to replay up to 64 KiB of scrollback.
/// - **MCP (`kernel_pty_read(since_seq:)`)**: calls `read(sinceSeq:maxBytes:)` for lossless cursor reads and accurate
///   `droppedBytes` reporting whenever output outpaces polling.
public final class UnkernelPTYBuffer: Sendable {
    /// Default circular buffer size: 64 KiB.
    public static let defaultCapacity = 64 * 1024

    public let capacity: Int

    private struct Storage {
        var ring: [UInt8]
        var writeHead: Int = 0
        var count: Int = 0
        var totalWritten: UInt64 = 0

        init(capacity: Int) {
            self.ring = [UInt8](repeating: 0, count: capacity)
        }

        var startSeq: UInt64 {
            totalWritten - UInt64(count)
        }

        mutating func append(_ data: Data) {
            let n = data.count
            guard n > 0 else { return }
            let cap = ring.count
            guard cap > 0 else {
                totalWritten &+= UInt64(n)
                return
            }

            if n >= cap {
                // Keep only the trailing `cap` bytes.
                let tailOffset = n - cap
                data.withUnsafeBytes { raw in
                    guard let src = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                    ring.withUnsafeMutableBufferPointer { dst in
                        dst.baseAddress?.update(from: src.advanced(by: tailOffset), count: cap)
                    }
                }
                writeHead = 0
                count = cap
                totalWritten &+= UInt64(n)
                return
            }

            data.withUnsafeBytes { raw in
                guard let src = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                let firstPart = min(n, cap - writeHead)
                let secondPart = n - firstPart
                ring.withUnsafeMutableBufferPointer { dst in
                    guard let dstBase = dst.baseAddress else { return }
                    dstBase.advanced(by: writeHead).update(from: src, count: firstPart)
                    if secondPart > 0 {
                        dstBase.update(from: src.advanced(by: firstPart), count: secondPart)
                    }
                }
            }
            writeHead = (writeHead + n) % cap
            count = min(cap, count + n)
            totalWritten &+= UInt64(n)
        }

        func copyBytes(offsetFromOldest: Int, length: Int) -> Data {
            guard length > 0, count > 0, offsetFromOldest < count else { return Data() }
            let cap = ring.count
            let clampedLen = min(length, count - offsetFromOldest)
            let oldestIndex = (writeHead - count + cap) % cap
            let readStart = (oldestIndex + offsetFromOldest) % cap

            var out = Data(count: clampedLen)
            out.withUnsafeMutableBytes { dstRaw in
                guard let dst = dstRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                ring.withUnsafeBufferPointer { src in
                    guard let srcBase = src.baseAddress else { return }
                    let firstPart = min(clampedLen, cap - readStart)
                    let secondPart = clampedLen - firstPart
                    dst.update(from: srcBase.advanced(by: readStart), count: firstPart)
                    if secondPart > 0 {
                        dst.advanced(by: firstPart).update(from: srcBase, count: secondPart)
                    }
                }
            }
            return out
        }

        mutating func clear() {
            writeHead = 0
            count = 0
        }
    }

    private let state: Mutex<Storage>

    public init(capacity: Int = UnkernelPTYBuffer.defaultCapacity) {
        let clamped = max(1, capacity)
        self.capacity = clamped
        self.state = Mutex(Storage(capacity: clamped))
    }

    /// Appends raw PTY output bytes and returns the new monotonic `seq` cursor.
    @discardableResult
    public func append(_ data: Data) -> UInt64 {
        state.withLock { storage in
            storage.append(data)
            return storage.totalWritten
        }
    }

    /// Convenience UTF-8 append.
    @discardableResult
    public func append(_ text: String) -> UInt64 {
        append(Data(text.utf8))
    }

    /// Current monotonic end sequence number (total bytes ever appended).
    public var currentSeq: UInt64 {
        state.withLock { $0.totalWritten }
    }

    /// Oldest sequence number still retained in the ring buffer.
    public var oldestSeq: UInt64 {
        state.withLock { $0.startSeq }
    }

    /// Currently buffered byte count (at most `capacity`).
    public var bufferedBytes: Int {
        state.withLock { $0.count }
    }

    /// Returns the entire retained ring buffer in chronological order for instant terminal replay.
    public func snapshot() -> UnkernelPTYBufferRead {
        state.withLock { storage in
            let data = storage.copyBytes(offsetFromOldest: 0, length: storage.count)
            return UnkernelPTYBufferRead(
                data: data,
                startSeq: storage.startSeq,
                nextSeq: storage.totalWritten,
                droppedBytes: 0
            )
        }
    }

    /// Reads bytes produced since `sinceSeq`, reporting any overwritten bytes in `droppedBytes`.
    public func read(sinceSeq: UInt64, maxBytes: Int? = nil) -> UnkernelPTYBufferRead {
        state.withLock { storage in
            let endSeq = storage.totalWritten
            let startSeq = storage.startSeq

            if sinceSeq >= endSeq {
                return UnkernelPTYBufferRead(
                    data: Data(),
                    startSeq: endSeq,
                    nextSeq: endSeq,
                    droppedBytes: 0
                )
            }

            let effectiveStart: UInt64
            let dropped: Int
            if sinceSeq < startSeq {
                effectiveStart = startSeq
                let gap = startSeq - sinceSeq
                dropped = gap > UInt64(Int.max) ? Int.max : Int(gap)
            } else {
                effectiveStart = sinceSeq
                dropped = 0
            }

            let offset = Int(effectiveStart - startSeq)
            let available = Int(endSeq - effectiveStart)
            let toRead: Int
            if let maxBytes {
                toRead = min(available, max(0, maxBytes))
            } else {
                toRead = available
            }

            let data = storage.copyBytes(offsetFromOldest: offset, length: toRead)
            let nextSeq = effectiveStart + UInt64(data.count)
            return UnkernelPTYBufferRead(
                data: data,
                startSeq: effectiveStart,
                nextSeq: nextSeq,
                droppedBytes: dropped
            )
        }
    }

    /// Clears retained bytes while preserving the monotonic sequence counter.
    public func clear() {
        state.withLock { $0.clear() }
    }

    // MARK: - ANSI Escape Stripping

    /// Removes ANSI CSI, OSC, DCS/APC/PM, and single-byte ESC control sequences from terminal output
    /// so MCP consumers and logs receive clean readable text.
    public static func stripANSI(_ input: String) -> String {
        guard input.utf8.contains(0x1B) || input.utf8.contains(0x0D) else {
            return input
        }
        let bytes = Array(input.utf8)
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count)

        var i = 0
        let count = bytes.count
        while i < count {
            let b = bytes[i]
            if b == 0x1B {
                // ESC sequence
                i += 1
                guard i < count else { break }
                let next = bytes[i]
                switch next {
                case 0x5B: // '[' -> CSI: ESC [ <params 0x30-0x3F>* <intermediates 0x20-0x2F>* <final 0x40-0x7E>
                    i += 1
                    while i < count {
                        let c = bytes[i]
                        i += 1
                        if c >= 0x40 && c <= 0x7E {
                            break
                        }
                    }
                case 0x5D: // ']' -> OSC: ESC ] ... (BEL 0x07 | ST ESC \)
                    i += 1
                    while i < count {
                        let c = bytes[i]
                        if c == 0x07 {
                            i += 1
                            break
                        }
                        if c == 0x1B, i + 1 < count, bytes[i + 1] == 0x5C {
                            i += 2
                            break
                        }
                        i += 1
                    }
                case 0x50, 0x58, 0x5E, 0x5F: // DCS (P), SOS (X), PM (^), APC (_) -> terminated by ST (ESC \)
                    i += 1
                    while i < count {
                        if bytes[i] == 0x1B, i + 1 < count, bytes[i + 1] == 0x5C {
                            i += 2
                            break
                        }
                        i += 1
                    }
                case 0x28, 0x29, 0x2A, 0x2B: // Character set designation: ESC ( X, etc.
                    i = min(count, i + 2)
                default:
                    // Two-byte ESC sequence (e.g. ESC 7, ESC 8, ESC =, ESC >)
                    i += 1
                }
            } else if b == 0x0D {
                // Normalize CRLF -> LF; drop stray bare CR used for progress redraws
                if i + 1 < count, bytes[i + 1] == 0x0A {
                    out.append(0x0A)
                    i += 2
                } else {
                    i += 1
                }
            } else {
                out.append(b)
                i += 1
            }
        }
        return String(decoding: out, as: UTF8.self)
    }
}
