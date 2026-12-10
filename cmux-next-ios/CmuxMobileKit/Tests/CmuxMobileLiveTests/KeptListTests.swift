import Foundation
import Testing
@testable import CmuxMobileLive

/// A phone that kept its list asks the Mac only for what changed since (`KeptList`): one reply
/// when nothing or little changed, the changed rows in pages when they are many, and after a
/// daemon restart only the rows whose digest it does not hold.
@Suite(.serialized) struct KeptListTests {
    /// A daemon that answers `since` (in pages of `perPage` changed rows), `since_stale` with
    /// digests for another epoch, and `rows`.
    final class Mac: @unchecked Sendable {
        var rows: [Int: [String: Any]] = [:]
        var order: [Int] = []
        var epoch = "e1"
        var seq = 1
        /// The seq each row last changed at, and the removed ids by seq.
        var changedAt: [Int: Int] = [:]
        var removed: [(seq: Int, id: Int)] = []
        var orderSeq = 0
        var perPage = 1000
        var digests = true
        var requests: [[String: Any]] = []
        /// Runs before the reply to each request past the first (a change while the phone reads).
        var between: ((Mac) -> Void)?

        init(count: Int) {
            for id in 1...count { rows[id] = Self.row(id, name: "ws \(id)") }
            order = Array(1...count)
            changedAt = Dictionary(uniqueKeysWithValues: order.map { ($0, 1) })
        }

        static func row(_ id: Int, name: String) -> [String: Any] {
            ["id": id, "key": "k\(id)", "name": name, "screens": [] as [Any]]
        }

        static func digest(_ row: [String: Any]) -> String {
            let text = "\(row["id"] as? Int ?? 0)|\(row["name"] as? String ?? "")"
            var hash: UInt64 = 0xcbf2_9ce4_8422_2325
            for byte in text.utf8 { hash = (hash ^ UInt64(byte)) &* 0x100_0000_01b3 }
            return String(String(hash, radix: 16).suffix(8)).padding(toLength: 8, withPad: "0", startingAt: 0)
        }

        func rename(_ id: Int, _ name: String) {
            seq += 1
            rows[id] = Self.row(id, name: name)
            changedAt[id] = seq
        }

        func close(_ id: Int) {
            seq += 1
            rows[id] = nil
            changedAt[id] = nil
            order.removeAll { $0 == id }
            removed.append((seq, id))
            orderSeq = seq
        }

        func create(_ id: Int) {
            seq += 1
            rows[id] = Self.row(id, name: "new \(id)")
            changedAt[id] = seq
            order.insert(id, at: 0)
            orderSeq = seq
        }

        /// A daemon restart: another epoch, the same rows.
        func restart() {
            epoch += "x"
            seq = 1
            removed = []
            orderSeq = 0
            changedAt = Dictionary(uniqueKeysWithValues: order.map { ($0, 1) })
        }

        var list: [[String: Any]] { order.compactMap { rows[$0] } }

        /// The list as a whole read joins it, kept at the cursor now.
        func kept() -> KeptList {
            let tree: [String: Any] = ["workspaces": list, "groups": [] as [Any], "registry_id": "reg", "generation": "gen",
                                       "workspace_revision": 3, "tree_revision": "t\(seq)"]
            let digests = Dictionary(uniqueKeysWithValues: list.map { ($0["id"] as! Int, Self.digest($0)) })
            return KeptList(macID: "mac", epoch: epoch, seq: seq,
                            tree: try! JSONSerialization.data(withJSONObject: ["ok": true, "data": tree]), digests: digests)
        }

        func answer(_ json: Data) -> Data {
            let params = (try? JSONSerialization.jsonObject(with: json)) as? [String: Any] ?? [:]
            if !requests.isEmpty { between?(self) }
            requests.append(params)
            var data: [String: Any] = ["registry_id": "reg", "generation": "gen", "workspace_revision": 4]
            if let ids = params["rows"] as? [Int] {
                let read = ids.prefix(perPage).compactMap { rows[$0] }
                data["workspaces"] = read
                if digests { data["digests"] = read.map(Self.digest).joined() }
                if ids.count > perPage { data["next"] = perPage }
                return line(data)
            }
            let since = params["since"] as? [String: Any] ?? [:]
            guard since["epoch"] as? String == epoch, let from = since["seq"] as? Int, from <= seq else {
                data["since_stale"] = true
                data["workspaces"] = [] as [Any]
                data["epoch"] = epoch
                data["seq"] = seq
                if digests {
                    data["order"] = order
                    data["digests"] = list.map(Self.digest).joined()
                    data["total"] = order.count
                    data["groups"] = [] as [Any]
                }
                return line(data)
            }
            let after = params["after"] as? Int ?? 0
            let ids = changedAt.filter { $0.value > from && $0.key > after }.keys.sorted()
            let page = ids.prefix(perPage).compactMap { rows[$0] }
            data["delta"] = true
            data["epoch"] = epoch
            data["seq"] = seq
            data["changed"] = page
            data["workspaces"] = [] as [Any]
            data["total"] = order.count
            if digests, !page.isEmpty { data["digests"] = page.map(Self.digest).joined() }
            data["removed"] = after == 0 ? removed.filter { $0.seq > from }.map(\.id) : []
            if after == 0, orderSeq > from { data["order"] = order }
            if ids.count > perPage {
                data["next"] = ids[perPage - 1]
            } else if after == 0 {
                data["tree_revision"] = "t\(seq)"
            }
            return line(data)
        }

