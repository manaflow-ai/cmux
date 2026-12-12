import Foundation

extension DaemonStore {
    /// The closed tab that stand-in tab `id` shows again, while its reopen is not answered (``ClosedTabLook``,
    /// `ReopenedTabCommand`); nil for any other tab.
    ///
    /// The app keeps what the store cannot of a closed page tab (its page's last frame), by the closed tab's id. The
    /// stand-in of its reopen has an id of its own, so the view the app makes for the stand-in asks here which tab it
    /// is: by the reopen's own create intent, never by a guess from what the two show.
    public func closedTab(shownBy id: String) -> ResourceID? {
        guard ProvisionalTab.isProvisional(id) else { return nil }
        return closedLooks.reopening.first { reopen in
            intentLog.entries.contains { $0.transaction == reopen.transaction && $0.kind.standInTab?.tabResourceID?.rawValue == id }
        }?.look.tab
    }

    /// The daemon tab that took stand-in tab `id`'s place, whichever pane lists it; nil for any other id and for a
    /// stand-in still shown. What the app made for a stand-in that left the tree (its page) goes to that tab.
    public func tab(inPlaceOfStandIn id: String) -> TabModel? {
        guard ProvisionalTab.isProvisional(id), let surface = intentLog.replacement(ofStandIn: id) else { return nil }
        return tab(surface: surface)
    }
}
