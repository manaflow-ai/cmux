public import CmuxNextDaemon
public import CmuxNextSidebar
public import CmuxNextDesign

extension SidebarMapping {
    /// The band items (pinned tiles, top rows) of `workspaces`, in order: each row as `rows` maps it with `pageFace`,
    /// the face the list's rows read (`AppServices.sidebarPageFace`), and its shell's folder as the label. An unread
    /// workspace's item shows the blue dot its list row shows (`showsUnread`, `notifications.attention.showOnSidebar`):
    /// mapped with no unread state, a pinned workspace never showed a finished chat's dot
    /// (https://github.com/manaflow-ai/cmux/issues/74457).
    /// Pinning moves a row and never renames it: an item shows the title its list row shows, the workspace's own name
    /// or the auto name the face gives one nobody named (Lawrence 2026-11-07: "i pinned a workspace and it's name
    /// disappeared and went back to workspace-936"; the favicon-only face it read fell back to the daemon's name).
    public func tileInfos(_ workspaces: [(workspace: WorkspaceModel, machine: MachineID)],
                          pageFace: @escaping (WorkspaceModel, TabModel, TabModel?) -> PageFace,
                          homeShellTitle: (MachineID) -> String?, showsUnread: Bool = DesignSettings.shared.attention.showsOnSidebar,
                          faces: SidebarFaceBatch? = nil) -> [SidebarItemInfo] {
        let mapped = self.rows(workspaces, showsUnread: showsUnread, pageFace: pageFace,
                               homeShellTitle: homeShellTitle, foldersLabel: true, faces: faces)
        return zip(workspaces, mapped).map { item, row in
            var info = SidebarItemInfo(workspaceRow: row, color: color(item.workspace.color))
            info.activity = row.activity
            info.activityStyle = row.activityStyle
            info.unreadDot = row.unread.isUnread
            (info.workspace, info.workspaceRow) = (row.id, row) // the row's hover card reads `workspaceRow`
            return info
        }
    }
}
