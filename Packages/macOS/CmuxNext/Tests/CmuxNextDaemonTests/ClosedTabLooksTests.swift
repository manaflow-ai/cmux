import Foundation
import Testing
@testable import CmuxNextDaemon

/// What the store keeps of a tab the person closes, and what a reopen does with it (`ClosedTabLook`,
/// tab-close/reopen-in-turn).
///
/// 2026-12-08: Reopen Closed Tab showed nothing until the daemon answered, and its tab then arrived with its address
/// as its title. The daemon's closed record names the tab's pane, kind and address, not its title or its id. The
/// store keeps the closed tab's last record; a reopen shows a stand-in made from it; the daemon reopens the tab
/// under its own id, so its `tab-added` is the stand-in's tab by identity and takes its place in that apply, with
/// the title the tab closed with.
///
/// The store only: one pane of three tabs, the daemon a list of snapshots and events the row gives. The stand-in is
/// the record `ProvisionalTab.browser(_:)` makes, as `ReopenedTabCommand` (another module) makes it.
@MainActor
struct ClosedTabLooksTests {
    private static let pane = PaneID(rawValue: 3), paneResource = ResourceID(rawValue: "pane_3")
    private static let first = SurfaceID(rawValue: 4), page = SurfaceID(rawValue: 5), notes = SurfaceID(rawValue: 6)
    private static let pageTab = ResourceID(rawValue: "tab_5"), address = "https://example.com/a"

    private static func tree(afterTheClose closed: Bool = false, _ tabs: [TabSnapshot]) -> DaemonTree {
        let workspace = WorkspaceSnapshot(
            id: WorkspaceHandle(rawValue: 1), key: WorkspaceKey(rawValue: "00000000-0000-4000-8000-000000000001"), name: "1",
            screens: [ScreenSnapshot(id: ScreenID(rawValue: 2), active: true, activePane: pane, layout: .leaf(pane),
                                     panes: [PaneSnapshot(id: pane, resourceID: paneResource, tabs: tabs)])])
        return closed ? DaemonTree(workspaceRevision: 2, workspaces: [workspace]) : DaemonTree(workspaceRevision: 1, workspaces: [workspace])
    }

    private static func tab(_ surface: SurfaceID) -> TabSnapshot {
        switch surface {
        case page: TabSnapshot(surface: page, tabResourceID: pageTab, kind: .browser, title: "Example A", url: address,
                               browserRenderer: "frontend", browserEngine: "cef")
        case notes: TabSnapshot(surface: notes, tabResourceID: ResourceID(rawValue: "tab_6"), kind: .pty, title: "notes")
        default: TabSnapshot(surface: surface, tabResourceID: ResourceID(rawValue: "tab_\(surface.rawValue)"), kind: .pty, title: "~")
        }
    }

    /// A store that lists the three tabs.
    private static func store() -> DaemonStore {
        let store = DaemonStore()
        store.apply(snapshot: tree([tab(first), tab(page), tab(notes)]))
        return store
    }

