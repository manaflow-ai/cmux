import Foundation

extension Notification.Name {
    /// Posted after a workspace commits a selected/focused surface change.
    /// Workspace.applyTabSelection must post this after committing its request.
    static let customSidebarWorkspaceDataDidChange =
        Notification.Name("cmux.customSidebarWorkspaceDataDidChange")
    static let customSidebarAgentServiceDidChange =
        Notification.Name("cmux.customSidebarAgentServiceDidChange")
}

