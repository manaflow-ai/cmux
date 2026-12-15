import CmuxMobileModel
import Foundation
import Testing
@testable import CmuxMobileWorkspaces

/// A busy Mac changes a few rows of a long list every frame (a spinner in a title, an agent
/// starting or stopping). The Workspaces inbox updated those rows alone? Before, every change of
/// the store built the whole inbox (filters, statuses, a sort and maps of every row): O(rows) on
/// the main thread per event, 500 rows read for one changed title (WS-10).
@MainActor
@Suite struct WorkspaceInboxPatchTests {
    static let now = Date(timeIntervalSince1970: 2_000_000_000)
    static let macs = [
        MacDevice(id: "m1", name: "Mac Studio", isOnline: true),
        MacDevice(id: "m2", name: "MacBook Pro", isOnline: true),
        MacDevice(id: "m3", name: "Mac mini", isOnline: false),
    ]

    static func rows(_ count: Int, macOrder: Bool = false, macs: [String] = ["m1", "m2"]) -> [Workspace] {
        (0..<count).map { index in
            var ws = Workspace(id: "w\(index)", macID: macs[index % macs.count], title: "agent \(index)",
                               directory: "~/src/p\(index % 7)", tabs: [],
                               lastActivityAt: now.addingTimeInterval(-Double(index * 13 % 997)),
                               isWorking: index % 5 == 0, focusOrder: index % 3)
            if macOrder { ws.sidebarIndex = index / macs.count }
            return ws
        }
    }

    static func store(_ rows: [Workspace]) -> AppStore {
        let store = AppStore.mock(now: now)
        store.workspaces = rows
        return store
    }

    /// The input the Workspaces list gives the memo for `store` now.
    static func input(_ store: AppStore, _ memo: WorkspaceInbox.Memo, scope: MacScope = .all, query: String = "",
                      macs: [MacDevice] = macs) -> WorkspaceInbox.Memo.Input {
        let changed = memo.revision.flatMap { since in store.rowsChanged(since: since).map { (since, $0) } }
        return WorkspaceInbox.Memo.Input(scope: scope, macs: macs, workspaces: store.workspaces,
                                         workspacesRevision: store.workspacesRevision, query: query, changedRows: changed)
    }

    /// One changed row in a 500-row list: the inbox reads that row, builds nothing whole, and is
    /// the inbox a whole build makes.
    @Test func oneChangedRowReadsOneRowOf500() {
        let store = Self.store(Self.rows(500))
        let memo = WorkspaceInbox.Memo()
        _ = memo.inbox(Self.input(store, memo))
        let whole = memo.wholeBuilds, read = memo.rowsEvaluated
        var row = store.workspaces[250]
        row.title = "agent 250 (spinner)"
        store.updateWorkspaces(macID: row.macID, rows: [row])
        let inbox = memo.inbox(Self.input(store, memo))
        #expect(memo.wholeBuilds == whole, "a changed title built the whole inbox")
        #expect(memo.rowsEvaluated - read == 1, "rows read for one changed row: \(memo.rowsEvaluated - read)")
        #expect(memo.lastPatchedRows == ["w250"], "the row kept its place: the list redraws it alone")
        #expect(inbox == WorkspaceInbox(scope: .all, macs: Self.macs, workspaces: store.workspaces))
    }

    /// An active workspace jumps to the top (newer activity): an update with one move, reading
    /// one row, not a whole build.
    @Test func aRowJumpingToTheTopIsAnUpdateWithOneMove() {
        let store = Self.store(Self.rows(500))
        let memo = WorkspaceInbox.Memo()
        _ = memo.inbox(Self.input(store, memo))
        let whole = memo.wholeBuilds, read = memo.rowsEvaluated
        var row = store.workspaces[400]
        row.lastActivityAt = Self.now.addingTimeInterval(60)
        row.isWorking.toggle()
        store.updateWorkspaces(macID: row.macID, rows: [row])
        let inbox = memo.inbox(Self.input(store, memo))
        #expect(memo.wholeBuilds == whole)
        #expect(memo.rowsEvaluated - read == 1)
        #expect(memo.lastPatch?.moved == true)
        #expect(inbox.recent.first?.id == "w400")
        #expect(inbox == WorkspaceInbox(scope: .all, macs: Self.macs, workspaces: store.workspaces))
    }

