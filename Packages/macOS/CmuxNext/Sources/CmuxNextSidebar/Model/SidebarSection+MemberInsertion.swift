import Foundation

/// A set of the sections that only adds one workspace to one group (a create from a row in a group draws the new
/// workspace's row in that group at the press): the list splices that one member row into the layout it shows
/// (`SidebarLayout.insertMember`) instead of laying every row out again, as `SidebarRowInsertion` does for a loose row.
nonisolated struct SidebarMemberInsertion: Sendable {
    /// Off (`CMUX_NEXT_SIDEBAR_MEMBER_SPLICE=0` in the app's environment), a member added to a group lays the list out
    /// in full, as before the splice.
    static let isOn = ProcessInfo.processInfo.environment["CMUX_NEXT_SIDEBAR_MEMBER_SPLICE"] != "0"

    /// `SidebarModel.sectionsRevision` before the set and after it (as `SidebarRowInsertion`).
    let from: UInt64
    let to: UInt64
    /// `SidebarModel.contentRevision` after the set: a row patch since changed the rows `section` holds, so the list
    /// lays out in full.
    let content: UInt64
    /// The section that lists the group, as the set left it.
    let section: SidebarSection
    /// The group's node index in `section`.
    let node: Int
    /// The new workspace's index among the group's workspaces.
    let member: Int
    /// The section before the set, which the set's rule vouches is `section` without the member (as
    /// `SidebarRowInsertion.before`): a list that drew this very section need not compare the rows to know it.
    var before: SidebarSection?

    /// The group that took the member, as the set left it.
    var group: SidebarGroup? {
        if section.nodes.indices.contains(node), case let .group(listed) = section.nodes[node] { listed } else { nil }
    }

    /// The added workspace.
    var workspace: SidebarWorkspace? {
        group.flatMap { $0.workspaces.indices.contains(member) ? $0.workspaces[member] : nil }
    }
}

nonisolated extension SidebarGroup {
    /// The index of the one workspace this group holds more than `shorter`: the two are otherwise one group (its name,
    /// fold, color, items and every flag) and every other workspace is the same in the same order (a row that is a copy
    /// is known by its storage, ``ChangedWindow``; no row is hashed). Nil for any other difference.
    func addedMember(to shorter: SidebarGroup) -> Int? {
        guard workspaces.count == shorter.workspaces.count + 1 else { return nil }
        var (mine, theirs) = (self, shorter)
        (mine.workspaces, theirs.workspaces) = ([], [])
        guard mine == theirs else { return nil }
        var work = ChangedWindow.Work()
        defer {
            SidebarPerfCounters.add(.nodesScanned, work.copies)
            SidebarPerfCounters.add(.nodesCompared, work.compared)
        }
        let window = ChangedWindow.of(shorter.workspaces, workspaces, copy: { $0.isSameCopy(as: $1) }, work: &work)
        return window.prefix + window.suffix == shorter.workspaces.count ? window.prefix : nil
    }
}

nonisolated extension SidebarSection {
    /// Where `new` adds one workspace to one group of `old` with nothing else changed: the same sections in the same
    /// order, every other section equal, and in the one that changed the same shell and the same nodes but that group,
    /// which is the same group but for the one member (`SidebarGroup.addedMember`). Nil for any other change. Read from
    /// the set's changed windows (`RustSidebarSections.Pair.changes`): one compare per member of that group, no layout.
    static func memberInsertion(_ pair: RustSidebarSections.Pair) -> (section: Int, node: Int, member: Int)? {
        guard SidebarMemberInsertion.isOn, let changes = pair.changes else { return nil }
        var found: (section: Int, node: Int, member: Int)?
        for (s, change) in changes.enumerated() where !change.isSame {
            guard found == nil, change.sameShell, change.oldCount == change.newCount else { return nil }
            let window = change.window.range(in: change.newCount)
            guard window.count == 1, case let .group(before) = pair.old[s].nodes[window.lowerBound],
                  case let .group(after) = pair.new[s].nodes[window.lowerBound],
                  let member = after.addedMember(to: before) else { return nil }
            found = (s, window.lowerBound, member)
        }
        return found
    }

    /// Whether this section is `shorter` with one workspace more at `member` in the group at `node`: the same shell,
    /// every other node the same in the same order, and that group the same but for the one member.
    func adds(memberAt member: Int, ofNode node: Int, to shorter: SidebarSection) -> Bool {
        guard nodes.count == shorter.nodes.count, nodes.indices.contains(node), hasShell(of: shorter),
              case let .group(group) = nodes[node], case let .group(drawn) = shorter.nodes[node],
              group.addedMember(to: drawn) == member else { return false }
        var work = ChangedWindow.Work()
        defer {
            SidebarPerfCounters.add(.nodesScanned, work.copies)
            SidebarPerfCounters.add(.nodesCompared, work.compared)
        }
        return ChangedWindow.same(shorter.nodes, 0..<node, nodes, 0..<node, work: &work)
            && ChangedWindow.same(shorter.nodes, (node + 1)..<nodes.count, nodes, (node + 1)..<nodes.count, work: &work)
    }
}
