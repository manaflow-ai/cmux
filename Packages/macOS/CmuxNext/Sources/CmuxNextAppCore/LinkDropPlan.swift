public import CmuxNextDaemon
public import CmuxNextLayout

/// What a link dropped on a layout target does (a ``LinkDragItem`` over a pane drop zone): the
/// same zones a dragged tab has. The center of a pane adds a tab there; an edge makes a split on
/// that side; a column gap a new column; a screen edge band a dock. Nil: the drop is refused (the
/// center of a pane that takes no tabs, the pinned Home column), and the preview hides.
public enum LinkDropPlan: Equatable {
    /// A new tab in the pane, selected.
    case tab(in: CmuxNextLayout.PaneID)
    /// A new split of the pane on `edge` holding the link.
    case split(CmuxNextLayout.PaneID, edge: PaneEdge)
    /// A new column after `after` (nil: before the first) on `screen`.
    case column(screen: CmuxNextLayout.ScreenID, after: CmuxNextLayout.ColumnID?)
    /// A new dock band on `edge` of `screen`.
    case dock(screen: CmuxNextLayout.ScreenID, edge: CmuxNextLayout.DockEdge)

    /// The plan for a drop on `target`; `takesTabs` says whether a pane can hold a new tab
    /// (its strip shows the New Tab button).
    public init?(_ target: CmuxNextLayout.DropTarget, takesTabs: (CmuxNextLayout.PaneID) -> Bool) {
        switch target {
        case .pane(let pane, .center):
            guard takesTabs(pane) else { return nil }
            self = .tab(in: pane)
        case .pane(let pane, .left): self = .split(pane, edge: .left)
        case .pane(let pane, .right): self = .split(pane, edge: .right)
        case .pane(let pane, .top): self = .split(pane, edge: .top)
        case .pane(let pane, .bottom): self = .split(pane, edge: .bottom)
        case .newColumn(let screen, let after): self = .column(screen: screen, after: after)
        case .newDock(let screen, let edge): self = .dock(screen: screen, edge: edge)
        }
    }

    /// The pane the dropped link's tab is made in (nil: it is gone), and the column a new column goes after.
    public func anchor(on screens: [LayoutScreen]) -> (pane: CmuxNextLayout.PaneID?, column: CmuxNextLayout.ColumnID?) {
        switch self {
        case .tab(let pane), .split(let pane, _): return (pane, nil)
        case .column(let screen, let after):
            let columns = screens.first { $0.id == screen }?.layout.columns ?? []
            let column = after.flatMap { id in columns.first { $0.id == id } } ?? columns.last { $0.dock == nil }
            return (column?.root.panes.last, column?.id)
        case .dock(let screen, _): return (screens.first { $0.id == screen }?.layout.panes.first, nil)
        }
    }
}
