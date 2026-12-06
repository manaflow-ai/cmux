import AppKit
import CmuxNextActions
@testable import CmuxNextApp
import CmuxNextDaemon
import CmuxNextPalette
import CmuxNextSidebar
@testable import CmuxNextTabs
import Foundation
import Testing

/// Lawrence 2026-12-03, of Cmd-Shift-P listing "Add Workspace to Top/Remove from Top": "how can we make this more
/// intuitive?" A toggle's palette row named both of its changes ("Pin/Unpin Workspace", "Pin/Unpin Tab") while
/// its right-click row named the one it makes. The palette row now reads the change it makes on the
/// focused workspace, as the menu row does on the clicked one; Keyboard Shortcuts, the CLI and MCP keep the catalog's
/// title, since they have no workspace to read. The row runs through the real registry against a same-tree cmux-tui.
@MainActor @Suite(.serialized, .timeLimit(.minutes(3)), .enabled(if: SameTreeDaemonBinary.url != nil, "needs the same-tree cmux-tui"))
struct PaletteToggleTitlesTests {
    /// The title the palette lists for `id` now, as an open of Cmd-Shift-P builds it.
    private static func row(_ services: AppServices, _ id: ActionID, sourceLocation: SourceLocation = #_sourceLocation) throws -> String {
        let items = RegistryPaletteProvider(registry: services.registry).makeItems()
        return try #require(items.first { $0.actionID == id }, "no palette row for \(id)", sourceLocation: sourceLocation).title
    }

    @Test func pinWorkspaceReadsAsTheChangeItMakesOnTheFocusedWorkspace() async throws {
        try await AppHarnessWindows.withApp { services, _ in
            let workspace = try #require(services.windows.active?.workspaceContent?.workspace, "the window shows no workspace")
            let pins = PinCommands(context: AppActionContext(services: services))
            #expect(!pins.isWorkspacePinned(workspace), "a fresh workspace is pinned")
            #expect(try Self.row(services, "palette.toggleWorkspacePin") == "Pin Workspace")
            #expect(try Self.row(services, "palette.toggleTabPin") == "Pin Tab", "the focused pane's tab")
            #expect(try Self.row(services, "workspace.toggleArchive") == "Archive Workspace")

            #expect(services.registry.perform("palette.toggleWorkspacePin", invocation: ActionInvocation()), "the palette's Pin Workspace did not run")
            try await PinnedPageTests.until({ pins.isWorkspacePinned(workspace) }, report: { "Pin Workspace left \(workspace.id) unpinned" })
            #expect(try Self.row(services, "palette.toggleWorkspacePin") == "Unpin Workspace")

            // Keyboard Shortcuts, the CLI and MCP have no workspace to read: they keep the catalog's title.
            #expect(services.registry.descriptor(for: "palette.toggleWorkspacePin")?.title == "Pin/Unpin Workspace")
        }
    }

    /// Cmd-Shift-P on one of several selected sidebar rows or tabs acts on all of them (`rowTargets`, `actingTabs`), so
    /// its row reads Pin Workspaces, Archive Workspaces and Pin Tabs, as their menus do, and its Pin Tabs pins every one.
    @Test func aRowOnSeveralSelectedObjectsNamesThemAllAndActsOnThemAll() async throws {
        try await AppHarnessWindows.withApp { services, connection in
            let controller = try #require(services.windows.active)
            let first = try #require(controller.state.workspaceID, "the window shows no workspace")
            let second = try await services.windows.createWorkspace(WorkspaceSpawn(name: "toggle-titles"), into: controller.state.id)
            try await PinnedPageTests.until({
                if controller.state.workspaceID != second { services.windows.show(workspaceID: second, in: controller.state) }
                return controller.state.workspaceID == second && controller.sidebar.model.selectableWorkspaces.count > 1
            }, within: .seconds(60), report: { "the second workspace never showed" })
            controller.sidebar.model.toggleSelection(WorkspaceID(first))
            #expect(controller.sidebar.model.orderedSelection.count == 2, "fixture: two selected rows")
            #expect(try Self.row(services, "palette.toggleWorkspacePin") == "Pin Workspaces")
            #expect(try Self.row(services, "workspace.toggleArchive") == "Archive Workspaces")

            let pane = try #require(controller.focusedPane, "the window has no focused pane")
            for _ in pane.pane.tabs.count..<3 { _ = try await connection.newTab(in: pane.pane.handle) }
            try await PinnedPageTests.until({ pane.stripModel.tabs.count >= 3 }, report: { "\(pane.stripModel.tabs.map(\.id))" })
            let ids = pane.stripModel.orderedTabs.map(\.id)
            for (id, click) in [(ids[0], TabMultiSelection.Click.plain), (ids[2], .range)] {
                if let next = pane.stripModel.click(id, click) { pane.select(next) }
                try await PinnedPageTests.until({ pane.stripModel.selectedID == id })
            }
            try await PinnedPageTests.until({ pane.stripModel.selectedTabIDs.count == 3 }, report: { "selected \(pane.stripModel.selectedTabIDs)" })
            #expect(try Self.row(services, "palette.toggleTabPin") == "Pin Tabs")
            #expect(services.registry.perform("palette.toggleTabPin", invocation: ActionInvocation()), "the palette's Pin Tabs did not run")
            try await PinnedPageTests.until({ ids.allSatisfy { pane.tab($0)?.pinned == true } }, report: { "pinned \(ids.map { pane.tab($0)?.pinned })" })
        }
    }
}
