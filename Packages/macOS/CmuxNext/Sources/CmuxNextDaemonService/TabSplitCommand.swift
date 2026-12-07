public import CmuxNextDaemon

/// The daemon side of moving a tab into a new split beside a pane (`move-tab-to-split`). On a daemon that takes the
/// new pane's id (`tab-split-client-pane-v1`) the tab shows in its new pane in the input's turn
/// (``ProvisionalTabSplit``), as a dock shows its column (``DockColumnCommand``); a refusal puts it back exactly.
/// Where the store cannot show the daemon's result (``TabSplitMove/shown(in:)``), ``start(on:)`` returns nil and the
/// caller sends the move the way it did before, waiting for the reply.
public struct TabSplitCommand: Sendable {
    public let move: TabSplitMove
    public let keepFocus: Bool
    public let transaction: ClientTransactionID

    public init(surface: SurfaceID, pane: PaneID, edge: PaneEdge, keepFocus: Bool, sizing: SplitSizingPolicy?,
                transaction: ClientTransactionID) {
        move = TabSplitMove(surface: surface, pane: pane, edge: edge, sizing: sizing)
        self.keepFocus = keepFocus
        self.transaction = transaction
    }

    /// Shows the move now when `daemon` can take it first, and returns the send: true when the daemon moved the tab.
    /// Nil: nothing was shown or sent.
    @MainActor public func start(on daemon: DaemonService) -> (@MainActor () async -> Bool)? {
        guard daemon.supports(DaemonCapability.tabSplitClientPane.rawValue), daemon.supports(DaemonCapability.tabDrag.rawValue),
              let shown = move.shown(in: daemon.store) else { return nil }
        let request = MoveTabToSplitKeyedRequest(surface: move.surface, pane: move.pane, edge: move.edge, keepFocus: keepFocus,
                                                 sizing: move.sizing, paneID: shown.paneID, transaction: transaction)
        let send = daemon.intendNowReporting("move-tab-to-split", shown.intent, transaction: transaction) { connection in
            try await request.send(on: connection)
        }
        return { (try? await send().get()) != nil }
    }
}
