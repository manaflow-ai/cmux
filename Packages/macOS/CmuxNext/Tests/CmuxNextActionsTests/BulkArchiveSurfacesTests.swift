@testable import CmuxNextActions
import Testing

/// Archive counterparts of the workspace row's several-at-once closes (user, 2026-11-05: "we need
/// archive workspaces below/above etc"): Archive Other Workspaces, Archive Workspaces Below, Archive
/// Workspaces Above and Archive Other Workspaces in Group, worded and ordered as their close rows, in
/// the row menu's Archive folder, Cmd-Shift-P, the CLI and MCP.
@MainActor @Suite struct BulkArchiveSurfacesTests {
    nonisolated static let pairs: [(archive: ActionID, close: ActionID, title: String)] = [
        ("workspace.archiveOtherWorkspaces", "palette.closeOtherWorkspaces", "Archive Other Workspaces"),
        ("workspace.archiveOthersInGroup", "workspace.closeOthersInGroup", "Archive Other Workspaces in Group"),
        ("workspace.archiveWorkspacesBelow", "palette.closeWorkspacesBelow", "Archive Workspaces Below"),
        ("workspace.archiveWorkspacesAbove", "palette.closeWorkspacesAbove", "Archive Workspaces Above"),
    ]

    @Test(arguments: pairs.map(\.archive))
    func eachArchiveRowIsOnEverySurfaceItsCloseRowIs(_ id: ActionID) throws {
        let descriptor = try #require(ActionCatalog.all.first { $0.id == id }, "\(id) is no catalog action")
        let pair = try #require(Self.pairs.first { $0.archive == id })
        #expect(descriptor.title == pair.title)
        #expect(descriptor.targets == [.workspace], "\(id) acts on a workspace row")
        #expect(!descriptor.isDestructive, "\(id): archiving is undoable and loses nothing")
        let plan = descriptor.surfacePlan
        #expect(plan.palette.isOffered, "\(id): not in Cmd-Shift-P")
        #expect(plan.cli?.isOffered == true, "\(id): no CLI verb")
        #expect(plan.mcp?.isOffered == true, "\(id): no MCP tool")
    }

    /// The redesigned row menu has no More (#76346): the bulk closes and their archive counterparts are in the
    /// palette, and the menu of several selected rows keeps the closes (ContextMenuEssentials.selectionMenus).
    @Test func theRowMenuLeavesTheBulkRowsToThePalette() throws {
        let shown = ContextMenuCatalog.shared.referencedIDs(ContextMenuCatalog.shared.entries(for: .workspaceRow))
        #expect(shown.contains("workspace.toggleArchive") && shown.contains("closeWorkspace"))
        for id in Self.pairs.map(\.archive) + ["palette.closeOtherWorkspaces", "palette.closeWorkspacesBelow"] {
            #expect(!shown.contains(id), "\(id) is back in the row menu")
            let descriptor = try #require(ActionCatalog.all.first { $0.id == id })
            #expect(descriptor.isPaletteVisible, "\(id) is in neither the row menu nor the palette")
        }
    }
}
