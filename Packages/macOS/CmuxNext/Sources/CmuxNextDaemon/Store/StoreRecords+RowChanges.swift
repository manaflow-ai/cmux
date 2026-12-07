import CmuxNextCompat

/// How a daemon record says that its workspace's sidebar row changed (`WorkspaceRowChanges`, CmuxNextCompat).
///
/// A record field a sidebar row shows reports when its value changed (its `didSet` compares with the old value,
/// a list compares its records), through the record's own parents up to its workspace, which reports to the sink
/// of the store that lists it (``DaemonStore/rows``). The parents are the ones the unread count keeps
/// (`unreadPane`, `unreadScreen`, `unreadWorkspace`, `unreadStore`: set at every write of a tab, pane, screen or
/// workspace list), so the climb is four pointers, no lookup. A record no list holds yet (one being built, a tab of
/// a pane whose list is held, a workspace the store does not list) names nothing: the list's own write names its
/// workspace when it lands.
///
/// A tab's own write carries the tab's id, so a workspace that shows that tab in another's place is named too
/// (`WorkspaceRowChanges.changed(_:holding:)`). Inside an apply (an event batch, a snapshot, an intent: the store
/// opens the sink's batch) every workspace is reported once, when the apply ends; a write outside any apply (a
/// tab's command timer, this client's own read of a notification) reports at once.
extension TabModel {
    /// A field of this tab that a sidebar row shows changed.
    func rowChanged() { unreadPane?.rowChanged(tab: id) }
}

extension PaneModel {
    /// This pane's tab list, first tab, focus stamp or default tab changed, or a field of its tab `tab`.
    func rowChanged(tab: String? = nil) { unreadScreen?.rowChanged(tab: tab) }
}

extension ScreenModel {
    /// This screen's tree, zoom, pane list or active mark changed, or something a pane of it reports.
    func rowChanged(tab: String? = nil) { unreadWorkspace?.rowChanged(tab: tab) }
}

extension WorkspaceModel {
    /// A field of this workspace that its sidebar row shows changed, or something a screen of it reports.
    func rowChanged(tab: String? = nil) {
        guard let rows = unreadStore?.rows else { return }
        if let tab { rows.changed(id, holding: tab) } else { rows.changed(id) }
    }
}
