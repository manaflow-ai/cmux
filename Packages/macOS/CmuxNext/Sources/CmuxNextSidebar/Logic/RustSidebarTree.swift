import Foundation

nonisolated struct RustWorkspace: Codable {
    var id: String
    var machine: String
}

nonisolated struct RustNode: Encodable {
    var kind: String
    var workspace: RustWorkspace?
    var id: String?
    var machine: String?
    var workspaces: [RustWorkspace]?

    init(_ node: SidebarNode, in section: SidebarSection) {
        switch node {
        case let .workspace(workspace):
            kind = "workspace"
            self.workspace = RustWorkspace(id: workspace.id.rawValue, machine: workspace.machineID.rawValue)
            id = nil
            machine = nil
            workspaces = nil
        case let .group(group):
            kind = "group"
            workspace = nil
            id = group.id.rawValue
            machine = SidebarEdits.groupTreeMachine(group.id, in: section)?.rawValue
            workspaces = group.workspaces.map { RustWorkspace(id: $0.id.rawValue, machine: $0.machineID.rawValue) }
        case let .item(item):
            // Only the document drag places items; the older resolver sees an empty group.
            kind = "group"
            workspace = nil
            id = "item:" + item.id
            machine = nil
            workspaces = []
        }
    }
}

nonisolated struct RustSection: Encodable {
    /// The sections the drop resolver reads, including document sections (`.custom`) so pinned/custom groups resolve.
    static func resolvable(_ sections: [SidebarSection]) -> [RustSection] {
        sections.map(RustSection.init)
    }

    var id: RustSectionID
    var machine: String?
    var nodes: [RustNode]

    init(_ section: SidebarSection) {
        id = RustSectionID(section.id)
        machine = section.machine?.id.rawValue
        nodes = section.nodes.map { RustNode($0, in: section) }
    }
}
