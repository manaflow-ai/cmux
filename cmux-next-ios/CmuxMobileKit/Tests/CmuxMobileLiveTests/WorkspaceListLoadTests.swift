import Foundation
import Testing
@testable import CmuxMobileLive

/// `workspace-list-sync-v1` on the phone (2026-12-07). Aziz's rule: the person never sees a gap, a
/// placeholder row, or incorrect data; rows appear only whole, in the Mac's current order.
@Suite struct WorkspaceListLoadTests {
    /// A daemon that answers `workspace-list-sync-v1` as cmux-tui's `workspace_delta.rs` does:
    /// every reply with the sidebar order and the cursor, rows by id, `since` with what changed
    /// (rows past the reply's bound as `stale`), `too_old` with the order's first rows.
    final class SyncDaemon: @unchecked Sendable {
        let lock = NSLock()
        var epoch = "e1"
        var seq = 1
        /// A cursor older than this is `too_old` (the ring let its ids go).
        var floor = 1
        var order: [Int]
        var names: [Int: String]
        /// The seq each id last changed at (closed ids too).
        var changed: [Int: Int] = [:]
        /// Rows one reply carries at most (the daemon's 64 KiB).
        var perReply: Int
        var nextID: Int
        var replies = 0
        var bytes = 0
        /// The Mac's groups, as every reply carries them.
        var groups: [[String: Any]] = []
        var requests: [[String: Any]] = []
        /// Ids asked for by id after this daemon had already sent their row in the same read
        /// (``startRead()`` begins one); ids it named in `rest` (not sent) are not counted.
        var askedAgain = 0
        private var sentThisRead: Set<Int> = []
        func startRead() { lock.withLock { sentThisRead = []; askedAgain = 0 } }
        /// What the daemon sent: each reply's order, by its seq.
        var ordersSent: [Int: [Int]] = [:]
        /// Every name each id has had, with the seq it took it at.
        var history: [Int: [(seq: Int, name: String)]] = [:]
        /// Runs before each reply (a Mac that changes while the list is read).
        var beforeReply: ((SyncDaemon) -> Void)?

        init(count: Int, perReply: Int = 20) {
            order = Array(1...max(count, 1)).prefix(count).map { $0 }
            names = Dictionary(uniqueKeysWithValues: order.map { ($0, "ws \($0)") })
            for id in order { history[id] = [(1, "ws \(id)")] }
            self.perReply = perReply
            nextID = count + 1
        }

        func row(_ id: Int) -> [String: Any] {
            ["id": id, "key": "k\(id)", "name": names[id]!, "screens": [] as [Any]]
        }

        // Changes (each moves the seq).
        func rename(_ id: Int, _ name: String) {
            guard names[id] != nil else { return }
            seq += 1
            names[id] = name
            changed[id] = seq
            history[id, default: []].append((seq, name))
        }

        func insert(at index: Int) {
            seq += 1
            let id = nextID
            nextID += 1
            names[id] = "new \(id)"
            order.insert(id, at: min(index, order.count))
            changed[id] = seq
            history[id] = [(seq, "new \(id)")]
        }

        func close(_ id: Int) {
            guard names[id] != nil else { return }
            seq += 1
            names[id] = nil
            order.removeAll { $0 == id }
            changed[id] = seq
        }

        func move(_ id: Int, to index: Int) {
            guard let from = order.firstIndex(of: id) else { return }
            seq += 1
            order.remove(at: from)
            order.insert(id, at: min(index, order.count))
        }

        func answer(_ json: Data) -> Data {
            lock.lock()
            defer { lock.unlock() }
            beforeReply?(self)
            let params = (try? JSONSerialization.jsonObject(with: json)) as? [String: Any] ?? [:]
            requests.append(params)
            let since = params["since"] as? [String: Any] ?? [:]
            var data: [String: Any] = [
                "registry_id": "reg", "generation": "gen", "workspace_revision": seq, "groups": groups,
                "tree_revision": "t\(seq)", "epoch": epoch, "seq": seq, "sidebar_order": order, "workspaces": [] as [Any],
            ]
            ordersSent[seq] = order
            if let ids = since["ids"] as? [Int] {
                let present = ids.filter { names[$0] != nil }
                askedAgain += ids.filter(sentThisRead.contains).count
                sentThisRead.formUnion(present.prefix(perReply))
                data["rows"] = present.prefix(perReply).map(row)
                data["rest"] = Array(present.dropFirst(perReply))
                data["closed"] = ids.filter { names[$0] == nil }
            } else if since["epoch"] as? String == epoch, let cursor = since["seq"] as? Int, cursor >= floor, cursor <= seq {
                let ids = changed.filter { $0.value > cursor }.map(\.key).sorted()
                let present = ids.filter { names[$0] != nil }
                data["delta"] = true
                data["changed"] = present.prefix(perReply).map(row)
                data["stale"] = Array(present.dropFirst(perReply))
                data["removed"] = ids.filter { names[$0] == nil }
            } else {
                data["too_old"] = true
                data["rows"] = order.prefix(perReply).map(row)
            }
            let line = try! JSONSerialization.data(withJSONObject: ["ok": true, "data": data])
            replies += 1
            bytes += line.count
            return line
        }