        func line(_ data: [String: Any]) -> Data {
            try! JSONSerialization.data(withJSONObject: ["ok": true, "data": data])
        }

        var request: @Sendable (Data) async throws -> Data { { [self] json in answer(json) } }
    }

    static func rows(_ tree: Data) -> [[String: Any]] {
        (KeptList.fields(tree)?["workspaces"] as? [[String: Any]]) ?? []
    }

    static func same(_ held: Data, _ mac: Mac) -> Bool {
        NSArray(array: rows(held)).isEqual(to: mac.list)
    }

    /// Nothing changed: the setup's one reply is the whole answer, and no request follows it.
    @Test func nothingChangedIsOneReplyAndNoRequest() async throws {
        let mac = Mac(count: 300)
        let kept = mac.kept()
        let first = mac.answer(KeptList.json(KeptList.setupParams(cursor: kept.cursor)))
        mac.requests = []
        let caught = try #require(try await KeptList.catchUp(kept, first: first, request: mac.request))
        #expect(mac.requests.isEmpty)
        #expect(caught.unchanged)
        #expect(caught.path == "since")
        #expect(first.count < 400)
        #expect(Self.same(caught.kept.tree, mac))
        #expect(KeptList.fields(caught.kept.tree)?["tree_revision"] as? String == "t1")
    }

    /// Renames, a close and a create while away: one reply holds them, in the Mac's order.
    @Test func aFewChangesComeInOneReply() async throws {
        let mac = Mac(count: 300)
        let kept = mac.kept()
        for id in [7, 120, 299] { mac.rename(id, "renamed \(id)") }
        mac.close(40)
        mac.create(900)
        let caught = try #require(try await KeptList.catchUp(kept, request: mac.request))
        #expect(mac.requests.count == 1)
        #expect(!caught.unchanged)
        #expect(caught.rows == 4)
        #expect(Self.same(caught.kept.tree, mac))
        #expect(caught.kept.seq == mac.seq)
        #expect(caught.kept.digests.count == 300)
        #expect(caught.kept.digests[900] == Mac.digest(mac.rows[900]!))
        #expect(caught.kept.digests[40] == nil)
        // Back again with nothing changed: the list kept now answers in one reply.
        mac.requests = []
        let again = try #require(try await KeptList.catchUp(caught.kept, request: mac.request))
        #expect(mac.requests.count == 1 && again.unchanged)
    }

    /// More changed rows than a page holds come as pages, and a change that lands between two of
    /// them is in the answer the cursor is asked again for.
    @Test func manyChangesComeInPagesAndAChangeBetweenThemIsCaught() async throws {
        let mac = Mac(count: 600)
        mac.perPage = 100
        let kept = mac.kept()
        for id in 1...250 { mac.rename(id, "renamed \(id)") }
        var fired = false
        mac.between = { mac in
            guard !fired else { return }
            fired = true
            // A row the first page already gave, one a later page gives, and a close.
            mac.rename(5, "again 5")
            mac.rename(240, "again 240")
            mac.close(300)
        }
        let progress = Seen()
        let caught = try #require(try await KeptList.catchUp(kept, request: mac.request, progress: { await progress.add($0) }))
        #expect(fired)
        #expect(Self.same(caught.kept.tree, mac))
        // Three pages of the first round, then the round that holds the three changes.
        #expect(mac.requests.count == 4)
        #expect(mac.requests.compactMap { $0["after"] as? Int } == [0, 100, 200, 0])
        #expect(caught.kept.seq == mac.seq)
        let said: [Int] = await progress.values.map(\.read)
        #expect(said == [100, 200])
    }

    actor Seen {
        var values: [KeptList.Progress] = []
        func add(_ value: KeptList.Progress) { values.append(value) }
    }

    /// After a daemon restart the cursor is of another run: the Mac says which rows there are and
    /// each one's digest, and only the rows that differ are read.
    @Test func aRestartedDaemonIsAskedOnlyForTheRowsThatDiffer() async throws {
        let mac = Mac(count: 1488)
        mac.perPage = 70
        let kept = mac.kept()
        for id in stride(from: 10, through: 1000, by: 10) { mac.rename(id, "renamed \(id)") }
        mac.close(3)
        mac.create(5000)
        mac.restart()
        let caught = try #require(try await KeptList.catchUp(kept, request: mac.request))
        #expect(caught.path == "digests")
        #expect(Self.same(caught.kept.tree, mac))
        // 100 renamed and 1 new: two pages of rows, between the digests and the cursor asked after.
        #expect(caught.rows == 101)
        #expect(mac.requests.count == 4)
        #expect((mac.requests[1]["rows"] as? [Int])?.count == 101)
        #expect((mac.requests[2]["rows"] as? [Int])?.count == 31)
        #expect(mac.requests[3]["since"] != nil)
        #expect(caught.kept.epoch == mac.epoch)
        #expect(caught.kept.digests.count == 1488)
        // The digests are 8 characters a row.
        let stale = KeptList.fields(mac.answer(KeptList.json(KeptList.setupParams(cursor: kept.cursor))))
        #expect((stale?["digests"] as? String)?.count == 1488 * 8)
    }

