public import CmuxNextDaemon

/// The daemon side of a tab moved to a new split (`move-tab-to-split`; Move Tab to New Split, a drop on a pane's edge).
///
/// On a daemon that takes the new pane's id (`tab-split-client-pane-v1`) the split shows first: in the input's turn
/// the tab moves into a stand-in pane beside `target` (``ProvisionalTabSplit``), as a dock's tab moves into its
/// stand-in column (``DockColumnCommand``) and Cmd-D's pane shows (``PaneSplitCommand``), and the daemon's pane takes
/// the stand-in over by its public id. A refusal takes the stand-in out and puts the tab back where it was. Before,
/// the pane showed only at the reply: 26 to 35 ms after the key in a 30-workspace session, 164 to 184 ms in a
/// 1,500-workspace one, for a handler that takes 0.5 ms.
///
/// Only the move the daemon makes exactly as shown takes that path (``shownSource(on:)``): the tab's pane keeps
/// another tab (no pane closes, nothing respawns), both panes are the daemon's, and the daemon sizes the split in the
/// same commit. A pane's only tab takes it too when the caller's window shows that pane leaving in the same turn
/// (``emptied``) and the sizes that leaves are the daemon's. Every other move waits for the reply, as before.
public struct TabSplitCommand: Sendable {
    public let surface: SurfaceID
    /// The pane the tab is in; nil when the app does not know it (the move then waits for the reply).
    public let source: PaneID?
    /// The pane the new pane splits off.
    public let target: PaneID
    public let edge: PaneEdge
    public let keepFocus: Bool
    /// The split's atomic sizing (`split-sizing-policy-v1`); nil on a daemon without it.
    public let sizing: SplitSizingPolicy?
    /// Set when the caller's window shows the tab's pane leaving in the caller's turn should this move take the pane's
    /// only tab (a drag's drop on another pane's edge, with a layout that can hide the pane now). Nil: such a move
    /// waits for the reply.
    public let emptied: EmptiedPane?
    /// Sent when the daemon echoes it (`tab-drag-v1`); the shown move's intent settles on it.
    public let transaction: ClientTransactionID

    /// How the caller's window shows a pane that this move empties.
    public struct EmptiedPane: Sendable {
        /// Its layout shares the screen out again among the columns left when a column goes (`layout.newColumnWidth`
        /// fit to screen); the daemon keeps their widths for a tab's move.
        public let fitsColumns: Bool
        public init(fitsColumns: Bool) { self.fitsColumns = fitsColumns }
    }

    public init(surface: SurfaceID, source: PaneID?, target: PaneID, edge: PaneEdge, keepFocus: Bool, sizing: SplitSizingPolicy?,
                emptied: EmptiedPane? = nil, transaction: ClientTransactionID) {
        self.surface = surface
        self.source = source
        self.target = target
        self.edge = edge
        self.keepFocus = keepFocus
        self.sizing = sizing
        self.emptied = emptied
        self.transaction = transaction
    }

    /// The new split's direction: the new pane is beside the target for a left or right edge, else above or below it.
    private var direction: SplitDirection { edge == .left || edge == .right ? .right : .down }

    /// The tab's pane when `daemon` shows this move first, else nil: the daemon takes the new pane's id and sizes the
    /// split itself, the tab is in ``source``, neither pane is a stand-in still opening, and the target's screen is not
    /// zoomed (it shows one pane; the daemon's layout says what the move leaves on screen). The tab is beside another
    /// tab there, or it is the pane's only one, the caller's window shows the pane leaving (``emptied``) and what that
    /// leaves has the daemon's sizes (``DaemonStore/tabSplitLeavesShownSizes(emptying:target:direction:sizing:fitsColumns:)``).
    @MainActor public func shownSource(on daemon: DaemonService) -> PaneID? {
        guard let source, let sizing, daemon.connection != nil, daemon.supports(DaemonCapability.tabSplitClientPane.rawValue),
              daemon.supports(DaemonCapability.tabDrag.rawValue),
              !ProvisionalPane.isStandIn(source), !ProvisionalPane.isStandIn(target),
              let pane = daemon.store.pane(source), pane.tabs.contains(where: { $0.surface == surface }),
              daemon.store.pane(target) != nil, daemon.store.screen(containing: target)?.zoomedPane == nil else { return nil }
        if pane.tabs.count > 1 { return source }
        guard let emptied, daemon.store.tabSplitLeavesShownSizes(emptying: source, target: target, direction: direction, sizing: sizing,
                                                                 fitsColumns: emptied.fitsColumns) else { return nil }
        return source
    }