    /// The same through the store's whole-list setter (a Mac's whole list, rows changed in place).
    @Test func aWholeListWithRowsChangedInPlaceReadsThoseRows() {
        let store = Self.store(Self.rows(500))
        let memo = WorkspaceInbox.Memo()
        _ = memo.inbox(Self.input(store, memo))
        let read = memo.rowsEvaluated
        var next = store.workspaces
        next[3].isWorking.toggle()
        next[410].needsAttention = true
        store.workspaces = next
        let inbox = memo.inbox(Self.input(store, memo))
        #expect(memo.rowsEvaluated - read == 2)
        #expect(inbox.needsYou.map(\.id) == ["w410"])
        #expect(inbox == WorkspaceInbox(scope: .all, macs: Self.macs, workspaces: store.workspaces))
    }

    /// A busy Mac in its own sidebar order: an agent's title spinner stamps its row's activity
    /// time on every tick, and a new time does not move a row the Mac places. The row updates in
    /// place: before, each tick built the whole inbox (and the list's model) once a display frame,
    /// 23% of the main thread at rest with 664 rows under a busy Mac (perf loop, 2026-12-04).
    @Test func aNewActivityTimeKeepsAMacOrderedRowInPlace() {
        let store = Self.store(Self.rows(500, macOrder: true))
        let memo = WorkspaceInbox.Memo()
        _ = memo.inbox(Self.input(store, memo))
        let whole = memo.wholeBuilds, read = memo.rowsEvaluated
        var row = store.workspaces[250]
        row.lastActivityAt = Self.now.addingTimeInterval(60)
        row.title = "codex: refactor the dialer (spinner)"
        store.updateWorkspaces(macID: row.macID, rows: [row])
        let inbox = memo.inbox(Self.input(store, memo))
        #expect(memo.wholeBuilds == whole, "a Mac-ordered row's new activity time built the whole inbox")
        #expect(memo.rowsEvaluated - read == 1)
        #expect(memo.lastPatchedRows == ["w250"], "the row kept its place: the list redraws it alone")
        #expect(inbox == WorkspaceInbox(scope: .all, macs: Self.macs, workspaces: store.workspaces))
        // A move in the Mac's own order still builds whole.
        var moved = store.workspaces[10]
        moved.sidebarIndex = 400
        store.updateWorkspaces(macID: moved.macID, rows: [moved])
        let reordered = memo.inbox(Self.input(store, memo))
        #expect(memo.wholeBuilds == whole + 1)
        #expect(reordered == WorkspaceInbox(scope: .all, macs: Self.macs, workspaces: store.workspaces))
    }

    /// Beside a Mac in its own order, an older Mac's rows (no sidebar place) sort by time after
    /// the placed ones: one of them moving up by its time is an update with a move, not a whole build.
    @Test func anUnplacedRowMovesByTimeBesideAMacOrder() {
        var rows = Self.rows(300, macOrder: true)
        for i in rows.indices where rows[i].macID == "m2" { rows[i].sidebarIndex = nil }
        let store = Self.store(rows)
        let memo = WorkspaceInbox.Memo()
        _ = memo.inbox(Self.input(store, memo))
        let whole = memo.wholeBuilds
        var row = store.workspaces[201]
        #expect(row.macID == "m2" && row.sidebarIndex == nil)
        row.lastActivityAt = Self.now.addingTimeInterval(60)
        store.updateWorkspaces(macID: row.macID, rows: [row])
        let inbox = memo.inbox(Self.input(store, memo))
        #expect(memo.wholeBuilds == whole, "an unplaced row's move built the whole inbox")
        #expect(memo.lastPatch?.moved == true)
        #expect(inbox.recent.first { $0.sidebarIndex == nil }?.id == "w201")
        #expect(inbox == WorkspaceInbox(scope: .all, macs: Self.macs, workspaces: store.workspaces))
    }

