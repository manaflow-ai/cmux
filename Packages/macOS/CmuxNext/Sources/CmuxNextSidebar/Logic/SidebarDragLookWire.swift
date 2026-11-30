// The `sidebar_drag_look` op's wire (cmux-layout-reducer sidebar_drag_look.rs): what the drag look's pass reads of
// the sections, and its answer.
nonisolated enum DragLookWire {
    struct Member: Encodable { var id: String; var archived: Bool }

    struct Node: Encodable {
        var kind: String
        var id: String?
        var archived: Bool
        var parent: String?
        var collapsed: Bool?
        var workspaces: [Member]?
        var itemArchived: Bool?

        init(_ node: SidebarNode) {
            switch node {
            case let .workspace(ws):
                (kind, id, archived) = ("workspace", ws.id.rawValue, ws.isArchived)
            case let .group(group):
                (kind, id, archived, parent, collapsed) = ("group", group.id.rawValue, group.isArchived, group.parent?.rawValue, group.isCollapsed)
                workspaces = group.workspaces.map { Member(id: $0.id.rawValue, archived: $0.isArchived) }
                itemArchived = group.items.contains(where: \.item.isArchived)
            case let .item(item):
                (kind, archived) = ("item", item.isArchived)
            }
        }
    }

    struct Section: Encodable {
        var splits: Bool
        var nodes: [Node]
        init(_ section: SidebarSection, splits: Bool) { (self.splits, nodes) = (splits, section.nodes.map(Node.init)) }
    }

    struct Request: Encodable {
        var archive: Bool
        var active: String?
        var moving: [String]
        var sections: [Section]
        var rowSections: [UInt32]
    }

    struct Moving: Decodable { var section: Int; var node: Int; var member: Int? }
    struct Place: Decodable { var id: String; var section: Int; var node: Int }
    struct Run: Decodable { var section: UInt32; var lower: Int; var upper: Int }
    struct Leaving: Decodable { var section: Int; var count: Int }

    struct Reply: Decodable {
        var moving: [Moving]
        var groups: [Place]
        var subgroupParents: [String]
        var hidingSections: [Int]
        var archiveBound: [String]
        var looseLeaving: [Leaving]
        var sectionRows: [Run]
        var repeats: Bool
        var emptiesASection: Bool
    }
}
