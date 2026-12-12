// Reveal Workspace in Sidebar (Lawrence msg 20167: "we need a cmd shift p command like focus in sidebar/scroll to in
// sidebar"): what the model holds closed over a workspace's row. The sidebar view opens it (`SidebarView+RevealInSidebar`).
extension SidebarModel {
    /// The collapsed groups that hold workspace `id`: its own group, then each group above it (a nested group's
    /// parents), for every place the sidebar lists it. Empty when nothing folded hides it.
    func collapsedGroups(holding id: WorkspaceID) -> [GroupID] {
        var found: [GroupID] = [], seen: Set<GroupID> = []
        for path in listedPaths(of: id) where path.member != nil {
            guard case let .group(group) = sections[path.section].nodes[path.node] else { continue }
            var next: SidebarGroup? = group
            while let current = next, seen.insert(current.id).inserted {
                if current.isCollapsed { found.append(current.id) }
                next = current.parent.flatMap(self.group)
            }
        }
        return found
    }

    /// Opens the collapsed groups that hold workspace `id` (``collapsedGroups(holding:)``): outermost first, so each
    /// opens into a list that already shows it, and each through the window's own fold path (the intent a click on
    /// its arrow sends). This app's user asked for it, so the change may animate. False when none was folded.
    @discardableResult
    func openCollapsedGroups(holding id: WorkspaceID) -> Bool {
        let groups = collapsedGroups(holding: id)
        guard !groups.isEmpty else { return false }
        noteUserIntent()
        for group in groups.reversed() { send(.toggleCollapse(.group(group))) }
        return true
    }

    /// A person's new workspace on `machine`, placed from workspace `current` (the one their window shows), joins
    /// that workspace's group under every `workspaces.newPlacement`: first in it, right after `current`, or last.
    /// A folded group draws no member, the shown one neither (user, 2026-12-08), so while one holds `current` the new
    /// row would not show and the press would read as dead: those groups open first, as for a group's own +
    /// (user, 2026-12-09). Nothing when the sidebar does not list `current`, when it runs on another machine (a
    /// group holds one machine's workspaces, so the new one does not join it) or when it is archived (a new
    /// workspace keeps the place it had from there).
    public func openGroups(forNewWorkspaceOn machine: MachineID, from current: WorkspaceID) {
        guard let row = workspace(current), row.machineID == machine, !row.isArchived else { return }
        openCollapsedGroups(holding: current)
    }

    /// The lists (a section's loose rows, or one group's members) that list workspace `id`: the ids its "Done (N)",
    /// "Archived (N)" and "Show N more" rows fold under (``SidebarDoneFoldID``).
    func revealLists(of id: WorkspaceID) -> [SidebarDoneFoldID] {
        listedPaths(of: id).map { path in
            let section = sections[path.section]
            var group: GroupID?
            if path.member != nil, case let .group(holder) = section.nodes[path.node] { group = holder.id }
            return SidebarDoneFoldID(section: section.id, group: group)
        }
    }
}
