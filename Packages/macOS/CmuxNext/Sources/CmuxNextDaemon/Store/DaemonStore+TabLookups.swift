extension DaemonStore {
    // The lookups below read their own tab's cell first (StoreIndex+TabWaits.swift), so a tracked caller (a wait
    // for a tab to appear or move) hears that tab come, go or change pane, and no other tab's change;
    // `tab(surface:)` (hot paths) reads nothing (a wait by surface reads `tabListRevision` itself, as
    // AppServices.locateTab does).
    public func tab(terminal: TerminalID) -> TabModel? {
        index.tabWaits.read(.terminal(terminal))
        return index.tabsByTerminal[terminal]
    }
    /// The tab of a public terminal id (`term_…`, `CMUX_TUI_TERMINAL_ID`).
    public func tab(terminalResource id: ResourceID) -> TabModel? {
        index.tabWaits.read(.terminalResource(id))
        return index.tabsByTerminalResource[id]
    }
    /// The tab with durable id `id` (`TabModel.id`).
    public func tab(id: String) -> TabModel? {
        index.tabWaits.read(.id(id))
        return index.tabsByID[id]
    }
    public func tab(resourceID id: ResourceID) -> TabModel? { index.tabWaits.read(.resource(id)); return index.tabsByResource[id] }
    /// The tab with durable id or tab resource id `id` (a tab first seen
    /// without a `tab_` resource id keeps its first id; links name it by
    /// the resource id).
    public func tab(idOrResource id: String) -> TabModel? {
        index.tabWaits.read(.id(id))
        index.tabWaits.read(.resource(ResourceID(rawValue: id)))
        return index.tabsByID[id] ?? index.tabsByResource[ResourceID(rawValue: id)]
    }
    /// The pane currently holding `surface`.
    public func pane(containing surface: SurfaceID) -> PaneModel? {
        index.tabWaits.read(.surface(surface))
        return index.tabsBySurface[surface].flatMap(index.pane(holding:))
    }

    /// The pane holding `tab` (by identity).
    public func pane(holding tab: TabModel) -> PaneModel? {
        index.tabWaits.read(.surface(tab.surface))
        return index.pane(holding: tab)
    }
}
