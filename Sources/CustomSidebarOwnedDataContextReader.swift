import CmuxNotifications
import SwiftUI

@MainActor
struct CustomSidebarOwnedDataContextReader<Content: View>: View {
    @State private var store: CustomSidebarDataContextStore
    let content: (CustomSidebarDataContextStore) -> Content

    init(
        tabManager: TabManager,
        sidebarUnread: SidebarUnreadModel,
        content: @escaping (CustomSidebarDataContextStore) -> Content
    ) {
        _store = State(initialValue:
            tabManager.customSidebarDataContextStore(sidebarUnread: sidebarUnread)
        )
        self.content = content
    }

    var body: some View { content(store) }
}
