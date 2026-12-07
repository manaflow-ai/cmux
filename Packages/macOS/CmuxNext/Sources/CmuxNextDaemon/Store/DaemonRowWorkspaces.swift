/// Which workspaces of one store hold a tab, a pane, a surface, a terminal or an agent session, as ids (`WorkspaceModel.id`, the sidebar
/// row's id): what the app gives `WorkspaceRowChanges` (CmuxNextCompat) as its resolvers, so a writer that knows only
/// its own key names the right rows. Each answer comes from the store's index in O(the records of that key), never a
/// walk of the workspaces, and reads no observed state (the caller is a writer, not a tracked reader).
///
/// A type of its own, not methods of `DaemonStore`: the store's type is at its line budget.
@MainActor
public struct DaemonRowWorkspaces {
    private let store: DaemonStore

    public init(_ store: DaemonStore) { self.store = store }

    /// The id of the workspace that holds tab `id` (`TabModel.id`); empty when the store lists no such tab.
    public func ids(holdingTab id: String) -> [String] { store.index.workspaceIDs(holdingTab: id) }

    /// The id of the workspace whose screens hold the pane with public or resource id `id` (`PaneModel.id`, the
    /// key of a window's tab selection); empty when the store lists no such pane. Reads the index only, never the
    /// workspace list.
    public func ids(holdingPane id: String) -> [String] { store.index.workspaceIDs(holdingPane: id) }

    /// The ids of the workspaces with a tab that shows the terminal with public id `terminal` (`term_…`,
    /// `TabModel.terminalResourceID`): one for each workspace with a view of it, in O(its views).
    public func ids(viewingTerminal terminal: String) -> [String] {
        store.index.workspaceIDs(viewingTerminal: ResourceID(rawValue: terminal))
    }

    /// The ids of the workspaces that hold a tab on terminal or page surface `surface` (`SurfaceID.rawValue`):
    /// normally one, none when the store shows no such surface.
    public func ids(holdingSurface surface: UInt64) -> [String] {
        store.index.workspaceIDs(holdingSurface: SurfaceID(rawValue: surface))
    }

    /// The ids of the workspaces with a tab that shows agent session `session` (the acpmux session id of
    /// `TabModel.agentSession`, as `DaemonStore.tabs(agentSession:)`), each once.
    public func ids(showingAgentSession session: String) -> [String] { store.index.workspaceIDs(showingAgentSession: session) }
}
