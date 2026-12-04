import CmuxMobileModel
import Foundation
import Testing
@testable import CmuxMobileWorkspaces

// WorkspaceTabsSource is iOS-only, and `ws-strip` is DEBUG mock data: these run in the iOS
// simulator test pass.
#if os(iOS) && DEBUG
import CmuxMobileAgentChat

/// The paged strip lists every tab of the workspace, pane by pane (Aziz, 2026-12-03), and follows
/// the Mac's list as it changes.
@MainActor @Suite(.serialized) struct StripAllPanesTests {
    /// `ws-strip`: a pane of six tabs, a pane of one (server) and a pane of two (tests, git).
    private static let order = ["t-strip-wellbeing", "t-strip-ho", "t-strip-greeting", "t-strip-zsh", "t-strip-docs", "t-strip-long",
                                "t-strip-solo", "t-strip-tests", "t-strip-git"]

    private func make() -> (AppStore, WorkspaceTabsSource) {
        let store = AppStore.mock(tabMemory: .inMemory())
        let strip = AppStore.mockStripWorkspace(now: Date())
        store.replaceWorkspaces(macID: strip.macID, with: [strip] + store.workspaces.filter { $0.macID == strip.macID })
        return (store, WorkspaceTabsSource(store: store, workspaceID: strip.id, sessions: AgentSessionDirectory()))
    }

    @Test func everyPaneInTheMacsOrderWhicheverTabIsActive() {
        let (_, source) = make()
        for active in ["t-strip-wellbeing", "t-strip-solo", "t-strip-git"] {
            #expect(source.stripTabs(for: active).map(\.id) == Self.order, "active \(active)")
        }
        #expect(source.stripTabs(for: "t-strip-solo").map(\.stripGroup) ==
                Array(repeating: "pane-1", count: 6) + ["pane-2", "pane-3", "pane-3"])
    }

    /// The Mac opens a tab in the second pane, closes one in the third and reorders the first:
    /// the strip lists what the Mac lists now.
    @Test func theMacsChangesShowInTheStrip() throws {
        let (store, source) = make()
        var workspace = try #require(store.workspace(id: "ws-strip"))
        var layout = try #require(workspace.layout)
        workspace.tabs.append(WorkspaceTab(id: "t-strip-new", kind: .terminal, title: "build", subtitle: "~/Development/cmux"))
        layout.screens[0].panes[1].tabIDs.append("t-strip-new")
        workspace.tabs.removeAll { $0.id == "t-strip-tests" }
        layout.screens[0].panes[2].tabIDs.removeAll { $0 == "t-strip-tests" }
        layout.screens[0].panes[0].tabIDs.swapAt(0, 1)
        workspace.layout = layout
        store.replaceWorkspaces(macID: workspace.macID, with: store.workspaces.filter { $0.macID == workspace.macID }.map {
            $0.id == workspace.id ? workspace : $0
        })
        source.refreshTabs()
        #expect(source.stripTabs(for: "t-strip-solo").map(\.id) == [
            "t-strip-ho", "t-strip-wellbeing", "t-strip-greeting", "t-strip-zsh", "t-strip-docs", "t-strip-long",
            "t-strip-solo", "t-strip-new", "t-strip-git",
        ])
    }
}
#endif
