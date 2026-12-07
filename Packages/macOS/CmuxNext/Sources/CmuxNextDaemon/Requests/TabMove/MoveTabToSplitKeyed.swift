import Foundation

/// `move-tab-to-split` with `pane_id` (`tab-split-client-pane-v1`): the new pane takes the caller's public id, so
/// the app shows the tab in its new pane before the reply (``ProvisionalTabSplit``) and the daemon's pane is that
/// pane when it arrives. Refused before sending to a daemon without the capability, which would mint its own id.
public struct MoveTabToSplitKeyedRequest: DaemonRequest {
    public typealias Response = TabMoveResult
    public static let command = "move-tab-to-split"
    public static let requiredCapability: String? = DaemonCapability.tabSplitClientPane.rawValue
    public var surface: SurfaceID
    public var pane: PaneID
    public var edge: PaneEdge
    /// The new pane does not take focus (`tab-split-keep-focus-v1`, which every daemon with this capability has).
    public var keepFocus: Bool
    public var sizing: SplitSizingPolicy?
    /// `pane_<32 hex>`: the new pane's public id (``ProvisionalPane/paneID``).
    public var paneID: String
    public var transaction: ClientTransactionID

    public init(surface: SurfaceID, pane: PaneID, edge: PaneEdge, keepFocus: Bool = false, sizing: SplitSizingPolicy? = nil,
                paneID: String, transaction: ClientTransactionID) {
        self.surface = surface
        self.pane = pane
        self.edge = edge
        self.keepFocus = keepFocus
        self.sizing = sizing
        self.paneID = paneID
        self.transaction = transaction
    }

    private enum CodingKeys: String, CodingKey { case surface, pane, edge, keepFocus, sizing, paneID = "pane_id", transaction }

    /// Sends this request on `connection`.
    @discardableResult
    public func send(on connection: DaemonConnection) async throws -> TabMoveResult {
        try await connection.request(self)
    }
}
