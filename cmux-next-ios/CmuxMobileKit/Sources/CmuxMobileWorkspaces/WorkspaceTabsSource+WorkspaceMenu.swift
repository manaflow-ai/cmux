#if os(iOS)
import CmuxMobileDesign
import CmuxMobileModel
import CmuxTabsKit
import SwiftUI
import UIKit

/// The workspace's own actions in the tab grid's More menu (`WorkspaceGridMenu`): the ones its row
/// has in Workspaces, done by the same `WorkspaceCreator` calls, with the row's questions asked
/// over this screen (`WorkspaceMenuQuestions`).
extension WorkspaceTabsSource {
    /// What the workspace allows now, as its row's menu reads it, and what the grid can do.
    var gridMenuFacts: WorkspaceGridMenu.Facts? {
        guard let workspace, let creator else { return nil }
        return WorkspaceGridMenu.Facts(
            title: workspace.title, canManage: creator.canManage(workspace), canArrange: creator.canArrange(workspace), canGroup: creator.canGroup(workspace),
            canDuplicate: creator.canDuplicate(workspace), isPinned: workspace.isPinnedAnywhere, isGrouped: workspace.group != nil,
            groupChoices: creator.groupChoices(for: workspace).map(WorkspaceGridMenu.Facts.Group.init),
            newTabOptions: newTabOptions.map { .init(id: $0.id, title: $0.title, systemImage: $0.systemImage) },
            tabCount: workspace.tabs.count, color: WorkspaceColor(stored: workspace.colorHex), hasColor: workspace.colorHex != nil,
            hasUnread: store.showsUnread(workspace), hasLink: workspace.copyLinkText != nil,
            canArchive: creator.canArchive(workspace), isArchived: workspace.isArchived)
    }

    public func overviewMenu() -> [TabsKitMenuSection] { overviewMenu(gridMenuFacts) }

    /// The grid's More from `facts` read before (the host bar's snapshot, `WorkspaceHostBarModel`).
    func overviewMenu(_ facts: WorkspaceGridMenu.Facts?) -> [TabsKitMenuSection] {
        guard let facts else { return [] }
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
        // The Workspaces row's swatch, drawn once per color.
        item.image = row.swatch.map(WorkspaceSwatch.image)
        return item
    }

    /// A row of the menu was chosen: the kit's step (New Tab, Select Tabs, Close All Tabs) asked
    /// of the grid, or the workspace's done at once as from its row, or asked first.
    func runWorkspaceAction(_ action: WorkspaceGridMenu.Action) {
        switch action {
        case let .newTab(id):
            // The grid's (+) with this option, through the kit's own path.
            guard let option = newTabOptions.first(where: { $0.id == id }) else { return }
            overviewRequest = .newTab(option)
            return
        case .selectTabs:
            overviewRequest = .selectTabs
            return
        case .closeAllTabs:
            overviewRequest = .closeAll
            return
        default:
            break
        }
        guard let workspace, let creator else { return }
        let theme = CmuxMobileTheme.standard
        switch action {
        case .rename:
            renamingWorkspace = workspace
        case let .setColor(color):
            creator.setColor(workspace, color)
        case .chooseIcon:
            choosingWorkspaceIcon = workspace
        case let .setPinned(pinned):
            theme.haptics.selection()
            withAnimation(theme.motion.smooth.animation.unlessReduceMotion) { creator.setPinned(workspace, pinned) }
        case let .setArchived(archived):
            theme.haptics.selection()
            withAnimation(theme.motion.smooth.animation.unlessReduceMotion) { creator.setArchived(workspace, archived) }
        case let .setUnread(unread):
            creator.setUnread(workspace, unread)
        case .moveToGroup, .moveToNewGroup, .removeFromGroup:
            creator.runGroupRow(action, on: workspace) { groupingWorkspace = workspace }
        case .duplicate:
            creator.duplicate(workspace)
        case .copyLink:
            guard let link = workspace.copyLinkText else { return }
            copyText(link)
        case .close:
            closingWorkspace = workspace
        case .newTab, .selectTabs, .closeAllTabs:
            break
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

extension WorkspaceCreator {
    /// A row of `WorkspaceGridMenu.groupRows` was chosen, from the tab grid's More or the
    /// workspace's row menu in Workspaces: into one of the Mac's groups or out of its own at once
    /// (undone if the Mac refuses), or `askNewGroupName` for Move Workspace to New Group.
    func runGroupRow(_ action: WorkspaceGridMenu.Action, on workspace: Workspace, askNewGroupName: () -> Void) {
        let theme = CmuxMobileTheme.standard
        switch action {
        case let .moveToGroup(id):
            guard let group = groupChoices(for: workspace).first(where: { $0.id == id }) else { return }
            withAnimation(theme.motion.smooth.animation.unlessReduceMotion) { place(workspace, in: group) }
        case .moveToNewGroup:
            askNewGroupName()
        case .removeFromGroup:
            withAnimation(theme.motion.smooth.animation.unlessReduceMotion) { place(workspace, in: nil) }
        default:
            break
        }
    }
}
#endif
