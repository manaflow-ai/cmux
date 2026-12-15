import Foundation
import Testing
@testable import CmuxMobileLive

/// `list-workspaces-page-bytes-v1`: the pages of a list after its first ask for `page_bytes` sized
/// to the link (``ListPageSizer``). The first page stays the Mac's 64 KiB, the pages grow where the
/// replies come fast and go back to what they were where they come slowly, a Mac without the
/// capability is asked exactly as before, and the joined list is the Mac's list whatever the sizes.
@Suite struct ListPageSizerTests {
    static let kib = 1024

    // MARK: The sizer

    @Test func nothingIsAskedBeforeAReplyWasTimed() {
        let sizer = ListPageSizer()
        #expect(sizer.pageBytes(window: 1) == nil)
        #expect(sizer.pageBytes(window: 6) == nil)
    }

    @Test func pagesGrowWithTheRepliesAndStopAtTheCap() {
        let sizer = ListPageSizer()
        let start = ContinuousClock.now
        // A 64 KiB first page in 100 ms: 640 KiB/s. Two seconds of it is 1.25 MiB, but one page so
        // far says little: at most four times the largest reply.
        sizer.note(textBytes: 64 * Self.kib, asked: start, arrived: start + .milliseconds(100))
        #expect(sizer.pageBytes(window: 1) == 256 * Self.kib)
        // Shared among six pages on their way: 1.25 MiB / 6.
        #expect(sizer.pageBytes(window: 6) == 640 * Self.kib * 2 / 6)
        // A 256 KiB page came as fast: the next may be the cap, never more.
        sizer.note(textBytes: 256 * Self.kib, asked: start + .milliseconds(100), arrived: start + .milliseconds(500))
        #expect(sizer.pageBytes(window: 1) == ListPageSizer.cap)
        sizer.note(textBytes: 1024 * Self.kib, asked: start + .milliseconds(500), arrived: start + .milliseconds(600))
        #expect(sizer.pageBytes(window: 1) == ListPageSizer.cap)
        #expect(ListPageSizer.pageBytes(textBytesPerSecond: 1e12, window: 1, largestReply: 8 * 1024 * Self.kib) == ListPageSizer.cap)
    }

    @Test func aSlowReplyShrinksTheNextPages() throws {
        let sizer = ListPageSizer()
        let start = ContinuousClock.now
        sizer.note(textBytes: 64 * Self.kib, asked: start, arrived: start + .milliseconds(50))
        sizer.note(textBytes: 256 * Self.kib, asked: start + .milliseconds(50), arrived: start + .milliseconds(250))
        let fast: Int = try #require(sizer.pageBytes(window: 1))
        #expect(fast == ListPageSizer.cap)
        // The link slowed: 256 KiB took four seconds. The rate is over the last two replies
        // (512 KiB in 4.2 s), and the next page is two seconds of it.
        sizer.note(textBytes: 256 * Self.kib, asked: start + .milliseconds(250), arrived: start + .milliseconds(4250))
        let slowed: Int = try #require(sizer.pageBytes(window: 1))
        #expect(slowed < fast / 4)
        #expect(slowed == Int(Double(512 * Self.kib) / 4.2 * 2))
        // And slower still: the page is the Mac's own again (nothing asked).
        sizer.note(textBytes: 64 * Self.kib, asked: start + .milliseconds(4250), arrived: start + .milliseconds(14250))
        #expect(sizer.pageBytes(window: 1) == nil)
    }

    @Test func aLinkThatCarriesNoMoreThanAPageIsAskedAsBefore() {
        // 20 KB/s of text: two seconds is 40 KB, under the Mac's 64 KiB page.
        #expect(ListPageSizer.pageBytes(textBytesPerSecond: 20_000, window: 1, largestReply: 64 * Self.kib) == nil)
        // 100 KB/s over six pages at once: 33 KB each.
        #expect(ListPageSizer.pageBytes(textBytesPerSecond: 100_000, window: 6, largestReply: 64 * Self.kib) == nil)
        #expect(ListPageSizer.pageBytes(textBytesPerSecond: 0, window: 1, largestReply: 0) == nil)
    }

