#if os(iOS) && DEBUG
import CmuxMobileModel
import CmuxMobileSupport
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileWorkspaces

/// Aziz, 2026-12-18: menus make him "chase" their options. A workspace's pages (the grid's More,
/// Panes, Screens, a tab group's page) read the workspace through `store.workspace(id:)`,
/// which reads every Mac's list, so each publish of agents at work re-ran them and rebuilt their
/// menus, open or not. They now read a snapshot of what they show (`MenuSnapshotHost`), so agents
/// at work build none of their menus.
@MainActor
@Suite(.serialized) struct WorkspacePagesMenusStillTests {
    private func settle(_ seconds: TimeInterval = 0.4) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    /// A workspace with two panes, two screens and a tab group, its agent at work.
    private func fixture() -> (AppStore, WorkspaceTabsSource) {
        let store = AppStore.mock()
        let group = WorkspaceTab.TabGroupRef(id: "grp-1", name: "Review", color: "blue")
        let tabs = [
            WorkspaceTab(id: "p-agent", kind: .agent, title: "Claude Code", harness: "claude", agentStatus: .working, group: group),
            WorkspaceTab(id: "p-zsh", kind: .terminal, title: "zsh", subtitle: "~/Development/web", group: group),
            WorkspaceTab(id: "p-tests", kind: .terminal, title: "tests", subtitle: "~/Development/web"),
        ]
        let layout = WorkspaceLayout(screens: [WorkspaceLayout.Screen(id: 1, isActive: true, panes: [
            WorkspaceLayout.Pane(id: 1, tabIDs: ["p-agent", "p-zsh"], activeTabID: "p-agent", isFocused: true),
            WorkspaceLayout.Pane(id: 2, tabIDs: ["p-tests"], activeTabID: "p-tests"),
        ], root: .split(id: 9, axis: .horizontal, ratio: 0.5, first: .pane(1), second: .pane(2)))])
        let screens = [MacScreen(id: 1, isActive: true, tabIDs: ["p-agent", "p-zsh"]), MacScreen(id: 2, tabIDs: ["p-tests"])]
        var workspace = Workspace(id: "ws-pages", macID: "mac-studio", title: "pages", directory: "~/Development/web",
                                  tabs: tabs, lastActivityAt: Date(), isWorking: true, activeTabID: "p-agent")
        workspace.layout = layout
        workspace.screens = screens
        store.workspaces.append(workspace)
        let creator = WorkspaceCreator(store: store, backend: ForkToWorkspaceBackend(store: store))
        let source = WorkspaceTabsSource(store: store, workspaceID: "ws-pages", creator: creator)
        return (store, source)
    }

    /// One publish of agents at work: the shown workspace's agent works on (its activity, its tab's
    /// status), and another workspace on the Mac gets new activity.
    private func agentsWork(_ store: AppStore, tick: Int) throws {
        var shown = try #require(store.workspace(id: "ws-pages"))
        shown.lastActivityAt = Date().addingTimeInterval(Double(tick))
        var tabs = shown.tabs
        tabs[0].agentStatus = tick % 2 == 0 ? .working : .waiting
        shown.tabs = tabs
        store.updateWorkspaces(macID: shown.macID, rows: [shown])
        var other = try #require(store.workspace(id: "ws-web"))
        other.lastActivityAt = Date().addingTimeInterval(Double(tick))
        store.updateWorkspaces(macID: other.macID, rows: [other])
    }

    /// Mounts `page`, checks `menus` were built, then expects 20 publishes of agents at work to
    /// build none of them again.
    private func expectStill(_ store: AppStore, _ menus: [String], _ page: some View) throws {
        let controller = UIHostingController(rootView: NavigationStack { page })
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        settle(1.0)
        for menu in menus { #expect(MenuBuildProbe.count(menu) > 0, "\(menu) was never built") }
        let before = menus.map(MenuBuildProbe.count)
        for tick in 1 ... 20 {
            try agentsWork(store, tick: tick)
            settle(0.05)
        }
        settle()
        for (menu, built) in zip(menus, before) {
            #expect(MenuBuildProbe.count(menu) == built,
                    "\(menu) was built \(MenuBuildProbe.count(menu) - built) more times over 20 publishes of agents at work")
        }
    }

    @Test func panesMenusHoldStill() throws {
        let (store, source) = fixture()
        try expectStill(store, ["panes.pane", "panes.tab"], PanesScreen(source: source))
    }

    @Test func screensMenusHoldStill() throws {
        let (store, source) = fixture()
        try expectStill(store, ["screens.screen"], ScreensPage(source: source))
    }

    @Test func tabGroupMenusHoldStill() throws {
        let (store, source) = fixture()
        try expectStill(store, ["tabGroup.color"], TabGroupPage(source: source, groupID: "grp-1"))
    }

    @Test func gridMoreHoldsStill() throws {
        let (store, _) = fixture()
        let creator = WorkspaceCreator(store: store, backend: ForkToWorkspaceBackend(store: store))
        // The grid's More (the kit's, `OverviewMoreMenu`); its rows (`OverviewHostMenu`) are built
        // only when it opens.
        try expectStill(store, ["tabs.grid.more"],
                        WorkspaceScreen(store: store, workspaceID: "ws-pages", creator: creator, startsInGrid: true))
    }
}
#endif
