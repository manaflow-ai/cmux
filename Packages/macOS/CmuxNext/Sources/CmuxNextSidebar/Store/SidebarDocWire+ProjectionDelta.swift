import Foundation

/// The mirror's delta `project` (cmux-layout-reducer `sidebar_doc::project_delta`, RFD 0226 piece 4): the request names
/// the generation of the projection the app holds, and the reply is what changed since then, or the whole projection.
extension SidebarDocWire {
    /// `project`: `since` the generation the app holds (absent: none), `live` absent when it is the last request's.
    nonisolated struct DeltaRequest: Encodable {
        /// Asks for `{gen, delta}` or `{gen, full}`; without it the mirror answers the bare projection.
        var delta = true
        var since: UInt64?
        var live: [SidebarDocWorkspaceRef]?
        var filter: String?
        var collapsed: [String]
    }

    /// `{gen, full}` or `{gen, delta}`.
    nonisolated struct DeltaReply: Decodable {
        var gen: UInt64
        var full: Projection?
        var delta: ProjectionDelta?
    }

    /// What changed from one projection to the next; an absent field did not change.
    nonisolated struct ProjectionDelta: Decodable {
        var sections: [ProjectedSection]?
        var machines: [NodeEdits]?
        var machinesRemoved: [String]?
        var itemsSet: [Member]?
        var itemsRemoved: [SidebarDocWorkspaceRef]?
        var machineSections: [String: String]?
        var machineOrder: [String]?
        var unplaced: [SidebarDocWorkspaceRef]?
        var bandGroups: [Group]?
        var hostGroups: IDChanges?
        var archived: IDChanges?
        var groupSorts: [String: String]?
        var pinnedInGroup: IDChanges?

        enum CodingKeys: String, CodingKey {
            case sections, machines, unplaced, archived
            case machinesRemoved = "machines_removed"
            case itemsSet = "items_set"
            case itemsRemoved = "items_removed"
            case machineSections = "machine_sections"
            case machineOrder = "machine_order"
            case bandGroups = "band_groups"
            case hostGroups = "host_groups"
            case groupSorts = "group_sorts"
            case pinnedInGroup = "pinned_in_group"
        }
    }

    /// One machine's nodes as keyed edits (`sidebar_doc::node_diff`), applied in order.
    nonisolated struct NodeEdits: Decodable {
        var session: String
        var edits: [NodeEdit]
    }

    /// One edit of a node list, applied to the list the edits before it left (RFD 0226 piece 6).
    nonisolated enum NodeEdit: Decodable {
        case remove(at: Int)
        case insert(at: Int, node: Node)
        case move(from: Int, to: Int)
        case replace(at: Int, node: Node)

        enum CodingKeys: String, CodingKey { case op, at, node, from, to }

        init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            switch try c.decode(String.self, forKey: .op) {
            case "remove": self = .remove(at: try c.decode(Int.self, forKey: .at))
            case "insert": self = .insert(at: try c.decode(Int.self, forKey: .at), node: try c.decode(Node.self, forKey: .node))
            case "move": self = .move(from: try c.decode(Int.self, forKey: .from), to: try c.decode(Int.self, forKey: .to))
            case "replace": self = .replace(at: try c.decode(Int.self, forKey: .at), node: try c.decode(Node.self, forKey: .node))
            case let other:
                throw DecodingError.dataCorruptedError(forKey: .op, in: c, debugDescription: "node edit \(other)")
            }
        }
    }

    nonisolated struct IDChanges: Decodable {
        var added: [String]?
        var removed: [String]?
    }
}

extension SidebarDocWire.Projection {
    /// Folds `delta` onto the projection it was made from (as `project_delta::apply` does). Keyed parts keep their
    /// content, not their order: the app reads the items as a table and the id lists as sets. False when an edit
    /// does not fit (another base): the caller asks for the whole projection.
    nonisolated mutating func apply(_ delta: SidebarDocWire.ProjectionDelta) -> Bool {
        for session in delta.machinesRemoved ?? [] { machines[session] = nil }
        for edit in delta.machines ?? [] {
            var nodes = machines.removeValue(forKey: edit.session) ?? []
            guard nodes.apply(edit.edits) else { return false }
            machines[edit.session] = nodes
        }
        let set = delta.itemsSet ?? [], removed = delta.itemsRemoved ?? []
        if !set.isEmpty || !removed.isEmpty {
            let gone = Set(removed).union(set.map(\.ref))
            items.removeAll { gone.contains($0.ref) }
            items.append(contentsOf: set)
        }
        if let sections = delta.sections { self.sections = sections }
        if let machineSections = delta.machineSections { self.machineSections = machineSections }
        if let machineOrder = delta.machineOrder { self.machineOrder = machineOrder }
        if let unplaced = delta.unplaced { self.unplaced = unplaced }
        if let bandGroups = delta.bandGroups { self.bandGroups = bandGroups }
        if let groupSorts = delta.groupSorts { self.groupSorts = groupSorts }
        Self.apply(delta.hostGroups, to: &hostGroups)
        Self.apply(delta.archived, to: &archived)
        Self.apply(delta.pinnedInGroup, to: &pinnedInGroup)
        return true
    }

    private nonisolated static func apply(_ changes: SidebarDocWire.IDChanges?, to list: inout [String]) {
        guard let changes else { return }
        if let removed = changes.removed, !removed.isEmpty {
            let gone = Set(removed)
            list.removeAll { gone.contains($0) }
        }
        if let added = changes.added, !added.isEmpty {
            let present = Set(list)
            list.append(contentsOf: added.filter { !present.contains($0) })
        }
    }
}

extension Array where Element == SidebarDocWire.Node {
    /// Applies `edits` in order (as `node_diff::apply_edits` does). False when one does not fit.
    nonisolated mutating func apply(_ edits: [SidebarDocWire.NodeEdit]) -> Bool {
        for edit in edits {
            switch edit {
            case .remove(let at):
                guard indices.contains(at) else { return false }
                remove(at: at)
            case .insert(let at, let node):
                guard at >= 0, at <= count else { return false }
                insert(node, at: at)
            case .move(let from, let to):
                guard indices.contains(from), indices.contains(to) else { return false }
                insert(remove(at: from), at: to)
            case .replace(let at, let node):
                guard indices.contains(at) else { return false }
                self[at] = node
            }
        }
        return true
    }
}
