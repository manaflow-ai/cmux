import Foundation

/// The sidebar flattening's changes of one workspace at a time: a workspace that joins the store's list (Cmd-N's
/// stand-in, a daemon's new workspace) or leaves it (the stand-in lifted for a daemon batch, a close) goes into or out
/// of its own section, and the workspace set changes by that one id. A whole flattening (`DaemonStore.recomputeSidebar`)
/// reads every workspace, and the set check after it hashed every id: in a session of 1,500 workspaces that was each
/// Cmd-N's `intend`, and every daemon batch applied while a Cmd-N waited for its reply (the lift takes the stand-in
/// out and puts it back). Kept here until the store publishes it once (`DaemonStore.publishSidebarSplices`), as a
/// whole flattening is published once per batch.
///
/// A section is the list filtered by group, in the list's order: a workspace that joins goes after its nearest
/// predecessor of the same section, so the workspaces read are the one that changed and the neighbors up to that
/// predecessor (none when it is the one before it, as for a new workspace among ungrouped ones).
@MainActor
struct SidebarSplices {
    /// One splice: `workspace` at `position` of section `section`.
    private struct Splice {
        let section: Int
        let position: Int
        let workspace: ObjectIdentifier
        let joined: Bool
    }

    /// The sections with the splices since the last publication; nil: none ran.
    private var draft: [SidebarSection]?
    /// The splices that the draft holds over the published sections, in order: one that undoes the last (a stand-in
    /// lifted and put back at its place) takes it out again, so an empty log is the published sections.
    private var log: [Splice] = []
    /// Net joins (+1) and leaves (-1) by list id since the last workspace-set check. nil: not known (a whole
    /// flattening ran, or no check yet), so the check reads the list.
    private var setChanges: [String: Int]?

    /// A whole flattening of `list`: one walk of it (O(workspaces + groups)), not one per group with a scan of the
    /// groups per workspace. It replaces the draft and says nothing of what joined or left. `changed`: the sections
    /// differ from the `published` ones.
    mutating func flattenWhole(_ list: [WorkspaceModel], groups: [WorkspaceGroupModel], published: [SidebarSection]) -> (sections: [SidebarSection], changed: Bool) {
        (draft, log, setChanges) = (nil, [], nil)
        let known = Set(groups.lazy.map(\.id))
        var ungrouped: [WorkspaceModel] = [], grouped: [WorkspaceGroupID: [WorkspaceModel]] = [:]
        for workspace in list {
            if let id = workspace.group, known.contains(id) { grouped[id, default: []].append(workspace) } else { ungrouped.append(workspace) }
        }
        var sections = [SidebarSection(group: nil, workspaces: ungrouped)]
        for group in groups.sorted(by: { $0.index < $1.index }) {
            sections.append(SidebarSection(group: group, workspaces: grouped[group.id] ?? []))
        }
        let unchanged = sections.count == published.count && zip(sections, published).allSatisfy { new, old in
            new.group === old.group && new.workspaces.count == old.workspaces.count
                && zip(new.workspaces, old.workspaces).allSatisfy { $0 === $1 }
        }
        return (sections, !unchanged)
    }

    /// `workspace` is in `list` at `index` now and was in no section. Returns the workspaces read, nil when it cannot
    /// be placed from what is kept (the caller flattens whole).
    mutating func join(_ workspace: WorkspaceModel, at index: Int, in list: [WorkspaceModel], published: [SidebarSection]) -> Int? {
        let sections = draft ?? published
        guard list[checked: index] === workspace else { return nil }
        let section = Self.section(of: workspace, in: sections)
        guard var members = sections[checked: section]?.workspaces else { return nil }
        var visits = 1, position = 0
        if !members.isEmpty {
            for neighbor in list.prefix(index).reversed() {
                visits += 1
                guard Self.section(of: neighbor, in: sections) == section else { continue }
                // From the end: a new workspace is most often the list's last.
                guard let found = members.lastIndex(where: { $0 === neighbor }) else { return nil }
                position = found + 1
                break
            }
        }
        members.insert(workspace, at: position)
        guard let spliced = Self.setting(members, at: section, in: sections) else { return nil }
        draft = spliced
        note(Splice(section: section, position: position, workspace: ObjectIdentifier(workspace), joined: true))
        setChanges?[workspace.listID, default: 0] += 1
        return visits
    }

    /// `workspace` left the list. Returns the workspaces read (itself), nil when no section kept here lists it.
    mutating func leave(_ workspace: WorkspaceModel, published: [SidebarSection]) -> Int? {
        let sections = draft ?? published
        let section = Self.section(of: workspace, in: sections)
        guard var members = sections[checked: section]?.workspaces, let position = members.lastIndex(where: { $0 === workspace }) else { return nil }
        members.remove(at: position)
        guard let spliced = Self.setting(members, at: section, in: sections) else { return nil }
        draft = spliced
        note(Splice(section: section, position: position, workspace: ObjectIdentifier(workspace), joined: false))
        setChanges?[workspace.listID, default: 0] -= 1
        return 1
    }

    /// `sections` with section `index` listing `members`.
    private static func setting(_ members: [WorkspaceModel], at index: Int, in sections: [SidebarSection]) -> [SidebarSection]? {
        guard let old = sections[checked: index] else { return nil }
        var next = sections
        next.replaceSubrange(index...index, with: [SidebarSection(group: old.group, workspaces: members)])
        return next
    }

    /// Ends the draft. `ran`: a splice ran since the last call; `sections`: the sections to publish, nil when the
    /// splices left the published ones as they were.
    mutating func take() -> (ran: Bool, sections: [SidebarSection]?) {
        guard let sections = draft else { return (false, nil) }
        let changed = !log.isEmpty
        (draft, log) = (nil, [])
        return (true, changed ? sections : nil)
    }

    /// Brings `notified` (the workspace set last reported, by list id) up to the list, and counts from here again.
    /// With only splices since the last call, the set changes by the ids that joined and left, net, and `list` is not
    /// read; else (a whole flattening ran, or nothing was reported yet) it is compared with every workspace's id.
    /// `changed`: the set differs from the one last reported; `visits`: the workspaces read.
    mutating func setChanged(_ notified: inout Set<String>?, list: () -> [WorkspaceModel]) -> (changed: Bool, visits: Int) {
        defer { setChanges = [:] }
        if let changes = setChanges, notified != nil {
            var changed = false
            for (id, change) in changes where change != 0 {
                if change > 0 { notified?.insert(id) } else { notified?.remove(id) }
                changed = true
            }
            return (changed, 0)
        }
        let workspaces = list()
        if let notified, notified.count == workspaces.count, workspaces.allSatisfy({ notified.contains($0.listID) }) { return (false, workspaces.count) }
        let all = Set(workspaces.map(\.listID))
        guard all != notified else { return (false, workspaces.count) }
        notified = all
        return (true, workspaces.count)
    }

    private mutating func note(_ splice: Splice) {
        if let last = log.last, last.joined != splice.joined, last.section == splice.section, last.position == splice.position,
           last.workspace == splice.workspace {
            log.removeLast()
        } else {
            log.append(splice)
        }
    }

    /// The section of `workspace`: its group's, else the first (the ungrouped one), as a whole flattening files it.
    private static func section(of workspace: WorkspaceModel, in sections: [SidebarSection]) -> Int {
        guard let group = workspace.group else { return 0 }
        return sections.firstIndex { $0.group?.id == group } ?? 0
    }
}
