import Foundation
import Testing
@testable import CmuxMobileLive

/// `list-workspaces-page-bytes-v1`: the pages of a snapshot read are sized to the link's rate, and
/// the list read is the same list whatever the sizes.
@Suite struct ListPageSizerTests {
    typealias Daemon = WholeListSnapshotTests.SnapshotDaemon

    /// A time the test moves.
    final class Time: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Duration = .zero
        var now: Duration { lock.withLock { value } }
        func advance(_ by: Duration) { lock.withLock { value += by } }
    }

    /// A Mac whose page holds `perPage` rows at 64 KiB and that many more at a larger `page_bytes`
    /// (kept within 64 KiB and 1 MiB), as the daemon cuts it.
    final class SizedDaemon: @unchecked Sendable {
        let daemon: Daemon
        let perPage: Int
        private let lock = NSLock()
        private var asked: [[String: Any]] = []
        var onPage: (@Sendable () -> Void)?
        /// A sized request that starts before this row comes 3 rows short (the Mac's byte bound
        /// ended the page early: its rows were larger than the first page's).
        var cutsShortBefore = 0
        init(count: Int, perPage: Int) {
            daemon = Daemon(count: count, perPage: 100_000)
            self.perPage = perPage
        }
        var requests: [[String: Any]] { lock.withLock { asked } }
        func answer(_ json: Data) -> Data {
            lock.withLock {
                var params = (try? JSONSerialization.jsonObject(with: json)) as? [String: Any] ?? [:]
                asked.append(params)
                guard params["since"] == nil, let limit = params["limit"] as? Int else { return daemon.answer(json) }
                let bytes = min(max(params["page_bytes"] as? Int ?? ListPageSizer.floorBytes, ListPageSizer.floorBytes),
                                ListPageSizer.ceilingBytes)
                params["limit"] = min(limit, perPage * bytes / ListPageSizer.floorBytes)
                if params["page_bytes"] != nil, (params["after"] as? Int ?? 0) < cutsShortBefore, limit > 6 {
                    params["limit"] = min(params["limit"] as? Int ?? limit, limit - 3)
                }
                params.removeValue(forKey: "page_bytes")
                onPage?()
                return daemon.answer(try! JSONSerialization.data(withJSONObject: params))
            }
        }
    }

    @Test func aLinkThatCarriesNoMoreThanAPageAsksAsBefore() async {
        let time = Time()
        let sizer = ListPageSizer(elapsed: { time.now })
        #expect(await sizer.pageBytes() == nil, "nothing measured yet")
        await sizer.begin()
        time.advance(.seconds(1))
        // 70 KB/s of text: 35 KB in half a second, under a 64 KiB page.
        await sizer.note(textBytes: 70_000)
        #expect(await sizer.pageBytes() == nil)
        #expect(ListPageSizer.rows(75, pageBytes: nil) == 75)
    }

    @Test func aFasterLinkAsksForHalfASecondOfItsRateUpToAMebibyte() async {
        let time = Time()
        let sizer = ListPageSizer(elapsed: { time.now })
        await sizer.begin()
        time.advance(.seconds(1))
        await sizer.note(textBytes: 600_000)
        #expect(await sizer.pageBytes() == 300_000)
        #expect(ListPageSizer.rows(75, pageBytes: 300_000) == 343)
        await sizer.note(textBytes: 40_000_000)
        #expect(await sizer.pageBytes() == ListPageSizer.ceilingBytes)
    }

    /// The same rows in the same order with sized pages as with 64 KiB ones, in fewer requests, and
    /// the first page asked without a size.
    @Test func sizedPagesReadTheSameListInFewerRequests() async throws {
        let plain = SizedDaemon(count: 2_000, perPage: 40)
        let expected = try await WorkspaceSync.wholeList(
            params: WholeListSnapshotTests.json([:]), pages: true, snapshots: true, macID: "mac", window: 6
        ) { plain.answer($0) }
        #expect(WholeListSnapshotTests.ids(expected) == Array(0..<2_000))
        #expect(plain.requests.allSatisfy { $0["page_bytes"] == nil }, "no sizer: asked as before")

        let sized = SizedDaemon(count: 2_000, perPage: 40)
        let time = Time()
        // Each page answered takes 10 ms: 64 KiB of rows in that is a fast link.
        sized.onPage = { time.advance(.milliseconds(10)) }
        let sizer = ListPageSizer(elapsed: { time.now })
        let reply = try await WorkspaceSync.wholeList(
            params: WholeListSnapshotTests.json([:]), pages: true, snapshots: true, macID: "mac", window: 6, sizer: sizer
        ) { sized.answer($0) }
        #expect(WholeListSnapshotTests.ids(reply) == WholeListSnapshotTests.ids(expected))
        #expect(sized.requests.first?["page_bytes"] == nil, "the first page is the daemon's 64 KiB")
        #expect(sized.requests.contains { ($0["page_bytes"] as? Int ?? 0) > ListPageSizer.floorBytes })
        #expect(sized.requests.count < plain.requests.count, "\(sized.requests.count) of \(plain.requests.count)")
    }

    /// A Mac that gives less than the size asked (its own bound) is asked for the rows it left out.
    @Test func aPageCutShortIsFollowedByItsRest() async throws {
        let daemon = SizedDaemon(count: 3_000, perPage: 10)
        daemon.cutsShortBefore = 400
        let time = Time()
        daemon.onPage = { time.advance(.milliseconds(1)) }
        let reply = try await WorkspaceSync.wholeList(
            params: WholeListSnapshotTests.json([:]), pages: true, snapshots: true, macID: "mac", window: 4,
            sizer: ListPageSizer(elapsed: { time.now })
        ) { daemon.answer($0) }
        #expect(WholeListSnapshotTests.ids(reply) == Array(0..<3_000))
        #expect(daemon.requests.contains { ($0["page_bytes"] as? Int ?? 0) > ListPageSizer.floorBytes })
        #expect(daemon.requests.filter { $0["snapshot"] as? Bool == true }.count == 1, "one snapshot: the read never started over")
    }
}
