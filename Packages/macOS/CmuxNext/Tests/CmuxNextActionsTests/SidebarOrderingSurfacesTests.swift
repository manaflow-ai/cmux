@testable import CmuxNextActions
import Testing

/// Every sidebar ordering and organizing verb (plans/cmux-next/sidebar-ordering-AUDIT.md, Lawrence
/// 2026-10-19: "I need an option to move a group to the top and move a workspace to the top of a
/// group … add all of them") is one catalog action offered in its object's right-click and ···
/// menu, the palette, the CLI and MCP. The menus are generated, so a verb reached from the menu
/// runs the same registered action as the palette, the CLI and MCP
/// (`ActionSurfaceParityTests.everyMenuItemRunsItsOwnActionThroughTheRegistry`).
@MainActor @Suite struct SidebarOrderingSurfacesTests {
    /// A group's verbs, as its menu shows them.
    nonisolated static let groupMenu: [ActionID] = [
        "workspaceGroup.rename", "workspaceGroup.setColor", "toggleFocusedWorkspaceGroupCollapsed", "workspaceGroup.collapseOthers",
        "workspaceGroup.ungroup", "workspaceGroup.closeWorkspaces", "workspaceGroup.duplicate", "workspaceGroup.newWorkspace",
        "workspaceGroup.sortByName", "workspaceGroup.sortByLastUsed", "workspaceGroup.sortByDirectory", "workspaceGroup.setSort",
    ]
    /// A workspace row's verbs its menu shows (#50116 left reordering to dragging; #66977 kept the group rows).
    nonisolated static let workspaceMenu: [ActionID] = [
        "moveWorkspaceToGroup", "workspace.moveToNewGroup", "removeWorkspaceFromGroup", "palette.toggleWorkspacePin", "workspace.duplicate",
    ]
    /// A group's reordering verbs: a drag, the palette, the CLI and MCP, no menu (#50116, Leo 2026-11-22: "just move it
    /// yourself. you can drag it anywhere you want").
    nonisolated static let groupDragged: [ActionID] = [
        "workspaceGroup.moveToTop", "workspaceGroup.moveToBottom", "workspaceGroup.moveUp", "workspaceGroup.moveDown",
    ]
    /// A workspace row's verbs reached from the palette, the CLI and MCP (and dragging), not its menu.
    nonisolated static let workspaceScripted: [ActionID] = [
        "palette.moveWorkspaceToTop", "workspace.moveToBottom", "moveWorkspaceUp", "moveWorkspaceDown", "workspace.closeOthersInGroup",
    ]
    /// Collapse/Expand is one toggle in the menu; the CLI and MCP run its two directions.
    nonisolated static let scripted: [ActionID] = (groupMenu + groupDragged + workspaceMenu + workspaceScripted).filter { $0 != "toggleFocusedWorkspaceGroupCollapsed" }
        + ["workspaceGroup.collapse", "workspaceGroup.expand"]

    @Test(arguments: groupMenu.map { ($0, ActionMenuContext.workspaceGroup) } + workspaceMenu.map { ($0, ActionMenuContext.workspaceRow) })
    func verbIsInItsObjectsMenu(_ id: ActionID, _ context: ActionMenuContext) {
        let shown = ContextMenuCatalog.shared.referencedIDs(ContextMenuCatalog.shared.entries(for: context))
        #expect(shown.contains(id), "\(id) is not in the \(context) menu")
    }

    @Test(arguments: scripted)
    func verbIsInThePaletteTheCLIAndMCP(_ id: ActionID) throws {
        let descriptor = try #require(ActionCatalog.all.first { $0.id == id }, "\(id) is no catalog action")
        let plan = descriptor.surfacePlan
        #expect(plan.palette.isOffered, "\(id): not in the palette")
        #expect(plan.cli?.isOffered == true, "\(id): no CLI verb")
        #expect(plan.mcp?.isOffered == true, "\(id): no MCP tool")
    }

    /// The group verbs a person reorders with can take a shortcut in Settings and cmux.json.
    @Test(arguments: ["workspaceGroup.moveToTop", "workspaceGroup.moveToBottom", "workspaceGroup.moveUp", "workspaceGroup.moveDown",
                      "palette.moveWorkspaceToTop", "workspace.moveToBottom"] as [ActionID])
    func reorderVerbTakesAShortcut(_ id: ActionID) throws {
        let descriptor = try #require(ActionCatalog.all.first { $0.id == id })
        #expect(descriptor.surfaces.contains(.keyboard), "\(id) cannot take a shortcut")
    }

    /// The workspace menu has one Move: Move to Group ▸ (and Move to Space ▸ with a second Space); no
    /// Move ▸ folder beside it reads as a second Move (#66977).
    @Test func workspaceMenuHasNoSecondMoveFolder() {
        let entries = ContextMenuCatalog.shared.entries(for: .workspaceRow)
        #expect(!entries.contains { if case .folder(.move, _) = $0 { true } else { false } })
        #expect(entries.contains(.choices("moveWorkspaceToGroup")))
    }

    /// The group menu had Move to Top and a Move ▸ with Up, Down, Bottom (Lawrence 2026-10-20). #50116 (Leo
    /// 2026-11-22: "pick a f***ing option") left each reordering verb to the drag: no menu offers it, its catalog
    /// row says why (`dragGesture`), and the group menu's Move ▸ keeps only the moves a drag in the list cannot make.
    @Test func reorderingVerbsLeaveEveryMenuForTheDrag() throws {
        let shown = Set(ActionMenuContext.allCases.flatMap { ContextMenuCatalog.shared.referencedIDs(ContextMenuCatalog.shared.entries(for: $0)) })
        for id in Self.groupDragged + Self.workspaceScripted where id != "workspace.closeOthersInGroup" {
            #expect(!shown.contains(id), "\(id) is back in a menu")
            let descriptor = try #require(ActionCatalog.all.first { $0.id == id })
            #expect(descriptor.surfacePlan.contextMenuExemption == .dragGesture, "\(id) leaves the menus for another reason")
        }
        let move = try #require(ContextMenuCatalog.shared.entries(for: .workspaceGroup).lazy.compactMap { entry -> [ContextMenuEntry]? in
            if case .folder(.move, let children) = entry { children } else { nil }
        }.first, "the group menu has no Move ▸")
        let ids = ContextMenuCatalog.shared.referencedIDs(move)
        #expect(ids.first == "workspaceGroup.moveToNewWindow", "group Move ▸: \(ids)")
        #expect(Set(ids).isDisjoint(with: Self.groupDragged), "group Move ▸ reorders: \(ids)")
    }
}
