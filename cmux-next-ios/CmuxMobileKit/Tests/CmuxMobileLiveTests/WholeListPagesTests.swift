import Foundation
import Testing
@testable import CmuxMobileLive

/// The whole `list-workspaces` tree read as pages (2026-12-02): a Mac with 295 workspaces answered
/// one 1.3 MB line the phone's 15 s deadline cut over a relay, so the Workspaces list stayed on
/// the first window, which held only the 9 pinned rows.
@Suite struct WholeListPagesTests {
    /// A daemon of `count` workspaces that pages `perPage` rows at a time, as `list-workspaces-page-v1`.
    final class FakeDaemon: @unchecked Sendable {
        var count: Int
        let perPage: Int
        var revision = 7
        /// The tree revision each page says it was read at (`page_tree_revision`); nil: an older daemon.
        var pageRevision: String?
        var requests: [[String: Any]] = []
        /// Runs before each page past the first is answered.
        var beforePage: ((FakeDaemon, Int) -> Void)?

        init(count: Int, perPage: Int) {
            self.count = count
            self.perPage = perPage
        }

        func row(_ i: Int) -> [String: Any] {
            ["id": i, "key": "k\(i)", "name": "ws \(i)", "pinned": i < 3, "screens": [] as [Any]]
        }

        func answer(_ json: Data) -> Data {
            let params = (try? JSONSerialization.jsonObject(with: json)) as? [String: Any] ?? [:]
            requests.append(params)
            var data: [String: Any] = ["registry_id": "reg", "generation": "gen", "workspace_revision": revision,
                                       "groups": [] as [Any]]
            guard let limit = params["limit"] as? Int else {
                data["workspaces"] = (0..<count).map(row)
                data["tree_revision"] = "whole"
                return Self.line(data)
            }
            let after = params["after"] as? Int ?? 0
            if after > 0 { beforePage?(self, after) }
            let end = min(count, after + min(limit, perPage))
            data["workspaces"] = (after..<end).map(row)
            data["total"] = count
            if end < count { data["next"] = end }
            if let pageRevision { data["page_tree_revision"] = pageRevision }
            return Self.line(data)
        }

        static func line(_ data: [String: Any]) -> Data {
            try! JSONSerialization.data(withJSONObject: ["ok": true, "data": data])
        }
    }

    static func json(_ object: [String: Any]) -> Data {
        try! JSONSerialization.data(withJSONObject: object)
    }

    static func rows(_ reply: Data) -> [[String: Any]] {
        let object = try! JSONSerialization.jsonObject(with: reply) as! [String: Any]
        return (object["data"] as! [String: Any])["workspaces"] as! [[String: Any]]
    }

    static func data(_ reply: Data) -> [String: Any] {
        (try! JSONSerialization.jsonObject(with: reply) as! [String: Any])["data"] as! [String: Any]
    }

    /// Pages all read at one tree revision join into a tree that holds it, so the next list sends
    /// it as `known` and is answered `unchanged`; before, a long list was read whole every time.
    @Test func pagesReadAtOneRevisionJoinIntoATreeThatHoldsIt() async throws {
        let daemon = FakeDaemon(count: 40, perPage: 9)
        daemon.pageRevision = "boot.12"
        let reply = try await WorkspaceSync.wholeList(params: Self.json(["known": [String: Any]()]), pages: true) { daemon.answer($0) }
        let data = Self.data(reply)
        #expect(Self.rows(reply).count == 40)
        #expect(data["tree_revision"] as? String == "boot.12")
        #expect(data["page_tree_revision"] == nil)
    }

    /// A change that lands between two pages moves the revision: the joined tree holds none, and
    /// the next list reads again.
    @Test func pagesReadAcrossAChangeHoldNoRevision() async throws {
        let daemon = FakeDaemon(count: 40, perPage: 9)
        daemon.pageRevision = "boot.12"
        daemon.beforePage = { daemon, after in if after == 18 { daemon.pageRevision = "boot.13" } }
        let reply = try await WorkspaceSync.wholeList(params: Self.json(["known": [String: Any]()]), pages: true) { daemon.answer($0) }
        #expect(Self.rows(reply).count == 40)
        #expect(Self.data(reply)["tree_revision"] == nil)
    }

