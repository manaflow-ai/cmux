import Foundation

/// `move-tab-to-split` with `keep_focus` (`tab-split-keep-focus-v1`): the new
/// pane does not take focus. Refused before sending to a daemon without the
/// capability, which would ignore the field and focus the new pane.
public struct MoveTabToSplitKeepingFocusRequest: DaemonRequest {
    public typealias Response = TabMoveResult
    public static let command = "move-tab-to-split"
    public static let requiredCapability: String? = DaemonCapability.tabSplitKeepFocus.rawValue
    public var surface: SurfaceID
    public var pane: PaneID
    public var edge: PaneEdge
    public var ratio: Double?
    public var keepFocus = true
    public var sizing: SplitSizingPolicy?
    public var transaction: ClientTransactionID?
    public init(surface: SurfaceID, pane: PaneID, edge: PaneEdge, ratio: Double? = nil, sizing: SplitSizingPolicy? = nil,
                transaction: ClientTransactionID? = nil) {
        self.surface = surface
        self.pane = pane
        self.edge = edge
        self.ratio = ratio
        self.sizing = sizing
        self.transaction = transaction
    }
}

/// `move-tab-to-split` with `pane_id` (`tab-split-client-pane-v1`): the new pane takes the
/// client-minted public id, under which the store already shows its stand-in
/// (``ProvisionalTabSplit``). Refused before sending to a daemon without the capability,
/// which would ignore the field and make a pane the stand-in never becomes.
public struct MoveTabToSplitKeyedRequest: DaemonRequest {
    public typealias Response = TabMoveResult
    public static let command = "move-tab-to-split"
    public static let requiredCapability: String? = DaemonCapability.tabSplitClientPane.rawValue
    public var surface: SurfaceID
    public var pane: PaneID
    public var edge: PaneEdge
    /// `tab-split-keep-focus-v1`: true when the new pane does not take focus; nil (not sent) otherwise.
    public var keepFocus: Bool?
    /// `split-sizing-policy-v1`; nil (not sent) for a daemon without it.
    public var sizing: SplitSizingPolicy?
    /// The new pane's public id, `pane_` and 32 lowercase hex digits (``ProvisionalPane/paneID``).
    public var paneID: String
    public var transaction: ClientTransactionID?
    public init(surface: SurfaceID, pane: PaneID, edge: PaneEdge, keepFocus: Bool = false, sizing: SplitSizingPolicy? = nil,
                paneID: String, transaction: ClientTransactionID? = nil) {
        self.surface = surface
        self.pane = pane
        self.edge = edge
        self.keepFocus = keepFocus ? true : nil
        self.sizing = sizing
        self.paneID = paneID
        self.transaction = transaction
    }

    private enum CodingKeys: String, CodingKey { case surface, pane, edge, keepFocus, sizing, paneID = "pane_id", transaction }
}

/// Destination screen of a column drop: named directly or by any of its panes.
public enum ColumnDropTarget: Sendable, Hashable {
    case screen(ScreenID)
    case pane(PaneID)
}

/// Drop between strip columns: new viewport column holding the tab.
public struct MoveTabToColumnRequest: DaemonRequest {
    public typealias Response = TabMoveResult
    public static let command = "move-tab-to-column"
    public static let requiredCapability: String? = DaemonCapability.tabDrag.rawValue
    public var surface: SurfaceID
    public var target: ColumnDropTarget
    /// Insert after this column; nil = after the last one.
    public var afterColumn: ColumnID?
    /// Viewport fraction 0.1...1.0; nil = 2/3.
    public var width: Double?
    /// Pins the new column to an edge in the same commit (edge-docks-v1).
    public var dock: DockSnapshot?
    /// The new column's pane does not take focus (`tab-split-keep-focus-v1`; sent only when true,
    /// and ``DaemonConnection/moveTabToColumn`` sends true only to a daemon that has it).
    public var keepFocus: Bool
    public var transaction: ClientTransactionID?
    public init(surface: SurfaceID, target: ColumnDropTarget, afterColumn: ColumnID? = nil, width: Double? = nil,
                dock: DockSnapshot? = nil, keepFocus: Bool = false, transaction: ClientTransactionID? = nil) {
        self.surface = surface
        self.target = target
        self.afterColumn = afterColumn
        self.width = width
        self.dock = dock
        self.keepFocus = keepFocus
        self.transaction = transaction
    }

    enum CodingKeys: String, CodingKey { case surface, pane, screen, afterColumn, width, dock, keepFocus, transaction }
    enum PinKeys: String, CodingKey { case edge, mode, role, pinned }
    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(surface, forKey: .surface)
        switch target {
        case .screen(let screen): try c.encode(screen, forKey: .screen)
        case .pane(let pane): try c.encode(pane, forKey: .pane)
        }
        try c.encodeIfPresent(afterColumn, forKey: .afterColumn)
        try c.encodeIfPresent(width, forKey: .width)
        if let dock {
            var pin = c.nestedContainer(keyedBy: PinKeys.self, forKey: .dock)
            try pin.encode(dock.edge.rawValue, forKey: .edge)
            try pin.encode(dock.mode.rawValue, forKey: .mode)
            try pin.encodeIfPresent(dock.role?.rawValue, forKey: .role)
            // `pinned-dock-alone-v1`: only a pinned dock may take a screen's only tab (Home's dock).
            if dock.isPinned { try pin.encode(true, forKey: .pinned) }
        }
        if keepFocus { try c.encode(true, forKey: .keepFocus) }
        try c.encodeIfPresent(transaction, forKey: .transaction)
    }
}
