#if os(iOS)
import CmuxMobileDesign
import CmuxMobileModel
import CmuxTabsKit
import SwiftUI

/// The workspace's own actions in the tab grid's More menu (`WorkspaceGridMenu`): the ones its row
/// has in Workspaces, done by the same `WorkspaceCreator` calls, with the row's questions asked
/// over this screen (`WorkspaceMenuQuestions`).
extension WorkspaceTabsSource {
    /// What the workspace allows now, as its row's menu reads it.
    var gridMenuFacts: WorkspaceGridMenu.Facts? {
        guard let workspace, let creator else { return nil }
        return WorkspaceGridMenu.Facts(
            title: workspace.title, canManage: creator.canManage(workspace), canArrange: creator.canArrange(workspace), canGroup: creator.canGroup(workspace),
            canDuplicate: creator.canDuplicate(workspace), isPinned: workspace.isPinnedAnywhere, isGrouped: workspace.group != nil,
            groupChoices: creator.groupChoices(for: workspace).map { .init(id: $0.id, name: $0.displayName) },
            canArchive: creator.canArchive(workspace), isArchived: workspace.isArchived)
    }

    public func overviewMenu() -> [TabsKitMenuSection] {
        guard let facts = gridMenuFacts else { return [] }
        return WorkspaceGridMenu(facts).sections.map { TabsKitMenuSection(title: $0.title, $0.rows.map(menuItem)) }
    }

    private func menuItem(_ row: WorkspaceGridMenu.Row) -> TabsKitMenuItem {
        var item: TabsKitMenuItem
        if let action = row.action {
            item = TabsKitMenuItem(id: row.id, title: row.title, systemImage: row.systemImage, isDestructive: row.isDestructive) { [weak self] in
                self?.runWorkspaceAction(action)
            }
        } else {
            item = TabsKitMenuItem(id: row.id, title: row.title, systemImage: row.systemImage, children: row.children.map { $0.map(menuItem) })
        }
        item.accessibilityLabel = row.spoken
        return item
    }

    /// A row of the menu was chosen: done at once as from the workspace's row, or asked first.
    func runWorkspaceAction(_ action: WorkspaceGridMenu.Action) {
        guard let workspace, let creator else { return }
        let theme = CmuxMobileTheme.standard
        switch action {
        case .rename:
            renamingWorkspace = workspace
        case let .setPinned(pinned):
            theme.haptics.selection()
            withAnimation(theme.motion.smooth.animation.unlessReduceMotion) { creator.setPinned(workspace, pinned) }
        case let .setArchived(archived):
            theme.haptics.selection()
            withAnimation(theme.motion.smooth.animation.unlessReduceMotion) { creator.setArchived(workspace, archived) }
        case let .moveToGroup(id):
            guard let group = creator.groupChoices(for: workspace).first(where: { $0.id == id }) else { return }
            withAnimation(theme.motion.smooth.animation.unlessReduceMotion) { creator.place(workspace, in: group) }
        case .moveToNewGroup:
            groupingWorkspace = workspace
        case .removeFromGroup:
            withAnimation(theme.motion.smooth.animation.unlessReduceMotion) { creator.place(workspace, in: nil) }
        case .duplicate:
            creator.duplicate(workspace)
        case .close:
            closingWorkspace = workspace
        }
    }

    /// Rename…'s answer.
    func renameWorkspace(_ workspace: Workspace, to title: String) {
        creator?.rename(workspace, to: title)
    }

    /// Move Workspace to New Group's answer.
    func moveWorkspaceToNewGroup(_ workspace: Workspace, name: String) {
        let theme = CmuxMobileTheme.standard
        withAnimation(theme.motion.smooth.animation.unlessReduceMotion) { creator?.moveToNewGroup(workspace, name: name) }
    }

    /// Close Workspace, confirmed. The screen goes back to Workspaces first, where a close from the
    /// workspace's row leaves the person, and the row goes from the list there. It is the
    /// person's own close: nothing says "closed on the Mac" about it (`leavingClosed`). If the Mac
    /// refuses, the row comes back and Workspaces says so (`WorkspaceCreator.close`).
    func closeWorkspace(_ workspace: Workspace) {
        guard let creator, creator.canManage(workspace) else { return }
        closeCovers()
        dismissKeyboard()
        exitOnce()
        let theme = CmuxMobileTheme.standard
        withAnimation(theme.motion.smooth.animation.unlessReduceMotion) { creator.close(workspace) }
    }
}
#endif