    @Test func readsEveryPageIntoOneTree() async throws {
        let daemon = FakeDaemon(count: 295, perPage: 9)
        let reply = try await WorkspaceSync.wholeList(params: Self.json(["known": [String: Any]()]), pages: true) { daemon.answer($0) }
        let rows = Self.rows(reply)
        #expect(rows.count == 295)
        #expect(rows.map { $0["key"] as? String } == (0..<295).map { "k\($0)" })
        // Every page is small: the first carries `known`, the rest page from `next`.
        #expect(daemon.requests.count == 33)
        #expect(daemon.requests.first?["known"] != nil)
        #expect(daemon.requests.dropFirst().allSatisfy { $0["known"] == nil && $0["after"] != nil })
        // A joined tree is whole, with no page fields and no revision to send back as `known`.
        let data = Self.data(reply)
        #expect(data["next"] == nil && data["total"] == nil && data["tree_revision"] == nil)
        #expect(data["registry_id"] as? String == "reg")
        // The projection reads it as a whole tree.
        let tree = try DaemonTree(reply: reply, macID: "mac")
        #expect(tree.workspaces.count == 295)
    }

    @Test func aSmallTreeIsOnePage() async throws {
        let daemon = FakeDaemon(count: 5, perPage: 9)
        let reply = try await WorkspaceSync.wholeList(params: Self.json([:]), pages: true) { daemon.answer($0) }
        #expect(Self.rows(reply).count == 5)
        #expect(daemon.requests.count == 1)
    }

    @Test func withoutPagesItIsTheOneRequest() async throws {
        let daemon = FakeDaemon(count: 295, perPage: 9)
        let reply = try await WorkspaceSync.wholeList(params: Self.json(["known": [String: Any]()]), pages: false) { daemon.answer($0) }
        #expect(Self.rows(reply).count == 295)
        #expect(daemon.requests.count == 1)
        #expect(daemon.requests.first?["limit"] == nil)
        #expect(Self.data(reply)["tree_revision"] as? String == "whole")
    }

    @Test func unchangedAndErrorsComeBackAsSent() async throws {
        let unchanged = FakeDaemon.line(["unchanged": true, "workspaces": [] as [Any], "tree_revision": "t"])
        let reply = try await WorkspaceSync.wholeList(params: Self.json(["known": ["tree_revision": "t"]]), pages: true) { _ in unchanged }
        #expect(WorkspaceSync.isUnchanged(reply))
        let error = try! JSONSerialization.data(withJSONObject: ["ok": false, "error": "nope"])
        #expect(try await WorkspaceSync.wholeList(params: Self.json([:]), pages: true) { _ in error } == error)
    }

    @Test func readsAgainWhenWorkspacesChangeMidway() async throws {
        let daemon = FakeDaemon(count: 30, perPage: 10)
        var changed = false
        daemon.beforePage = { daemon, after in
            guard !changed, after == 20 else { return }
            changed = true
            daemon.count = 31
            daemon.revision += 1
        }
        let reply = try await WorkspaceSync.wholeList(params: Self.json([:]), pages: true) { daemon.answer($0) }
        #expect(Self.rows(reply).count == 31)
        #expect(daemon.requests.filter { $0["after"] == nil }.count == 2)
    }

    /// A daemon that pages an explicit order of workspaces, each page read from the order as it is
    /// then (the real daemon keeps nothing between two pages).
    final class OrderedDaemon: @unchecked Sendable {
        var order: [Int]
        let perPage: Int
        var revision = 7
        var requests: [[String: Any]] = []
        /// Runs before each page past the first is answered.
        var beforePage: ((OrderedDaemon, Int) -> Void)?

        init(count: Int, perPage: Int) {
            order = Array(0..<count)
            self.perPage = perPage
        }

        func answer(_ json: Data) -> Data {
            let params = (try? JSONSerialization.jsonObject(with: json)) as? [String: Any] ?? [:]
            requests.append(params)
            let after = params["after"] as? Int ?? 0
            if after > 0 { beforePage?(self, after) }
            let end = min(order.count, after + min(params["limit"] as? Int ?? perPage, perPage))
            var data: [String: Any] = ["registry_id": "reg", "generation": "gen", "workspace_revision": revision, "groups": [] as [Any],
                                       "total": order.count,
                                       "workspaces": order[min(after, end)..<end].map { ["id": $0, "key": "k\($0)", "name": "ws \($0)", "screens": [] as [Any]] }]
            if end < order.count { data["next"] = end }
            return FakeDaemon.line(data)
        }
    }

