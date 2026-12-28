public import CmuxNextSidebar

extension ConnectingRowWindows {
    /// The pending row of machine `machineID`: a titled placeholder, never selected, dragged, renamed or closed, and
    /// never saved in the sidebar snapshot (the placeholder guards).
    public static func row(machineID: MachineID, title: String, stage: String?) -> SidebarWorkspace {
        SidebarWorkspace(id: WorkspaceID(prefix + machineID.rawValue), machineID: machineID, title: title, kind: .terminal,
                         progress: SidebarProgress(value: nil), rowState: .placeholder, isClosable: false, stage: stage)
    }

    /// `sections` with pending `row` where its workspace will go: at `place` in This Mac's list when the sidebar mixes
    /// machines and that names a place there, else last in its own machine's section (`machine` makes a missing one).
    public static func listing(_ row: SidebarWorkspace, at place: NewWorkspaceDefaultSlot?, in sections: [SidebarRowSection],
                               home: String?, machine: () -> SidebarMachine) -> [SidebarRowSection] {
        var sections = sections
        let own = SectionID.machine(row.machineID)
        if let place, case let list = place.list(for: row.machineID, in: sections, mixes: true), list != own,
           case let rows = NewWorkspaceDefaultSlot.rows(for: row.machineID, in: list, of: sections),
           let position = place.slot(for: row.id.rawValue, section: list, in: rows, home: home)?.position(moving: [], section: list, in: rows) {
            let position = WorkspaceSlot.leavingForeignGroup(position, machine: row.machineID, moving: [], in: sections)
            SidebarEdits.insert([row], at: position, in: &sections)
        } else if let index = sections.firstIndex(where: { $0.machine?.id == row.machineID }) {
            sections[index].nodes.append(.workspace(row))
        } else {
            sections.append(SidebarSection(kind: .machine(machine()), nodes: [.workspace(row)]))
        }
        return sections
    }
}
