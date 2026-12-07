public import CmuxNextCompat
public import CmuxNextDaemon

/// Which workspaces' sidebar rows read a tab, a surface, a pane, an agent session or a terminal: the resolvers of
/// the app's ``WorkspaceRowChanges``, asked of every machine's store, so a writer that knows only its own key names
/// the right rows. The composition root makes one and installs it once (``install(in:)``).
///
/// Each answer comes from a store's row lookups (`DaemonRowWorkspaces`: its index, no observed state read, no walk
/// of the workspaces), in O(the records of that key). A key no store lists names nothing (no listed row shows it).
///
/// A row reads more than the records its own workspace holds, and each such case is answered here:
/// - a Cloud tab a Mac tab shows in place: the Mac tab's workspace reads the Cloud tab (``macTabsShowing``);
/// - a chat a terminal wears the look of: the terminal's workspace reads the chat's session (``surfacesWearing``);
/// - a tab the tab store renamed: a writer may still name it by its provisional id (``renamedTab``).
@MainActor
public struct SidebarRowResolvers {
    /// Every machine's store, now.
    public var stores: @MainActor () -> [DaemonStore]
    /// The stable id of a tab a writer names by a provisional id, nil when it was never renamed.
    public var renamedTab: @MainActor (String) -> String? = { _ in nil }
    /// The ids of the Mac tabs that show Cloud tab `id` in place.
    public var macTabsShowing: @MainActor (String) -> [String] = { _ in [] }
    /// The id of the Mac tab that shows the chat of Cloud workspace `id` in place.
    public var macTabShowingWorkspace: @MainActor (String) -> String? = { _ in nil }
    /// The surfaces of the terminals that wear the look of agent session `id` (its bare id).
    public var surfacesWearing: @MainActor (String) -> [UInt64] = { _ in [] }

    public init(stores: @escaping @MainActor () -> [DaemonStore]) { self.stores = stores }

    /// Sets `rows`' resolvers to these.
    public func install(in rows: WorkspaceRowChanges) {
        var resolvers = WorkspaceRowChanges.Resolvers()
        resolvers.tab = { [self] id in workspaces(readingTab: id) }
        resolvers.alsoShowingTab = { [self] id in macTabsShowing(id).flatMap(workspaces(holdingTab:)) }
        resolvers.alsoShowing = { [self] id in macTabShowingWorkspace(id).map(workspaces(holdingTab:)) ?? [] }
        resolvers.surface = { [self] id in workspaces(holdingSurface: id) }
        resolvers.pane = { [self] id in workspaces(holdingPane: id) }
        resolvers.session = { [self] id in workspaces(showingSession: id) }
        resolvers.terminal = { [self] id in workspaces(viewingTerminal: id) }
        rows.resolvers = resolvers
    }

    /// The workspace that lists tab `id`, on any machine, and the workspaces of the Mac tabs that show it in place.
    public func workspaces(readingTab id: String) -> [String] {
        workspaces(holdingTab: id) + macTabsShowing(id).flatMap(workspaces(holdingTab:))
    }

    func workspaces(holdingTab id: String) -> [String] {
        let renamed = renamedTab(id)
        return stores().flatMap { store in
            let rows = DaemonRowWorkspaces(store), ids = rows.ids(holdingTab: id)
            return ids.isEmpty ? renamed.map { $0 == id ? [] : rows.ids(holdingTab: $0) } ?? [] : ids
        }
    }

    func workspaces(holdingSurface id: UInt64) -> [String] {
        stores().flatMap { DaemonRowWorkspaces($0).ids(holdingSurface: id) }
    }

    /// The workspaces with a tab that shows session `id` as a chat, and those of the terminals that wear its look.
    func workspaces(showingSession id: String) -> [String] {
        stores().flatMap { DaemonRowWorkspaces($0).ids(showingAgentSession: id) } + surfacesWearing(id).flatMap(workspaces(holdingSurface:))
    }

    func workspaces(holdingPane id: String) -> [String] {
        stores().flatMap { DaemonRowWorkspaces($0).ids(holdingPane: id) }
    }

    func workspaces(viewingTerminal id: String) -> [String] {
        stores().flatMap { DaemonRowWorkspaces($0).ids(viewingTerminal: id) }
    }

    /// The workspaces with `handle`, on any machine.
    public func workspaces(ofHandle handle: WorkspaceHandle) -> [String] {
        stores().compactMap { $0.workspace(handle: handle)?.id }
    }
}
