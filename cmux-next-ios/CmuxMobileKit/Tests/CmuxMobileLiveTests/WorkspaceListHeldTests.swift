import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileLive

/// After the Mac's daemon restarted, the phone says which rows it holds and is sent the ones that
/// differ, not the list (`list-workspaces {have}`, `list-workspaces-have-v1`).
///
/// 2026-12-14, a pair on a 1.5 Mbit/s link, 1,004 workspaces: the daemon answered the phone's
/// place `since_stale` (its changes are kept in memory, and a restart numbers every screen, pane
/// and tab again), and the phone read all 1,004 rows, 651 to 656 KB in 13 pages. Each test of a
/// restart below fails without the change: it counts the pages the Mac was asked for.
@MainActor
@Suite(.serialized) struct WorkspaceListHeldTests {
    /// A restart that changed three rows, closed one and made one, and numbered every slot again:
    /// one `have`, no page, and the list is the Mac's. Then another restart: the rows whose
    /// numbers were set are said with the digests the Mac has for them now.
    @Test func aMacThatRestartedSendsOnlyWhatDiffersFromTheRowsHeld() async throws {
        let mac = CatchUpMac(workspaces: 300, digests: true)
        let first = CatchUpChannel(mac)
        let sync = WorkspaceSync(deviceID: "test", deviceName: "iPhone")
        let link = MockMacLink()
        await sync.bind(first, macID: "held-restart", owner: link)
        _ = try await sync.listNow()
        first.finish()
        let wholeReads = mac.snapshotsMade
        let pages = mac.pageRequests
        let pageBytes = mac.pageBytes

        mac.restart(renumbering: true)
        mac.rename(5, "after the restart")
        mac.rename(150, "one-fifty after it")
        mac.close(42)
        let made = mac.add("made after the restart")
        let second = CatchUpChannel(mac)
        await sync.bind(second, macID: "held-restart", owner: link)
        let tree = try await sync.listNow()

        #expect(second.setupAskedSince)
        #expect(mac.staleReplies == 1, "the place of another run was answered")
        #expect(mac.haveRequests == 1)
        #expect(mac.snapshotsMade == wholeReads, "the list was read whole after the restart")
        #expect(mac.pageRequests == pages, "the list was read as pages after the restart")
        #expect(mac.lastHave.changed == 3)
        #expect(mac.lastHave.removed == 1)
        #expect(mac.lastHave.renumbered == 297)
        #expect(tree.workspaces.map(\.id) == mac.keysInOrder)
        #expect(tree.workspaces.first { $0.id == CatchUpMac.key(5) }?.title == "after the restart")
        #expect(!tree.workspaces.contains { $0.id == CatchUpMac.key(42) })
        #expect(tree.workspaces.contains { $0.id == CatchUpMac.key(made) })
        #expect(mac.haveBytes * 4 < pageBytes, "the have took \(mac.haveBytes) bytes against \(pageBytes) for the pages")
        print("HELD-RESTART workspaces=300 pages_bytes=\(pageBytes) have_reply_bytes=\(mac.haveBytes)")

        // The place the have gave is this run's: the next list is a catch-up from it.
        mac.rename(6, "later")
        let asks = mac.sinceRequests
        let later = try await sync.listNow()
        #expect(mac.sinceRequests >= asks + 1)
        #expect(mac.haveRequests == 1)
        #expect(mac.pageRequests == pages)
        #expect(later.workspaces.first { $0.id == CatchUpMac.key(6) }?.title == "later")
        second.finish()

        // Once more: every row is held as the Mac has it now, numbers and digest.
        mac.restart(renumbering: true)
        let third = CatchUpChannel(mac)
        defer { third.finish() }
        await sync.bind(third, macID: "held-restart", owner: link)
        let again = try await sync.listNow()
        #expect(mac.haveRequests == 2)
        #expect(mac.pageRequests == pages)
        #expect(mac.lastHave.changed == 0, "a row whose numbers were set was not said with its digest")
        #expect(mac.lastHave.renumbered == 300)
        #expect(again.workspaces.map(\.id) == mac.keysInOrder)
        await sync.unbind()
    }

