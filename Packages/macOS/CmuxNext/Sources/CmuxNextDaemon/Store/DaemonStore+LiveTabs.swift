// Which tabs a store's live tree lists, for the App's watchers that let go of a closed tab's view,
// surface or page (GoneTabWatch, AgentTabStore, InternalPageTabStore). They ask about the few tabs they
// track by O(1) lookups and wake on the store's tab-list revision, never by building the set of
// every tab of every workspace on each change: a script that moves panes or adds columns in 50
// workspaces then costs each watcher its own tabs, not the session (CLAUDE.md "Go past Chrome
// where cmux is scripted").
extension DaemonStore {
    /// The tab-list revision while the store is connected with a loaded tree, else nil: what a
    /// gone-tab watcher observes. It changes when a tab comes, goes or moves, or a pane comes or goes (``tabListRevision``).
    public var liveTabListRevision: UInt64? {
        guard case .connected = connectionState, isLoaded else { return nil }
        return tabListRevision
    }

    /// Whether the live tree lists the tab with durable id `id`; nil while the store has no live
    /// tree (disconnected or not loaded), when no tab may be called gone.
    public func liveTreeLists(tab id: String) -> Bool? {
        guard liveTabListRevision != nil else { return nil }
        // A tab a person's close only hides while the daemon's read decides (`HiddenTabClose`) is still the daemon's:
        // its content stays until the close is sent, so a Cancel brings back the same view (review of #31875).
        return tab(id: id) != nil || heldTabIDs.contains(id)
    }

    /// Tabs hidden by a pending ``Intent/closeTabs(surfaces:)`` the caller holds back from the daemon, or the tabs of a
    /// closed workspace its window still shows (``holdTabs(_:)``): out of the visible state, still listed by the live
    /// tree for its watchers. Returns the ones not held before, which are the caller's to release.
    @discardableResult public func holdTabs(_ ids: Set<String>) -> Set<String> {
        let added = ids.subtracting(heldTabIDs)
        heldTabIDs.formUnion(added)
        return added
    }

    /// The hide of `ids` ended (the close went out, or the tabs came back). One the tree no longer lists is gone now:
    /// the tab list changed for its watchers, which otherwise heard it only with the next tree change.
    public func releaseHeldTabs(_ ids: Set<String>) {
        heldTabIDs.subtract(ids)
        guard liveTabListRevision != nil, ids.contains(where: { tab(id: $0) == nil }) else { return }
        tabListRevision &+= 1
        for sweep in heldTabsGone.values { sweep() } // now, before a teardown in this turn; their streams find nothing more
    }

    /// Holds the tabs `workspace` lists now (``holdTabs(_:)``): a closed workspace its window still shows, whose chats and
    /// terminals keep drawing until that window's hold ends. `afterHold` takes their release, run when the hold ends
    /// (false: released now). A hold cancelled with its window drops it, as it drops the closed workspace's teardown.
    public func holdTabs(of workspace: WorkspaceModel, until afterHold: (@escaping () -> Void) -> Bool) {
        let held = holdTabs(Set(workspace.screens.flatMap(\.panes).flatMap(\.tabs).map(\.id)))
        if !afterHold({ [weak self] in self?.releaseHeldTabs(held) }) { releaseHeldTabs(held) }
    }

    /// Whether the live tree lists the pane with durable id `id` (``PaneModel/id``); nil while the
    /// store has no live tree (disconnected or not loaded), when no pane may be called gone.
    public func liveTreeLists(pane id: String) -> Bool? {
        guard liveTabListRevision != nil else { return nil }
        return index.listsPane(id: id)
    }
}