    /// A restart with nothing changed reads no row at all.
    @Test func aRestartWithNothingChangedReadsNoRow() async throws {
        let mac = Mac(count: 300)
        let kept = mac.kept()
        mac.restart()
        let caught = try #require(try await KeptList.catchUp(kept, request: mac.request))
        #expect(caught.rows == 0)
        #expect(mac.requests.count == 2)
        #expect(mac.requests.allSatisfy { $0["rows"] == nil })
        #expect(Self.same(caught.kept.tree, mac))
    }

    /// The list is read as pages (nil) when the Mac says no digests, when most rows differ, and
    /// when the rows the catch-up ends with are not as many as the Mac says.
    @Test func whatCannotBeCaughtUpIsReadAsPages() async throws {
        let plain = Mac(count: 50)
        plain.digests = false
        let kept = plain.kept()
        plain.restart()
        #expect(try await KeptList.catchUp(kept, request: plain.request) == nil)

        let busy = Mac(count: 100)
        let before = busy.kept()
        for id in 1...70 { busy.rename(id, "renamed \(id)") }
        busy.restart()
        #expect(try await KeptList.catchUp(before, request: busy.request) == nil)
        #expect(busy.requests.count == 1, "no row is read before the pages are")

        let off = Mac(count: 20)
        var missing = off.kept()
        var tree = try #require(KeptList.fields(missing.tree))
        tree["workspaces"] = Array(off.list.dropLast())
        missing.tree = KeptList.json(["ok": true, "data": tree])
        #expect(try await KeptList.catchUp(missing, request: off.request) == nil)
    }

    /// A whole read's replies give the list to keep: a digest for each row and the cursor of the
    /// catch-up merged after the pages; the files give it back at the next launch.
    @Test func aWholeReadIsKeptAndReadBack() async throws {
        let mac = Mac(count: 40)
        let recorder = KeptList.Recorder()
        var first: [String: Any] = ["workspaces": Array(mac.list.prefix(25)), "snapshot": "s1", "epoch": "e1", "seq": 1,
                                    "next": 25, "total": 40]
        first["digests"] = mac.list.prefix(25).map(Mac.digest).joined()
        recorder.note(mac.line(first))
        var second: [String: Any] = ["workspaces": Array(mac.list.suffix(15)), "snapshot": "s1"]
        second["digests"] = mac.list.suffix(15).map(Mac.digest).joined()
        recorder.note(mac.line(second))
        mac.rename(9, "renamed")
        recorder.note(mac.answer(KeptList.json(["since": ["epoch": "e1", "seq": 1], "limit": 100_000])))
        let whole = mac.kept().tree
        let kept = try #require(recorder.kept(whole, macID: "mac-1"))
        #expect(kept.seq == 2 && kept.epoch == "e1")
        #expect(kept.digests[9] == Mac.digest(mac.rows[9]!))
        #expect(kept.digests.count == 40)
        // A read whose replies say no digests keeps nothing.
        let none = KeptList.Recorder()
        none.note(mac.line(["workspaces": mac.list, "snapshot": "s2", "epoch": "e1", "seq": 2]))
        #expect(none.kept(whole, macID: "mac-1") == nil)

        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("kept-\(UUID().uuidString)")
        let standard = KeptList.directory
        KeptList.directory = folder
        defer {
            KeptList.directory = standard
            try? FileManager.default.removeItem(at: folder)
        }
        #expect(KeptList.cursor("mac-1") == nil)
        kept.save()
        #expect(KeptList.cursor("mac-1") == KeptList.Cursor(epoch: "e1", seq: 2))
        let back = try #require(KeptList.load("mac-1"))
        #expect(back.tree == kept.tree && back.digests == kept.digests && back.epoch == "e1")
        // A tree file that is not the one the cursor was saved with is no kept list.
        try Data("{}".utf8).write(to: folder.appendingPathComponent("mac_1.tree.json"))
        #expect(KeptList.load("mac-1") == nil)
        KeptList.forgetAll()
        #expect(KeptList.cursor("mac-1") == nil)
    }

    /// The setup of a Mac with a kept list asks `since` in its one write; the rows that differ and
    /// the pages of what changed go on the list's own channel.
    @Test func theRequestsOfAKeptListAreTheListsOwn() {
        let setup = KeptList.setupParams(cursor: KeptList.Cursor(epoch: "e", seq: 4))
        #expect(setup["after"] as? Int == 0 && setup["limit"] as? Int == WorkspaceSync.wholeListPageLimit)
        #expect(WorkspaceListLane.isPage(["limit": 100_000, "rows": [1, 2]]))
        #expect(WorkspaceListLane.isPage(["limit": 100_000, "after": 70, "since": ["epoch": "e", "seq": 4]]))
    }
}
