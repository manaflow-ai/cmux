public import CmuxNextDaemon
public import CmuxNextDesign
public import CmuxNextSidebar

extension SidebarMapping {
    /// The band items (pinned tiles, top rows) of `workspaces`, in order: each row as `rows` maps it with `pageFace`,
    /// the face the list's rows read (`AppServices.sidebarPageFace`), and its shell's folder as the label.
    /// Pinning moves a row and never renames it: an item shows the title its list row shows, the workspace's own name
    /// or the auto name the face gives one nobody named (Lawrence 2026-11-07: "i pinned a workspace and it's name
    /// disappeared and went back to workspace-936"; the favicon-only face it read fell back to the daemon's name).
    /// Pinning never hides that a workspace is unread either: the item draws the blue dot its list row would
    /// (`showsUnread`, the list's `notifications.attention.showOnSidebar`). Jump to Latest Unread (Shift-Command-U)
    /// reads the same state (`WorkspaceModel.showsUnreadDot`), so it never lands on a pinned row without a dot
    /// (Lawrence 2026-12-07: "it focuses a workspace that i think is indeed unread, but doesnt look unread").
    public func tileInfos(_ workspaces: [(workspace: WorkspaceModel, machine: MachineID)],
                          pageFace: @escaping (WorkspaceModel, TabModel, TabModel?) -> PageFace, frontedTab: @escaping (TabModel) -> TabModel? = { _ in nil },
                          homeShellTitle: (MachineID) -> String?, showsUnread: Bool = true,
                          faces: SidebarFaceBatch? = nil) -> [SidebarItemInfo] {
        let mapped = self.rows(workspaces, showsUnread: showsUnread, pageFace: pageFace, frontedTab: frontedTab,
                               homeShellTitle: homeShellTitle, foldersLabel: true, faces: faces)
        return zip(workspaces, mapped).map { item, row in
            var info = SidebarItemInfo(workspaceRow: row, color: color(item.workspace.color))
            (info.unreadDot, info.activity) = Self.bandMark(unread: row.unread.isUnread, activity: row.activity)
            info.activityStyle = row.activityStyle
            (info.workspace, info.workspaceRow) = (row.id, row) // the row's hover card reads `workspaceRow`
            return info
        }
    }

    /// A band item's one mark, as a list row's badge picks it (`WorkspaceRowBadges.simple`, never two dots): an error
    /// or a wait for the person, else the blue unread dot, else the work or the done mark.
    static func bandMark(unread: Bool, activity: StatusIndicatorState) -> (dot: Bool, activity: StatusIndicatorState) {
        switch activity {
        case .error, .waiting: (false, activity)
        case .idle, .busy, .paused, .working, .success: unread ? (true, .idle) : (false, activity)
        }
    }
}
