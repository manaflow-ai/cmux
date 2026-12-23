import Foundation
import Testing
@testable import CmuxMobileLive

/// The whole `list-workspaces` tree read as the pages of one snapshot (`list-workspaces-snapshot-v1`):
/// pages cut by position from the Mac's live tree skipped or repeated a workspace added, closed or
/// moved between two of them, and the phone patched that with rows read again and reads started over.
@Suite struct WholeListSnapshotTests {
    /// A daemon that cuts each read's pages from a copy of its order made at the first page
    /// (`snapshot: true`), and answers the catch-up (`since`) with `catchUp`.
    final class SnapshotDaemon: @unchecked Sendable {
        var order: [Int]
        let perPage: Int
        var revision = 7
        var requests: [[String: Any]] = []
        /// The snapshots made, by id.
        var snapshots: [String: [Int]] = [:]
        var made = 0
        /// Runs before each page past the first is answered (the live order may change).
        var beforePage: ((SnapshotDaemon, Int) -> Void)?
        /// Pages asked for after this position find their snapshot gone, this many times.
        var expireAfter: Int?
        var expiries = 0
        /// The catch-up's reply data; nil: a delta that changed nothing.
        var catchUp: [String: Any]?
        /// Whether the first page says a snapshot (a daemon that listed the capability but made none says none).
        var makesSnapshots = true
        /// A request without `limit` answers `too_large` (a whole tree past the frame cap).
        var wholeTooLarge = false
        /// The rows of each snapshot answered so far: a snapshot is dropped once all of its rows were
        /// read, whatever order its pages were answered in (`window` > 1 sends them at once).
        var served: [String: Set<Int>] = [:]
        /// Pages sent at once (`window` > 1) are answered one at a time, as the Mac's daemon does.
        private let lock = NSLock()

        init(count: Int, perPage: Int) {
            order = Array(0..<count)
            self.perPage = perPage
        }

        static func row(_ id: Int) -> [String: Any] {
            ["id": id, "key": "k\(id)", "name": "ws \(id)", "screens": [] as [Any]]
        }

        func answer(_ json: Data) -> Data {
            lock.lock()
            defer { lock.unlock() }
            let params = (try? JSONSerialization.jsonObject(with: json)) as? [String: Any] ?? [:]
            requests.append(params)
            var data: [String: Any] = ["registry_id": "reg", "generation": "gen", "workspace_revision": revision,
                                       "groups": [] as [Any]]
            if params["since"] != nil {
                if let catchUp { return FakeDaemonLine.line(catchUp) }
                // A catch-up that changed nothing says no groups either.
                data.removeValue(forKey: "groups")
                data["delta"] = true
                data["epoch"] = "e"
                data["seq"] = 5
                data["changed"] = [] as [Any]
                data["removed"] = [] as [Any]
                data["workspaces"] = [] as [Any]
                return FakeDaemonLine.line(data)
            }
            if wholeTooLarge, params["limit"] == nil {
                return FakeDaemonLine.line(["too_large": true, "workspaces": [] as [Any], "total": order.count])
            }
            let after = params["after"] as? Int ?? 0
            if after > 0 { beforePage?(self, after) }
            var rows = order
            var id: String?
            if params["snapshot"] as? Bool == true, makesSnapshots {
                made += 1
                let name = "s\(made)"
                snapshots = [name: order]
                id = name
                data["epoch"] = "e"
                data["seq"] = 5
            } else if let asked = params["snapshot"] as? String {
                if let expireAfter, after >= expireAfter, expiries > 0 {
                    expiries -= 1
                    snapshots = [:]
                }
                guard let held = snapshots[asked] else {
                    return FakeDaemonLine.line(["snapshot_expired": true, "workspaces": [] as [Any], "total": 0])
                }
                rows = held
                id = asked
            }
            let end = min(rows.count, after + min(params["limit"] as? Int ?? perPage, perPage))
            data["workspaces"] = rows[min(after, end)..<end].map(Self.row)
            data["total"] = rows.count
            if end < rows.count { data["next"] = end }
            if let id {
                data["snapshot"] = id
                data["page_tree_revision"] = "rev\(revision)"
                // Dropped after its last row is read, not after the page at the end: with a window,
                // the last page can be answered before the pages ahead of it, which then found the
                // snapshot gone ("list-workspaces snapshot expired", job 154709881484, 2026-12-17).
                served[id, default: []].formUnion(min(after, end)..<end)
                if served[id]?.count ?? 0 >= rows.count {
                    snapshots = [:]
                    served = [:]
                }
            }
            return FakeDaemonLine.line(data)
        }
    }

