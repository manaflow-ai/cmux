#if os(iOS)
import CmuxMobileDesign
import CmuxMobileModel
import SwiftUI

private let theme = CmuxMobileTheme.standard

/// What the SwiftUI cells did themselves, for the Metal list (`WorkspacesMetalActions`): a row's button and press
/// fill, a group header's button, their VoiceOver actions (`WorkspaceListRow`, `groupHeader`), and rename, which the
/// Metal list does in place.
extension WorkspacesList {
    var metalActions: WorkspacesMetalActions {
        let host = self
        return WorkspacesMetalActions(
            tap: { _, item in host.metalTap(item) },
            pressBegan: { _, item in
                guard case let .row(model) = item else { return }
                host.rowPressBegan(host.inbox.workspace(model.workspace.id) ?? model.workspace, status: model.status)
            },
            accessibility: { _, item, name in host.metalAccessibilityAction(item, name) },
            rename: { _, item, name in
                guard case let .row(model) = item else { return }
                host.creator.rename(host.inbox.workspace(model.workspace.id) ?? model.workspace, to: name)
            }
        )
    }

    private func metalTap(_ item: WorkspacesListItem) {
        switch item {
        case let .row(model):
            openWorkspace(inbox.workspace(model.workspace.id) ?? model.workspace, status: model.status)
        case let .group(header):
            theme.haptics.selection()
            withAnimation(theme.motion.smooth.animation.unlessReduceMotion) {
                creator.setGroupCollapsed(header.group, on: header.macID, !header.group.isCollapsed)
            }
        default:
            break
        }
    }

    /// The row's and the header's VoiceOver actions, by name (`WorkspacesMetalActionName`).
    private func metalAccessibilityAction(_ item: WorkspacesListItem, _ name: String) {
        switch item {
        case let .row(model):
            let ws = inbox.workspace(model.workspace.id) ?? model.workspace
            switch name {
            case WorkspaceActionCopy.pinTitle(pinned: ws.isPinnedAnywhere): creator.setPinned(ws, !ws.isPinnedAnywhere)
            case WorkspaceActionCopy.archiveTitle(archived: ws.isArchived): creator.setArchived(ws, !ws.isArchived)
            case WorkspacesMetalActionName.moveUp: creator.move(ws, by: -1, among: inbox.macOrder(of: ws))
            case WorkspacesMetalActionName.moveDown: creator.move(ws, by: 1, among: inbox.macOrder(of: ws))
            case WorkspacesMetalActionName.rename: startRename(ws)
            case WorkspaceCreator.duplicateTitle: creator.duplicate(ws)
            case WorkspacesMetalActionName.close: confirmClose(ws)
            default: break
            }
        case let .group(header):
            switch name {
            case WorkspacesMetalActionName.renameGroup: startRenameGroup(header.group, macID: header.macID)
            case WorkspacesMetalActionName.deleteGroup: confirmDeleteGroup(GroupTarget(group: header.group, macID: header.macID))
            default: break
            }
        default:
            break
        }
    }
}
#endif
