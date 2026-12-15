public import CmuxNextDaemon

extension EmptyWorkspaceRepair {
    /// Whether `key` is about to change by itself: its first terminal is on
    /// its way (this app's create, or a repair) or it is being closed. An
    /// empty workspace that is settling is not waiting for the user.
    public func isSettling(_ key: WorkspaceKey) -> Bool { states[key] != nil }

    /// Why `key`'s first terminal did not start, while it is still empty.
    public func failure(_ key: WorkspaceKey) -> String? { failures[key] }

    /// This repair with ``keepsEmpty`` set (for a stored property's initializer): a window's dock stays empty on its
    /// empty Dock page; `createFirstTab(_:terminal:using:created:)` fills it when the page asks (New Chat, New Terminal, Open Chief).
    public func keepingEmpty(_ rule: @escaping @MainActor (WorkspaceKey) -> Bool) -> EmptyWorkspaceRepair {
        keepsEmpty = rule
        return self
    }
}
