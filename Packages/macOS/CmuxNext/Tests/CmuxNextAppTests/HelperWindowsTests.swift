import AppKit
import CmuxNextActions
@testable import CmuxNextApp
@testable import CmuxNextRemoteLayerPane
import CmuxNextDaemon
import CmuxNextFocus
import CmuxNextSidebar
import CmuxNextTestSupport
import Foundation
import Testing

/// A helper app that fills a window (`cmux helper open --full-window`, `RemoteLayerWindows`), against a real daemon: its row,
/// what opens beside it, closing and reopening it. The helper is an app nobody added, so it never runs here: what is
/// asked holds while a helper is blocked, crashed or not started.
/// `PinnedPageTests.withApp` and not `PasswordManagerRouteTests.withApp`: its connection takes session events, so the
/// app has the daemon's closed history Reopen Closed reads, and its body starts after the launch's restore.
@MainActor @Suite(.serialized, .timeLimit(.minutes(4)), .enabled(if: SameTreeDaemonBinary.url != nil, "needs the same-tree cmux-tui"), .closesItsWindows)
struct HelperWindowsTests {
    private static let source = RemoteLayerHelperSource.launch(path: "/System/Applications/Calculator.app", arguments: [])

    private static func open(_ services: AppServices, focus: Bool) async throws -> (workspace: WorkspaceModel, tab: TabModel, key: String) {
        let page = try #require(services.pages.provider(.remoteLayer) as? RemoteLayerPageService)
        let reply = await page.openWindow(source, focus: focus, once: nil)
        let id = try #require(reply["workspace"] as? String, "\(reply)"), key = try #require(reply["tab"] as? String)
        let workspace = try #require(services.daemon.store.workspace(id: id))
        return (workspace, try #require(workspace.windowHelperTab, "the workspace is not a helper's window"), key)
    }

    private static func panes(_ workspace: WorkspaceModel) -> [PaneModel] { workspace.screens.flatMap(\.panes) }
    private static func press(_ services: AppServices, _ action: String) {
        _ = services.registry.perform(ActionID(rawValue: action), invocation: ActionInvocation(origin: .user))
    }

    /// Two opens are two rows, each with a tab of its own, and neither moves the person's window.
    @Test func eachOpenIsARowOfItsOwnAndMovesNothing() async throws {
        try await PinnedPageTests.withApp { services, _ in
            let window = try #require(services.windows.active), shown = window.state.workspaceID
            let first = try await Self.open(services, focus: false), second = try await Self.open(services, focus: false)
            #expect(first.workspace.id != second.workspace.id && first.tab.id != second.tab.id)
            #expect(window.state.workspaceID == shown, "the window stayed on its workspace")
            for made in [first, second] {
                #expect(Self.panes(made.workspace).count == 1 && Self.panes(made.workspace)[0].tabs.count == 1, "the helper alone, no shell")
                #expect(made.workspace.name == "Calculator")
                #expect(services.pages.storeKey(of: made.tab.id) == made.key, "the daemon's tab shows the page that was opened")
                #expect(services.windows.registry.value.owner(of: made.workspace.id) == window.state.id)
            }
        }
    }

    /// The row wears the app's own icon, in its colours, whatever is focused beside it; an unknown icon is the pack's.
    @Test func theRowShowsTheAppsIcon() async throws {
        try await PinnedPageTests.withApp { services, _ in
            let made = try await Self.open(services, focus: true)
            try await PasswordManagerRouteTests.until({ services.sidebarPageFace(made.workspace, tab: made.tab, work: nil).favicon != nil },
                                                       report: { "the app's icon was never read" })
            let face = services.sidebarPageFace(made.workspace, tab: made.tab, work: nil)
            #expect(face.favicon?.isAppIcon == true && face.title == nil, "the row keeps its workspace's name")
            let row = { services.windows.active?.sidebar.model.sections.flatMap(\.workspaces).first { $0.id.rawValue == made.workspace.id } }
            try await PasswordManagerRouteTests.until({ row()?.icon == face.favicon.map(WorkspaceIcon.favicon) }, report: { "the row's icon is \(String(describing: row()?.icon))" })
            Self.press(services, "splitRight")
            try await PasswordManagerRouteTests.until({ Self.panes(made.workspace).count == 2 })
            try await PasswordManagerRouteTests.until({ services.windows.active?.focusedPane?.pane === Self.panes(made.workspace).last })
            #expect(row()?.icon == face.favicon.map(WorkspaceIcon.favicon), "a terminal focused beside the helper took its icon")
            #expect(row()?.title == "Calculator")
            #expect(row()?.iconFromShownTab == false, "a pinned row keeps it")
        }
    }

    /// Splits and new tabs open beside it, as in Chief's window. Cmd-W with something beside it closes nothing of the
    /// helper's; alone, it closes the row as any workspace's last tab does, and Reopen Closed brings it back whole.
    @Test func panesOpenBesideItAndCmdWClosesItAlone() async throws {
        try await PinnedPageTests.withApp { services, _ in
            let window = try #require(services.windows.active)
            let made = try await Self.open(services, focus: true)
            #expect(window.state.workspaceID == made.workspace.id)
            try await PasswordManagerRouteTests.until({ window.focusedPane?.pane === Self.panes(made.workspace).first })
            let helper = try #require(window.focusedPane)
            #expect(helper.view.hidesStrip && helper.isLoneWindowHelper)
            #expect(PaneTabBarHandlers.noToggleReason(helper) == RefusalStrings.appPaneHasNoTabBar)

            for (index, action) in ["newSurface", "splitRight"].enumerated() {
                let content = try #require(window.content), id = try #require(content.handles.paneIDs[helper.pane.handle])
                PaneHandlers.focus(id, in: content)
                try await PasswordManagerRouteTests.until({ window.focusedPane === helper })
                Self.press(services, action)
                try await PasswordManagerRouteTests.until({ Self.panes(made.workspace).flatMap(\.tabs).count == index + 2 },
                                                           report: { "\(action): \(Self.panes(made.workspace).map { $0.tabs.map(\.id) })" })
                #expect(helper.pane.tabs.map(\.id) == [made.tab.id], "\(action) opened in the helper's own pane")
                #expect(helper.view.hidesStrip)
            }

            // A tab made beside it shows under a stand-in's id (`pending_tab_…`) until the daemon's tab takes its place:
            // the ids kept below are the daemon's, so each comparison names the same tabs before and after a close.
            let tabs = { Self.panes(made.workspace).flatMap(\.tabs).map(\.id) }
            try await PasswordManagerRouteTests.until({ !tabs().contains(where: { ProvisionalTab.isProvisional($0) }) && tabs().count == 3 },
                                                       report: { "tabs still being made: \(tabs())" })

            // The helper focused, panes beside it: Cmd-W closes nothing. With a pane beside it focused, it closes that
            // pane's tab: the commands run in order, so what is left after each one shows what the one before it did.
            @MainActor func focus(_ pane: PaneModel) async throws {
                let content = try #require(window.content), id = try #require(content.handles.paneIDs[pane.handle])
                PaneHandlers.focus(id, in: content)
                try await PasswordManagerRouteTests.until({ window.focusedPane?.pane === pane }, report: { "pane \(pane.id) never took the focus" })
            }
            for left in [2, 1] {
                try await focus(helper.pane)
                Self.press(services, "closeTab")
                let beside = try #require(Self.panes(made.workspace).last { $0 !== helper.pane })
                try await focus(beside)
                // Cmd-W closes the focused pane's selected tab, which need not be its first: a split's new tab is selected.
                // The strip may still name it by its stand-in's key; the pane says which tab that is, as a close reads it.
                let closing = try #require(window.focusedPane.flatMap { pane in pane.stripModel.selectedID.flatMap(pane.tab)?.id },
                                           "the pane beside has no selected tab")
                let kept = Self.panes(made.workspace).flatMap(\.tabs).map(\.id).filter { $0 != closing }
                #expect(beside.tabs.map(\.id).contains(closing) && kept.contains(made.tab.id), "the close takes a tab beside the helper")
                Self.press(services, "closeTab")
                try await PasswordManagerRouteTests.until({ Self.panes(made.workspace).flatMap(\.tabs).count == left }, report: {
                    "\(left) left: \(Self.panes(made.workspace).map { $0.tabs.map(\.id) })"
                })
                #expect(Set(Self.panes(made.workspace).flatMap(\.tabs).map(\.id)) == Set(kept))
            }

            // Alone again, it closes the row.
            try await PasswordManagerRouteTests.until({ helper.isLoneWindowHelper && window.focusedPane === helper }, report: { "the helper is not alone and focused" })
            // The last Cmd-W emptied the pane beside it, and a press made before the frame showing the focus back on the
            // helper is presented aims at that closed pane and closes nothing (PaneCloseAim): a person sees the move first.
            try await PasswordManagerRouteTests.until({
                window.content.map { !$0.focus.aimsAtEmptiedPane(.init(time: ProcessInfo.processInfo.systemUptime, isKey: false, isRepeat: false)) } == true
            }, report: { "the frame showing the helper focused was never presented" })
            Self.press(services, "closeTab")
            try await PasswordManagerRouteTests.until({ services.daemon.store.workspace(id: made.workspace.id) == nil }, report: {
                "Cmd-W left the row: \(Self.panes(made.workspace).map { $0.tabs.map(\.id) }), lone \(helper.isLoneWindowHelper), focused \(window.focusedPane === helper)"
            })

            Self.press(services, "reopenClosedBrowserPanel")
            try await PasswordManagerRouteTests.until({ services.daemon.store.workspace(holdingTab: made.tab.id)?.windowHelperTab?.id == made.tab.id }, report: {
                "tab \(made.tab.id) is in \(String(describing: services.daemon.store.workspace(holdingTab: made.tab.id)?.id))"
            })
            let back = try #require(services.daemon.store.workspace(holdingTab: made.tab.id))
            #expect(Self.panes(back).flatMap(\.tabs).map(\.id) == [made.tab.id], "the helper alone, no shell beside it")
        }
    }

    /// An open that cannot finish leaves no row behind.
    @Test func anOpenWithNoDaemonSaysSoAndMakesNoRow() async throws {
        let services = AppServices(environment: AppEnvironment.current([:]))
        AppActions.bind(services)
        let page = try #require(services.pages.provider(.remoteLayer) as? RemoteLayerPageService)
        let reply = await page.openWindow(Self.source, focus: true, once: nil)
        #expect(reply["code"] as? String == "not_connected")
        #expect(services.windows.claims.pending.isEmpty)
    }
}
