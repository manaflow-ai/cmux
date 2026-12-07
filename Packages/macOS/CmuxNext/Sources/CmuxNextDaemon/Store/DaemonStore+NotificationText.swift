/// The text of a tab's unread notification (``NotificationTexts``), which its workspace's hover card shows (and its
/// sidebar row, with `sidebar.workspaceRow.notification` on, classic's `sidebar.showNotificationMessage`): the body,
/// else the title, trimmed.
extension DaemonStore {
    /// The text of `tab`'s unread notification, nil when it has none.
    public func notificationText(for tab: TabModel) -> String? { notificationTexts.text(for: tab) }

    /// Seeds the texts of notifications posted before this connection from the `list-notifications` ledger (newest
    /// first), as one report of the rows whose text changed.
    public func seedNotificationTexts(_ ledger: [ListNotificationsRequest.Entry]) {
        rows.batch { notificationTexts.seed(ledger, in: self) }
    }
}
