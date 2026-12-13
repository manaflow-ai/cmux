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

    /// The row menu's More has Chrome's two bulk closes and the one archive counterpart a person asked for
    /// most, Archive Other Workspaces, after them; the Below, Above and In Group variants are in the
    /// palette (#66977: "too much stuff here").
    @Test func theRowMenuListsArchiveOthersAfterTheCloseRows() throws {
        let shown = ContextMenuCatalog.shared.referencedIDs(ContextMenuCatalog.shared.entries(for: .workspaceRow))
        let archive = try #require(shown.firstIndex(of: "workspace.archiveOtherWorkspaces"), "Archive Other Workspaces left the row menu")
        for close: ActionID in ["palette.closeOtherWorkspaces", "palette.closeWorkspacesBelow"] {
            let index = try #require(shown.firstIndex(of: close), "\(close) left the row menu")
            #expect(index < archive, "\(close) comes after Archive Other Workspaces")
        }
        for id in Self.pairs.map(\.archive) where id != "workspace.archiveOtherWorkspaces" {
            #expect(!shown.contains(id), "\(id) is back in the row menu")
        }
    }
}
