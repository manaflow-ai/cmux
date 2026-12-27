import CmuxNextHibernation

// Workspace hibernation (plans/cmux-next/workspace-hibernation-DESIGN.md): one-line forwards to the App's owners.
extension AppServices: WorkspaceHibernationHost {
    func hibernationResidents() -> [WorkspaceHibernationResident] { windows.hibernationResidents(in: machines.daemons.map(\.store), holdsMemory: holdsTabMemory) }
    func hibernationShownWorkspaces() -> Set<String> { windows.shownWorkspaceIDs }
    func hibernationShownSpaces() -> Set<String> { Set(windows.shownSpaceIDs.map(\.rawValue)) }
    func hibernationPolicy() -> WorkspaceHibernationPlanner.Policy { WorkspaceHibernationPlanner.Policy(settings?.snapshot.workspaceHibernation) }
    func hibernate(workspace id: String) { hibernateWorkspace(id) }
    func hibernate(workspace id: String, byPerson: Bool) { hibernateWorkspace(id, byPerson: byPerson) }
    func mirrorKeepAwake(_ workspaces: Set<String>, keptAwake: Bool, byPerson: Bool) { WorkspaceKeepAwakeFlags.live(owner: machines.workspaceOwner(byPerson: byPerson)).mirror(workspaces, keptAwake: keptAwake) }
}
