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

    /// Where Jump to Latest Unread (Shift-Command-U) may land, in tree order: every place a sidebar dot stands for
    /// (``WorkspaceModel/showsUnreadDot``, the rule the list rows and the pinned items draw by). Each tab that shows
    /// unread (``TabModel/showsUnread``) ranks by its unread notification's time, a tab marked unread or asked about
    /// by an agent as the oldest; a workspace whose dot is its own mark alone lands at its front tab, as the oldest.
    /// So the key lands only where a dot shows and reaches every dot (Lawrence 2026-12-07: "it focuses a workspace
    /// that i think is indeed unread, but doesnt look unread").
    public func unreadDotPlaces() -> [UnreadPlace] {
        workspaces.filter(\.showsUnreadDot).flatMap { workspace -> [UnreadPlace] in
            let panes = workspace.screens.flatMap(\.panes)
            let places = panes.flatMap { pane in
                pane.tabs.filter(\.showsUnread).map {
                    UnreadPlace(workspace: workspace, pane: pane, tab: $0, createdAtMs: $0.hasUnread ? $0.notification?.createdAtMs : nil)
                }
            }
            guard places.isEmpty else { return places }
            // The front tab: the selected one of the pane focused last.
            guard let pane = panes.filter({ !$0.tabs.isEmpty }).max(by: { $0.focusedAt < $1.focusedAt }) else { return [] }
            let tab = pane.tabs[pane.tabs.indices.contains(pane.defaultTabIndex) ? pane.defaultTabIndex : 0]
            return [UnreadPlace(workspace: workspace, pane: pane, tab: tab, createdAtMs: nil)]
        }
    }
}