    /// Rows coming or going, an offline Mac's row, a new search or a reorder in the Mac's own
    /// order still build the inbox whole.
    @Test func otherChangesBuildWhole() {
        let store = Self.store(Self.rows(40, macs: ["m1", "m2", "m3"]))
        let memo = WorkspaceInbox.Memo()
        _ = memo.inbox(Self.input(store, memo))
        var whole = memo.wholeBuilds
        store.workspaces.removeLast()
        _ = memo.inbox(Self.input(store, memo))
        #expect(memo.wholeBuilds == whole + 1, "a removed row")
        whole = memo.wholeBuilds
        var offline = store.workspaces[2]
        #expect(offline.macID == "m3")
        offline.title = "asleep"
        store.updateWorkspaces(macID: "m3", rows: [offline])
        let inbox = memo.inbox(Self.input(store, memo))
        #expect(memo.wholeBuilds == whole + 1, "an offline Mac's row (its fold)")
        #expect(inbox == WorkspaceInbox(scope: .all, macs: Self.macs, workspaces: store.workspaces))
        whole = memo.wholeBuilds
        _ = memo.inbox(Self.input(store, memo, query: "agent 1"))
        #expect(memo.wholeBuilds == whole + 1, "a new search")
    }

    /// A small deterministic generator (the same rounds on every run).
    struct Generator {
        var state: UInt64
        mutating func next(_ bound: Int) -> Int {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int((state >> 33) % UInt64(bound))
        }
    }

    struct Case: CustomTestStringConvertible, Sendable {
        var name: String
        var scope: MacScope
        var query: String
        var macOrder: Bool
        /// Macs whose rows carry no sidebar place (an older Mac beside one in its own order).
        var unplaced: [String] = []
        var testDescription: String { name }
    }

    nonisolated static let cases = [
        Case(name: "all, newest first", scope: .all, query: "", macOrder: false),
        Case(name: "search", scope: .all, query: "agent 1", macOrder: false),
        Case(name: "one Mac", scope: .mac("m1"), query: "", macOrder: false),
        Case(name: "Mac order", scope: .all, query: "", macOrder: true),
        Case(name: "Mac order beside unplaced rows", scope: .all, query: "", macOrder: true, unplaced: ["m2"]),
    ]

    /// 400 random live changes (activity that moves a row, an agent asking or answering, a
    /// working flag, a title, a pin, through either store path): after each one the updated inbox
    /// is exactly the inbox a whole build makes.
    @Test(arguments: cases) func everyUpdateIsTheWholeBuild(_ c: Case) {
        var rows = Self.rows(90, macOrder: c.macOrder, macs: ["m1", "m2", "m3"])
        for i in rows.indices where c.unplaced.contains(rows[i].macID) { rows[i].sidebarIndex = nil }
        let store = Self.store(rows)
        let memo = WorkspaceInbox.Memo()
        _ = memo.inbox(Self.input(store, memo, scope: c.scope, query: c.query))
        var random = Generator(state: 7)
        for round in 0..<400 {
            let count = 1 + random.next(3)
            var changed: [Workspace] = []
            for _ in 0..<count {
                var row = store.workspaces[random.next(store.workspaces.count)]
                guard !changed.contains(where: { $0.id == row.id }) else { continue }
                switch random.next(6) {
                case 0: row.lastActivityAt = Self.now.addingTimeInterval(Double(round))
                case 1: row.needsAttention.toggle()
                case 2: row.isWorking.toggle()
                case 3: row.title = "agent \(random.next(200)) r\(round)"
                case 4:
                    row.isPinned.toggle()
                    row.pinIndex = row.isPinned ? random.next(4) : nil
                default: row.focusOrder = random.next(5)
                }
                changed.append(row)
            }
            if random.next(2) == 0 {
                for macID in Set(changed.map(\.macID)) {
                    store.updateWorkspaces(macID: macID, rows: changed.filter { $0.macID == macID })
                }
            } else {
                var next = store.workspaces
                for row in changed { if let i = next.firstIndex(where: { $0.id == row.id }) { next[i] = row } }
                store.workspaces = next
            }
            let inbox = memo.inbox(Self.input(store, memo, scope: c.scope, query: c.query))
            let whole = WorkspaceInbox(scope: c.scope, macs: Self.macs, workspaces: store.workspaces, query: c.query)
            #expect(inbox == whole, "round \(round): the updated inbox differs from a whole build")
            if inbox != whole { return }
        }
        #expect(memo.patches > 0, "no update was patched (\(memo.wholeBuilds) whole builds)")
    }

