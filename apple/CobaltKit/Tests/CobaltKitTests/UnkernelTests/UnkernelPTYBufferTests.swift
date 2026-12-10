import Foundation
import Testing
@testable import CobaltKit

@Suite struct UnkernelPTYBufferTests {
    @Test func wrapsAt64KiBAndPreservesLatestBytes() {
        let buffer = UnkernelPTYBuffer()
        #expect(buffer.capacity == 64 * 1024)

        // Write 90 KiB in 1 KiB chunks with distinct repeating byte markers.
        var totalSent = Data()
        for chunkIdx in 0..<90 {
            let chunk = Data(repeating: UInt8(chunkIdx & 0xFF), count: 1024)
            buffer.append(chunk)
            totalSent.append(chunk)
        }

        #expect(buffer.currentSeq == UInt64(90 * 1024))
        #expect(buffer.oldestSeq == UInt64(26 * 1024))
        #expect(buffer.bufferedBytes == 64 * 1024)

        let snap = buffer.snapshot()
        #expect(snap.startSeq == UInt64(26 * 1024))
        #expect(snap.nextSeq == UInt64(90 * 1024))
        #expect(snap.droppedBytes == 0)
        #expect(snap.data == totalSent.suffix(64 * 1024))
    }

    @Test func singleAppendLargerThanCapacityKeepsTrailingSlice() {
        let buffer = UnkernelPTYBuffer(capacity: 16)
        let payload = Data("0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ".utf8)
        let seq = buffer.append(payload)

        #expect(seq == UInt64(payload.count))
        #expect(buffer.bufferedBytes == 16)
        #expect(buffer.oldestSeq == UInt64(payload.count - 16))
        #expect(String(decoding: buffer.snapshot().data, as: UTF8.self) == "KLMNOPQRSTUVWXYZ")
    }

    @Test func cursorReadsReportExactSequenceAndDroppedBytes() {
        let buffer = UnkernelPTYBuffer(capacity: 16)
        buffer.append("hello ")
        let first = buffer.read(sinceSeq: 0)
        #expect(String(decoding: first.data, as: UTF8.self) == "hello ")
        #expect(first.nextSeq == 6)
        #expect(first.droppedBytes == 0)

        // Reading at currentSeq yields empty data.
        let empty = buffer.read(sinceSeq: first.nextSeq)
        #expect(empty.data.isEmpty)
        #expect(empty.nextSeq == 6)
        #expect(empty.droppedBytes == 0)

        // Append more without overflowing relative to cursor.
        buffer.append("world!")
        let second = buffer.read(sinceSeq: first.nextSeq, maxBytes: 3)
        #expect(String(decoding: second.data, as: UTF8.self) == "wor")
        #expect(second.nextSeq == 9)
        #expect(second.droppedBytes == 0)

        // Now overflow well past cursor 9 (append 20 bytes -> total 32, oldestSeq 16).
        buffer.append("0123456789abcdefghij")
        let caughtUp = buffer.read(sinceSeq: second.nextSeq)
        #expect(caughtUp.droppedBytes == 7) // 16 - 9 = 7 dropped bytes
        #expect(caughtUp.startSeq == 16)
        #expect(caughtUp.nextSeq == 32)
        #expect(String(decoding: caughtUp.data, as: UTF8.self) == "456789abcdefghij")
    }

    @Test func stripANSIRemovesColorCSIOSCAndNormalizesCRLF() {
        let raw = "\u{1B}]0;alpine:/mnt/io\u{07}\u{1B}[1;32muser@cobalt\u{1B}[0m:\u{1B}[34m/mnt/io\u{1B}[0m$ ls\r\nfile.txt\r\n\u{1B}[2Kprogress\rdone\u{1B}]133;A\u{1B}\\"
        let stripped = UnkernelPTYBuffer.stripANSI(raw)
        #expect(stripped == "user@cobalt:/mnt/io$ ls\nfile.txt\nprogressdone")
    }
}
