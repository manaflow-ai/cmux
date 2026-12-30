@testable import CmuxNextHome
import Foundation
import Testing

struct HomeClipboardLogByteAccountingTests {
    @Test func incrementalTotalBytesTracksInsertDedupEvictAndClear() {
        var log = HomeClipboardLog(capacity: 3, maxTotalBytes: 10)
        #expect(log.totalBytes == 0)

        let recorded1 = log.record(.text("abcd"), changeCount: 1)
        #expect(recorded1)
        #expect(log.totalBytes == 4)

        let recorded2 = log.record(.text("efgh"), changeCount: 2)
        #expect(recorded2)
        #expect(log.totalBytes == 8)

        // Re-copying the top item updates changeCount in-place without changing totalBytes.
        let recorded3 = log.record(.text("efgh"), changeCount: 3)
        #expect(recorded3)
        #expect(log.entries.map(\.id) == [3, 1])
        #expect(log.totalBytes == 8)

        // Re-copying an older item promotes it to front without changing totalBytes.
        let recorded4 = log.record(.text("abcd"), changeCount: 4)
        #expect(recorded4)
        #expect(log.entries.map(\.id) == [4, 3])
        #expect(log.totalBytes == 8)

        // Adding 4 more bytes exceeds maxTotalBytes (10), evicting the oldest entry.
        let recorded5 = log.record(.text("ijkl"), changeCount: 5)
        #expect(recorded5)
        #expect(log.entries.map(\.id) == [5, 4])
        #expect(log.totalBytes == 8)

        // Oversized single entry stays alone and accounts for its exact byte count.
        let huge = Data(repeating: 0xAB, count: 16)
        let recorded6 = log.record(.image(huge, typeIdentifier: "public.png"), changeCount: 6)
        #expect(recorded6)
        #expect(log.entries.count == 1)
        #expect(log.totalBytes == 16)

        log.clear()
        #expect(log.entries.isEmpty)
        #expect(log.totalBytes == 0)
    }

    @Test func capacityEvictionKeepsTotalBytesExactAcrossMixedEntries() {
        var log = HomeClipboardLog(capacity: 2, maxTotalBytes: 100)
        _ = log.record(.text("hello"), changeCount: 1)
        _ = log.record(.text("world!"), changeCount: 2)
        #expect(log.totalBytes == 11)

        // Third distinct entry evicts "hello" by capacity, leaving "world!" (6) + "ok" (2) = 8.
        _ = log.record(.text("ok"), changeCount: 3)
        #expect(log.entries.map(\.id) == [3, 2])
        #expect(log.totalBytes == 8)
        let recomputed = log.entries.reduce(0) { $0 + $1.content.byteCount }
        #expect(log.totalBytes == recomputed)
    }

    @Test func canonicalEquivalentPromotionAdjustsTotalBytesAndTrims() {
        let nfc = "\u{00E9}" // 2 UTF-8 bytes
        let nfd = "e\u{0301}" // 3 UTF-8 bytes
        #expect(nfc == nfd)
        #expect(nfc.utf8.count == 2)
        #expect(nfd.utf8.count == 3)

        // Top-entry promotion: NFC (2) -> NFD (3) -> NFC (2).
        var log = HomeClipboardLog(capacity: 3, maxTotalBytes: 6)
        let recorded1 = log.record(.text(nfc), changeCount: 1)
        #expect(recorded1)
        #expect(log.totalBytes == 2)

        let recorded2 = log.record(.text(nfd), changeCount: 2)
        #expect(recorded2)
        #expect(log.entries.map(\.id) == [2])
        #expect(log.totalBytes == 3)
        #expect(log.totalBytes == log.entries.reduce(0) { $0 + $1.content.byteCount })

        let recorded3 = log.record(.text(nfc), changeCount: 3)
        #expect(recorded3)
        #expect(log.entries.map(\.id) == [3])
        #expect(log.totalBytes == 2)
        #expect(log.totalBytes == log.entries.reduce(0) { $0 + $1.content.byteCount })

        // Non-top promotion: 2 (nfc) + 4 ("abcd") = 6 (at cap); promoting nfc -> nfd (+1) exceeds cap 6 and trims "abcd".
        let recorded4 = log.record(.text("abcd"), changeCount: 4)
        #expect(recorded4)
        #expect(log.totalBytes == 6)

        let recorded5 = log.record(.text(nfd), changeCount: 5)
        #expect(recorded5)
        #expect(log.entries.map(\.id) == [5])
        #expect(log.totalBytes == 3)
        #expect(log.totalBytes == log.entries.reduce(0) { $0 + $1.content.byteCount })

        // Subsequent eviction stays exact and never goes negative.
        let recorded6 = log.record(.text("1234"), changeCount: 6)
        #expect(recorded6)
        #expect(log.entries.map(\.id) == [6])
        #expect(log.totalBytes == 4)
        #expect(log.totalBytes == log.entries.reduce(0) { $0 + $1.content.byteCount })
    }
}
