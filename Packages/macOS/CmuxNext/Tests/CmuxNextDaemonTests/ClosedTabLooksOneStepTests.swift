import Foundation
import Testing
@testable import CmuxNextDaemon

/// Two terminal tabs of one pane closed in one step, and whose kept record each of their closed items finds
/// (`ClosedTabLook`, tab-close/reopen-in-turn). An open fault, on record here.
///
/// 2026-12-08: a reopen shows a stand-in made from the record the store kept of the closed tab. The daemon's closed
/// record names the tab's pane and kind (and a browser tab's address), not its tab id, so the store takes the kept
/// record closed nearest in time to the item, the newest of equals. Two terminal tabs of one pane closed in one
/// step are a few milliseconds apart at most, and time is no identity: both items find the record of the tab
/// closed last. Reopened out of order (the tab closed first is asked for first), the stand-in shows the other tab's
/// title until the daemon's tab takes its place under its own id. Reopen Closed Tab takes the newest item first,
/// where the rule is right; the closed list lets a person pick the other.
///
/// The fix is the tab id in the daemon's closed record: the item then names its kept record by identity. Whoever
/// lands it gives the two items below their ids and takes the known-issue wrapper off.
///
/// The store only: one pane of three terminal tabs, no daemon.
@MainActor
struct ClosedTabLooksOneStepTests {
    private static let pane = PaneID(rawValue: 3), paneResource = ResourceID(rawValue: "pane_3")
    private static let build = SurfaceID(rawValue: 4), shell = SurfaceID(rawValue: 5), logs = SurfaceID(rawValue: 6)

    private static func tab(_ surface: SurfaceID, _ title: String) -> TabSnapshot {
        TabSnapshot(surface: surface, tabResourceID: ResourceID(rawValue: "tab_\(surface.rawValue)"), kind: .pty, title: title)
    }

    /// A store that lists the three tabs.
    private static func store() -> DaemonStore {
        let workspace = WorkspaceSnapshot(
            id: WorkspaceHandle(rawValue: 1), key: WorkspaceKey(rawValue: "00000000-0000-4000-8000-000000000001"), name: "1",
            screens: [ScreenSnapshot(id: ScreenID(rawValue: 2), active: true, activePane: pane, layout: .leaf(pane),
                                     panes: [PaneSnapshot(id: pane, resourceID: paneResource,
                                                          tabs: [tab(build, "build"), tab(shell, "~"), tab(logs, "logs")])])])
        let store = DaemonStore()
        store.apply(snapshot: DaemonTree(workspaceRevision: 1, workspaces: [workspace]))
        return store
    }

    /// The daemon's closed item of a terminal tab of the pane that closed at `index`, stamped after the store's
    /// records of the step (the daemon closes the tabs after the app hid them). An item says nothing else of its tab.
    private static func item(_ id: String, index: Int) -> ClosedItem {
        ClosedItem(id: id, kind: .tab, paneID: paneResource, index: index, closedAtMs: .max,
                   screens: [ClosedItem.Screen(tabs: [ClosedItem.Tab(kind: "terminal")])])
    }

    @Test func ofTwoTerminalTabsClosedInOneStepEachItemFindsItsOwnRecord() throws {
        let store = Self.store()
        try #require(store.intendClose([Self.build, Self.logs]) != nil, "setup: the close found no tab")
        let ofBuild = store.closedLook(of: Self.item("closed_1", index: 0))
        let ofLogs = store.closedLook(of: Self.item("closed_2", index: 2))
        let found = [ofBuild?.snapshot.title, ofLogs?.snapshot.title]
        try #require(ofBuild?.tab != nil && ofLogs?.tab != nil, "setup: the store kept no record of a tab it closed: \(found)")
        withKnownIssue("the daemon's closed record names no tab id, so both items find the record of the tab closed last") {
            #expect(found == ["build", "logs"], "the items of build and logs find the records of \(found)")
        }
    }
}
