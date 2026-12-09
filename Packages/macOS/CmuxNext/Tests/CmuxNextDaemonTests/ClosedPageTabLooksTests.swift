import Foundation
import Testing
@testable import CmuxNextDaemon

/// A closed file page tab (a Markdown file) and the stand-in of its reopen (`ClosedTabLook`,
/// markdown-tabs/reopen-own-row).
///
/// 2026-12-08: Reopen Closed Tab on a Markdown tab had no stand-in, so the tab came back a round trip later and its
/// pane kept the tab before it, address row included, until the new page's first frame. The daemon's closed record
/// of a page tab names its page and not its route, under the kind `conversation` or, to a client that did not ask
/// for that kind, `browser` on `about:blank`; the store's kept record has the route. A reopen shows a stand-in with
/// that page and route; the app keeps the closed tab's picture by the closed tab's id, so it asks the store which
/// closed tab a stand-in shows, and which daemon tab took a stand-in's place.
///
/// The store only: one pane of a terminal tab and a Markdown tab, the daemon a list of snapshots and events.
@MainActor
struct ClosedPageTabLooksTests {
    private static let pane = PaneID(rawValue: 3), paneResource = ResourceID(rawValue: "pane_3")
    private static let shell = SurfaceID(rawValue: 4), file = SurfaceID(rawValue: 5)
    private static let fileTab = ResourceID(rawValue: "tab_5"), route = "/notes/plan.md"

    private static func tree(revision: UInt64, _ tabs: [TabSnapshot]) -> DaemonTree {
        let workspace = WorkspaceSnapshot(
            id: WorkspaceHandle(rawValue: 1), key: WorkspaceKey(rawValue: "00000000-0000-4000-8000-000000000001"), name: "1",
            screens: [ScreenSnapshot(id: ScreenID(rawValue: 2), active: true, activePane: pane, layout: .leaf(pane),
                                     panes: [PaneSnapshot(id: pane, resourceID: paneResource, tabs: tabs)])])
        return revision == 2 ? DaemonTree(workspaceRevision: 2, workspaces: [workspace]) : DaemonTree(workspaceRevision: 1, workspaces: [workspace])
    }

    private static func shellTab() -> TabSnapshot {
        TabSnapshot(surface: shell, tabResourceID: ResourceID(rawValue: "tab_4"), kind: .pty, title: "~")
    }

    /// The Markdown tab as the daemon lists it on `surface`.
    private static func markdownTab(on surface: SurfaceID = file, title: String = "The plan") -> TabSnapshot {
        var tab = TabSnapshot(surface: surface, tabResourceID: fileTab, kind: .conversation, title: title, browserRenderer: "frontend")
        tab.conversation = ConversationTabRef(page: "markdown", route: route)
        return tab
    }

    /// A store that lists the two tabs.
    private static func store() -> DaemonStore {
        let store = DaemonStore()
        store.apply(snapshot: tree(revision: 1, [shellTab(), markdownTab()]))
        return store
    }

    /// The daemon's closed item of a page tab: its page, under the kind `kind`.
    private static func item(kind: String, page: String?) -> ClosedItem {
        var tab = ClosedItem.Tab(kind: kind, url: kind == "browser" ? "about:blank" : nil)
        tab.page = page
        return ClosedItem(id: "closed_1", kind: .tab, paneID: paneResource, index: 1, screens: [ClosedItem.Screen(tabs: [tab])])
    }

    @Test func aClosedPageTabsRecordIsFoundByItsPageWhicheverKindItsItemNames() throws {
        let store = Self.store()
        try #require(store.intendClose([Self.file]) != nil, "setup: the close found no tab")
        var found = 0
        for kind in ["conversation", "browser"] {
            let look = store.closedLook(of: Self.item(kind: kind, page: "markdown"))
            if look?.tab == Self.fileTab, look?.snapshot.conversation?.route == Self.route { found += 1 }
        }
        #expect(found == 2, "the closed Markdown tab's record was found for \(found) of 2 kinds of item")
        #expect(store.closedLook(of: Self.item(kind: "browser", page: "diff"))?.tab == nil, "another page is another tab")
        #expect(store.closedLook(of: Self.item(kind: "browser", page: nil))?.tab == nil, "a browser tab on about:blank is no page tab")
        #expect(store.closedLook(of: Self.item(kind: "terminal", page: nil))?.tab == nil, "no terminal tab of the pane was closed")
    }

    @Test func aStandInNamesTheClosedTabItShowsAndTheDaemonsTabThatTookItsPlace() throws {
        let store = Self.store()
        try #require(store.intendClose([Self.file]) != nil, "setup: the close found no tab")
        store.apply(snapshot: Self.tree(revision: 2, [Self.shellTab()]))
        let look = try #require(store.closedLook(of: Self.item(kind: "browser", page: "markdown")), "setup: the store kept no record of the closed tab")
        // The stand-in, as `ReopenedTabCommand` makes it: the closed tab's page and route.
        let standIn = ProvisionalTab(), transaction = ClientTransactionID.generate()
        let shown = try #require(look.snapshot.conversation, "setup: the kept record shows no page")
        store.intend(.createTab(pane: Self.pane, provisional: standIn.conversation(shown)), transaction: transaction)
        store.reopens(look, by: transaction)
        let listed = try #require(store.pane(Self.pane), "the store has no pane").tabs.map(\.surface)
        try #require(listed == [Self.shell, standIn.surface], "setup: the stand-in is not in the pane: \(listed)")

        #expect(store.closedTab(shownBy: standIn.id) == Self.fileTab, "the stand-in does not name the closed tab it shows")
        #expect(store.closedTab(shownBy: Self.fileTab.rawValue) == nil, "a daemon tab's id is no stand-in")
        #expect(store.closedTab(shownBy: ProvisionalTab().id) == nil, "a stand-in of no reopen shows no closed tab")
        #expect(store.tab(inPlaceOfStandIn: standIn.id) == nil, "a stand-in still shown has no tab in its place")

        // The daemon reopens the tab under its own id, on a new surface.
        let made = SurfaceID(rawValue: 9)
        _ = store.apply(batch: [DaemonEventEnvelope(sequence: 1, event: .tabAdded(TabDelta(
            workspace: WorkspaceHandle(rawValue: 1), screen: ScreenID(rawValue: 2), pane: Self.pane, surface: made,
            index: 1, entity: Self.markdownTab(on: made, title: ""), clientTransactionID: nil)))])

        let after = try #require(store.pane(Self.pane), "the store has no pane").tabs.map(\.surface)
        #expect(after == [Self.shell, made], "the pane lists \(after): want the daemon's tab alone, in the stand-in's place")
        #expect(store.tab(inPlaceOfStandIn: standIn.id)?.surface == made, "the store does not name the tab that took the stand-in's place")
        #expect(store.creations.standIn(replacedBy: made) == standIn.id, "the daemon's tab does not name the stand-in it replaced")
        #expect(store.tab(inPlaceOfStandIn: Self.fileTab.rawValue) == nil, "a daemon tab's id is no stand-in")
        #expect(store.reopenLanded(transaction, tab: Self.fileTab, through: 1) == made)
        #expect(store.closedTab(shownBy: standIn.id) == nil, "an answered reopen still names a closed tab")
        #expect(store.mirrorViolations.isEmpty)
    }
}
