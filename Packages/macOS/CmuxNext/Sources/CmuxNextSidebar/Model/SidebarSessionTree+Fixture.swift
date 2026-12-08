extension SidebarSessionTree {
    /// `state` with ``fixtureParents`` added (captures only, `debug.sidebar_rows {lineage_fixture}`): who-started-whom
    /// every pass of the feed keeps, so a capture shows agent-started rows without running an agent.
    public func pinningFixture(_ state: SidebarSessionTreeState?) -> SidebarSessionTreeState? {
        guard !fixtureParents.isEmpty else { return state }
        var pinned = state ?? SidebarSessionTreeState()
        pinned.parents.merge(fixtureParents) { _, fixture in fixture }
        return pinned
    }
}
