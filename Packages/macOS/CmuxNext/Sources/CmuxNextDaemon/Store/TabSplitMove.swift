import Foundation

/// A tab's move into a new split beside a pane, as the app shows it before the daemon's reply
/// (`tab-split-client-pane-v1`, ``ProvisionalTabSplit``).
public struct TabSplitMove: Sendable {
    public let surface: SurfaceID
    /// The pane the new split is made beside.
    public let pane: PaneID
    public let edge: PaneEdge
    public let sizing: SplitSizingPolicy?

    public init(surface: SurfaceID, pane: PaneID, edge: PaneEdge, sizing: SplitSizingPolicy?) {
        self.surface = surface
        self.pane = pane
        self.edge = edge
        self.sizing = sizing
    }

    /// The intent that shows this move in `store` now and the public id its new pane takes (the request's
    /// `pane_id`), or nil when the store cannot show what the daemon will make of it: then the move waits for the
    /// daemon. A stand-in tab or pane (one the daemon has not made) is never moved or split this way.
    @MainActor public func shown(in store: DaemonStore) -> (intent: Intent, paneID: String)? {
        guard !ProvisionalTab.isProvisional(surface: surface), !ProvisionalPane.isStandIn(pane),
              store.pane(pane) != nil, let source = store.pane(containing: surface),
              !ProvisionalPane.isStandIn(source.handle),
              ProvisionalTabSplit.mirrors(source: source, target: pane, empties: source.tabs.count == 1, sizing: sizing, in: store)
        else { return nil }
        let before = edge == .left || edge == .top
        let provisional = ProvisionalPane().placed(before: before).sized(sizing)
        let direction: SplitDirection = edge == .left || edge == .right ? .right : .down
        return (.splitTab(surface: surface, pane: pane, direction: direction, ratio: 0.5, provisional: provisional), provisional.paneID)
    }
}
