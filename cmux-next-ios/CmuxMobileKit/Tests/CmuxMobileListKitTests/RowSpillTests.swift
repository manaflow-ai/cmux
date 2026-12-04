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

    /// Deletes a test spill's own cache folder once its queued work has run.
    static func remove(_ spill: RowSpill<Row>) {
        spill.flush()
        try? FileManager.default.removeItem(at: spill.cache.directory)
    }

    @Test func pagesComeBackNewestFirstInOrder() async {
        let spill = spill()
        defer { Self.remove(spill) }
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
        defer { Self.remove(spill) }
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
        defer { Self.remove(spill) }
        spill.push((0..<100).reversed().map(Row.init))
        #expect(spill.storedCount() == 30)
        #expect(await spill.pop().first?.id == 99)
    }

    @Test func resetEmptiesIt() async {
        let spill = spill()
        defer { Self.remove(spill) }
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
        // The three evicted pages below are skipped, and counted.
        let rest = await spill.popPage()
        #expect(rest.rows.isEmpty)
        #expect(rest.lostRows == 30)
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

/// Two spills of one list (a sign-in replacing the spill of the same account) keep apart: the old
/// one's reset, run on its own queue, never deletes the new one's pages.
@Suite struct RowSpillKeysTests {
    struct Row: Codable, Equatable, Sendable { var id: Int }

    @Test func twoSpillsOfOneListKeepTheirOwnPages() async {
        let folder = FileManager.default.temporaryDirectory.appending(path: "rowspill-two-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let cache = ListDiskCache(directory: folder)
        let old = RowSpill<Row>.forThisRun("feed", scope: "acct", quota: .feed, cache: cache, pageSize: 5)
        let new = RowSpill<Row>.forThisRun("feed", scope: "acct", quota: .feed, cache: cache, pageSize: 5)
        #expect(old.keyPrefix != new.keyPrefix)
        old.push((0..<5).reversed().map(Row.init))
        new.push((100..<105).reversed().map(Row.init))
        new.flush()
        old.reset()
        old.flush()
        #expect(await new.pop().map(\.id) == [104, 103, 102, 101, 100])
        #expect(await old.pop().isEmpty)
    }

    /// A page lost under the cache (a memory warning's trim) is reported by the pop that skips it,
    /// so the owner's count of rows on disk stays right.
    @Test func aTrimmedPageIsReportedLost() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "rowspill-trim-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let page = try JSONEncoder().encode((0..<10).map(Row.init)).count
        let cache = ListDiskCache(directory: folder, caps: [.agentTranscripts: page * 4 + page / 2])
        let spill = RowSpill<Row>(cache: cache, quota: .agentTranscripts, keyPrefix: "chat", pageSize: 10)
        spill.push((0..<40).reversed().map(Row.init))
        spill.flush()
        // Half the cap is kept: the two pages used longest ago (the oldest rows) go.
        cache.trim(.memoryWarning)
        #expect(await spill.pop().first?.id == 39)
        #expect(await spill.pop().first?.id == 29)
        let rest = await spill.popPage()
        #expect(rest.rows.isEmpty)
        #expect(rest.lostRows == 20)
    }
}
