import CmuxNextActions
import CmuxNextDaemon
import CmuxNextNotifications

typealias TabUnreadMark = CmuxNextNotifications.TabUnreadMark

extension TabUnreadMark {
    /// Toggles `tab`: reads its notification and clears its mark when it shows
    /// unread, else marks it unread. Throws the refusal when the tab's daemon
    /// cannot keep the mark (an older daemon than the app: restart it).
    static func toggle(_ tab: TabModel, pane: PaneModel, context: AppActionContext) throws {
        let daemon = context.services.daemon(for: pane)
        switch step(showsUnread: tab.showsUnread) {
        case .read:
            if tab.attention != nil {
                guard daemon.supports(DaemonCapability.tabAttentionRequestID.rawValue), daemon.store.servesStateResources else {
                    throw ActionFailure(message: daemon.missingCapabilityMessage(DaemonCapability.tabAttentionRequestID.rawValue))
                }
            }
            if tab.hasUnread { try NotificationHandlers.acknowledge([tab.surface], context) }
            if tab.markedUnread { try set(false, tab: tab, daemon: daemon) }
            if tab.attention != nil { try clearAttention(tab: tab, daemon: daemon) }
        case .markUnread:
            try set(true, tab: tab, daemon: daemon)
        }
    }
}
