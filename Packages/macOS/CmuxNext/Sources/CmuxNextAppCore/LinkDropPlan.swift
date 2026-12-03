public import CmuxNextBridge
public import CmuxNextDaemon
public import CmuxNextLayout
import CmuxNextWindowRules

/// What a link dropped on a layout target does (a ``LinkDragItem`` over a pane drop zone): the
/// same zones a dragged tab has. The center of a pane adds a tab there; an edge makes a split on
/// that side; a column gap a new column; a screen edge band a dock. Nil: the drop is refused (the
/// center of a pane that takes no tabs, the pinned Home column), and the preview hides.
public enum LinkDropPlan: Equatable {
    /// A new tab in the pane, selected.
    case tab(in: LayoutPaneID)
    /// A new split of the pane on `edge` holding the link.
    case split(LayoutPaneID, edge: PaneEdge)
    /// A new column after `after` (nil: before the first) on `screen`.
    case column(screen: LayoutScreenID, after: LayoutColumnID?)
    /// A new dock band on `edge` of `screen`.
    case dock(screen: LayoutScreenID, edge: CmuxNextLayout.DockEdge)

    /// The plan for a drop on `target`; `takesTabs` says whether a pane can hold a new tab
    /// (its strip shows the New Tab button). The rule is Rust's (cmux-layout-reducer
    /// `drop_rules::link_plan`, op `drop_link_plan`).
    public init?(_ target: LayoutDropTarget, takesTabs: (LayoutPaneID) -> Bool) {
        struct Request: Encodable { var target: LinkTarget, takesTabs: Bool }
        struct Reply: Decodable { var plan: String, edge: String? }
        let (wire, pane): (LinkTarget, LayoutPaneID?) = switch target {
        case .pane(let id, .center): (.paneCenter, id)
        case .pane(let id, let zone): (.paneEdge(zone.rawValue), id)
        case .newColumn: (.newColumn, nil)
        case .newDock: (.newDock, nil)
        }
        let takes = pane.map(takesTabs) ?? false
        guard let reply = WindowRules().call("drop_link_plan", Request(target: wire, takesTabs: takes), as: Reply.self) else { return nil }
        switch (reply.plan, target) {
        case ("tab", .pane(let id, _)): self = .tab(in: id)
        case ("split", .pane(let id, _)):
            guard let edge = reply.edge.flatMap(PaneEdge.init(rawValue:)) else { return nil }
            self = .split(id, edge: edge)
        case ("column", .newColumn(let screen, let after)): self = .column(screen: screen, after: after)
        case ("dock", .newDock(let screen, let edge)): self = .dock(screen: screen, edge: edge)
        default: return nil
        }
    }

    /// A layout target as `drop_link_plan` reads it.
    private enum LinkTarget: Encodable {
        case paneCenter, paneEdge(String), newColumn, newDock

        func encode(to encoder: any Encoder) throws {
            var container = encoder.singleValueContainer()
            switch self {
            case .paneCenter: try container.encode("paneCenter")
            case .paneEdge(let edge): try container.encode(["paneEdge": edge])
            case .newColumn: try container.encode("newColumn")
            case .newDock: try container.encode("newDock")
            }
        }
    }
}
