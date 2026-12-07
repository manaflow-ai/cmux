/// One tab an unread verb acts on, in its pane and workspace, with the time that ranks it.
@MainActor
public struct UnreadPlace {
    public let workspace: WorkspaceModel
    public let pane: PaneModel
    public let tab: TabModel
    /// When its unread notification was posted; nil ranks it as the oldest.
    public let createdAtMs: UInt64?
}

extension DaemonStore {
    /// The read verbs' places (Mark Oldest Read and Jump to Next, Mark All Read): the tabs with an unread
    /// notification, in tree order. A workspace whose kept unread count is zero is skipped unread.
    public func unreadNotificationPlaces() -> [UnreadPlace] {
        workspaces.filter { $0.unreadCount > 0 }.flatMap { workspace in
            workspace.screens.flatMap(\.panes).flatMap { pane in
                pane.tabs.filter(\.hasUnread).map { UnreadPlace(workspace: workspace, pane: pane, tab: $0, createdAtMs: $0.notification?.createdAtMs) }
            }
        }
    }

    /// Where Jump to Latest Unread may land (red stub: today's rule, the tabs with an unread notification).
    public func unreadDotPlaces() -> [UnreadPlace] { unreadNotificationPlaces() }
}
