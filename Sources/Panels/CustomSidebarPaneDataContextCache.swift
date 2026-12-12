import CmuxNotifications
import Foundation

/// Shares one semantic snapshot among this window's sidebar mounts.
@MainActor
final class CustomSidebarPaneDataContextCache {
    private final class Entry {
        weak var store: CustomSidebarDataContextStore?
        init(_ store: CustomSidebarDataContextStore) { self.store = store }
    }

    private var entries: [ObjectIdentifier: Entry] = [:]

    func store(tabManager: TabManager, sidebarUnread: SidebarUnreadModel) -> CustomSidebarDataContextStore {
        let identity = ObjectIdentifier(sidebarUnread)
        if let store = entries[identity]?.store { return store }
        entries = entries.filter { $0.value.store != nil }
        let store = CustomSidebarDataContextStore(tabManager: tabManager, sidebarUnread: sidebarUnread)
        entries[identity] = Entry(store)
        return store
    }
}
