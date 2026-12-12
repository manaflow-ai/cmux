import AppKit

extension SidebarListViewComponents {
    /// The selectable rows in visual order (placeholders left out).
    var visibleWorkspaceOrder: [WorkspaceID] {
        let placeholders = Set(model.allWorkspaces.filter { $0.rowState == .placeholder }.map(\.id))
        return displayed.rows.compactMap { if case let .workspace(id) = $0.key, !placeholders.contains(id) { id } else { nil } }
    }
}
