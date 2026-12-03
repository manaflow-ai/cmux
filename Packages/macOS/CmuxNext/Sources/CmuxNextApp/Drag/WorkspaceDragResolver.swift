import CmuxNextBridge
import CmuxNextDesign
import CmuxNextSidebar
import CmuxNextWindowRules
import CoreGraphics

/// Where a sidebar workspace drag lands inside a window.
enum WorkspaceDropTarget: Hashable {
    /// A slot in the window's sidebar (a gap opened there).
    case position(DropPosition)
    /// A group header in the window's sidebar.
    case intoGroup(GroupID)
    /// Anywhere else in the window: appended to its sidebar.
    case window
    /// A pane of the window's shown workspace: the dragged workspace's tabs
    /// join that pane (`.strip`) or a new split, column or dock there, and
    /// the emptied workspace closes (`TabDragSession+WorkspaceMerge`).
    case merge(TabDropKind)
    /// A pane edge of the window's shown workspace with Debug Settings `sidebar.multiView` on: the dragged
    /// workspace shows on that side of the shown one, whole (`WindowController.placeBeside`).
    case beside(TabDropEdge)
}

/// How a sidebar workspace drag ends. Window membership is frontend-local
/// (`WindowRegistry`); a sidebar slot adds one daemon order command per
/// workspace, a group header one move-to-group each.
enum WorkspaceDragOutcome: Hashable {
    case window(id: String, target: WorkspaceDropTarget)
    /// Released outside every window: a new window under the pointer.
    case newWindow(screenPoint: CGPoint)
    /// Released outside every window with every workspace of the source
    /// window: that window moves under the pointer instead.
    case moveWindow(screenPoint: CGPoint)
    case cancel
}

/// Outcome resolution for workspace drags (tested without windows): the rule is Rust's
/// (cmux-layout-reducer `drop_rules::workspace_outcome`, op `drop_workspace_outcome`); this keeps the
/// app's targets (the sidebar slot or group it hit, the pane kind) and maps the answer back to them.
enum WorkspaceDragResolver {
    /// - Parameters:
    ///   - windowID: the frontmost window under the pointer, nil outside all.
    ///   - sidebarHit: that window's sidebar target, if the pointer is on it.
    ///   - layoutHit: the pane target under the pointer, when the drag can
    ///     merge into the window's shown workspace.
    ///   - placesBeside: a pane edge places the workspace beside the shown
    ///     one instead of merging it (`sidebar.multiView`).
    ///   - isGroup: the drag carries a whole workspace group (never placed
    ///     at a slot or into another group).
    ///   - besideEdge: the shown workspace's edge near the pointer (`WindowController.besideEdge`). With
    ///     `placesBeside` it places the workspace beside where the layout has no pane target: a pane that takes no
    ///     drop (Home's pinned dock) or a screen edge dock band (`WorkspaceMerge.hit`).
    static func outcome(windowID: String?, sidebarHit: WorkspaceDropTarget?, layoutHit: TabDropKind? = nil, placesBeside: Bool = false,
                        sourceWindowID: String?, draggingAllOfSource: Bool, isGroup: Bool, screenPoint: CGPoint,
                        besideEdge: TabDropEdge? = nil) -> WorkspaceDragOutcome {
        struct PaneHit: Encodable { var splitEdge: String? }
        struct Request: Encodable {
            var window: String?, sidebarHit: String?, layoutHit: PaneHit?, placesBeside: Bool, sourceWindow: String?
            var draggingAllOfSource: Bool, isGroup: Bool, besideEdge: String?
        }
        struct Target: Decodable { var kind: String, edge: String? }
        struct Reply: Decodable { var outcome: String, id: String?, target: Target? }
        let sidebar: String? = switch sidebarHit {
        case .position?: "position"
        case .intoGroup?: "intoGroup"
        case nil: nil
        default: "window"
        }
        let pane = layoutHit.map { kind -> PaneHit in
            if case let .newSplit(_, edge) = kind { PaneHit(splitEdge: name(edge)) } else { PaneHit(splitEdge: nil) }
        }
        let request = Request(window: windowID, sidebarHit: sidebar, layoutHit: pane, placesBeside: placesBeside,
                              sourceWindow: sourceWindowID, draggingAllOfSource: draggingAllOfSource, isGroup: isGroup,
                              besideEdge: besideEdge.map(name))
        guard let reply = WindowRules().call("drop_workspace_outcome", request, as: Reply.self) else { return .cancel }
        switch reply.outcome {
        case "newWindow": return .newWindow(screenPoint: screenPoint)
        case "moveWindow": return .moveWindow(screenPoint: screenPoint)
        case "window":
            guard let id = reply.id, let target = reply.target else { return .cancel }
            switch target.kind {
            case "position", "intoGroup": guard let sidebarHit else { return .cancel }; return .window(id: id, target: sidebarHit)
            case "merge": guard let layoutHit else { return .cancel }; return .window(id: id, target: .merge(layoutHit))
            case "beside": guard let edge = target.edge.flatMap(edge(named:)) else { return .cancel }; return .window(id: id, target: .beside(edge))
            default: return .window(id: id, target: .window)
            }
        default: return .cancel
        }
    }

    private static func name(_ edge: TabDropEdge) -> String {
        switch edge {
        case .left: "left"
        case .right: "right"
        case .top: "top"
        case .bottom: "bottom"
        }
    }

    private static func edge(named name: String) -> TabDropEdge? {
        switch name {
        case "left": .left
        case "right": .right
        case "top": .top
        case "bottom": .bottom
        default: nil
        }
    }

    static func target(for drop: SidebarTabDrop) -> WorkspaceDropTarget {
        switch drop {
        case let .newWorkspace(section, group, index): .position(DropPosition(section: section, group: group, index: index))
        case let .intoGroup(group): .intoGroup(group)
        case .intoWorkspace: .window
        }
    }
}
