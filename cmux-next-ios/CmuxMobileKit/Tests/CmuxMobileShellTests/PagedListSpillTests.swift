import CmuxMobileListKit
import Foundation
import Testing
@testable import CmuxMobileDesign

/// A windowed list's spill in the shared list cache's window-spill quota: dead rows never hold the
/// quota, and a spill that outlives a sign-out loses no row and writes nothing of the account before.
@MainActor
@Suite struct PagedListSpillTests {
    struct Row: Codable, Sendable, Identifiable, Equatable {
        var id: Int
        var text: String
    }

    static func rows(_ ids: Range<Int>) -> [Row] { ids.map { Row(id: $0, text: String(repeating: "r", count: 200)) } }

    static func stats(_ spill: PagedListSpill<Row>) async -> (onDisk: Int, inOverflow: Int, fileBytes: Int) {
        await withCheckedContinuation { continuation in
            spill.stats { continuation.resume(returning: ($0, $1, $2)) }
        }
    }

    static func read(_ spill: PagedListSpill<Row>, _ ids: [Int]) async -> [Int: Row] {
        await withCheckedContinuation { continuation in
            spill.read(ids) { continuation.resume(returning: $0) }
        }
    }

    /// A chunk left at most half live is written again with only its live rows: the quota holds
    /// what the list still needs, and every live row reads back.
    @Test func aMostlyDeadChunkIsCompacted() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "pagedspill-compact-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let cache = ListDiskCache(directory: folder)
        let spill = PagedListSpill<Row>(cache: cache)
        spill.write(Self.rows(0..<64))
        let full = await Self.stats(spill)
        #expect(full.onDisk == 64)
        spill.remove(Array(0..<40))
        let compacted = await Self.stats(spill)
        #expect(compacted.onDisk == 24)
        #expect(compacted.fileBytes < full.fileBytes / 2)
        #expect(cache.usage()[.windowSpill].bytes == compacted.fileBytes)
        let back = await Self.read(spill, Array(0..<64))
        #expect(back.keys.sorted() == Array(40..<64))
    }

    /// After a sign-out the spill writes nothing more to disk, but keeps the rows it is handed (as
    /// a list with no spill would) instead of losing them; once emptied it uses the new store.
    @Test func aSpillThatOutlivesSignOutLosesNoRow() async {
        let folder = FileManager.default.temporaryDirectory.appending(path: "pagedspill-signout-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let cache = ListDiskCache(directory: folder)
        let spill = PagedListSpill<Row>(cache: cache)
        cache.removeAll()
        spill.write(Self.rows(0..<10))
        let kept = await Self.stats(spill)
        #expect(kept.onDisk == 0)
        #expect(kept.inOverflow == 10)
        #expect(cache.usage().totalBytes == 0)
        #expect(await Self.read(spill, Array(0..<10)).count == 10)

        spill.removeAll()
        spill.write(Self.rows(10..<20))
        let after = await Self.stats(spill)
        #expect(after.onDisk == 10)
        #expect(after.inOverflow == 0)
        #expect(await Self.read(spill, Array(10..<20)).count == 10)
    }
}