    /// A long list whose workspaces change while its pages are read is read once, not again from
    /// the start: a busy Mac's list changes during every read of it, and 10,000 workspaces were
    /// read three times over (48 s) before the list went live. The workspace that closed pulled
    /// the next row back across the place two pages meet; the rows before that place are read
    /// again, so no workspace is left out.
    @Test func aLongReadAcrossAChangeIsReadOnceAndLeavesNoWorkspaceOut() async throws {
        let daemon = OrderedDaemon(count: 400, perPage: 10)
        var changed = false
        daemon.beforePage = { daemon, after in
            guard !changed, after == 200 else { return }
            changed = true
            // A workspace among the pages read closes: every later row is one place earlier,
            // and k200 is now the last row of a page the read is past.
            daemon.order.removeAll { $0 == 5 }
            daemon.revision += 1
        }
        let reply = try await WorkspaceSync.wholeList(params: Self.json([:]), pages: true) { daemon.answer($0) }
        let keys = Self.rows(reply).compactMap { $0["key"] as? String }
        #expect(daemon.requests.filter { $0["after"] == nil }.count == 1, "the read started again")
        #expect(keys.contains("k200"), "the row pulled back across the pages' meeting place was left out")
        #expect(Set(keys).count == keys.count)
        // Every workspace of the Mac, and the one that closed (the caller's events take it out).
        #expect(Set(keys) == Set((0..<400).map { "k\($0)" }))
        // In the Mac's order where the pages met.
        let at = try #require(keys.firstIndex(of: "k200"))
        #expect(keys[at - 1] == "k199" && keys[at + 1] == "k201")
    }

    /// A short list still reads again: it costs little, and the second read is likely clean.
    @Test func aShortReadAcrossAChangeStillStartsAgain() async throws {
        let daemon = OrderedDaemon(count: 40, perPage: 10)
        var changed = false
        daemon.beforePage = { daemon, after in
            guard !changed, after == 20 else { return }
            changed = true
            daemon.order.removeAll { $0 == 5 }
            daemon.revision += 1
        }
        let reply = try await WorkspaceSync.wholeList(params: Self.json([:]), pages: true) { daemon.answer($0) }
        #expect(daemon.requests.filter { $0["after"] == nil }.count == 2)
        #expect(Self.rows(reply).compactMap { $0["key"] as? String } == (0..<40).filter { $0 != 5 }.map { "k\($0)" })
    }

    @Test func aPageThatDoesNotAdvanceFails() async throws {
        let stuck = FakeDaemon.line(["workspaces": [["key": "a"]], "next": 0, "total": 2])
        await #expect(throws: DaemonReplyError.self) {
            _ = try await WorkspaceSync.wholeList(params: Self.json([:]), pages: true) { _ in stuck }
        }
    }

    /// The rows shown while the pages are read (`firstRows`): lock-kept, as the read's closure is sendable.
    final class Shown: @unchecked Sendable {
        private let lock = NSLock()
        private var kept: [Int] = []
        func add(_ count: Int) { lock.withLock { kept.append(count) } }
        var counts: [Int] { lock.withLock { kept } }
    }

    /// A long list draws its first page at once, then each time the pages read have doubled: a
    /// handful of partial lists however long the tree, each holding the one before and more, and
    /// never the last page (the whole tree is the read's own answer). Before, nothing was shown
    /// until every page had been read: 33 round trips for 295 workspaces.
    @Test func theFirstPagesAreShownWhileTheRestAreRead() async throws {
        let daemon = FakeDaemon(count: 295, perPage: 9)
        let shown = Shown()
        let reply = try await WorkspaceSync.wholeList(params: Self.json([:]), pages: true, firstRows: { part in
            // A part is a tree the projection's mapper reads, with no page fields.
            #expect(Self.data(part)["next"] == nil && Self.data(part)["tree_revision"] == nil)
            shown.add(Self.rows(part).count)
        }) { daemon.answer($0) }
        #expect(Self.rows(reply).count == 295)
        #expect(shown.counts == [9, 18, 36, 72, 144, 288])
        // The same requests as a read that shows nothing.
        #expect(daemon.requests.count == 33)
    }

    /// A tree of one page has no first rows to show: it is whole.
    @Test func aSmallTreeShowsNoPart() async throws {
        let daemon = FakeDaemon(count: 5, perPage: 9)
        let shown = Shown()
        _ = try await WorkspaceSync.wholeList(params: Self.json([:]), pages: true, firstRows: { shown.add(Self.rows($0).count) }) { daemon.answer($0) }
        #expect(shown.counts.isEmpty)
    }

    /// A read that starts again (the workspaces changed midway) never shows fewer rows than it
    /// showed: the list on screen only grows.
    @Test func aReadThatStartsAgainNeverShowsFewerRows() async throws {
        let daemon = FakeDaemon(count: 60, perPage: 10)
        var changed = false
        daemon.beforePage = { daemon, after in
            guard !changed, after == 50 else { return }
            changed = true
            daemon.count = 61
            daemon.revision += 1
        }
        let shown = Shown()
        let reply = try await WorkspaceSync.wholeList(params: Self.json([:]), pages: true, firstRows: { shown.add(Self.rows($0).count) }) { daemon.answer($0) }
        #expect(Self.rows(reply).count == 61)
        #expect(shown.counts == shown.counts.sorted() && Set(shown.counts).count == shown.counts.count, "shown: \(shown.counts)")
        #expect(shown.counts.first == 10)
    }
}
