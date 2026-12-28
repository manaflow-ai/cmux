/// Loose workspaces that another machine's list holds (`cmux ssh` puts its workspace where Cmd-N would).
extension SidebarDocProjection {
    public nonisolated struct Guest: Hashable, Sendable {
        public var workspaceID: String
        public var item: String
        public var list: String
        /// The item right before it in that list (nil: it is first): a move there changes no row of either machine, so
        /// the drawn list compares this to know it is behind (`SidebarModel.arrangementIsCurrent`).
        public var after: String?
    }

    nonisolated static func guests(_ machines: [String: [Node]]) -> [String: [Guest]] {
        var guests: [String: [Guest]] = [:]
        for (list, nodes) in machines.sorted(by: { $0.key < $1.key }) {
            var after: String?
            for node in nodes {
                switch node {
                case .workspace(let ref, let item):
                    if ref.sessionID != list {
                        guests[ref.sessionID, default: []].append(Guest(workspaceID: ref.workspaceID, item: item, list: list, after: after))
                    }
                    after = item
                case .group(let group): after = group.id
                case .link(let listed): after = listed.id
                }
            }
        }
        return guests
    }

    /// The item that places `row` in this projection. `drag.item` answers only once the daemon confirmed the item, and
    /// that confirmation changes nothing the list draws, so a row seated by it alone would stay where it was.
    @MainActor func placedItem(_ row: SidebarWorkspace, drag: SidebarDocDrag) -> String? {
        if let item = drag.item(.workspace(row.id)) { return item }
        guard let ref = drag.adoptRef(row.id), let session = ref["session_id"], let workspace = ref["workspace_id"] else { return nil }
        return items[SidebarDocWorkspaceRef(sessionID: session, workspaceID: workspace)]
    }

    /// `sections` with each loose workspace row in the machine section whose list holds it (``guests``), last there
    /// (`machineNodes` orders it); one no other list holds any more goes back to its own machine's section. A row the
    /// document does not place (a "Connecting to…" row) stays where it was put.
    @MainActor static func seatingGuests(_ sections: [SidebarSection], _ projection: SidebarDocProjection, drag: SidebarDocDrag) -> [SidebarSection] {
        let visiting = sections.contains { section in
            guard let machine = section.machine?.id else { return false }
            return section.nodes.contains { if case .workspace(let row) = $0 { row.machineID != machine } else { false } }
        }
        guard visiting || !projection.guests.isEmpty else { return sections }
        var sections = sections.map { $0.unwrappedHostGroup() }
        var listOf: [String: String] = [:]
        for guest in projection.guests.values.joined() { listOf[guest.item] = projection.machineSections[guest.list] }
        var byDocSection: [String: Int] = [:], byMachine: [MachineID: Int] = [:]
        for (index, section) in sections.enumerated() {
            guard let machine = section.machine else { continue }
            byMachine[machine.id] = index
            if let doc = drag.section(section.id) { byDocSection[doc] = index }
        }
        var moved: [Int: [SidebarNode]] = [:]
        for index in sections.indices where sections[index].machine != nil {
            sections[index].nodes.removeAll { node in
                guard case .workspace(let row) = node, let item = projection.placedItem(row, drag: drag),
                      let seat = listOf[item].flatMap({ byDocSection[$0] }) ?? byMachine[row.machineID], seat != index else { return false }
                moved[seat, default: []].append(node)
                return true
            }
        }
        for (index, nodes) in moved { sections[index].nodes += nodes }
        return sections
    }
}