        var current: [(id: Int, name: String)] {
            lock.lock()
            defer { lock.unlock() }
            return order.map { ($0, names[$0]!) }
        }
    }

    /// The list's `(id, name)` rows from a snapshot.
    static func rows(_ snapshot: Data) -> [(id: Int, name: String)] {
        let object = try! JSONSerialization.jsonObject(with: snapshot) as! [String: Any]
        let data = object["data"] as? [String: Any] ?? object
        return (data["workspaces"] as! [[String: Any]]).map { ($0["id"] as! Int, $0["name"] as! String) }
    }

    final class Shown: @unchecked Sendable {
        let lock = NSLock()
        var parts: [Data] = []
        func add(_ part: Data) {
            lock.withLock { parts.append(part) }
        }
    }

    static func read(_ daemon: SyncDaemon, from seed: WorkspaceListLoad = WorkspaceListLoad(), shown: Shown? = nil) async throws
        -> (Data, WorkspaceListLoad) {
        let result = try await WorkspaceSync.syncList(from: seed, prefix: shown.map { shown in { @Sendable part in shown.add(part) } }) { daemon.answer($0) }
        guard case .synced(let list, let load) = result else {
            Issue.record("not synced")
            throw WorkspaceListLoad.Malformed()
        }
        return (list, load)
    }

    /// The invariant, under a Mac that renames, opens, closes and moves workspaces while the list
    /// is read, over many seeds: every part shown is the top of an order the Mac sent, with no id
    /// missing or repeated, each row a name the Mac gave that workspace; the whole list at the end
    /// is the Mac's order as it is then, each row as the Mac has it or held stale (read once this
    /// read, changed since), and the next read makes it the Mac's list.
    @Test(arguments: 0..<24)
    func everyPartShownIsTheTopOfTheMacsOrderWithWholeRows(seed: Int) async throws {
        let daemon = SyncDaemon(count: 300, perReply: 7 + seed % 11)
        var rng = UInt64(seed * 7919 + 17)
        func random(_ bound: Int) -> Int {
            rng = rng &* 6364136223846793005 &+ 1442695040888963407
            return Int((rng >> 33) % UInt64(max(bound, 1)))
        }
        daemon.beforeReply = { daemon in
            for _ in 0..<(1 + random(4)) {
                let id = daemon.order.isEmpty ? 0 : daemon.order[random(daemon.order.count)]
                switch random(10) {
                case 0: daemon.insert(at: random(daemon.order.count + 1))
                case 1: daemon.close(id)
                case 2: daemon.move(id, to: random(daemon.order.count))
                default: daemon.rename(id, "renamed \(daemon.seq)")
                }
            }
        }
        let shown = Shown()
        let (list, load) = try await Self.read(daemon, shown: shown)
        daemon.beforeReply = nil
        #expect(!shown.parts.isEmpty, "a long list shows its top while the rest is read")
        for part in shown.parts {
            let rows = Self.rows(part)
            let ids = rows.map(\.id)
            #expect(Set(ids).count == ids.count, "no row twice")
            // The top of some order the Mac sent, with nothing skipped.
            let matches = daemon.ordersSent.values.contains { Array($0.prefix(ids.count)) == ids }
            #expect(matches, "part \(ids.prefix(8))… is not the top of an order the Mac sent")
            for row in rows {
                let names = daemon.history[row.id]?.map(\.name) ?? []
                #expect(names.contains(row.name), "row \(row.id) shows \(row.name), never its name")
            }
        }
        try await Self.expectHeldAsTheMac(list, load, daemon)
    }