    /// Pages asked together come one after another: each is timed from the end of the one before it,
    /// not from when it was asked (which would count the pages ahead of it as its own time).
    @Test func pagesAskedTogetherAreTimedFromTheReplyBeforeThem() {
        let sizer = ListPageSizer()
        let start = ContinuousClock.now
        // Three pages asked at once over a 500 ms round trip; each takes 100 ms of the link.
        for index in 0..<3 {
            sizer.note(textBytes: 100_000, asked: start, arrived: start + .milliseconds(500 + 100 * index))
        }
        // The last two: 200,000 bytes in 200 ms, a megabyte a second (not 100,000 in 700 ms).
        #expect(ListPageSizer.pageBytes(textBytesPerSecond: 1_000_000, window: 1, largestReply: 100_000) == 400_000)
        #expect(sizer.pageBytes(window: 1) == 400_000)
        // A reply noted late (it came before one already noted) is not a reading.
        sizer.note(textBytes: 900_000, asked: start, arrived: start + .milliseconds(650))
        #expect(sizer.pageBytes(window: 1) == 400_000)
    }

    @Test func aLargerPageAsksForAsManyMoreRows() {
        #expect(ListPageSizer.rows(30, pageBytes: nil) == 30)
        #expect(ListPageSizer.rows(30, pageBytes: 64 * Self.kib) == 30)
        #expect(ListPageSizer.rows(30, pageBytes: 256 * Self.kib) == 120)
        #expect(ListPageSizer.rows(30, pageBytes: ListPageSizer.cap) == 480)
        #expect(ListPageSizer.rows(1, pageBytes: 100_000) == 1)
    }

    // MARK: The read

    /// A Mac that cuts pages as cmux-tui does: at `limit` rows and at the page's budget of row
    /// bytes (64 KiB, or `page_bytes` within 64 KiB and 1 MiB), at least one row. Its link carries
    /// `bytesPerSecond` after `roundTrip`, on a clock of its own, and it tells `sizer` of each reply.
    final class SizedDaemon: @unchecked Sendable {
        private let lock = NSLock()
        let count: Int
        /// The bytes of row `id` on the Mac.
        let rowBytes: @Sendable (Int) -> Int
        let sizer: ListPageSizer?
        var bytesPerSecond: Double = 4_000_000
        private var requests: [[String: Any]] = []
        private let epoch = ContinuousClock.now
        /// When the link is free, in seconds on its own clock.
        private var free: Double = 0

        init(count: Int, sizer: ListPageSizer?, rowBytes: @escaping @Sendable (Int) -> Int = { _ in 1_000 }) {
            self.count = count
            self.sizer = sizer
            self.rowBytes = rowBytes
        }

        var asked: [[String: Any]] { lock.withLock { requests } }

        static func row(_ id: Int, bytes: Int) -> [String: Any] {
            ["id": id, "key": "k\(id)", "name": "ws \(id)", "screens": [] as [Any], "pad": String(repeating: "x", count: bytes)]
        }

