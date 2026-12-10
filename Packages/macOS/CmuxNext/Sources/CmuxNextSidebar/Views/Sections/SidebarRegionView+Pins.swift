import AppKit

/// A region's workspace pins: the App's Pin/Unpin Workspace for its rows (`SidebarModel.workspacePin`).
extension SidebarRegionView {
    var pinHook: (isPinned: (WorkspaceID) -> Bool?, toggle: (WorkspaceID) -> Void)? {
        docList?.model.workspacePin ?? workspacePin?()
    }

    /// Unpins `workspace`, a row this region draws pinned (Leo 2026-11-29: "i can neither unpin by clicking the pin
    /// icon nor can i do anything with right clicking the workspace"): in that direction, never a toggle, which would
    /// pin it again where the pin predicate disagrees with the drawn row; the toggle only without that hook.
    func unpin(_ workspace: WorkspaceID) {
        if let set = docList?.model.workspaceSetPinned ?? workspaceSetPinned?() { return set(workspace, false) }
        pinHook?.toggle(workspace)
    }
}