    /// The list a read under churn ends with: an order the Mac sent, whole, each row a name the Mac
    /// gave it (a change after the read stopped chasing comes with the next delta); the next read,
    /// the Mac quiet, is the Mac's list exactly.
    static func expectHeldAsTheMac(_ list: Data, _ load: WorkspaceListLoad, _ daemon: SyncDaemon) async throws {
        let final = rows(list)
        let ids = final.map(\.id)
        #expect(daemon.ordersSent.values.contains(ids), "the list is no order the Mac sent")
        for row in final {
            #expect(daemon.history[row.id]?.map(\.name).contains(row.name) == true, "row \(row.id) shows \(row.name), never its name")
        }
        let (again, _) = try await read(daemon, from: load)
        let current = daemon.current
        #expect(rows(again).map(\.id) == current.map(\.id))
        #expect(rows(again).map(\.name) == current.map(\.name))
    }

    /// A volatile Mac: hundreds of changes land during the read; the list read is the Mac's list
    /// at its end, and every reply stayed bounded.
    @Test func aVolatileLoadEndsAsTheMacsList() async throws {
        let daemon = SyncDaemon(count: 1_500, perReply: 25)
        var step = 0
        daemon.beforeReply = { daemon in
            step += 1
            daemon.rename(daemon.order[(step * 37) % daemon.order.count], "busy \(step)")
            if step % 5 == 0 { daemon.insert(at: (step * 13) % daemon.order.count) }
            if step % 7 == 0 { daemon.close(daemon.order[(step * 11) % daemon.order.count]) }
            if step % 3 == 0 { daemon.move(daemon.order[(step * 17) % daemon.order.count], to: 0) }
        }
        let (list, load) = try await Self.read(daemon)
        daemon.beforeReply = nil
        try await Self.expectHeldAsTheMac(list, load, daemon)
        #expect(load.isComplete || load.wholeHeld)
        #expect(daemon.replies < 200, "\(daemon.replies) replies for 1,500 rows at 25 a reply")
    }

    /// A cold read under more churn than it reads (the bench, 2026-12-08: 20 changes a second on a
    /// relay, 139 s and 13.4 MB against the paged read's 44 s and 4.3 MB): each row is asked for once,
    /// so the read ends in about the replies the list takes; rows changed after they were read stay
    /// held stale, and the next read takes them.
    @Test func aColdReadUnderChurnAsksForEachRowOnce() async throws {
        let daemon = SyncDaemon(count: 1_500, perReply: 25)
        var step = 0
        daemon.beforeReply = { daemon in
            for _ in 0..<12 {
                step += 1
                daemon.rename(daemon.order[(step * 97) % daemon.order.count], "churn \(step)")
            }
        }
        daemon.startRead()
        let (list, load) = try await Self.read(daemon)
        daemon.beforeReply = nil
        // A row is asked again only when a reply left it out (`rest`): never once its row came.
        #expect(daemon.askedAgain == 0, "\(daemon.askedAgain) rows asked for again after they came, in one read")
        #expect(daemon.replies < 90, "\(daemon.replies) replies for 1,500 rows at 25 a reply")
        #expect(load.holdsStale, "rows renamed after they were read are held stale")
        try await Self.expectHeldAsTheMac(list, load, daemon)
    }

    /// A Mac that opens workspaces faster than the read settles (each `since` names new ones to read):
    /// the read ends after its chase rounds (``WorkspaceSync/syncChaseRounds``) on an order the Mac
    /// sent, whole, and the next delta brings the rest. Without the bound it chased them until its
    /// runaway bound threw.
    @Test func aReadUnderNewWorkspacesEndsAfterItsChaseRounds() async throws {
        let daemon = SyncDaemon(count: 300, perReply: 25)
        var step = 0
        daemon.beforeReply = { daemon in
            step += 1
            daemon.insert(at: (step * 31) % (daemon.order.count + 1))
            daemon.insert(at: (step * 7) % (daemon.order.count + 1))
        }
        let (list, load) = try await Self.read(daemon)
        daemon.beforeReply = nil
        #expect(daemon.replies < 60, "\(daemon.replies) replies for 300 rows at 25 a reply")
        #expect(load.wholeHeld)
        try await Self.expectHeldAsTheMac(list, load, daemon)
    }

