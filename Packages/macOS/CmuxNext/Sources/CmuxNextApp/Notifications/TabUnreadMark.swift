import CmuxNextDaemon
import CmuxNextNotifications

typealias TabUnreadMark = CmuxNextNotifications.TabUnreadMark

@MainActor
extension CmuxNextNotifications.TabUnreadMark {
    /// Toggles `tab` on its owning daemon (`Option-Command-U`, palette Mark Tab Unread, and tab menu).
    static func toggle(_ tab: TabModel, pane: PaneModel, context: AppActionContext) throws {
        let daemon = context.services.daemon(for: pane), notifications = context.services.notifications
        try toggle(
            tab, daemon: daemon, hasFinishedRing: notifications.hasAgentFinishedRing(tab, on: daemon),
            clearAgentFinished: { notifications.clearAgentFinished(tab) },
            acknowledge: { notifications.acknowledge(tab, owner: daemon) },
            noteMarkedWhileViewed: { notifications.noteMarkedWhileViewed(tab, in: pane, on: daemon) })
    }
}