    /// A Mac whose daemon answers no `have` (an older build) is read whole after a restart, once.
    @Test func aMacThatAnswersNoHaveIsReadWhole() async throws {
        let mac = CatchUpMac(workspaces: 120)
        let first = CatchUpChannel(mac)
        let sync = WorkspaceSync(deviceID: "test", deviceName: "iPhone")
        let link = MockMacLink()
        await sync.bind(first, macID: "held-older", owner: link)
        _ = try await sync.listNow()
        first.finish()
        let before = mac.snapshotsMade
        mac.restart(renumbering: true)
        let second = CatchUpChannel(mac)
        defer { second.finish() }
        await sync.bind(second, macID: "held-older", owner: link)
        let tree = try await sync.listNow()
        #expect(mac.haveRequests == 0)
        #expect(mac.snapshotsMade == before + 1)
        #expect(tree.workspaces.map(\.id) == mac.keysInOrder)
        await sync.unbind()
    }

    /// The phone asks for digests with the second slim row, unless a developer switch is off.
    @Test func digestsAreAskedWithTheSecondSlimRow() throws {
        let name = "held-capabilities-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        #expect(WorkspaceSync.listCapabilities(defaults).contains("list-workspaces-row-digest-v1"))
        defaults.set("off", forKey: "devswitch.workspaces.have")
        #expect(!WorkspaceSync.listCapabilities(defaults).contains("list-workspaces-row-digest-v1"))
        defaults.removeObject(forKey: "devswitch.workspaces.have")
        defaults.set("v1", forKey: "devswitch.workspaces.slim")
        #expect(!WorkspaceSync.listCapabilities(defaults).contains("list-workspaces-row-digest-v1"))
    }

    // MARK: The rows after a have

    /// A reply to a `have`, to change and merge.
    @MainActor private struct Asked {
        let projection: WorkspaceProjection
        let have: WorkspaceProjection.Held
        let good: [String: Any]

        /// Whether `good` with `change` made to it is merged.
        func merged(_ change: (inout [String: Any]) -> Void) async throws -> Bool {
            var data: [String: Any] = good
            change(&data)
            let reply: Data = try JSONSerialization.data(withJSONObject: ["ok": true, "data": data])
            let caught: WorkspaceProjection.CaughtUp = await projection.caughtUp(holding: reply, asked: have)
            if case .stale = caught { return false }
            return true
        }
    }

    private static func same(_ one: [String: Any], _ other: [String: Any]) -> Bool {
        NSDictionary(dictionary: one).isEqual(to: other)
    }

    /// Changes the `renumbered` entries of a reply's data.
    private static func edit(_ data: inout [String: Any], _ change: (inout [[Int]]) -> Void) {
        var entries: [[Int]] = data["renumbered"] as? [[Int]] ?? []
        change(&entries)
        data["renumbered"] = entries
    }

    private func listed(_ mac: CatchUpMac) throws -> (reply: Data, rows: [[String: Any]]) {
        let data = mac.list(["snapshot": true, "limit": CatchUpMac.perPage])
        let rows = try #require(data["workspaces"] as? [[String: Any]])
        return (try JSONSerialization.data(withJSONObject: ["ok": true, "data": data]), rows)
    }

