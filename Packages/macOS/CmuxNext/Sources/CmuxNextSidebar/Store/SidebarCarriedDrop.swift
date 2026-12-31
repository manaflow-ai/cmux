import Foundation

/// The workspaces a drag from outside the list carries: the app's workspace drag, which takes a row over when it
/// leaves its sidebar sideways and flies it over every window (`SidebarView.onDragHandoff`).
///
/// That drag proposed its slot by the tab drag's rules, which know rows and machines and nothing of the sidebar
/// document: every slot between two rows of the right machine opened its gap, and the drop wrote a move there. The
/// list's own drag asks the document's drop table first and opens no gap where it says no. So a member carrying its
/// group's pin mark, carried out sideways and let go at a list's top level, lost the mark: the reducer's move drops it
/// at a top level, which is why the table refuses that place (a drag never unpins).
///
/// A slot is asked of that same table (`SidebarDocDrag.begin`: one reducer call a drag, as for the list's own drag)
/// for the target the drop would write (`SidebarDocDrag.target`). Refused, the list offers no slot there.
@MainActor
public final class SidebarCarriedDrop {
    /// The carried workspaces, in the order the drop moves them.
    public let workspaces: [WorkspaceID]
    /// Whether the table was asked for (once a drag, at the first slot).
    private var began = false
    /// The carried rows' items in the document.
    private var items: [String] = []
    /// The drop table for them; nil when a carried row has no item (the document does not place it yet).
    private var table: [String: SidebarDocAcceptance]?
    /// The last slot asked and the rows it was asked over: a pointer resting in one slot asks once.
    private var last: (drop: SidebarTabDrop, content: UInt64, refused: Bool)?

    public init(workspaces: [WorkspaceID]) {
        self.workspaces = workspaces
    }

    /// Whether the document's drop table refuses the carried workspaces the place `drop` would put them in. False
    /// off the document, for a workspace it does not place, and wherever the table has no answer.
    public func refuses(_ drop: SidebarTabDrop, model: SidebarModel) -> Bool {
        guard let doc = model.docDrag else { return false }
        if let last, last.drop == drop, last.content == model.contentRevision { return last.refused }
        if !began {
            began = true
            if let moving = doc.items(.workspaces(workspaces)), !moving.isEmpty {
                items = moving
                table = doc.begin(moving)
            }
        }
        let refused = table.map { refuses(drop, table: $0, doc: doc, model: model) } ?? false
        last = (drop, model.contentRevision, refused)
        return refused
    }

    private func refuses(_ drop: SidebarTabDrop, table: [String: SidebarDocAcceptance], doc: SidebarDocDrag, model: SidebarModel) -> Bool {
        switch drop {
        case .intoWorkspace:
            // On a row the window takes the workspace; nothing is written to the document.
            return false
        case let .intoGroup(group):
            return table[doc.item(.group(group)) ?? group.rawValue]?.into == false
        case let .newWorkspace(section, group, index):
            let position = DropPosition(section: section, group: group, index: index)
            guard let target = doc.target(position, moving: items, model: model) else { return false }
            if let before = target.before { return table[before]?.before == false }
            if let after = target.after { return table[after]?.after == false }
            // No row to name the place by: it is its group's, or its section's.
            return table[target.parent ?? target.section]?.into == false
        }
    }
}

/// What an app drag brings to a sidebar: the machine of its tabs or workspaces, and for a workspace drag the
/// workspaces it carries. The app's drop target for a sidebar holds one for the drag and hands it to the sidebar at
/// every move (`SidebarView.tabDragUpdate`), so the drop table is asked once a drag.
@MainActor
public struct SidebarDragSource {
    /// Machine of the dragged tabs or workspaces; drops stay on it.
    public var machine: MachineID = .local
    /// The workspaces a workspace drag carries: the sidebar offers them no place its document's drop table refuses,
    /// as its own drag does. Nil for a tab drag and for a carried group.
    public private(set) var carried: SidebarCarriedDrop?

    public init() {}

    /// A workspace drag over the sidebar: its rows' machine and the ids of the workspaces it carries, kept from the
    /// first move that names any. None for a carried group, which moves by its own rule.
    public mutating func carry(_ workspaces: [String], from machine: MachineID) {
        self.machine = machine
        if carried == nil, !workspaces.isEmpty { carried = SidebarCarriedDrop(workspaces: workspaces.map { WorkspaceID($0) }) }
    }
}
