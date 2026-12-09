#if os(iOS)
import CmuxMobileModel
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileWorkspaces

/// Where the warm ahead's touches come from: a pressed Workspaces row warms the tab the open will
/// show, a list scroll lets go, and a tab card or toolbar swipe (TabsKit's `warmAhead`) warms a
/// terminal tab of the workspace on screen.
@MainActor @Suite(.serialized) struct WarmAheadTouchTests {
    @MainActor final class RecordingTerminal: TerminalTabContent {
        var warmed: [String] = []
        var letGo = 0
        func page(for tab: WorkspaceTab, in workspace: Workspace, context: TerminalTabContext) -> AnyView { AnyView(EmptyView()) }
        func card(for tab: WorkspaceTab, in workspace: Workspace) -> AnyView { AnyView(EmptyView()) }
        func attachAhead(for tab: WorkspaceTab, in workspace: Workspace) { warmed.append(tab.id) }
        func letGoAttachAhead() { letGo += 1 }
    }

    static func store() -> (AppStore, Workspace) {
        let store = AppStore.mock(tabMemory: .inMemory())
        let macID = store.workspaces.first?.macID ?? "mac"
        let tabs = [WorkspaceTab(id: "term1", kind: .terminal, title: "zsh"),
                    WorkspaceTab(id: "term2", kind: .terminal, title: "zsh"),
                    WorkspaceTab(id: "web1", kind: .browser, title: "Docs")]
        let ws = Workspace(id: "ws-warm", macID: macID, title: "Warm", directory: "~", tabs: tabs, lastActivityAt: Date())
        store.workspaces.append(ws)
        return (store, ws)
    }

    @Test func aPressedRowWarmsTheTabItOpensAndAScrollLetsGo() throws {
        let (store, ws) = Self.store()
        let terminal = RecordingTerminal()
        let list = WorkspacesList(store: store, creator: WorkspaceCreator(store: store, backend: MockWorkspaceCreationBackend(latency: .zero)),
                                  terminal: terminal, open: { _ in })
        let opening = try #require(store.openingTab(for: ws))
        list.rowPressBegan(ws, status: .idle)
        #expect(terminal.warmed == [opening.id])
        // An offline Mac's row opens nothing: nothing to warm.
        list.rowPressBegan(ws, status: .offline)
        #expect(terminal.warmed == [opening.id])
        list.listScrollBegan()
        #expect(terminal.letGo == 1)
    }

    @Test func theListTellsItsOwnerWhenAFingerStartsScrolling() {
        var began = 0
        let list = WorkspacesListController(control: WorkspacesListControl())
        let view = list.makeView()
        let actions = WorkspacesCollectionActions(
            row: { _ in fatalError("no rows") },
            content: { _, _ in AnyView(EmptyView()) },
            menu: { _, _ in nil },
            swipe: { _, _ in nil },
            refresh: nil,
            scrollBegan: { began += 1 }
        )
        list.update(model: WorkspacesListModel(), actions: actions, animated: false, membershipKey: 0)
        list.scrollViewWillBeginDragging(view)
        #expect(began == 1)
    }

    @Test func aTabCardOrSwipeWarmsOnlyTerminalTabs() {
        let (store, ws) = Self.store()
        let terminal = RecordingTerminal()
        let source = WorkspaceTabsSource(store: store, workspaceID: ws.id, terminal: terminal)
        source.warmAhead("term2")
        source.warmAhead("web1")
        source.warmAhead("missing")
        #expect(terminal.warmed == ["term2"])
        // The overview scrolled under the finger that touched a card: what it warmed goes.
        source.letGoWarmAhead()
        #expect(terminal.letGo == 1)
    }
}
#endif