    private func answer(_ mac: CatchUpMac, _ have: WorkspaceProjection.Held) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["ok": true, "data": mac.list(["have": have.params, "limit": 80])])
    }

    private func rows(_ caught: WorkspaceProjection.CaughtUp) throws -> [[String: Any]] {
        guard case .whole(let data, _) = caught else {
            Issue.record("the have was not merged")
            return []
        }
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let fields = try #require(object["data"] as? [String: Any])
        return try #require(fields["workspaces"] as? [[String: Any]])
    }

    /// After a have, each row held is the row a fresh read gives, digest and all: nothing wrong,
    /// nothing missing, and the phone can say what it holds again.
    @Test func theRowsAfterAHaveAreTheRowsAFreshReadGives() async throws {
        let mac = CatchUpMac(workspaces: 40, digests: true)
        let projection = WorkspaceProjection()
        try await projection.reset(snapshot: try listed(mac).reply, macID: "held-rows")
        let have = try #require(await projection.have())
        #expect(have.ids == Array(0..<40))

        mac.restart(renumbering: true)
        mac.rename(3, "three")
        mac.close(8)
        let made = mac.add("made")
        mac.move(20, to: 0)
        let caught: WorkspaceProjection.CaughtUp = await projection.caughtUp(holding: try answer(mac, have), asked: have)
        let now: [[String: Any]] = try rows(caught)
        let fresh = try listed(mac).rows
        #expect(now.count == 40)
        #expect(now.map { $0["id"] as? Int } == fresh.map { $0["id"] as? Int })
        for (held, row) in zip(now, fresh) {
            let same: Bool = Self.same(held, row)
            #expect(same, "a row is not the Mac's")
        }
        let ids: [Int] = now.compactMap { $0["id"] as? Int }
        #expect(ids.contains(made))
        let zero: [String: Any] = try #require(now.first { $0["id"] as? Int == 0 })
        let screens: [[String: Any]] = try #require(zero["screens"] as? [[String: Any]])
        let screen: Int? = screens.first?["id"] as? Int
        #expect(screen == 10_000)
    }

    /// A row this phone changed itself (an event's title) is not the row the Mac's digest is of:
    /// it is not said, and comes whole. A have that names it from before is not merged.
    @Test func aRowThisPhoneChangedIsNotSaid() async throws {
        let mac = CatchUpMac(workspaces: 12, digests: true)
        let projection = WorkspaceProjection()
        try await projection.reset(snapshot: try listed(mac).reply, macID: "held-edited")
        let before = try #require(await projection.have())
        _ = try await projection.apply(.titleChanged(surface: 7, title: "typed here"), agents: AgentStates(), activity: [:])
        let have = try #require(await projection.have())
        #expect(have.ids == Array(0..<12).filter { $0 != 7 })

        mac.restart(renumbering: true)
        let caught = await projection.caughtUp(holding: try answer(mac, have), asked: have)
        let now = try rows(caught)
        #expect(mac.lastHave.changed == 1)
        let seven: [String: Any] = try #require(now.first { $0["id"] as? Int == 7 })
        let sameSeven: Bool = Self.same(seven, mac.rowNow(7))
        #expect(sameSeven)

        // Said before the event changed the row: the Mac left it out as held, and it is not.
        let late: WorkspaceProjection.CaughtUp = await projection.caughtUp(holding: try answer(mac, before), asked: before)
        guard case .stale = late else {
            Issue.record("a have that names a row changed since was merged")
            return
        }
    }

    /// A held row that is stale and that nothing vouches for is never kept: a row this phone
    /// changed has no digest, so the Mac must send it whole; a reply that lists it and does not
    /// (the answer to another `have`, or a Mac that took another row's digest for it) is not
    /// merged, and the list is read as pages.
    @Test func aStaleHeldRowTheMacDidNotSendIsNotKept() async throws {
        let mac = CatchUpMac(workspaces: 12, digests: true)
        let projection = WorkspaceProjection()
        try await projection.reset(snapshot: try listed(mac).reply, macID: "held-stale-row")
        let whole = try #require(await projection.have())
        _ = try await projection.apply(.titleChanged(surface: 7, title: "typed here"), agents: AgentStates(), activity: [:])
        let have = try #require(await projection.have())
        #expect(!have.ids.contains(7))
        mac.restart(renumbering: false)
        // The answer to a `have` that named every row but 7, from a Mac that lists 7 and sends
        // nothing for it: no row, no numbers.
        var data: [String: Any] = mac.list(["have": whole.params, "limit": 80])
        #expect(mac.lastHave.changed == 0)
        var numbers: [[Int]] = try #require(data["renumbered"] as? [[Int]])
        var ends: [Character] = Array(try #require(data["renumbered_h"] as? String))
        let at: Int = try #require(numbers.firstIndex { $0.first == 7 })
        numbers.remove(at: at)
        ends.removeSubrange(at * 8..<(at + 1) * 8)
        data["renumbered"] = numbers
        data["renumbered_h"] = String(ends)
        let reply: Data = try JSONSerialization.data(withJSONObject: ["ok": true, "data": data])
        let caught: WorkspaceProjection.CaughtUp = await projection.caughtUp(holding: reply, asked: have)
        guard case .stale = caught else {
            Issue.record("a row this phone changed stayed as it made it")
            return
        }
    }

    /// A reply that does not add up is not merged: the list is read as pages.
    @Test func aReplyThatDoesNotAddUpIsNotMerged() async throws {
        let mac = CatchUpMac(workspaces: 12, digests: true)
        let projection = WorkspaceProjection()
        try await projection.reset(snapshot: try listed(mac).reply, macID: "held-refused")
        let have = try #require(await projection.have())
        mac.restart(renumbering: true)
        let good = mac.list(["have": have.params, "limit": 80])
        let asked = Asked(projection: projection, have: have, good: good)
        let goodTook: Bool = try await asked.merged { _ in }
        #expect(goodTook)
        var took: Bool = try await asked.merged { $0["held"] = nil }
        #expect(!took, "a catch-up of another kind")
        took = try await asked.merged { $0["order"] = nil }
        #expect(!took, "no order")
        took = try await asked.merged { $0["epoch"] = nil }
        #expect(!took, "no place")
        took = try await asked.merged { $0["renumbered_h"] = "abcd" }
        #expect(!took, "digests that do not pair with the rows")
        took = try await asked.merged { data in Self.edit(&data) { $0[0].removeLast() } }
        #expect(!took, "a number short")
        took = try await asked.merged { data in Self.edit(&data) { $0[0].append(9) } }
        #expect(!took, "a number too many")
        took = try await asked.merged { data in Self.edit(&data) { $0[0][0] = 9_999 } }
        #expect(!took, "a row this phone does not hold")
        took = try await asked.merged { $0["renumbered"] = "all" }
        #expect(!took, "numbers that are not numbers")
        let other = WorkspaceProjection.Held(ids: Array(have.ids.dropFirst()), digests: Array(have.digests.dropFirst()))
        let reply = try JSONSerialization.data(withJSONObject: ["ok": true, "data": good])
        let unnamed: WorkspaceProjection.CaughtUp = await projection.caughtUp(holding: reply, asked: other)
        guard case .stale = unnamed else {
            Issue.record("numbers for a row the have did not name were set")
            return
        }
    }

    /// The slot places and their order are the daemon's (`visit_slots`, cmux-tui
    /// `tree_wire/row_digest.rs`): its test `the_slot_places_are_the_ones_a_client_sets` reads the
    /// same two rows. A number anywhere else (`unread_count`, `focused_at`, `active_tab`, the
    /// row's own `id`) stays.
    @Test func theSlotPlacesAreTheDaemons() throws {
        let before = try #require(try JSONSerialization.jsonObject(with: Data(Self.slotsBefore.utf8)) as? [String: Any])
        let after = try #require(try JSONSerialization.jsonObject(with: Data(Self.slotsAfter.utf8)) as? [String: Any])
        let numbers: [Int] = Array(101...120)
        let set: [String: Any] = try #require(WorkspaceProjection.renumbered(before, to: numbers[...]))
        let same: Bool = Self.same(set, after)
        #expect(same)
        let short: [String: Any]? = WorkspaceProjection.renumbered(before, to: numbers.dropLast())
        #expect(short == nil, "a number short")
        let long: [Int] = numbers + [121]
        let over: [String: Any]? = WorkspaceProjection.renumbered(before, to: long[...])
        #expect(over == nil, "a number too many")
    }

    static let slotsBefore = #"""
    {"id":9,"h":"x","unread_count":3,"screens":[{"id":1,"active":true,"active_pane":2,"zoomed_pane":3,"layout":{"type":"split","split":4,"dir":"h","ratio":0.5,"a":{"type":"leaf","pane":5},"b":{"type":"stack","panes":[6,7],"expanded":8}},"columns":[{"id":9,"layout":{"type":"leaf","pane":10},"rows":[{"id":11,"layout":{"type":"leaf","pane":12}}]}],"panes":[{"id":13,"active_tab":0,"focused_at":13,"tabs":[{"surface":14,"kind":"pty","title":"a"},{"surface":15,"kind":"pty"}]},{"id":16,"tabs":[]}]},{"id":17,"active_pane":18,"zoomed_pane":null,"layout":null,"panes":[{"id":19,"tabs":[{"surface":20}]}]}]}
    """#
    static let slotsAfter = #"""
    {"id":9,"h":"x","unread_count":3,"screens":[{"id":101,"active":true,"active_pane":102,"zoomed_pane":103,"layout":{"type":"split","split":104,"dir":"h","ratio":0.5,"a":{"type":"leaf","pane":105},"b":{"type":"stack","panes":[106,107],"expanded":108}},"columns":[{"id":109,"layout":{"type":"leaf","pane":110},"rows":[{"id":111,"layout":{"type":"leaf","pane":112}}]}],"panes":[{"id":113,"active_tab":0,"focused_at":13,"tabs":[{"surface":114,"kind":"pty","title":"a"},{"surface":115,"kind":"pty"}]},{"id":116,"tabs":[]}]},{"id":117,"active_pane":118,"zoomed_pane":null,"layout":null,"panes":[{"id":119,"tabs":[{"surface":120}]}]}]}
    """#
}