    /// Starts the move. `shown`: the new pane holds the tab in the store's visible records when this returns, in the
    /// caller's turn (the caller lays it out). `run` sends the move and answers whether the daemon made it; a refusal
    /// of a shown move has taken the stand-in out and put the tab back by then.
    ///
    /// `respawn` (a pane's only tab on its own edge) and `waits` (the app sizes the split once it landed) wait for the
    /// reply; a drag's drop does not: it shows as a key's move does. A shown move of a pane's only tab leaves that pane
    /// with no tab in the store's visible records: the caller hides it in the same turn (``emptied``).
    /// `fallback` makes the split on a daemon without `tab-drag-v1`.
    /// A target still opening (a pending create's stand-in) is waited for and named by its daemon pane
    /// (``DaemonStore/daemonTarget(_:)``): a stand-in id never leaves for the daemon.
    @MainActor public func start(on daemon: DaemonService, respawn: SplitRespawn?, waits: Bool,
                                 fallback: @escaping @Sendable (isolated DaemonConnection) async throws -> Void)
        -> (shown: Bool, run: @MainActor () async -> Bool) {
        if respawn == nil, !waits, let source = shownSource(on: daemon) {
            let send = intendNow(on: daemon, source: source)
            return (true, { (try? await send().get()) != nil })
        }
        let surface = surface, target = target, edge = edge, keepFocus = keepFocus, sizing = sizing
        let transaction = daemon.supports(DaemonCapability.tabDrag.rawValue) ? transaction : nil
        let daemonTarget: @MainActor @Sendable () async throws -> PaneID = { try await daemon.store.daemonTarget(target) }
        return (false, {
            await daemon.request("move-tab-to-split") { connection -> Void in
                let pane = try await daemonTarget()
                do {
                    if let respawn {
                        try await MoveTabToSplitRespawnRequest(surface: surface, pane: pane, edge: edge, respawn: respawn, sizing: sizing,
                                                               transaction: transaction).send(on: connection)
                    } else {
                        _ = try await connection.moveTabToSplit(surface, pane: pane, edge: edge, keepFocus: keepFocus, sizing: sizing,
                                                                transaction: transaction)
                    }
                } catch DaemonError.missingCapabilities where respawn == nil {
                    try await fallback(connection)
                }
            } != nil
        })
    }

    /// The new pane holds the tab in the store's visible records when this returns; the returned work sends the move
    /// and answers the daemon's result or its refusal (the real one, never a fixed text).
    @MainActor private func intendNow(on daemon: DaemonService, source: PaneID) -> @MainActor () async -> Result<TabMoveResult, any Error> {
        // The new pane is the split's first side for a left or top edge, as `move-tab-to-split` puts it.
        let provisional = ProvisionalPane().placed(before: edge == .left || edge == .top).sized(sizing)
        let intent = Intent.splitTab(surface: surface, pane: source, target: target, direction: direction, provisional: provisional)
        let keepFocus = keepFocus && daemon.supports(DaemonCapability.tabSplitKeepFocus.rawValue)
        let request = MoveTabToSplitKeyedRequest(surface: surface, pane: target, edge: edge, keepFocus: keepFocus, sizing: sizing,
                                                 paneID: provisional.paneID, transaction: transaction)
        return daemon.intendNowReporting("move-tab-to-split", intent, transaction: transaction) { connection in
            try await connection.request(request)
        }
    }
}
