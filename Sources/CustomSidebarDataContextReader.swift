import CmuxNotifications
import SwiftUI

struct CustomSidebarDataContextIdentity: Hashable {
    let manager: ObjectIdentifier
    let unread: ObjectIdentifier

    init(tabManager: TabManager, sidebarUnread: SidebarUnreadModel) {
        manager = ObjectIdentifier(tabManager)
        unread = ObjectIdentifier(sidebarUnread)
    }
}

/// The inner State owns the shared observable store; the outer identity remounts it
/// if a SwiftUI location is rebound to a different manager or unread model.
@MainActor
struct CustomSidebarDataContextReader<Content: View>: View {
    let tabManager: TabManager
    let sidebarUnread: SidebarUnreadModel
    let content: (CustomSidebarDataContextStore) -> Content

    init(
        tabManager: TabManager,
        sidebarUnread: SidebarUnreadModel,
        @ViewBuilder content: @escaping (CustomSidebarDataContextStore) -> Content
    ) {
        self.tabManager = tabManager
        self.sidebarUnread = sidebarUnread
        self.content = content
    }

    var body: some View {
        CustomSidebarOwnedDataContextReader(
            tabManager: tabManager, sidebarUnread: sidebarUnread, content: content
        )
        .id(CustomSidebarDataContextIdentity(
            tabManager: tabManager, sidebarUnread: sidebarUnread
        ))
    }
}