    enum FakeDaemonLine {
        static func line(_ data: [String: Any]) -> Data {
            try! JSONSerialization.data(withJSONObject: ["ok": true, "data": data])
        }
    }

    static func json(_ object: [String: Any]) -> Data {
        try! JSONSerialization.data(withJSONObject: object)
    }

    static func data(_ reply: Data) -> [String: Any] {
        (try! JSONSerialization.jsonObject(with: reply) as! [String: Any])["data"] as! [String: Any]
    }

    static func ids(_ reply: Data) -> [Int] {
        (data(reply)["workspaces"] as! [[String: Any]]).compactMap { $0["id"] as? Int }
    }

    /// The pages of one snapshot join into the tree as it was at the first page, however the live
    /// tree changes between them: no rows are read again and the read does not start over.
    @Test func pagesOfOneSnapshotIgnoreChangesBetweenThem() async throws {
        let daemon = SnapshotDaemon(count: 40, perPage: 10)
        var changed = false
        daemon.beforePage = { daemon, after in
            guard !changed, after == 20 else { return }
            changed = true
            // A workspace among the pages read closes and a new one opens: cut from the live
            // tree, the next page would skip a row.
            daemon.order.removeAll { $0 == 5 }
            daemon.order.append(40)
            daemon.revision += 1
        }
        let reply = try await WorkspaceSync.wholeList(params: Self.json(["known": [String: Any]()]), pages: true,
                                                      snapshots: true) { daemon.answer($0) }
        #expect(Self.ids(reply) == Array(0..<40))
        // The first page asks for a snapshot (with `known`), the rest name it, then one catch-up.
        try #require(daemon.requests.count == 5)
        #expect(daemon.requests[0]["snapshot"] as? Bool == true)
        #expect(daemon.requests[0]["known"] != nil)
        let later = daemon.requests[1...3]
        #expect(later.allSatisfy { $0["snapshot"] as? String == "s1" && $0["after"] != nil })
        // No rows read again around a change: every page asks the whole limit.
        #expect(daemon.requests.allSatisfy { $0["limit"] as? Int == WorkspaceSync.wholeListPageLimit })
        let since = try #require(daemon.requests[4]["since"] as? [String: Any])
        #expect(since["epoch"] as? String == "e" && since["seq"] as? Int == 5)
        #expect(daemon.requests[4]["snapshot"] == nil)
        // The catch-up changed nothing: the tree holds the snapshot's revision, and no page fields.
        let data = Self.data(reply)
        #expect(data["tree_revision"] as? String == "rev7")
        for key in ["next", "total", "snapshot", "page_tree_revision"] { #expect(data[key] == nil) }
        // The catch-up's cursor stays: the next list asks only what changed past it.
        #expect(data["epoch"] as? String == "e" && data["seq"] as? Int == 5)
        let tree = try DaemonTree(reply: reply, macID: "mac")
        #expect(tree.workspaces.count == 40)
    }

    /// A later page whose snapshot the daemon dropped starts the read again from a new snapshot.
    @Test func anExpiredSnapshotStartsTheReadAgain() async throws {
        let daemon = SnapshotDaemon(count: 40, perPage: 10)
        daemon.expireAfter = 20
        daemon.expiries = 1
        let reply = try await WorkspaceSync.wholeList(params: Self.json([:]), pages: true, snapshots: true) { daemon.answer($0) }
        #expect(Self.ids(reply) == Array(0..<40))
        #expect(daemon.requests.filter { $0["snapshot"] as? Bool == true }.count == 2)
        #expect(daemon.requests.contains { $0["snapshot"] as? String == "s2" })
    }

    /// A snapshot that expires on every read fails the list after `wholeListAttempts` reads.
    @Test func aSnapshotThatAlwaysExpiresFails() async throws {
        let daemon = SnapshotDaemon(count: 40, perPage: 10)
        daemon.expireAfter = 10
        daemon.expiries = 100
        await #expect(throws: DaemonReplyError.self) {
            _ = try await WorkspaceSync.wholeList(params: Self.json([:]), pages: true, snapshots: true) { daemon.answer($0) }
        }
        #expect(daemon.requests.filter { $0["snapshot"] as? Bool == true }.count == WorkspaceSync.wholeListAttempts)
    }