        func answer(_ json: Data) -> Data {
            let params = (try? JSONSerialization.jsonObject(with: json)) as? [String: Any] ?? [:]
            return lock.withLock {
                requests.append(params)
                var data: [String: Any] = ["registry_id": "reg", "generation": "gen", "workspace_revision": 7, "groups": [] as [Any]]
                if params["since"] != nil {
                    data.removeValue(forKey: "groups")
                    for key in ["changed", "removed", "workspaces"] { data[key] = [] as [Any] }
                    data["delta"] = true
                    data["epoch"] = "e"
                    data["seq"] = 5
                    return try! JSONSerialization.data(withJSONObject: ["ok": true, "data": data])
                }
                let after: Int = params["after"] as? Int ?? 0
                let limit: Int = params["limit"] as? Int ?? count
                let budget: Int = (params["page_bytes"] as? Int).map { min(max($0, 64 * 1024), 1024 * 1024) } ?? 64 * 1024
                var rows: [[String: Any]] = []
                var bytes = 0
                var at: Int = after
                while at < count, rows.count < limit {
                    let size: Int = rowBytes(at)
                    if !rows.isEmpty, bytes + size > budget { break }
                    rows.append(Self.row(at, bytes: size))
                    bytes += size
                    at += 1
                }
                data["workspaces"] = rows
                data["total"] = count
                if at < count { data["next"] = at }
                if params["snapshot"] != nil {
                    data["snapshot"] = "s1"
                    data["page_tree_revision"] = "rev7"
                    if params["snapshot"] as? Bool == true {
                        data["epoch"] = "e"
                        data["seq"] = 5
                    }
                }
                let reply: Data = try! JSONSerialization.data(withJSONObject: ["ok": true, "data": data])
                // The link's own clock: the replies come one after another at its rate.
                let asked: Double = free
                free += Double(reply.count) / bytesPerSecond
                sizer?.note(textBytes: reply.count, asked: epoch + .seconds(asked), arrived: epoch + .seconds(free))
                return reply
            }
        }
    }

    static func ids(_ reply: Data) -> [Int] {
        WholeListSnapshotTests.ids(reply)
    }

    static func read(_ daemon: SizedDaemon, window: Int, snapshots: Bool = true) async throws -> Data {
        try await WorkspaceSync.wholeList(params: WholeListSnapshotTests.json(["known": [String: Any]()]), pages: true,
                                          snapshots: snapshots, window: window, sizer: daemon.sizer) { daemon.answer($0) }
    }

    /// The requests for a page (not the catch-up).
    static func pages(_ daemon: SizedDaemon) -> [[String: Any]] {
        daemon.asked.filter { $0["since"] == nil }
    }

