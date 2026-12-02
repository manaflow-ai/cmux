import AppKit
import CmuxNextBridge
import CmuxNextDaemon
import CmuxNextSidebar

// The last tab of the last pane takes its workspace along (coordinator
// decision 2026-09-30, REWRITE.md round 3), the same way dragging a window's
// only tab moves the window. A drag that carries every tab of its workspace
// either moves the workspace itself (tear-off, sidebar gap), or, when the
// tabs land in another workspace, closes the emptied workspace instead of
// leaving it for the empty-workspace repair to refill. When that workspace
// was its window's last, the window closes in the same step
// (`WindowRegistry`).
extension TabDragSession {
    /// The source workspace a committed tab move leaves empty, if any.
    func emptiedSourceWorkspace(_ drag: Drag) -> WorkspaceModel? {
        guard drag.source.context.emptiesSourceWorkspace else { return nil }
        return services.workspace(id: drag.source.context.sourceWorkspaceID)
    }

    /// `moveWorkspaceToNewWindow` / `moveWorkspace`: no tab moves; the
    /// source workspace changes window (and sidebar slot).
    func moveSourceWorkspace(_ outcome: TabDragOutcome, drag: Drag) {
        let id = drag.source.context.sourceWorkspaceID
        switch outcome {
        case .moveWorkspaceToNewWindow(let point):
            let size = drag.source.window?.window?.frame.size ?? drag.source.windowSize
            if let controller = services.windows.openWindow(workspaces: [id], frame: tearOffFrame(drag, at: point, size: size)) {
                services.windows.bringToFront(controller); WindowOwnSpace.give(controller.state.id, in: services.windows)
            }
        case .moveWorkspace:
            // The row-drag path: window membership, then one reorder per the
            // slot (personal order, or move-workspace-to-group at the slot
            // counted without this workspace's own row).
            let target = drag.winner?.window ?? drag.source.window
            let sidebar = drag.winner?.provider as? SidebarTabDropTarget
            guard let bridge = sidebar?.bridgeForDrop ?? target?.sidebar else { return }
            let ids = [SidebarWorkspaceID(id)]
            switch sidebar?.lastDrop {
            case .newWorkspace(let section, let group, let index)?:
                let raw = DropPosition(section: section, group: group, index: index)
                bridge.accept(ids, at: WorkspaceMovePlan(window: bridge.model.sections).excluding([id], from: raw))
            case .intoGroup(let group)?:
                bridge.accept(ids, intoGroup: group)
            case .intoWorkspace?, nil:
                bridge.accept(ids, at: nil)
            }
        default:
            break
        }
    }
}