    /// The changes made while the pages were read come in the catch-up and are merged in: the tree
    /// then holds no revision, so the next list reads it again.
    @Test func aCatchUpThatChangedRowsIsMergedWithNoRevision() async throws {
        let daemon = SnapshotDaemon(count: 30, perPage: 10)
        var renamed = SnapshotDaemon.row(4)
        renamed["name"] = "renamed"
        let changedRows: [[String: Any]] = [renamed, SnapshotDaemon.row(30)]
        var catchUp: [String: Any] = ["delta": true, "epoch": "e", "seq": 9, "workspaces": [] as [Any]]
        catchUp["changed"] = changedRows
        catchUp["removed"] = [7]
        catchUp["registry_id"] = "reg"
        catchUp["generation"] = "gen"
        catchUp["workspace_revision"] = 11
        catchUp["pane_revision"] = 3
        catchUp["terminal_revision"] = 4
        daemon.catchUp = catchUp
        let reply = try await WorkspaceSync.wholeList(params: Self.json([:]), pages: true, snapshots: true) { daemon.answer($0) }
        #expect(Self.ids(reply) == Array(0..<30).filter { $0 != 7 } + [30])
        let data = Self.data(reply)
        #expect(data["tree_revision"] == nil)
        #expect(data["workspace_revision"] as? Int == 11)
        let rows = try #require(data["workspaces"] as? [[String: Any]])
        #expect(rows.first { $0["id"] as? Int == 4 }?["name"] as? String == "renamed")
    }

    /// A catch-up that fails or is not understood leaves the snapshot's tree, with no revision.
    @Test func aFailedCatchUpKeepsTheRowsWithNoRevision() async throws {
        let daemon = SnapshotDaemon(count: 30, perPage: 10)
        let reply = try await WorkspaceSync.wholeList(params: Self.json([:]), pages: true, snapshots: true) { json in
            let params = (try? JSONSerialization.jsonObject(with: json)) as? [String: Any] ?? [:]
            if params["since"] != nil { throw DaemonReplyError(message: "gone", code: nil) }
            return daemon.answer(json)
        }
        #expect(Self.ids(reply) == Array(0..<30))
        #expect(Self.data(reply)["tree_revision"] == nil)
    }