    /// A held list whose cursor the Mac's ring no longer reaches (`too_old`) is read as pages, never
    /// row by row from nothing (the redesign of #77177: a cold load is pages).
    @Test func aHeldListTooOldForTheRingReadsPages() async throws {
        let daemon = SyncDaemon(count: 100, perReply: 10)
        let (_, held) = try await Self.read(daemon)
        daemon.rename(5, "after")
        daemon.floor = daemon.seq + 1
        let before = daemon.requests.count
        let result = try await WorkspaceSync.syncList(from: held) { daemon.answer($0) }
        guard case .needsPages = result else {
            Issue.record("a too-old held list was not sent to pages: \(result)")
            return
        }
        #expect(daemon.requests.count == before + 1, "rows were read by id after too_old")
    }

    /// A paged list is held at the cursor its first page carried: the next read is one `since` from
    /// there, and the rows changed during the pages come with it.
    @Test func aPagedListIsHeldAtItsFirstPagesCursor() async throws {
        let daemon = SyncDaemon(count: 40, perReply: 10)
        let rows = daemon.current.map { ["id": $0.id, "key": "k\($0.id)", "name": $0.name, "screens": [] as [Any]] as [String: Any] }
        let paged = try JSONSerialization.data(withJSONObject: ["ok": true, "data": [
            "registry_id": "reg", "epoch": daemon.epoch, "seq": daemon.seq, "workspaces": rows,
        ] as [String: Any]])
        let held = try #require(WorkspaceListLoad(paged: paged))
        #expect(held.isComplete && held.prefixCount == 40)
        daemon.rename(7, "during the pages")
        let (list, _) = try await Self.read(daemon, from: held)
        #expect(daemon.requests.count == 1, "one since")
        #expect(Self.rows(list).first { $0.id == 7 }?.name == "during the pages")
    }

    /// Warm: the list held at its cursor costs one short `since` for one rename, and one that
    /// finds nothing leaves the load's change count as it was.
    @Test func aHeldListReadsOnlyWhatChanged() async throws {
        let daemon = SyncDaemon(count: 1_500, perReply: 25)
        let (_, held) = try await Self.read(daemon)
        let (repliesBefore, bytesBefore) = (daemon.replies, daemon.bytes)
        daemon.rename(42, "one rename")
        let (list, after) = try await Self.read(daemon, from: held)
        #expect(daemon.replies - repliesBefore == 1, "one since")
        let warmBytes = daemon.bytes - bytesBefore
        #expect(warmBytes < bytesBefore / 10, "warm \(warmBytes) bytes vs cold \(bytesBefore)")
        #expect(Self.rows(list).first { $0.id == 42 }?.name == "one rename")
        #expect(Self.rows(list).map(\.id) == daemon.current.map(\.id))
        let (_, again) = try await Self.read(daemon, from: after)
        #expect(!again.dirty, "nothing changed past the cursor")
    }

    /// A held list whose Mac changed more rows than a `since` reply carries (2026-12-08 bench: a
    /// warm relay read under 20 changes a second showed nothing for 20 s): the rows past the
    /// reply's bound stay held, so the top is never shorter; they are read again, each once, and
    /// the list is whole only then, as the Mac has it.
    @Test func rowsChangedPastTheBoundStayHeldUntilReadAgain() async throws {
        let daemon = SyncDaemon(count: 100, perReply: 10)
        let (_, held) = try await Self.read(daemon)
        for id in 1...60 { daemon.rename(id, "renamed \(id)") }
        var load = held
        try load.apply(daemon.answer(Self.body(load.sinceParams)))
        #expect(load.prefixCount == 100, "the top stays whole: \(load.prefixCount)")
        #expect(load.staleIDs.count == 50 && !load.isComplete)
        let requestsBefore = daemon.requests.count
        let (list, after) = try await Self.read(daemon, from: held)
        let asked = daemon.requests.dropFirst(requestsBefore).flatMap { ($0["since"] as? [String: Any])?["ids"] as? [Int] ?? [] }
        #expect(Set(asked) == Set(11...60), "only the stale rows read again: \(Set(asked).count)")
        #expect(Self.rows(list).map(\.name) == daemon.current.map(\.name))
        #expect(after.isComplete && after.staleIDs.isEmpty)
    }

