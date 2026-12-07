import CmuxNextCompat

/// The workspaces that hold a tab, a pane, a surface, a terminal or an agent session, as ids (`WorkspaceModel.id`,
/// the sidebar row's id), from the index and its parents: each is O(the records of that key), never a walk of the
/// workspaces. ``DaemonRowWorkspaces`` is their public face.
extension StoreIndex {
    /// The id of the workspace that holds tab `id` (`TabModel.id`); empty when no indexed tab has it.
    func workspaceIDs(holdingTab id: String) -> [String] {
        guard let tab = tabsByID[id], let workspace = workspaceID(holding: tab) else { return [] }
        return [workspace]
    }

    /// The id of the workspace whose screens hold the pane with public or resource id `id` (`PaneModel.id`,
    /// `pane_…`); empty when no indexed pane has it.
    func workspaceIDs(holdingPane id: String) -> [String] {
        guard let found = panesByResource[ResourceID(rawValue: id)] ?? pane(id: id),
              let holder = screen(holding: found).flatMap({ workspace(holding: $0) }) else { return [] }
        return [holder.id]
    }

    /// The ids of the workspaces that hold a tab record on `surface`: normally one.
    func workspaceIDs(holdingSurface surface: SurfaceID) -> [String] {
        workspaceIDs(holding: tabs(onSurface: surface))
    }

    /// The ids of the workspaces with a tab that shows terminal `terminal` (its public id, `term_…`): one for each
    /// workspace with a view of it, each once.
    func workspaceIDs(viewingTerminal terminal: ResourceID) -> [String] {
        workspaceIDs(holding: tabs(terminalResource: terminal))
    }

    /// The ids of the workspaces with a tab that shows acpmux session `session`, each once.
    func workspaceIDs(showingAgentSession session: String) -> [String] {
        workspaceIDs(holding: tabs(agentSession: session))
    }

    /// The rows of the workspaces that hold a tab on `surface` may show something else now: a write the store keeps
    /// by surface (a notification's text), which no record's own field reports.
    func rowChanged(surface: SurfaceID, _ rows: WorkspaceRowChanges) {
        rows.changed(workspaceIDs(holdingSurface: surface))
    }

    /// Gives every indexed tab its store's former hosts (``DaemonStore/formerLocalHosts``, set once at launch on
    /// this Mac's own store): each tab whose copy differs reports its row.
    func setFormerLocalHosts(_ hosts: [String: String]) {
        for tab in tabsBySurface.values where tab.formerLocalHosts != hosts { tab.formerLocalHosts = hosts }
    }

    private func workspaceIDs(holding tabs: [TabModel]) -> [String] {
        var ids: [String] = []
        for tab in tabs {
            guard let id = workspaceID(holding: tab), !ids.contains(id) else { continue }
            ids.append(id)
        }
        return ids
    }

    private func workspaceID(holding tab: TabModel) -> String? {
        pane(holding: tab).flatMap(screen(holding:)).flatMap(workspace(holding:))?.id
    }
}