    /// Collapse Workspace Group: a tap folds every member's group in place (same group id, rows in
    /// their places), on this phone only. The group's header and the rows it hides read the
    /// section's group, so the inbox must carry the fold there too: an update that only swapped
    /// the member rows left the header on its old fold, and the tap did nothing (2026-12-03).
    @Test func aGroupFoldShowsInItsSection() {
        let group = MacWorkspaceGroup(id: "g1", name: "Ship", color: "green")
        var rows = Self.rows(6, macOrder: true, macs: ["m1"])
        for index in 1...3 { rows[index].group = group }
        let store = Self.store(rows)
        let memo = WorkspaceInbox.Memo()
        func section(_ inbox: WorkspaceInbox) -> RecentSection? { inbox.recentSections.first { $0.group?.id == "g1" } }
        #expect(section(memo.inbox(Self.input(store, memo)))?.group?.isCollapsed == false)

        // The tap: each member's group folds in place (WorkspaceCreator.setGroupCollapsed).
        store.setGroupCollapsed("g1", on: "m1", true)
        var inbox = memo.inbox(Self.input(store, memo))
        #expect(section(inbox)?.group?.isCollapsed == true, "the header still shows the group open")
        #expect(inbox == WorkspaceInbox(scope: .all, macs: Self.macs, workspaces: store.workspaces))

        // A live update from the Mac (a member's title, the group open as the Mac holds it): still
        // folded, since the phone's fold is its own.
        var live = store.workspaces.filter { $0.group?.id == "g1" }
        live[0].title = "agent 1 (spinner)"
        for index in live.indices { live[index].group?.isCollapsed = false }
        store.updateWorkspaces(macID: "m1", rows: live)
        inbox = memo.inbox(Self.input(store, memo))
        #expect(section(inbox)?.group?.isCollapsed == true, "a live update opened the group")
        #expect(inbox.workspace("w1")?.title == "agent 1 (spinner)")

        // Expand on the phone.
        store.setGroupCollapsed("g1", on: "m1", false)
        inbox = memo.inbox(Self.input(store, memo))
        #expect(section(inbox)?.group?.isCollapsed == false, "the header still shows the group folded")
        #expect(inbox == WorkspaceInbox(scope: .all, macs: Self.macs, workspaces: store.workspaces))

        // A rename and a color from the Mac show on the header the same way.
        var next = store.workspaces
        for index in next.indices where next[index].group?.id == "g1" {
            next[index].group?.name = "Shipped"
            next[index].group?.color = "red"
        }
        store.workspaces = next
        inbox = memo.inbox(Self.input(store, memo))
        #expect(section(inbox)?.group?.name == "Shipped" && section(inbox)?.group?.color == "red")
    }

    /// The Mac folds or opens a group in its own sidebar: the phone's section keeps the phone's
    /// fold, through the live path (`updateWorkspaces`, the inbox's patch) and the whole list
    /// alike. The two are views of the same data (Aziz, 2026-12-04).
    @Test func aMacFoldLeavesThePhonesSectionAlone() {
        let group = MacWorkspaceGroup(id: "g1", name: "Ship", color: "green")
        var rows = Self.rows(6, macOrder: true, macs: ["m1"])
        for index in 1...3 { rows[index].group = group }
        let store = Self.store(rows)
        let memo = WorkspaceInbox.Memo()
        func section(_ inbox: WorkspaceInbox) -> RecentSection? { inbox.recentSections.first { $0.group?.id == "g1" } }
        _ = memo.inbox(Self.input(store, memo))
        let wholeBefore = memo.wholeBuilds

        // The Mac folds it: a live update of every member, nothing else changed.
        var live = store.workspaces.filter { $0.group?.id == "g1" }
        for index in live.indices { live[index].group?.isCollapsed = true }
        store.updateWorkspaces(macID: "m1", rows: live)
        var inbox = memo.inbox(Self.input(store, memo))
        #expect(section(inbox)?.group?.isCollapsed == false, "the Mac's fold folded the phone's section")
        #expect(store.workspaces.allSatisfy { $0.group?.isCollapsed != true })
        #expect(memo.wholeBuilds == wholeBefore, "a fold made on the Mac rebuilt the phone's list")

        // The phone folds it, then the Mac's whole list arrives with the group open.
        store.setGroupCollapsed("g1", on: "m1", true)
        var next = store.workspaces
        for index in next.indices where next[index].group?.id == "g1" { next[index].group?.isCollapsed = false }
        store.replaceWorkspaces(macID: "m1", with: next)
        inbox = memo.inbox(Self.input(store, memo))
        #expect(section(inbox)?.group?.isCollapsed == true, "the Mac's open group opened the phone's")
    }