    /// A bind's read ends at its last page: the changes made while the pages were read are asked by
    /// the refresh that follows it, from the place the snapshot's first page gave, which the tree keeps.
    ///
    /// Asked inside the read, the catch-up held the whole list back: after the Mac's daemon restarted
    /// under a phone with 1,002 workspaces, the 13 pages of rows were in after 7 s and the catch-up
    /// (254 KB of rows that changed while the daemon restored them, on the channel its events queue
    /// on) took 18 to 46 s more, with the rows from before the restart on screen all that time
    /// (2026-12-13, CH2-daemon-restart).
    @Test func aBindsReadEndsAtItsLastPageAndKeepsTheSnapshotsPlace() async throws {
        for window in [1, 4] {
            let daemon = SnapshotDaemon(count: 30, perPage: 10)
            let reply = try await WorkspaceSync.wholeList(params: Self.json([:]), pages: true, snapshots: true, window: window,
                                                          catchUpLater: true) { daemon.answer($0) }
            #expect(Self.ids(reply) == Array(0..<30))
            // No catch-up was asked: the last request is the last page's.
            #expect(!daemon.requests.contains { $0["since"] != nil })
            let data = Self.data(reply)
            // The place the first page gave: the refresh after the bind asks what changed past it.
            #expect(data["epoch"] as? String == "e" && data["seq"] as? Int == 5)
            // Not known current until that catch-up says nothing changed.
            #expect(data["tree_revision"] == nil)
            for key in ["next", "total", "snapshot", "page_tree_revision"] { #expect(data[key] == nil) }
            let tree = try DaemonTree(reply: reply, macID: "mac")
            #expect(tree.workspaces.count == 30)
        }
    }

    /// The fake holds a snapshot until all of its rows were read, in whatever order a window's pages
    /// are answered: the last page answered first left the page ahead of it `snapshot_expired`.
    @Test func theFakeHoldsASnapshotUntilEveryRowIsRead() throws {
        let daemon = SnapshotDaemon(count: 30, perPage: 10)
        let first = daemon.answer(Self.json(["limit": 10, "snapshot": true]))
        let id = try #require(Self.data(first)["snapshot"] as? String)
        let last = daemon.answer(Self.json(["limit": 10, "after": 20, "snapshot": id]))
        #expect(Self.ids(last) == Array(20..<30))
        let middle = daemon.answer(Self.json(["limit": 10, "after": 10, "snapshot": id]))
        #expect(Self.data(middle)["snapshot_expired"] == nil)
        #expect(Self.ids(middle) == Array(10..<20))
        #expect(daemon.snapshots.isEmpty)
    }

    /// A read that is not a bind's (nothing asks the changes after it) still ends with its catch-up.
    @Test func aReadThatIsNotABindsStillAsksItsCatchUp() async throws {
        let daemon = SnapshotDaemon(count: 30, perPage: 10)
        _ = try await WorkspaceSync.wholeList(params: Self.json([:]), pages: true, snapshots: true) { daemon.answer($0) }
        #expect(daemon.requests.last?["since"] != nil)
    }

    static func joined(_ ids: [Int]) -> Data {
        FakeDaemonLine.line(["workspaces": ids.map(SnapshotDaemon.row), "registry_id": "reg", "generation": "gen",
                             "workspace_revision": 7, "groups": [] as [Any]])
    }

    static func delta(_ fields: [String: Any]) -> Data {
        var data: [String: Any] = ["delta": true, "epoch": "e", "seq": 6, "changed": [] as [Any], "removed": [] as [Any],
                                   "workspaces": [] as [Any], "registry_id": "reg", "generation": "gen", "workspace_revision": 8]
        for (key, value) in fields { data[key] = value }
        return FakeDaemonLine.line(data)
    }

    @Test func mergeAppliesChangedRemovedAndOrder() throws {
        var renamed = SnapshotDaemon.row(2)
        renamed["name"] = "two"
        let changedRows: [[String: Any]] = [renamed, SnapshotDaemon.row(9)]
        let groups: [[String: Any]] = [["id": "g"]]
        var fields: [String: Any] = ["changed": changedRows, "removed": [1], "order": [9, 0]]
        fields["groups"] = groups
        fields["pane_revision"] = 5
        let merged = WorkspaceSync.mergeCatchUp(joined: Self.joined([0, 1, 2, 3]), catchUp: Self.delta(fields), snapshotRevision: "rev")
        #expect(Self.ids(merged) == [9, 0, 2, 3])
        let data = Self.data(merged)
        #expect(data["tree_revision"] == nil)
        #expect(data["workspace_revision"] as? Int == 8)
        #expect(data["pane_revision"] as? Int == 5)
        #expect((data["groups"] as? [[String: Any]])?.first?["id"] as? String == "g")
        let rows = try #require(data["workspaces"] as? [[String: Any]])
        try #require(rows.count > 2)
        #expect(rows[2]["name"] as? String == "two")
    }

    @Test func mergeOfANewRowWithNoOrderPutsItLast() throws {
        let merged = WorkspaceSync.mergeCatchUp(joined: Self.joined([0, 1]),
                                                catchUp: Self.delta(["changed": [SnapshotDaemon.row(5)]]), snapshotRevision: "rev")
        #expect(Self.ids(merged) == [0, 1, 5])
        #expect(Self.data(merged)["tree_revision"] == nil)
    }

    /// A catch-up that says its revision (a daemon that reads it before the tree the delta was cut
    /// from): the merged tree holds it even when rows changed, so the next list is `unchanged`
    /// rather than the whole tree read again.
    @Test func aCatchUpWithItsRevisionIsHeldAtIt() throws {
        let fields: [String: Any] = ["changed": [SnapshotDaemon.row(1)], "removed": [2], "tree_revision": "rev9"]
        let merged = WorkspaceSync.mergeCatchUp(joined: Self.joined([0, 1, 2]), catchUp: Self.delta(fields), snapshotRevision: "rev")
        #expect(Self.ids(merged) == [0, 1])
        #expect(Self.data(merged)["tree_revision"] as? String == "rev9")
    }

    @Test func mergeThatChangedNothingHoldsTheSnapshotRevision() throws {
        let merged = WorkspaceSync.mergeCatchUp(joined: Self.joined([0, 1, 2]), catchUp: Self.delta([:]), snapshotRevision: "rev")
        #expect(Self.ids(merged) == [0, 1, 2])
        #expect(Self.data(merged)["tree_revision"] as? String == "rev")
        #expect(Self.data(merged)["workspace_revision"] as? Int == 8)
    }

    @Test func aStaleCursorKeepsTheRowsWithNoRevision() throws {
        let joined = Self.joined([0, 1, 2])
        let stale = FakeDaemonLine.line(["since_stale": true, "workspaces": [] as [Any], "total": 0])
        let merged = WorkspaceSync.mergeCatchUp(joined: joined, catchUp: stale, snapshotRevision: "rev")
        #expect(Self.ids(merged) == [0, 1, 2])
        #expect(Self.data(merged)["tree_revision"] == nil)
        let error = try! JSONSerialization.data(withJSONObject: ["ok": false, "error": "nope"])
        #expect(WorkspaceSync.mergeCatchUp(joined: joined, catchUp: error, snapshotRevision: "rev") == joined)
        #expect(WorkspaceSync.mergeCatchUp(joined: joined, catchUp: Data("not json".utf8), snapshotRevision: "rev") == joined)
    }

    /// The setup's first page was sent before the Mac said it makes snapshots: a page with more
    /// after it is not one a snapshot read goes on from, so the first page is asked again.
    @Test func aHeldFirstPageWithoutASnapshotIsAskedAgain() async throws {
        let daemon = SnapshotDaemon(count: 30, perPage: 10)
        let held = daemon.answer(Self.json(["limit": WorkspaceSync.wholeListPageLimit]))
        daemon.requests.removeAll()
        let reply = try await WorkspaceSync.wholeList(params: Self.json([:]), pages: true, snapshots: true, first: held) { daemon.answer($0) }
        #expect(Self.ids(reply) == Array(0..<30))
        #expect(daemon.requests.first?["snapshot"] as? Bool == true)
    }

    /// A held first page that is the whole tree is the list, as before.
    @Test func aHeldWholeTreeIsTheList() async throws {
        let daemon = SnapshotDaemon(count: 5, perPage: 10)
        let held = daemon.answer(Self.json(["limit": WorkspaceSync.wholeListPageLimit]))
        daemon.requests.removeAll()
        let reply = try await WorkspaceSync.wholeList(params: Self.json([:]), pages: true, snapshots: true, first: held) { daemon.answer($0) }
        #expect(reply == held)
        #expect(daemon.requests.isEmpty)
    }

    /// A read kept from another channel is not gone on from: its snapshot was that channel's.
    @Test func aKeptResumeIsNotUsed() async throws {
        let daemon = SnapshotDaemon(count: 30, perPage: 10)
        let start = daemon.answer(Self.json(["limit": WorkspaceSync.wholeListPageLimit]))
        let last = daemon.answer(Self.json(["limit": WorkspaceSync.wholeListPageLimit, "after": 10]))
        daemon.requests.removeAll()
        let resume = WorkspaceSync.WholeListResume(macID: "mac", start: start, rows: [], last: last, count: 2, revision: nil)
        let reply = try await WorkspaceSync.wholeList(params: Self.json([:]), pages: true, snapshots: true, resume: resume,
                                                      macID: "mac") { daemon.answer($0) }
        #expect(Self.ids(reply) == Array(0..<30))
        #expect(daemon.requests.first?["snapshot"] as? Bool == true)
        #expect(daemon.requests.filter { $0["after"] != nil }.allSatisfy { $0["snapshot"] as? String == "s1" })
    }

    /// A daemon that listed the capability but made no snapshot is read as before.
    @Test func aFirstPageWithNoSnapshotIsReadAsBefore() async throws {
        let daemon = SnapshotDaemon(count: 30, perPage: 10)
        daemon.makesSnapshots = false
        let reply = try await WorkspaceSync.wholeList(params: Self.json([:]), pages: true, snapshots: true) { daemon.answer($0) }
        #expect(Self.ids(reply) == Array(0..<30))
        #expect(daemon.requests.count == 3)
        #expect(daemon.requests.dropFirst().allSatisfy { $0["snapshot"] == nil && $0["since"] == nil })
    }

    /// A whole-tree request (the `workspaces.firstList` switch) that a Mac answers `too_large` is read
    /// as snapshot pages, and so is a setup whose whole tree came `too_large` (held as its first reply):
    /// never shown as an empty list.
    @Test func aTooLargeWholeTreeIsReadAsSnapshotPages() async throws {
        let daemon = SnapshotDaemon(count: 30, perPage: 10)
        daemon.wholeTooLarge = true
        let reply = try await WorkspaceSync.wholeList(params: Self.json(["known": [String: Any]()]), pages: false,
                                                      snapshots: true) { daemon.answer($0) }
        #expect(Self.ids(reply) == Array(0..<30))
        #expect(daemon.requests.first?["limit"] == nil)
        #expect(daemon.requests[1]["snapshot"] as? Bool == true)
        #expect(Self.data(reply)["too_large"] == nil)

        let setup = SnapshotDaemon(count: 30, perPage: 10)
        setup.wholeTooLarge = true
        let held = setup.answer(Self.json([:]))
        #expect(WorkspaceSync.isTooLarge(held))
        let read = try await WorkspaceSync.wholeList(params: Self.json([:]), pages: true, snapshots: true, first: held) {
            setup.answer($0)
        }
        #expect(Self.ids(read) == Array(0..<30))
        #expect(setup.requests[1]["snapshot"] as? Bool == true)
    }

    /// An older daemon (no snapshot capability) gets the same requests as before: never `snapshot`
    /// or `since`, which it refuses, and the rows around a change are still read again.
    @Test func anOlderDaemonNeverGetsSnapshotOrSince() async throws {
        let daemon = WholeListPagesTests.OrderedDaemon(count: 400, perPage: 10)
        var changed = false
        daemon.beforePage = { daemon, after in
            guard !changed, after == 200 else { return }
            changed = true
            daemon.order.removeAll { $0 == 5 }
            daemon.revision += 1
        }
        let reply = try await WorkspaceSync.wholeList(params: Self.json(["known": [String: Any]()]), pages: true) { daemon.answer($0) }
        #expect(Set(Self.ids(reply)) == Set(0..<400))
        #expect(daemon.requests.allSatisfy { $0["snapshot"] == nil && $0["since"] == nil })
        // The bridge read before the page past the change.
        #expect(daemon.requests.contains { ($0["limit"] as? Int ?? 0) < WorkspaceSync.wholeListPageLimit })
    }
}