    /// One page at a time and six at once: the first page asks for no size (the Mac's 64 KiB, the
    /// first rows as soon as before), the pages after it ask for more, there are far fewer of
    /// them, and the joined list is every workspace once, in the Mac's order.
    @Test(arguments: [1, 6]) func theFirstPageStaysSmallAndTheRestGrowOnAFastLink(window: Int) async throws {
        let count = 3_000
        let plain = SizedDaemon(count: count, sizer: nil)
        let before: Data = try await Self.read(plain, window: window)
        #expect(Self.ids(before) == Array(0..<count))

        let sized = SizedDaemon(count: count, sizer: ListPageSizer())
        let after: Data = try await Self.read(sized, window: window)
        #expect(Self.ids(after) == Array(0..<count))
        // The joined trees are the same tree, row for row.
        let beforeRows = try #require(WholeListSnapshotTests.data(before)["workspaces"] as? [NSDictionary])
        let afterRows = try #require(WholeListSnapshotTests.data(after)["workspaces"] as? [NSDictionary])
        #expect(beforeRows == afterRows)
        #expect(WholeListSnapshotTests.data(after)["tree_revision"] as? String == "rev7")

        let asked: [[String: Any]] = Self.pages(sized)
        let first = try #require(asked.first)
        #expect(first["page_bytes"] == nil)
        #expect(first["after"] == nil && first["snapshot"] as? Bool == true)
        let later = asked.dropFirst()
        #expect(later.allSatisfy { $0["after"] != nil && $0["snapshot"] as? String == "s1" })
        let sizes: [Int] = later.compactMap { $0["page_bytes"] as? Int }
        #expect(!sizes.isEmpty)
        #expect(sizes.allSatisfy { $0 > ListPageSizer.floor && $0 <= ListPageSizer.cap })
        // Past four times the Mac's own page once a larger reply has come; one page at a time, the cap.
        #expect((sizes.max() ?? 0) > 4 * ListPageSizer.floor)
        if window == 1 { #expect(sizes.max() == ListPageSizer.cap) }
        // 3 MB of rows: 47 pages of 64 KiB one at a time (63 requests of three quarters of one
        // when six go at once), and a handful when sized.
        #expect(Self.pages(plain).count > 40)
        #expect(asked.count * 3 < Self.pages(plain).count)
        // The catch-up asks for no size.
        #expect(sized.asked.filter { $0["since"] != nil }.allSatisfy { $0["page_bytes"] == nil })
    }

    /// A Mac without the capability (no sizer): the requests are the ones sent before there was
    /// one, field for field.
    @Test(arguments: [1, 6]) func anOlderMacIsAskedExactlyAsBefore(window: Int) async throws {
        let count = 500
        let daemon = SizedDaemon(count: count, sizer: nil)
        let reply: Data = try await Self.read(daemon, window: window)
        #expect(Self.ids(reply) == Array(0..<count))
        let asked: [[String: Any]] = Self.pages(daemon)
        #expect(daemon.asked.allSatisfy { $0["page_bytes"] == nil })
        let first = try #require(asked.first)
        #expect(first["limit"] as? Int == WorkspaceSync.wholeListPageLimit)
        if window == 1 {
            // Each page from the one before it, the whole limit asked.
            #expect(asked.dropFirst().allSatisfy { $0["limit"] as? Int == WorkspaceSync.wholeListPageLimit })
            #expect(asked.count == 8)
        } else {
            // 65 rows fit the first page; the rest in requests of three quarters of that, by position.
            let perRequest = 65 * 3 / 4
            let expected: [[Int]] = stride(from: 65, to: count, by: perRequest).map { [$0, min(perRequest, count - $0)] }
            let sent: [[Int]] = asked.dropFirst().map { [$0["after"] as? Int ?? -1, $0["limit"] as? Int ?? -1] }
            #expect(sent.sorted { $0[0] < $1[0] } == expected)
        }
        // The live list's pages (a Mac that makes no snapshots) are never sized either.
        let live = SizedDaemon(count: count, sizer: nil)
        let liveReply: Data = try await Self.read(live, window: window, snapshots: false)
        #expect(Self.ids(liveReply) == Array(0..<count))
        #expect(live.asked.allSatisfy { $0["page_bytes"] == nil && $0["snapshot"] == nil })
    }

    /// A slow link (a relay at 20 KB/s): no page asks for more than the Mac's own, and the requests
    /// are the ones a Mac without the capability gets.
    @Test(arguments: [1, 6]) func aSlowLinkKeepsThePagesAsTheyWere(window: Int) async throws {
        let count = 500
        let slow = SizedDaemon(count: count, sizer: ListPageSizer())
        slow.bytesPerSecond = 20_000
        let reply: Data = try await Self.read(slow, window: window)
        #expect(Self.ids(reply) == Array(0..<count))
        #expect(slow.asked.allSatisfy { $0["page_bytes"] == nil })
        let plain = SizedDaemon(count: count, sizer: nil)
        _ = try await Self.read(plain, window: window)
        let sent: ([[String: Any]]) -> [[Int]] = { asked in
            asked.map { [$0["after"] as? Int ?? 0, $0["limit"] as? Int ?? -1] }.sorted { $0[0] < $1[0] }
        }
        #expect(sent(Self.pages(slow)) == sent(Self.pages(plain)))
    }

    /// Rows of very different sizes: a sized request the Mac's byte bound cut short is followed by
    /// one for the rows it left out, and the list still joins whole, in order, each row once.
    @Test(arguments: [1, 6]) func aSizedPageCutShortIsReadOn(window: Int) async throws {
        let count = 1_200
        // Light rows first (the first page holds many), then rows forty times heavier.
        let rowBytes: @Sendable (Int) -> Int = { $0 < 300 ? 500 : 20_000 }
        let daemon = SizedDaemon(count: count, sizer: ListPageSizer(), rowBytes: rowBytes)
        let reply: Data = try await Self.read(daemon, window: window)
        #expect(Self.ids(reply) == Array(0..<count))
        let plain = SizedDaemon(count: count, sizer: nil, rowBytes: rowBytes)
        let before: Data = try await Self.read(plain, window: window)
        #expect(Self.ids(before) == Array(0..<count))
        #expect(Self.pages(daemon).contains { $0["page_bytes"] != nil })
        #expect(Self.pages(daemon).count < Self.pages(plain).count)
    }
}