    /// Review of a69667ae: a stale row that leaves the order (made incognito: a remote view names
    /// it in no `removed`) no longer holds the read up; it goes, and the read completes.
    @Test func aStaleRowThatLeavesTheOrderDoesNotHoldTheReadUp() async throws {
        let daemon = SyncDaemon(count: 100, perReply: 10)
        let (_, held) = try await Self.read(daemon)
        for id in 1...40 { daemon.rename(id, "renamed \(id)") }
        var load = held
        try load.apply(daemon.answer(Self.body(load.sinceParams)))
        #expect(load.staleIDs.contains(35))
        // Hidden: out of the order, and in no `removed`.
        daemon.order.removeAll { $0 == 35 }
        daemon.seq += 1
        let (list, after) = try await Self.read(daemon, from: load)
        #expect(after.isComplete && !after.staleIDs.contains(35))
        #expect(!Self.rows(list).map(\.id).contains(35))
        #expect(Self.rows(list).map(\.name) == daemon.current.map(\.name))
    }

    /// Re-review of 60febcee: a rows reply at the seq of a `since` already applied may carry the
    /// order the Mac kept with an earlier read; it never moves the order back (no flicker).
    @Test func aRowsReplyAtTheSameSeqNeverMovesTheOrderBack() throws {
        let daemon = SyncDaemon(count: 10, perReply: 10)
        var load = WorkspaceListLoad()
        try load.apply(daemon.answer(Self.body(load.sinceParams)))
        let kept = daemon.answer(Self.body(load.rowsParams([3])))
        // Only the order moves; the cursor stays where it was.
        daemon.move(10, to: 0)
        daemon.seq -= 1
        try load.apply(daemon.answer(Self.body(load.sinceParams)))
        let moved = load.order
        #expect(moved.first == 10)
        try load.apply(kept, asked: [3])
        #expect(load.order == moved, "the older order came back: \(load.order.prefix(3))")
    }

    /// A stale row that leaves the order and comes back (hidden, then shown again) is read whole,
    /// as the Mac has it now, never the row held before it left.
    @Test func aStaleRowThatLeavesAndComesBackIsReadWhole() async throws {
        let daemon = SyncDaemon(count: 100, perReply: 10)
        let (_, held) = try await Self.read(daemon)
        for id in 1...40 { daemon.rename(id, "renamed \(id)") }
        var load = held
        try load.apply(daemon.answer(Self.body(load.sinceParams)))
        #expect(load.staleIDs.contains(35))
        daemon.order.removeAll { $0 == 35 }
        daemon.seq += 1
        try load.apply(daemon.answer(Self.body(load.sinceParams)))
        #expect(!load.heldIDs.contains(35) && !load.staleIDs.contains(35))
        // Shown again: no change names it, so it is read because it is not held.
        daemon.order.insert(35, at: 34)
        daemon.seq += 1
        let requestsBefore = daemon.requests.count
        let (list, after) = try await Self.read(daemon, from: load)
        let asked = daemon.requests.dropFirst(requestsBefore).flatMap { ($0["since"] as? [String: Any])?["ids"] as? [Int] ?? [] }
        #expect(asked.contains(35))
        #expect(Self.rows(list).first { $0.id == 35 }?.name == "renamed 35")
        #expect(Self.rows(list).map(\.id) == daemon.current.map(\.id))
        #expect(after.isComplete)
    }

    /// While rows not held at all are still to read, a stale row waits: it may change again, and
    /// the rows the person has never seen come first.
    @Test func rowsNeverHeldAreReadBeforeStaleOnes() throws {
        let daemon = SyncDaemon(count: 40, perReply: 5)
        var load = WorkspaceListLoad()
        try load.apply(daemon.answer(Self.body(load.sinceParams)))
        #expect(load.prefixCount == 5)
        try load.apply(daemon.answer(Self.body(load.rowsParams(Array(30...34)))), asked: Array(30...34))
        for id in Array(1...5) + Array(30...34) { daemon.rename(id, "renamed \(id)") }
        try load.apply(daemon.answer(Self.body(load.sinceParams)))
        // 1 through 5 came inline (the reply's five); 30 through 34 are stale, still held.
        #expect(load.staleIDs == Set(30...34))
        #expect(load.prefixCount == 5)
        let batch = load.nextBatch(limit: 8)
        #expect(batch == Array(6...13), "rows never held first: \(batch)")
    }

    @Test func anOldDaemonsWholeTreeIsTheList() async throws {
        let tree = try JSONSerialization.data(withJSONObject: ["ok": true, "data": [
            "registry_id": "reg", "workspace_revision": 3,
            "workspaces": [["id": 1, "key": "k1", "name": "one", "screens": [] as [Any]]],
        ] as [String: Any]])
        let result = try await WorkspaceSync.syncList(from: WorkspaceListLoad()) { _ in tree }
        guard case .whole(let whole) = result else {
            Issue.record("expected the whole tree")
            return
        }
        #expect(whole == tree)
    }

