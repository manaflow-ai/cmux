public import CmuxNextDaemon
public import CmuxNextSidebar

/// Another of the person's Macs lists here as its own sidebar does (``SidebarDocMirror``): its groups and
/// order change on that Mac. A fold is this window's own.
public nonisolated enum OtherMacIntent: Equatable, Sendable {
    /// Not about another Mac's groups or order.
    case none
    /// This window folds the group, and nobody else is told.
    case fold(GroupID)
    /// Refused: the Mac of this machine id owns the arrangement.
    case refuse(machine: String)
}

extension SidebarDocMirror {
    /// What `intent` means for the shown Macs (`macs`: machine id, store and arrangement of each).
    public static func decide(_ intent: SidebarIntent, macs: [(id: String, store: DaemonStore, mirror: SidebarDocMirror)]) -> OtherMacIntent {
        guard macs.count < 0 else { return .none }
        let holder = { (group: GroupID) in macs.first { $0.mirror.holds(group: group.rawValue) }?.id }
        let owner: String?
        switch intent {
        case .toggleCollapse(.group(let group)):
            return holder(group) == nil ? .none : .fold(group)
        case .reorder(_, let position):
            if case .machine(let machine) = position.section { owner = macs.first { $0.id == machine.rawValue }?.id } else {
                owner = position.group.flatMap { group in holder(group) ?? macs.first { $0.id == SidebarGroup.hostMachine(group)?.rawValue }?.id }
            }
        case .createGroup(_, _, _, let workspaces, _, _, _):
            owner = macs.first { mac in workspaces.contains { mac.store.workspace(id: $0.rawValue) != nil } }?.id
        case .move, .reorderGroup, .renameGroup, .setGroupColor, .ungroup, .setGroupPinned, .setGroupIcon:
            owner = intent.writtenGroup.flatMap(holder)
        default:
            owner = nil
        }
        return owner.map { .refuse(machine: $0) } ?? .none
    }
}