    /// Two changes before the list reads the inbox (two publications in one pass): both rows.
    @Test func changesSinceTheLastInboxAreAllUpdated() {
        let store = Self.store(Self.rows(200))
        let memo = WorkspaceInbox.Memo()
        _ = memo.inbox(Self.input(store, memo))
        var a = store.workspaces[10], b = store.workspaces[11]
        a.title = "a"
        b.title = "b"
        store.updateWorkspaces(macID: a.macID, rows: [a])
        store.updateWorkspaces(macID: b.macID, rows: [b])
        let whole = memo.wholeBuilds
        let inbox = memo.inbox(Self.input(store, memo))
        #expect(memo.wholeBuilds == whole)
        #expect(inbox.workspace("w10")?.title == "a")
        #expect(inbox.workspace("w11")?.title == "b")
        #expect(inbox == WorkspaceInbox(scope: .all, macs: Self.macs, workspaces: store.workspaces))
    }

    /// A busy Mac changes dozens of rows in one frame (40 agents' spinners): one update writes
    /// them all, in every list they are in, and is the inbox a whole build makes. Each changed row
    /// was found by its own scan of the list before: rows changed x rows listed per update.
    @Test(arguments: [false, true]) func manyRowsChangedAtOnceAreOneUpdate(_ macOrder: Bool) {
        var rows = Self.rows(600, macOrder: macOrder)
        for index in stride(from: 0, to: 600, by: 50) { rows[index].isPinned = true; rows[index].pinIndex = index }
        let store = Self.store(rows)
        let memo = WorkspaceInbox.Memo()
        _ = memo.inbox(Self.input(store, memo))
        let whole = memo.wholeBuilds, read = memo.rowsEvaluated
        var changed: [String: [Workspace]] = [:]
        for index in stride(from: 0, to: 600, by: 15) {
            var row = store.workspaces[index]
            row.title = "agent \(index) (spinner)"
            changed[row.macID, default: []].append(row)
        }
        // One Mac's rows in one write, as a frame's publication is.
        let mac = "m1"
        store.updateWorkspaces(macID: mac, rows: changed[mac] ?? [])
        let ids = Set((changed[mac] ?? []).map(\.id))
        let inbox = memo.inbox(Self.input(store, memo))
        #expect(ids.count == 20)
        #expect(memo.wholeBuilds == whole, "rows changed in place built the whole inbox")
        #expect(memo.rowsEvaluated - read == ids.count)
        #expect(memo.lastPatchedRows == ids, "every row kept its place: the list redraws those alone")
        #expect(inbox == WorkspaceInbox(scope: .all, macs: Self.macs, workspaces: store.workspaces))
        for id in ids { #expect(inbox.workspace(id)?.title.hasSuffix("(spinner)") == true) }
        // The next update starts from this one (the memo holds the updated inbox, not a copy).
        var again = store.workspaces[30]
        again.title = "agent 30 (next)"
        store.updateWorkspaces(macID: again.macID, rows: [again])
        let next = memo.inbox(Self.input(store, memo))
        #expect(memo.wholeBuilds == whole)
        #expect(next == WorkspaceInbox(scope: .all, macs: Self.macs, workspaces: store.workspaces))
    }
}