    /// The order's reply carries the first rows: a list from nothing shows its first screen after
    /// that one round trip.
    @Test func theFirstRowsComeWithTheOrder() async throws {
        let daemon = SyncDaemon(count: 100, perReply: 20)
        let shown = Shown()
        _ = try await Self.read(daemon, shown: shown)
        let first = try #require(shown.parts.first)
        #expect(Self.rows(first).map(\.id) == Array(1...20))
        let firstRequest = daemon.requests.first?["since"] as? [String: Any]
        #expect(firstRequest?["ids"] == nil, "the first request is the order")
    }

    /// The window starts at two requests out and grows while the throughput rises, never past its cap.
    @Test func theWindowGrowsWithTheLinkAndStopsAtItsCap() {
        let start = ContinuousClock.now
        var window = WorkspaceSync.SyncWindow(started: start)
        #expect(window.limit == 2)
        // A slow, long link: 300 ms round trips, 64 KiB replies arriving faster and faster.
        for i in 1...40 {
            let now = start + .milliseconds(300 + i * 40)
            window.reply(bytes: 65_536 * i, sent: now - .milliseconds(300), now: now)
        }
        #expect(window.limit > 2)
        #expect(window.limit <= WorkspaceSync.SyncWindow.cap)
    }

    /// The projection takes a synced list as it takes a whole tree.
    @Test func theProjectionTakesASyncedList() async throws {
        let daemon = SyncDaemon(count: 50, perReply: 9)
        let (list, _) = try await Self.read(daemon)
        let projection = WorkspaceProjection()
        let tree = try await projection.reset(snapshot: list, macID: "mac")
        #expect(tree.workspaces.count == 50)
        #expect(await projection.known != nil, "the synced list holds a tree revision for `known`")
    }

    struct Dropped: Error {}

    /// B1 of the #77177 review: the link drops two thirds of the way through a cold read. The next
    /// line resumes from what was read (its rows and cursor), and reads none of those rows again.
    @Test func aReadThatDropsMidwayResumesWithoutReadingItsRowsAgain() async throws {
        let daemon = SyncDaemon(count: 1_500, perReply: 25)
        let budget = Budget(40)
        var resumed: WorkspaceListLoad?
        do {
            _ = try await WorkspaceSync.syncList(from: WorkspaceListLoad()) { body in
                guard budget.take() else { throw Dropped() }
                return daemon.answer(body)
            }
            Issue.record("the read should have dropped")
        } catch let interrupted as WorkspaceSync.SyncInterrupted {
            #expect(interrupted.underlying is Dropped)
            resumed = interrupted.load
        }
        let held = try #require(resumed)
        let had = held.heldIDs
        #expect(had.count > 500, "\(had.count) rows read before the drop")
        #expect(held.asked.isEmpty && held.cursor != nil)
        let requestsBefore = daemon.requests.count
        let (list, _) = try await Self.read(daemon, from: held)
        let asked = daemon.requests.dropFirst(requestsBefore).flatMap { ($0["since"] as? [String: Any])?["ids"] as? [Int] ?? [] }
        #expect(Set(asked).isDisjoint(with: had), "\(Set(asked).intersection(had).count) rows read twice")
        #expect(Self.rows(list).map(\.id) == daemon.current.map(\.id))
    }

    /// B2: a group renamed on an idle Mac changes no row; the read still says the list changed.
    @Test func aGroupsOnlyChangeIsAChange() async throws {
        let daemon = SyncDaemon(count: 30, perReply: 30)
        let (_, held) = try await Self.read(daemon)
        daemon.groups = [["id": "g1", "name": "Renamed"]]
        daemon.seq += 1
        let (list, after) = try await Self.read(daemon, from: held)
        #expect(after.dirty)
        let data = try JSONSerialization.jsonObject(with: list) as! [String: Any]
        #expect((data["groups"] as? [[String: Any]])?.first?["name"] as? String == "Renamed")
    }