    private static func tabs(_ store: DaemonStore) throws -> [SurfaceID] { try #require(store.pane(pane), "the store has no pane").tabs.map(\.surface) }

    /// The daemon's closed item of a browser tab at `url` closed in the pane `in`.
    private static func item(url: String = address, in closedIn: ResourceID = paneResource, at closedAtMs: UInt64 = 0) -> ClosedItem {
        ClosedItem(id: "closed_1", kind: .tab, paneID: closedIn, index: 1, closedAtMs: closedAtMs,
                   screens: [ClosedItem.Screen(tabs: [ClosedItem.Tab(kind: "browser", url: url)])])
    }

    /// The reopened tab as the daemon lists it: under the id `id`, on a new surface, with no title.
    private static func reopened(as id: ResourceID, on surface: SurfaceID, sequence: UInt64) -> DaemonEventEnvelope {
        let entity = TabSnapshot(surface: surface, tabResourceID: id, kind: .browser, url: address, browserRenderer: "frontend", browserEngine: "cef")
        return DaemonEventEnvelope(sequence: sequence, event: .tabAdded(TabDelta(
            workspace: WorkspaceHandle(rawValue: 1), screen: ScreenID(rawValue: 2), pane: pane, surface: surface,
            index: 1, entity: entity, clientTransactionID: nil)))
    }

    /// The page tab closed and gone from the daemon's list, and a reopen's stand-in of its kept record shown.
    private static func reopening(_ store: DaemonStore) throws -> (standIn: ProvisionalTab, transaction: ClientTransactionID) {
        try #require(store.intendClose([page]) != nil, "setup: the close found no tab")
        store.apply(snapshot: tree(afterTheClose: true, [tab(first), tab(notes)]))
        let look = try #require(store.closedLook(of: item()), "setup: the store kept no record of the closed tab")
        let standIn = ProvisionalTab(), transaction = ClientTransactionID.generate()
        var record = standIn.browser(address)
        record.title = look.snapshot.title
        store.intend(.createTab(pane: pane, provisional: record), transaction: transaction)
        store.reopens(look, by: transaction)
        let listed = try tabs(store)
        try #require(listed == [first, notes, standIn.surface], "setup: the stand-in is not in the pane: \(listed)")
        return (standIn, transaction)
    }

    @Test func aClosedTabsRecordIsFoundByItsItem() throws {
        let store = Self.store()
        try #require(store.intendClose([Self.page]) != nil, "setup: the close found no tab")
        let look = try #require(store.closedLook(of: Self.item()), "the store kept no record of the closed tab")
        #expect(look.tab == Self.pageTab)
        #expect(look.snapshot.title == "Example A", "the kept title is \(look.snapshot.title)")
        #expect(store.closedLook(of: Self.item(url: "https://example.com/b"))?.tab == nil, "another address is another tab")
        #expect(store.closedLook(of: Self.item(in: ResourceID(rawValue: "pane_9")))?.tab == nil, "another pane is another tab")
        let terminal = ClosedItem(id: "closed_2", kind: .tab, paneID: Self.paneResource, index: 2,
                                  screens: [ClosedItem.Screen(tabs: [ClosedItem.Tab(kind: "terminal")])])
        #expect(store.closedLook(of: terminal)?.tab == nil, "no terminal tab of the pane was closed")
    }

    @Test func ofTwoKeptRecordsTheOneClosedNearestToTheItemIsIts() {
        let store = Self.store()
        let older = ClosedTabLook(tab: ResourceID(rawValue: "tab_70"), pane: Self.paneResource, closedAtMs: 1_000, snapshot: Self.tab(Self.page))
        let newer = ClosedTabLook(tab: ResourceID(rawValue: "tab_71"), pane: Self.paneResource, closedAtMs: 5_000, snapshot: Self.tab(Self.page))
        store.closedLooks.kept = [older, newer]
        #expect(store.closedLook(of: Self.item(at: 5_040))?.tab == newer.tab)
        #expect(store.closedLook(of: Self.item(at: 1_200))?.tab == older.tab)
        // Two closed in one step are equally near: the one closed last is the newest item's.
        let last = ClosedTabLook(tab: ResourceID(rawValue: "tab_72"), pane: Self.paneResource, closedAtMs: 5_000, snapshot: Self.tab(Self.page))
        store.closedLooks.kept = [older, newer, last]
        #expect(store.closedLook(of: Self.item(at: 5_040))?.tab == last.tab)
    }

    @Test func aTabWhoseCloseWasRefusedHasNoRecordToShow() throws {
        let store = Self.store()
        let close = try #require(store.intendClose([Self.page]), "setup: the close found no tab")
        store.rejectIntent(close)
        let listed = try Self.tabs(store)
        try #require(listed == [Self.first, Self.page, Self.notes], "setup: the refused close did not put the tab back: \(listed)")
        #expect(store.closedLook(of: Self.item())?.tab == nil, "a tab that is listed is not closed")
    }

    @Test func theReopenedTabUnderItsOwnIdTakesTheStandInsPlaceInItsApply() throws {
        let store = Self.store()
        let (_, transaction) = try Self.reopening(store)
        let made = SurfaceID(rawValue: 9)
        _ = store.apply(batch: [Self.reopened(as: Self.pageTab, on: made, sequence: 1)])
        let listed = try Self.tabs(store)
        #expect(listed == [Self.first, made, Self.notes], "the pane lists \(listed): want the daemon's tab alone, at its index")
        #expect(store.tab(surface: made)?.titleText == "Example A", "the reopened tab's title is \(store.tab(surface: made)?.titleText ?? "none"): want the one it closed with")
        #expect(store.reopenLanded(transaction, tab: Self.pageTab, through: 1) == made)
        #expect(try Self.tabs(store) == [Self.first, made, Self.notes])
        #expect(store.closedLook(of: Self.item())?.tab == nil, "the record is used")
        #expect(store.mirrorViolations.isEmpty)
    }

    /// A terminal tab the person named. The daemon lists the reopened tab without the name and renames it one event
    /// later (cmux-tui `closed_history.rs`: the tab is made, then `restore_tab_details`), so the tab that took the
    /// stand-in's place showed the new shell's title for that event (tab-close/reopen-keeps-name).
    @Test func aNamedTerminalTabComesBackUnderItsNameInTheApplyThatListsIt() throws {
        let store = DaemonStore()
        let named = ResourceID(rawValue: "tab_6")
        var closedRecord = Self.tab(Self.notes)
        closedRecord.name = "Build log"
        store.apply(snapshot: Self.tree([Self.tab(Self.first), Self.tab(Self.page), closedRecord]))
        try #require(store.intendClose([Self.notes]) != nil, "setup: the close found no tab")
        store.apply(snapshot: Self.tree(afterTheClose: true, [Self.tab(Self.first), Self.tab(Self.page)]))
        let item = ClosedItem(id: "closed_3", kind: .tab, paneID: Self.paneResource, index: 2,
                              screens: [ClosedItem.Screen(tabs: [ClosedItem.Tab(kind: "terminal")])])
        let look = try #require(store.closedLook(of: item), "setup: the store kept no record of the closed terminal tab")
        try #require(look.snapshot.name == "Build log", "setup: the kept record's name is \(look.snapshot.name ?? "none")")
        // The stand-in, as `ReopenedTabCommand` makes it: the closed tab's title and name.
        let standIn = ProvisionalTab(), transaction = ClientTransactionID.generate()
        var record = standIn.terminal(TerminalID.generate(), cwd: nil)
        record.title = look.snapshot.title
        record.name = look.snapshot.name
        store.intend(.createTab(pane: Self.pane, provisional: record), transaction: transaction)
        store.reopens(look, by: transaction)
        let pane = try #require(store.pane(Self.pane), "the store has no pane")
        let before = pane.tabs.first { $0.surface == standIn.surface }?.displayTitle
        try #require(before == "Build log", "setup: the stand-in shows \(before ?? "nothing"), not the name")

        // The daemon's tab under the closed tab's id as it is first listed: a new shell's title, no name.
        let made = SurfaceID(rawValue: 9)
        let listed = TabSnapshot(surface: made, tabResourceID: named, kind: .pty, title: "~")
        _ = store.apply(batch: [DaemonEventEnvelope(sequence: 1, event: .tabAdded(TabDelta(
            workspace: WorkspaceHandle(rawValue: 1), screen: ScreenID(rawValue: 2), pane: Self.pane, surface: made,
            index: 2, entity: listed, clientTransactionID: nil)))])
        let inPane = try Self.tabs(store)
        #expect(inPane == [Self.first, Self.page, made], "the pane lists \(inPane): want the daemon's tab alone, at its index")
        let shown = store.tab(surface: made)?.displayTitle
        #expect(shown == "Build log", "the reopened tab shows \(shown ?? "nothing") in the apply that lists it: want the name it closed with")

        // The daemon's rename, one event later, says the same name: nothing changes.
        var renamed = listed
        renamed.name = "Build log"
        _ = store.apply(batch: [DaemonEventEnvelope(sequence: 2, event: .tabRenamed(TabDelta(
            workspace: WorkspaceHandle(rawValue: 1), screen: ScreenID(rawValue: 2), pane: Self.pane, surface: made,
            index: 2, entity: renamed, clientTransactionID: nil)))])
        let after = store.tab(surface: made)?.displayTitle
        #expect(after == "Build log", "after the daemon's rename the tab shows \(after ?? "nothing")")
        #expect(store.reopenLanded(transaction, tab: named, through: 2) == made)
        #expect(store.mirrorViolations.isEmpty)
    }

    @Test func aTabUnderAnotherIdIsPairedByTheReply() throws {
        let store = Self.store()
        let (standIn, transaction) = try Self.reopening(store)
        let made = SurfaceID(rawValue: 9), other = ResourceID(rawValue: "tab_77")
        _ = store.apply(batch: [Self.reopened(as: other, on: made, sequence: 1)])
        #expect(Set(try Self.tabs(store)) == [Self.first, Self.notes, made, standIn.surface], "an id the store did not keep names no stand-in")
        #expect(store.reopenLanded(transaction, tab: other, through: 1) == made)
        let listed = try Self.tabs(store)
        #expect(listed == [Self.first, made, Self.notes], "the pane lists \(listed): want the daemon's tab alone")
        #expect(store.mirrorViolations.isEmpty)
    }

    @Test func aRefusedReopenTakesTheStandInBackAndKeepsTheRecord() throws {
        let store = Self.store()
        let (_, transaction) = try Self.reopening(store)
        store.reopenAnswered(transaction, refused: true)
        store.rejectIntent(transaction)
        #expect(try Self.tabs(store) == [Self.first, Self.notes])
        #expect(store.closedLook(of: Self.item())?.tab == Self.pageTab, "the tab is still closed: its record is kept")
    }
}
