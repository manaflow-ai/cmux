/// One docked column of the shown screen in the Dock section (a value snapshot).
public nonisolated struct DockSectionRow: Identifiable, Hashable, Sendable {
    /// The column's id (`column.undock`'s target).
    public let id: String
    public let edge: DockEdge
    /// The column's first pane (the row's click focuses it).
    public let pane: String
    /// Its selected tab's title.
    public let title: String

    public init(id: String, edge: DockEdge, pane: String, title: String) {
        (self.id, self.edge, self.pane, self.title) = (id, edge, pane, title)
    }

    /// The edge's SF Symbol.
    public var symbol: String {
        switch edge {
        case .left: "sidebar.left"
        case .right: "sidebar.right"
        case .top: "rectangle.tophalf.inset.filled"
        case .bottom: "rectangle.bottomhalf.inset.filled"
        }
    }
}