    /// N8: a rows reply read before the cursor's `since` (handed over out of order) may miss a change
    /// that `since` named: its row is never held as current. It is held stale (the row drawn, not
    /// a gap) and the next read reads it again, not this one: dropping it and asking again in the
    /// same read chased every `since` past the rows in flight, and a read under churn never ended
    /// (kit 48171807755).
    @Test func rowsReadBeforeTheCursorAreHeldStaleForTheNextRead() async throws {
        let daemon = SyncDaemon(count: 10, perReply: 3)
        var load = WorkspaceListLoad()
        try load.apply(daemon.answer(Self.body(load.sinceParams)))
        let early = daemon.answer(Self.body(load.rowsParams([5])))
        // A change after 5's read, which the `since` below names (6), moves the cursor past it.
        daemon.rename(6, "later")
        try load.apply(daemon.answer(Self.body(load.sinceParams)))
        try load.apply(early, asked: [5])
        #expect(load.heldIDs.contains(5) && load.staleIDs.contains(5), "the early read of 5 is held stale")
        let (list, _) = try await Self.read(daemon, from: load.resumable)
        #expect(Self.rows(list).map(\.name) == daemon.current.map(\.name), "the next read reads 5 again")
    }

    static func body(_ params: [String: Any]) -> Data {
        try! JSONSerialization.data(withJSONObject: params)
    }

    final class Budget: @unchecked Sendable {
        let lock = NSLock()
        var left: Int
        init(_ left: Int) { self.left = left }
        func take() -> Bool {
            lock.withLock {
                left -= 1
                return left >= 0
            }
        }
    }

    /// N3: the held list kept on disk. A relaunch (a new `HeldLists` over the same folder) seeds
    /// from it and asks `since`: one reply, the renamed row only, no row read by id.
    @Test func aRelaunchAsksOnlyForWhatChanged() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "held-lists-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let daemon = SyncDaemon(count: 1_500, perReply: 25)
        let (_, held) = try await Self.read(daemon)
        let before = WorkspaceSync.HeldLists(directory: folder)
        before.hold(held, for: "mac-1")
        before.flush()

        let relaunched = WorkspaceSync.HeldLists(directory: folder)
        let seed = try #require(relaunched.load(for: "mac-1"))
        #expect(seed.isComplete && seed.heldIDs.count == 1_500)
        daemon.rename(900, "after the relaunch")
        let (requests, replies) = (daemon.requests.count, daemon.replies)
        let (list, _) = try await Self.read(daemon, from: seed)
        #expect(daemon.replies - replies == 1, "one since")
        let byID = daemon.requests.dropFirst(requests).contains { ($0["since"] as? [String: Any])?["ids"] != nil }
        #expect(!byID, "no row read by id")
        #expect(Self.rows(list).first { $0.id == 900 }?.name == "after the relaunch")
        #expect(Self.rows(list).map(\.id) == daemon.current.map(\.id))

