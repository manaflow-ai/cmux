/// One place an unread verb acts on, with the time that ranks it.
@MainActor
public struct UnreadPlace {
    public let workspace: WorkspaceModel
    /// The tab and its pane; nil for a workspace whose dot is its own mark alone (Mark as Unread on its row).
    public let tab: (pane: PaneModel, tab: TabModel)?
    /// When it became unread: its notification's time, or when an agent asked; nil ranks it as the oldest.
    public let createdAtMs: UInt64?
}

extension DaemonStore {
    /// The read verbs' places (Mark Oldest Read and Jump to Next, Mark All Read): the tabs with an unread
    /// notification, in tree order. A workspace whose kept unread count is zero is skipped unread.
    public func unreadNotificationPlaces() -> [UnreadPlace] {
        workspaces.filter { $0.unreadCount > 0 }.flatMap { workspace in
            workspace.screens.flatMap(\.panes).flatMap { pane in
                pane.tabs.filter(\.hasUnread).map { UnreadPlace(workspace: workspace, tab: (pane, $0), createdAtMs: $0.notification?.createdAtMs) }
            }
        }
    }

    /// Where Jump to Latest Unread (Shift-Command-U) may land, in tree order: every place a sidebar dot stands for
    /// (``WorkspaceModel/showsUnreadDot``, the rule the list rows and the pinned items draw by). A tab that shows
    /// unread (``TabModel/showsUnread``) ranks by its unread notification's time, else by when its agent asked; a tab
    /// marked unread by hand ranks as the oldest. A workspace whose dot is its own mark alone is one place with no tab.
    /// So the key lands only where a dot shows and reaches every dot (Lawrence 2026-12-07: "it focuses a workspace
    /// that i think is indeed unread, but doesnt look unread"). The workspaces are read by their kept counts: only a
    /// workspace with a dot has its tabs read.
    /// `shownTab` and `shownWorkspace` (what the active window shows) are left out while another place remains, so a
    /// second press goes on to the next dot: an agent's request and a workspace's own mark stay until they are cleared.
    public func unreadDotPlaces(shownTab: String? = nil, shownWorkspace: String? = nil) -> [UnreadPlace] {
        let places = everyUnreadDotPlace()
        let others = places.filter { $0.tab.map { $0.tab.id != shownTab } ?? ($0.workspace.id != shownWorkspace) }
        return others.isEmpty ? places : others
    }

    private func everyUnreadDotPlace() -> [UnreadPlace] {
        workspaces.filter(\.showsUnreadDot).flatMap { workspace -> [UnreadPlace] in
            let places = workspace.screens.flatMap(\.panes).flatMap { pane in
                pane.tabs.filter(\.showsUnread).map { tab in
                    UnreadPlace(workspace: workspace, tab: (pane, tab),
                                createdAtMs: tab.hasUnread ? tab.notification?.createdAtMs : tab.attention?.atMs)
                }
            }
            return places.isEmpty ? [UnreadPlace(workspace: workspace, tab: nil, createdAtMs: nil)] : places
        }
    }
}
