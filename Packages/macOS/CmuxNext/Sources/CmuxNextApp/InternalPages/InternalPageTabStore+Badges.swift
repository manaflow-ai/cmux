import CmuxNextDaemon
import CmuxNextPages

extension InternalPageTabStore {
    /// The badge a store tab's page shows on it (a helper app's), nil for none: read by the key its name reads
    /// (``shownKey(_:)``), so another machine's routed tab shows none.
    func badgeCount(ofStoreTab tab: TabModel) -> Int? {
        shownKey(tab).flatMap { key in tab.page.flatMap { providers[InternalPageID(rawValue: $0)]?.badgeCount(for: key) } }
    }
}