        // Another run of the Mac's daemon: the kept list is read again from the Mac, as pages.
        daemon.epoch = "e2"
        let again = try await WorkspaceSync.syncList(from: seed) { daemon.answer($0) }
        guard case .needsPages = again else {
            Issue.record("another daemon run's list was not read as pages")
            return
        }
        // A forgotten Mac leaves no file a relaunch would read.
        relaunched.forget("mac-1")
        relaunched.flush()
        #expect(WorkspaceSync.HeldLists(directory: folder).load(for: "mac-1") == nil)
    }

    static func folder() -> URL {
        FileManager.default.temporaryDirectory.appending(path: "held-lists-\(UUID().uuidString)")
    }

    /// Re-review blocker 1: sign-out while a write waits. No file comes back, and the next account
    /// starts the Mac cold (no cursor of the account before).
    @Test func signOutLeavesNoHeldListBehind() async throws {
        let folder = Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let daemon = SyncDaemon(count: 40, perReply: 40)
        let (_, held) = try await Self.read(daemon)
        let lists = WorkspaceSync.HeldLists(directory: folder)
        lists.hold(held, for: "mac-1")
        lists.flush()
        #expect(FileManager.default.fileExists(atPath: folder.appending(path: "mac_1.json").path))
        daemon.rename(3, "pending")
        let (_, newer) = try await Self.read(daemon, from: held)
        lists.hold(newer, for: "mac-1")  // a write scheduled, not yet run
        lists.removeAll()
        lists.settle()
        try await Task.sleep(for: .seconds(2.5))  // past the scheduled write
        lists.settle()
        #expect(!FileManager.default.fileExists(atPath: folder.appending(path: "mac_1.json").path), "a file came back")
        #expect(lists.load(for: "mac-1") == nil, "the next account starts cold")
        #expect(WorkspaceSync.HeldLists(directory: folder).load(for: "mac-1") == nil)
    }

    /// Re-review blocker 2: a workspace that leaves the Mac's order (closed, or hidden as
    /// incognito) is not written, and a complete load lets its row go.
    @Test func aWorkspaceThatLeavesTheOrderLeavesTheFile() async throws {
        let folder = Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let daemon = SyncDaemon(count: 20, perReply: 20)
        daemon.rename(7, "secret plan")
        let (_, held) = try await Self.read(daemon)
        // Hidden from the phone: the order leaves it out, and nothing more is said of it.
        daemon.order.removeAll { $0 == 7 }
        daemon.seq += 1
        let (_, after) = try await Self.read(daemon, from: held)
        #expect(after.rowCount == 19, "the hidden row is let go")
        let lists = WorkspaceSync.HeldLists(directory: folder)
        lists.hold(after, for: "mac-1")
        lists.flush()
        let written = try Data(contentsOf: folder.appending(path: "mac_1.json"))
        #expect(String(decoding: written, as: UTF8.self).range(of: "secret plan") == nil)
        // The file is not another Mac's.
        #expect(WorkspaceListLoad(encoded: written, macID: "mac-2") == nil)
        #expect(WorkspaceListLoad(encoded: written, macID: "mac-1") != nil)
    }

    /// A refresh that found nothing writes nothing (the cursor did not move).
    @Test func aHoldThatSaysNothingNewWritesNothing() async throws {
        let folder = Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let daemon = SyncDaemon(count: 10, perReply: 10)
        let (_, held) = try await Self.read(daemon)
        let lists = WorkspaceSync.HeldLists(directory: folder)
        lists.hold(held, for: "mac-1")
        lists.flush()
        let file = folder.appending(path: "mac_1.json")
        try FileManager.default.removeItem(at: file)
        let (_, same) = try await Self.read(daemon, from: held)
        lists.hold(same, for: "mac-1")
        lists.flush()
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    /// A sign-out right after a launch, before the folder is gone: a load in between does not bring
    /// the account before's file back.
    @Test func aLoadRightAfterSignOutReadsNothingOfTheAccountBefore() async throws {
        let folder = Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let daemon = SyncDaemon(count: 10, perReply: 10)
        let (_, held) = try await Self.read(daemon)
        let writer = WorkspaceSync.HeldLists(directory: folder)
        writer.hold(held, for: "mac-1")
        writer.flush()
        let lists = WorkspaceSync.HeldLists(directory: folder)
        lists.removeAll()
        // Its removal waits on the queue; no load, here or in another instance, reads it.
        #expect(lists.load(for: "mac-1") == nil)
        #expect(WorkspaceSync.HeldLists(directory: folder).load(for: "mac-1") == nil)
        #expect(!FileManager.default.fileExists(atPath: folder.appending(path: "mac_1.json").path))
        lists.settle()
        #expect(!FileManager.default.fileExists(atPath: folder.path))
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: folder.deletingLastPathComponent().path)
            .filter { $0.hasPrefix(".\(folder.lastPathComponent)-signed-out-") }
        #expect(leftovers.isEmpty, "the renamed folder is removed")
    }

    /// Review item 2: a resumed read that held more of the list's top is written, even with its
    /// cursor where it was.
    @Test func aResumedReadThatHoldsMoreIsWritten() async throws {
        let folder = Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let daemon = SyncDaemon(count: 200, perReply: 10)
        let budget = Budget(4)
        var partial: WorkspaceListLoad?
        do {
            _ = try await WorkspaceSync.syncList(from: WorkspaceListLoad()) { body in
                guard budget.take() else { throw Dropped() }
                return daemon.answer(body)
            }
        } catch let interrupted as WorkspaceSync.SyncInterrupted {
            partial = interrupted.load
        }
        let first = try #require(partial)
        let lists = WorkspaceSync.HeldLists(directory: folder)
        lists.hold(first, for: "mac-1")
        lists.flush()
        var more = first
        // The batch in the order's order (a Set's order is random: the reply's first rows may not
        // be the top's, gate run on 1612d182).
        let batch = more.nextBatch(limit: 10)
        try more.apply(daemon.answer(Self.body(more.rowsParams(batch))), asked: batch)
        #expect(more.cursor == first.cursor && more.prefixCount > first.prefixCount)
        lists.hold(more, for: "mac-1")
        lists.flush()
        let kept = try #require(WorkspaceSync.HeldLists(directory: folder).load(for: "mac-1"))
        #expect(kept.prefixCount == more.prefixCount)
    }
}
