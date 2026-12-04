import CmuxMobileListKit
import Foundation
import Testing

/// Rows a list drops from memory wait in the list cache and come back newest page first, in order.
@Suite struct RowSpillTests {
    struct Row: Codable, Equatable, Sendable { var id: Int }

    func spill(pageSize: Int = 10, maxRows: Int = 1000) -> RowSpill<Row> {
        RowSpill(directory: FileManager.default.temporaryDirectory.appending(path: "rowspill-\(UUID().uuidString)"),
                 pageSize: pageSize, maxRows: maxRows)
    }

    @Test func pagesComeBackNewestFirstInOrder() async {
        let spill = spill()
        defer { spill.reset() }
        // A list evicts its oldest rows first: 0..<25 (newest first), then 25..<40 above them.
        spill.push((0..<25).reversed().map(Row.init))
        spill.push((25..<40).reversed().map(Row.init))
        #expect(spill.storedCount() == 40)
        var back: [Int] = []
        while true {
            let page = await spill.pop()
            if page.isEmpty { break }
            #expect(page.count <= 10)
            back += page.map(\.id)
        }
        #expect(back == Array((0..<40).reversed()))
        #expect(spill.storedCount() == 0)
    }

    /// One row at a time writes whole pages (no page rewrite per row); the newest rows short of
    /// a page wait in memory and come back first.
    @Test func singleRowEvictionsFillPages() async {
        let spill = spill(pageSize: 5)
        defer { spill.reset() }
        for id in 0..<12 { spill.push([Row(id: id)]) }
        #expect(spill.storedCount() == 12)
        #expect(spill.storedPages() == 2)
        #expect(spill.rowsInMemory().map(\.id) == [11, 10])
        #expect(await spill.pop().map(\.id) == [11, 10])
        #expect(await spill.pop().map(\.id) == [9, 8, 7, 6, 5])
    }

    /// Past its cap the spill drops its oldest pages, as the list did before it had one.
    @Test func capDropsTheOldestPages() async {
        let spill = spill(pageSize: 10, maxRows: 30)
        defer { spill.reset() }
        spill.push((0..<100).reversed().map(Row.init))
        #expect(spill.storedCount() == 30)
        #expect(await spill.pop().first?.id == 99)
    }

    @Test func resetEmptiesIt() async {
        let spill = spill()
        spill.push([Row(id: 1)])
        spill.reset()
        #expect(await spill.pop().isEmpty)
    }

    /// The pages are entries of the quota the spill names, so its cap bounds them: past it the
    /// oldest pages go first, and a pop skips them.
    @Test func theQuotaBoundsTheSpillOldestPagesFirst() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "rowspill-quota-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let page = try JSONEncoder().encode((0..<10).map(Row.init)).count
        let cache = ListDiskCache(directory: folder, caps: [.feed: page * 3 + page / 2])
        let spill = RowSpill<Row>(cache: cache, quota: .feed, keyPrefix: "feed/test", pageSize: 10, maxRows: 10_000)
        spill.push((0..<60).reversed().map(Row.init))
        spill.flush()
        #expect(cache.usage()[.feed].bytes <= cache.capBytes(.feed))
        #expect(spill.storedPages() == 3)
        // The newest three pages are left: 59...30.
        #expect(await spill.pop().first?.id == 59)
        #expect(await spill.pop().first?.id == 49)
        #expect(await spill.pop().first?.id == 39)
        #expect(await spill.pop().isEmpty)
    }

    /// A spill that began before a sign-out writes nothing after it.
    @Test func aSpillStartedBeforeSignOutWritesNothingAfter() async {
        let folder = FileManager.default.temporaryDirectory.appending(path: "rowspill-epoch-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let cache = ListDiskCache(directory: folder)
        let spill = RowSpill<Row>(cache: cache, quota: .agentTranscripts, keyPrefix: "chat", pageSize: 5)
        spill.push((0..<5).reversed().map(Row.init))
        spill.flush()
        #expect(cache.usage()[.agentTranscripts].entries == 1)
        cache.removeAll()
        spill.push((5..<10).reversed().map(Row.init))
        spill.flush()
        #expect(cache.usage().totalBytes == 0)
    }
}
