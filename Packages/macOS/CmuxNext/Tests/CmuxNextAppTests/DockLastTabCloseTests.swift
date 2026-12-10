import CmuxNextLayout
import Testing

/// Cmd-W on a dock's last tab (Austin 2026-12-10): the dock stays with its empty screen, Cmd-W on that empty screen
/// hides the dock, and a docked workspace that closes hands the window back to its stage, never the sidebar's first
/// unpinned row (`WindowDocks+Close`, applied by `DockLastTabClose` and `InstantClose`).
@Suite
struct DockLastTabCloseTests {
    private func docks(right: String = "ws-dock", hidden: Bool = false) -> WindowDocks {
        var docks = WindowDocks()
        _ = docks.dock(right, at: .right, hidden: hidden)
        return docks
    }

    @Test func aSidebarWorkspaceStillClosesWithItsLastTab() {
        #expect(docks().lastTabClose(of: "ws-app", onlyComposers: false) == .closeWorkspace)
        #expect(docks().lastTabClose(of: "ws-app", onlyComposers: true) == .closeWorkspace)
        #expect(WindowDocks().lastTabClose(of: "ws-app", onlyComposers: false) == .closeWorkspace)
    }

    @Test func theDocksLastTabKeepsTheDockWithItsComposer() {
        #expect(docks().lastTabClose(of: "ws-dock", onlyComposers: false) == .keepWithComposer)
        // Hidden or not, a docked workspace is never closed by its last tab (the CLI can close a hidden dock's tab).
        #expect(docks(hidden: true).lastTabClose(of: "ws-dock", onlyComposers: false) == .keepWithComposer)
    }

    @Test func closingTheDocksEmptyScreenHidesTheDock() {
        #expect(docks().lastTabClose(of: "ws-dock", onlyComposers: true) == .hideDock(.right))
        var left = WindowDocks()
        _ = left.dock("ws-left", at: .left)
        #expect(left.lastTabClose(of: "ws-left", onlyComposers: true) == .hideDock(.left))
    }

    @Test func aHiddenDocksEmptyScreenClosedFromTheCLIChangesNothing() {
        // Hiding again would be a toggle, which shows it: a hidden dock's empty screen stays as it is.
        #expect(docks(hidden: true).lastTabClose(of: "ws-dock", onlyComposers: true) == .keepAsIs)
    }

    @Test func closingTheShownDockReturnsToTheStageNotTheFirstUnpinnedRow() {
        // The sidebar lists ws-pinned, ws-first-unpinned, ws-app (the stage), ws-dock; the dock has the focus.
        let listed = ["ws-pinned", "ws-first-unpinned", "ws-app", "ws-dock"]
        let pick = docks().successor(closing: ["ws-dock"], shown: "ws-dock", previous: "ws-app",
                                     recency: ["ws-dock", "ws-first-unpinned", "ws-app"], listed: listed)
        #expect(pick == "ws-app")
    }

    @Test func withNoStageRecordedTheNewestUsedWorkspaceWins() {
        let pick = docks().successor(closing: ["ws-dock"], shown: "ws-dock", previous: nil,
                                     recency: ["ws-dock", "ws-app"], listed: ["ws-first-unpinned", "ws-app", "ws-dock"])
        #expect(pick == "ws-app")
    }

    @Test func aStageThatClosesTooFallsToTheNextFreeWorkspace() {
        let pick = docks().successor(closing: ["ws-dock", "ws-app"], shown: "ws-dock", previous: "ws-app",
                                     recency: ["ws-app"], listed: ["ws-other", "ws-app", "ws-dock"])
        #expect(pick == "ws-other")
    }

    @Test func anUndockedOrUnshownCloseLeavesTheSidebarRuleInCharge() {
        let listed = ["ws-app", "ws-other", "ws-dock"]
        // The stage closes: the sidebar's neighbor rule decides (nil).
        #expect(docks().successor(closing: ["ws-app"], shown: "ws-app", previous: "ws-app", recency: [], listed: listed) == nil)
        // The dock closes while the stage shows: nothing to repair.
        #expect(docks().successor(closing: ["ws-dock"], shown: "ws-app", previous: "ws-app", recency: [], listed: listed) == nil)
        // No dock at all.
        #expect(WindowDocks().successor(closing: ["ws-app"], shown: "ws-app", previous: nil, recency: [], listed: listed) == nil)
    }

    @Test func theDockAloneLeavesNoStage() {
        #expect(docks().successor(closing: ["ws-dock"], shown: "ws-dock", previous: nil, recency: [], listed: ["ws-dock"]) == nil)
    }
}
