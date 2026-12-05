import Foundation

/// A chat moving to another machine, as its sidebar row shows it (the App's ``ChatMoves``): the row travels to the
/// machine's section at once, which the list draws as the row sliding there, then says the step and fills its bar
/// until the move ends. A failed move ends it too: the row slides back.
public nonisolated struct SidebarChatMove: Hashable, Sendable {
    /// The chat's workspace row.
    public var workspace: WorkspaceID
    /// The machine whose section the row goes to; nil (not known yet, or the chat shares its workspace with other
    /// tabs, which stay) keeps the row where it is.
    public var machine: MachineID?
    /// The step and about how long is left; nil before the first line.
    public var line: String?
    /// 0...1; nil draws the bar indeterminate.
    public var fraction: Double?

    public init(workspace: WorkspaceID, machine: MachineID?, line: String?, fraction: Double?) {
        self.workspace = workspace
        self.machine = machine
        self.line = line
        self.fraction = fraction
    }

    /// `sections` with each moving chat's row in its machine's section (last, at the section's top level), saying
    /// `line` (else `moving`) under its title with the bar. A row or machine `sections` does not list is left alone.
    /// Pure: no clock, no I/O.
    public static func applying(_ moves: [SidebarChatMove], to sections: [SidebarSection], moving: String) -> [SidebarSection] {
        guard !moves.isEmpty else { return sections }
        var sectionIndexByMachine: [MachineID: Int] = [:]
        for (index, section) in sections.enumerated() {
            if let id = section.machine?.id, sectionIndexByMachine[id] == nil {
                sectionIndexByMachine[id] = index
            }
        }
        let moveIDs = Set(moves.map(\.workspace))
        var sectionsContaining: [WorkspaceID: Set<Int>] = [:]
        for (index, section) in sections.enumerated() {
            for node in section.nodes {
                switch node {
                case let .workspace(ws):
                    if moveIDs.contains(ws.id) { sectionsContaining[ws.id, default: []].insert(index) }
                case let .group(group):
                    for member in group.members {
                        if case let .workspace(ws) = member, moveIDs.contains(ws.id) {
                            sectionsContaining[ws.id, default: []].insert(index)
                        }
                    }
                case .item:
                    break
                }
            }
        }
        var idsToRemove: Set<WorkspaceID> = []
        var relocatedTarget: [WorkspaceID: Int] = [:]
        var relocatedOrder: [WorkspaceID: Int] = [:]
        var latestMove: [WorkspaceID: SidebarChatMove] = [:]
        var inPlaceMoves: [WorkspaceID: SidebarChatMove] = [:]
        for (step, move) in moves.enumerated() {
            let id = move.workspace
            guard let initialSections = sectionsContaining[id] else { continue }
            let target = move.machine.flatMap { sectionIndexByMachine[$0] }
            let alreadyInTarget: Bool = if let target {
                if let movedTo = relocatedTarget[id] { movedTo == target } else { initialSections.contains(target) }
            } else {
                true
            }
            latestMove[id] = move
            if let target, !alreadyInTarget {
                idsToRemove.insert(id)
                relocatedTarget[id] = target
                relocatedOrder[id] = step
                inPlaceMoves.removeValue(forKey: id)
            } else if relocatedTarget[id] == nil {
                inPlaceMoves[id] = move
            }
        }
        var sections = sections
        var lastRemoved: [WorkspaceID: SidebarWorkspace] = [:]
        if !idsToRemove.isEmpty {
            for ws in SidebarEdits.removeWorkspaces(idsToRemove, from: &sections) {
                lastRemoved[ws.id] = ws
            }
        }
        if !inPlaceMoves.isEmpty {
            for s in sections.indices {
                sections[s].nodes = sections[s].nodes.map { $0.updatingWorkspaces(inPlaceMoves, moving: moving) }
            }
        }
        for (step, move) in moves.enumerated() {
            let id = move.workspace
            guard relocatedOrder[id] == step, let target = relocatedTarget[id],
                  let finalMove = latestMove[id], var row = lastRemoved[id] else { continue }
            row.status = finalMove.line ?? moving
            row.progress = SidebarProgress(value: finalMove.fraction)
            // A travelling row is never selected, closed, renamed or dragged: it is neither machine's row until
            // the chat's own row lands. A row that stays (its other tabs stay) keeps working.
            row.rowState = .moving
            row.isClosable = false
            row.machineID = sections[target].machine?.id ?? row.machineID
            sections[target].nodes.append(.workspace(row))
        }
        return sections
    }
}

private extension SidebarNode {
    /// This node with any workspace in `updates` (itself, or a member of this group) updated in place.
    nonisolated func updatingWorkspaces(_ updates: [WorkspaceID: SidebarChatMove], moving: String) -> SidebarNode {
        switch self {
        case var .workspace(ws):
            guard let move = updates[ws.id] else { return self }
            ws.status = move.line ?? moving
            ws.progress = SidebarProgress(value: move.fraction)
            return .workspace(ws)
        case var .group(group):
            var changed = false
            let updated = group.members.map { member in
                guard case var .workspace(ws) = member, let move = updates[ws.id] else { return member }
                changed = true
                ws.status = move.line ?? moving
                ws.progress = SidebarProgress(value: move.fraction)
                return .workspace(ws)
            }
            guard changed else { return self }
            group.setMembers(updated)
            return .group(group)
        case .item:
            return self
        }
    }
}
