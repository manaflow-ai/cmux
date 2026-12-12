import CoreGraphics
import Foundation

/// The App's half of a drag on the sidebar document (sidebar-v2 S5): the
/// document item behind a list row, the machine section behind a list
/// section, the acceptance table (one FFI call per drag) and the drop (one
/// move intent). Set on `SidebarModel.docDrag` only while the document is
/// active; nil keeps the older drop resolver.
@MainActor
public struct SidebarDocDrag {
    /// The item a workspace or group row draws (the App's half); `item(_:)` answers item rows too.
    private var itemOf: (SidebarRowKey) -> String?
    /// The machine section a list section draws (the App's half); `section(_:)` answers custom sections too.
    private var sectionOf: (SectionID) -> String?
    /// What a drop of these items may do beside each row (`drag_begin`).
    public var begin: ([String]) -> [String: SidebarDocAcceptance]
    /// The drop: one change, one undo step (`SidebarDocStore.drop`).
    public var drop: ([String], SidebarDocTarget) -> Void
    /// The adopt ref (`session_id`, `workspace_id`, `workspace_key`) of a workspace the document does not place yet.
    public var adoptRef: (WorkspaceID) -> [String: String]?
    /// Whether another window lists this open workspace (the App's window registry): a Pinned or custom group
    /// holding it belongs to that window and is not drawn here (#25776). Without a window: every open one.
    public var listedElsewhere: (SidebarDocWorkspaceRef) -> Bool = { _ in true }
    /// The window's space (`ProfileID`): a group no open workspace here lists draws only in its own space
    /// (`SidebarDocProjection.Group.lists(inRoom:)`, spaces.md). Nil: every such group draws.
    public var room: String?
    /// The spaces that exist (`SidebarDocItem.owningRoom`); nil: every stored space counts.
    public var spaces: Set<String>?
    /// The app's own document store this drag acts on (what the list arranges by, the key of its last change); nil
    /// for a fixture with no document.
    public let document: SidebarDocStore?

    public init(document: SidebarDocStore? = nil, item: @escaping (SidebarRowKey) -> String?, section: @escaping (SectionID) -> String?,
                begin: @escaping ([String]) -> [String: SidebarDocAcceptance], drop: @escaping ([String], SidebarDocTarget) -> Void,
                adoptRef: @escaping (WorkspaceID) -> [String: String]? = { _ in nil }) {
        self.document = document
        self.adoptRef = adoptRef
        itemOf = item
        sectionOf = section
        self.begin = begin
        self.drop = drop
    }

    /// The item a row draws: a workspace's, a group's, a listed document item's.
    public func item(_ key: SidebarRowKey) -> String? {
        if case .item(let id) = key { return id }
        return itemOf(key)
    }

    /// The document section a list section draws.
    public func section(_ id: SectionID) -> String? {
        if case .custom(let section) = id { return section }
        return sectionOf(id)
    }

    /// The items a drag payload moves, in order; nil when one has no item.
    public func items(_ payload: DragPayload) -> [String]? {
        let keys: [SidebarRowKey] = switch payload {
        case .workspaces(let ids): ids.map(SidebarRowKey.workspace)
        case .group(let group): [.group(group)]
        case .item(let id): [.item(id)]
        }
        let items = keys.compactMap(item)
        return items.count == keys.count ? items : nil
    }

    /// The drag geometry over `layout`'s rows (the list as drawn without the dragged rows and the gap): one slot per
    /// workspace, group and section row and per block item, made as the drag's questions reach them
    /// (`SidebarDocDragGeometry`).
    func geometry(_ layout: SidebarLayout, width: CGFloat, acceptance: [String: SidebarDocAcceptance],
                  blocks: [String: SidebarRegionLayout] = [:]) -> SidebarDocDragGeometry {
        SidebarDocDragGeometry(self, layout: layout, width: width, acceptance: acceptance, blocks: blocks)
    }

    /// The anchor target of a list position (index counted without the moved items; in a group, among its
    /// member rows: workspaces and link, tab and app items, as `SidebarRow.siblingIndex` counts them).
    public func target(_ position: DropPosition, moving: [String], model: SidebarModel) -> SidebarDocTarget? {
        anchoredTarget(position, moving: moving, model: model)?.target
    }

    /// ``target(_:moving:model:)`` and the adopt ref of its anchor when the document this client holds does not
    /// place that row yet.
    ///
    /// Every row the list shows counts, as the position counts it. A workspace row with no item here takes the
    /// item id its adopt gives it (`SidebarDocStore.adoptedID`, the id the daemon uses), and `adopt` names it when
    /// it is the anchor, so the move sends its adopt first. Leaving such a row out of the count moved the position
    /// past it: Move to Top over rows the client had no item for landed right above the first group.
    public func anchoredTarget(_ position: DropPosition, moving: [String], model: SidebarModel) -> (target: SidebarDocTarget, adopt: [[String: String]])? {
        guard let section = section(position.section), let shown = model.section(position.section) else { return nil }
        var pending: [String: [String: String]] = [:]
        func workspaceItem(_ id: WorkspaceID) -> String? {
            if let placed = item(.workspace(id)) { return placed }
            guard let ref = adoptRef(id), let session = ref["session_id"], let workspace = ref["workspace_id"] else { return nil }
            let adopted = SidebarDocStore.adoptedID(SidebarDocWorkspaceRef(sessionID: session, workspaceID: workspace))
            pending[adopted] = ref
            return adopted
        }
        let siblings: [String] = if let group = position.group {
            (model.group(group)?.members ?? []).compactMap { member in
                switch member {
                case .workspace(let workspace): workspaceItem(workspace.id)
                case .item(let listed): listed.id
                }
            }
        } else {
            shown.nodes.compactMap { node in
                switch node {
                case .workspace(let workspace): workspaceItem(workspace.id)
                case .group(let group): group.id.rawValue
                case .item(let listed): listed.id
                }
            }
        }
        let target = SidebarDocStore.target(section: section, parent: position.group?.rawValue, index: position.index, siblings: siblings,
                                            moving: Set(moving), nested: position.group == nil ? Self.nestedGroups(shown) : nil)
        let adopt = (target.before ?? target.after).flatMap { pending[$0] }.map { [$0] } ?? []
        return (target, adopt)
    }

