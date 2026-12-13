import Foundation

/// The sidebar flattening and the workspace set (`onWorkspaceListChanged`), whole or by one workspace (`SidebarSplices`).
extension DaemonStore {
    /// `workspace` joined the list at `index`: its section takes it at the next publication, with no walk of the list.
    func sidebarJoined(_ workspace: WorkspaceModel, at index: Int) {
        if !sidebarNeedsRecompute { noteSplice(sidebarSplices.join(workspace, at: index, in: workspaceList, published: sidebarSections)) }
    }
    func sidebarLeft(_ workspace: WorkspaceModel) { // it left the list: its section drops it at the next publication
        if !sidebarNeedsRecompute { noteSplice(sidebarSplices.leave(workspace, published: sidebarSections)) }
    }
    private func noteSplice(_ visits: Int?) { // the workspaces it read; nil: it could not place the workspace, so the sidebar flattens whole
        if let visits { sidebarWorkspaceVisits &+= visits } else { sidebarNeedsRecompute = true }
    }
    /// Publishes the splices since the last flattening, once (a stand-in lifted for a batch and put back publishes nothing).
    func publishSidebarSplices() {
        let (ran, sections) = sidebarSplices.take()
        if ran { listGeneration &+= 1 }
        if let sections { sidebarSections = sections }
    }
    /// Runs `onWorkspaceListChanged` when the workspace set differs from the last one reported (outside a batch, once loaded). Order is not membership: a move or a group change leaves the set as it
    /// was. Tracked without a hook too: a hook installed later runs for the next change, not for a set its installer (`reconcileMembership`) has just read.
    func workspaceListMayHaveChanged() {
        guard applyDepth == 0, isLoaded, checkedListGeneration != listGeneration else { return }
        checkedListGeneration = listGeneration
        let (changed, visits) = sidebarSplices.setChanged(&notifiedWorkspaceList) { workspaces }
        workspaceSetVisits &+= visits
        guard changed else { return }
        workspaceSetRevision &+= 1
        onWorkspaceListChanged?()
    }
    func recomputeSidebar() { // the whole flattening: every workspace is read once
        let list = workspaces
        let (sections, changed) = sidebarSplices.flattenWhole(list, groups: groups, published: sidebarSections)
        (listGeneration, sidebarWorkspaceVisits) = (listGeneration &+ 1, sidebarWorkspaceVisits &+ list.count)
        if changed { sidebarSections = sections }
    }
}
