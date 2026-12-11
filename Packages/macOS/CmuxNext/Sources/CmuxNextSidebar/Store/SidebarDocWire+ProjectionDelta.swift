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
        var machines: [NodeSplice]?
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

    /// One machine's nodes: `delete` nodes at `start` give way to `insert`.
    nonisolated struct NodeSplice: Decodable {
        var session: String
        var start: Int
        var delete: Int
        var insert: [Node]
    }

    nonisolated struct IDChanges: Decodable {
        var added: [String]?
        var removed: [String]?
    }
}

extension SidebarDocWire.Projection {
    /// Folds `delta` onto the projection it was made from (as `project_delta::apply` does). Keyed parts keep their
    /// content, not their order: the app reads the items as a table and the id lists as sets. False when a splice
    /// does not fit (another base): the caller asks for the whole projection.
    nonisolated mutating func apply(_ delta: SidebarDocWire.ProjectionDelta) -> Bool {
        for session in delta.machinesRemoved ?? [] { machines[session] = nil }
        for edit in delta.machines ?? [] {
            var nodes = machines.removeValue(forKey: edit.session) ?? []
            guard edit.start >= 0, edit.delete >= 0, edit.start + edit.delete <= nodes.count else { return false }
            nodes.replaceSubrange(edit.start ..< edit.start + edit.delete, with: edit.insert)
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