    /// The groups in `section` that sit in another group (nested groups list flat, after their parent).
    static func nestedGroups(_ section: SidebarSection) -> Set<String> {
        Set(section.nodes.compactMap { node in
            if case let .group(group) = node, group.parent != nil { group.id.rawValue } else { nil }
        })
    }

    /// Where Move to Top (or a list reorder) sends workspace rows the document does not place when their
    /// list section has no document section here (a machine the client holds no section for yet): `index` of
    /// that machine's section, `sec_m_<session>`, which the rows' adopt (sent first) makes. Nil unless every
    /// moving row is a live workspace of one session with no item, outside a group.
    public func unplacedTarget(_ position: DropPosition, moving ids: [WorkspaceID]) -> SidebarDocTarget? {
        // The op decides (`unplaced_target`); when it does not answer, no move.
        let rows = ids.map { RustSidebarDocTarget.UnplacedRequest.Row(placed: item(.workspace($0)) != nil, session: adoptRef($0)?["session_id"]) }
        let request = RustSidebarDocTarget.UnplacedRequest(in_group: position.group != nil, index: position.index, rows: rows)
        return RustSidebarClient.call(RustSidebarDocTarget.op, request, as: RustSidebarDocTarget.OptionalTargetReply.self)?.target
    }

    /// The anchor target of a band position: `index` among `section`'s items in `layout`.
    public static func target(_ section: LayoutSectionID, index: Int, moving: [String], layout: SidebarLayoutDocument) -> SidebarDocTarget {
        let siblings = layout.section(section)?.items.map(\.id.rawValue) ?? []
        return SidebarDocStore.target(section: section.rawValue, index: index, siblings: siblings, moving: Set(moving))
    }

    /// Keyboard reorder while the list is filtered: the selection moves next
    /// to its visible neighbour above (`up`) or below, as one anchored move.
    public func keyboardMove(_ ids: [WorkspaceID], up: Bool, model: SidebarModel) -> Bool {
        guard let matches = model.filterMatches else { return false }
        let moving = Set(ids)
        // Every shown or moving workspace row in list order, with its document section, item and group; the op
        // (`keyboard_move`) picks the neighbour and the anchor. When it does not answer, no move.
        var visible: [RustSidebarDocTarget.KeyboardMoveRequest.Visible] = []
        for shown in model.sections {
            let docSection = section(shown.id)
            for node in shown.nodes {
                var group: String?
                if case .group(let nodeGroup) = node { group = nodeGroup.id.rawValue }
                for workspace in node.workspaces where matches.contains(workspace.id) || moving.contains(workspace.id) {
                    visible.append(.init(id: workspace.id.rawValue, section: docSection, item: item(.workspace(workspace.id)), group: group))
                }
            }
        }
        let request = RustSidebarDocTarget.KeyboardMoveRequest(visible: visible, moving: ids.map(\.rawValue),
                                                               items: ids.map { item(.workspace($0)) }, up: up)
        guard let move = RustSidebarClient.call(RustSidebarDocTarget.op, request, as: RustSidebarDocTarget.KeyboardMoveReply.self)?.move
        else { return false }
        drop(move.items, move.target)
        return true
    }

    /// The list's drop look for `hit` (the gap or the highlighted group).
    public static func display(_ hit: SidebarDragGeometry.Hit, row: SidebarRow) -> DropTarget {
        switch (hit.zone, row.key) {
        case (.into, .group(let group)):
            return .intoGroup(group)
        case (_, .section(let section)), (_, .emptySection(let section)):
            return .position(DropPosition(section: section, index: 0))
        case (_, .group):
            return .position(DropPosition(section: row.section, index: row.siblingIndex + (hit.zone == .after ? 1 : 0)))
        default:
            return .position(DropPosition(section: row.section, group: row.group, index: row.siblingIndex + (hit.zone == .after ? 1 : 0)))
        }
    }

    /// The chat move a refused `hit` makes (Leo 2026-11-19, a visible move between machines): a top-level slot of
    /// one of `targets`' machine sections, which the document refuses as another machine's. `row`: the list row the
    /// hit's slot draws. Nil anywhere else, and for a row with no chat to move (`targets` empty).
    public static func chatMove(_ hit: SidebarDragGeometry.Hit, row: SidebarRow?, targets: [MachineID]) -> DropPosition? {
        guard hit.target == nil, !targets.isEmpty, let row, case .machine(let machine) = row.section,
              targets.contains(machine), case .position(let position) = display(hit, row: row), position.group == nil else { return nil }
        return position
    }
}
