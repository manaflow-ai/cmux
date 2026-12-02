extension SidebarModel {
    /// The selection left `old`: a member of a collapsed group keeps drawing beside the active one, an
    /// agent-started session keeps its row (``keptStartedRows``), and the workspace is stamped as last looked at now
    /// (`SidebarLookedStore`).
    func noteLeft(_ old: SidebarItem?) {
        guard case let .workspace(id)? = old else { return }
        if let group = collapsedGroup(of: id) { revealedMembers[group, default: []].insert(id) }
        // Recorded in the same turn as the selection that leaves it, so the list lays out once, with the row in it.
        if SidebarSessionTree.shared.state?.parents[id] != nil { lookedStarted.insert(id) }
        // Only the hover card's "since you looked" line reads the stamps.
        SidebarLookedStore.shared.stamp(id)
    }

    /// The agent-started sessions this window draws while `sidebar.showAgentSessions` hides the rest: the selection,
    /// and every one the person showed in this window since, until it closes. Leaving a workspace never takes its row
    /// away: Settings… from one (it shows the window's Settings tab, in another workspace) hid the workspace the
    /// person was in (Leo 2026-11-30).
    public var keptStartedRows: Set<WorkspaceID> {
        lookedStarted.isEmpty ? selection : selection.union(lookedStarted.lazy.filter { self.workspace($0) != nil })
    }
}
