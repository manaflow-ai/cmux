import CoreGraphics

/// How the sections a list drew differ from the sections its model holds now, when every difference is in the member
/// workspaces of groups: the same sections in the same order, every top-level node in its place, each changed group
/// with its name, color, fold, parent and its link, tab and app members as they were.
///
/// A list reload that no row record covers (`SidebarListView.spliceInsertion` and the splices beside it) laid out
/// every row: a chat created, closed or moved inside a group, and every change that waited while the pointer was over
/// the rows or a scroll ran (the list then shows a layout several sets old, and the model's record names only the
/// last set). This compares what the list drew with what the model holds, so the number of sets in between does not
/// matter, and names the groups whose rows a reload lays out again (`relay`).
///
/// What it reads: one storage compare per unchanged section; in a changed section one reference compare per
/// top-level node and, for a group node that is not the same value, one per member (`ChangedWindow`). No row is
/// hashed, no content is made and no layout is read.
nonisolated struct SidebarSectionDelta {
    /// One group whose member workspaces differ, and nothing else of it.
    struct GroupChange {
        /// The section that lists the group, as the model holds it now.
        var section: SidebarSection
        /// The group as the list drew it, and as the model holds it now.
        var before: SidebarGroup
        var after: SidebarGroup
    }

    /// Why the sections differ by more than groups' members (the list lays out every row), as counted
    /// (`reload_delta_refused@<reason>`).
    enum Refusal: String, Error {
        /// Another number of sections, or a section the list did not draw.
        case sections
        /// A section's own values differ: its fold, its machine, its kind.
        case sectionShell = "section_shell"
        /// A top-level node came, went, moved or changed: a loose workspace, an item, a group's place.
        case topLevel = "top_level"
        /// A group's own values differ, or its link, tab and app members.
        case groupShell = "group_shell"
    }

    /// The sections that differ, as the model holds them now.
    var sections: [SidebarSection] = []
    /// The groups whose member workspaces differ, in the order the sections list them.
    var groups: [GroupChange] = []
    /// The nodes and members the compare read.
    var work = ChangedWindow.Work()

    /// The difference from `drawn` (the list's sections by id, as it drew them) to `now`.
    static func from(_ drawn: [SectionID: SidebarSection], to now: [SidebarSection]) -> Result<SidebarSectionDelta, Refusal> {
        guard drawn.count == now.count else { return .failure(.sections) }
        var delta = SidebarSectionDelta()
        for section in now {
            guard let shown = drawn[section.id] else { return .failure(.sections) }
            // The very nodes the list drew (a copy nothing wrote to): only the section's own values can differ.
            if shown.nodes.sharesStorage(with: section.nodes) {
                var (before, after) = (shown, section)
                (before.nodes, after.nodes) = ([], [])
                guard before == after else { return .failure(.sectionShell) }
                continue
            }
            let change = RustSidebarSections.Change(shown, section, work: &delta.work)
            guard change.sameShell else { return .failure(.sectionShell) }
            if change.isSame { continue }
            guard change.oldCount == change.newCount else { return .failure(.topLevel) }
            delta.sections.append(section)
            for n in change.window.range(in: section.nodes.count) {
                let (old, new) = (shown.nodes[n], section.nodes[n])
                if old.isSameCopy(as: new) || old == new { continue }
                guard case let .group(before) = old, case let .group(after) = new, before.id == after.id else { return .failure(.topLevel) }
                var (was, are) = (before, after)
                (was.workspaces, are.workspaces) = ([], [])
                guard was == are else { return .failure(.groupShell) }
                delta.groups.append(GroupChange(section: section, before: before, after: after))
            }
        }
        return .success(delta)
    }
}

nonisolated extension SidebarSectionDelta {
    /// Lays out `group`'s rows again in the place of the rows `layout` draws for it, and moves the rows after them by
    /// the height change. The rows come from `SidebarLayout.appendGroup`, the function `make` lays every group out
    /// with, at the header's own y and node index, so they are the rows `make` gives the same sections; the cost is
    /// the group's rows plus one move of the later rows' y, never the list's.
    ///
    /// Returns the keys of the group's rows before and after, in order, or nil (nothing changed) when the layout draws
    /// no header for the group: one a collapsed group or section hides.
    ///
    /// The caller answers for what `appendGroup` does not see: `group` is the group as `make` would hand it over (no
    /// workspace two lists hold, archived members left out when the layout leaves them out), the layout was made
    /// with `o` (the active workspace apart) and has no drop gap, and the group draws a header before and after.
    /// The layout's handle is not told (`replaceRows`): the next splice through it seeds it again.
    static func relay(_ group: SidebarGroup, in section: SidebarSection, hasSubgroups: Bool, metrics base: SidebarLayoutMetrics,
                      options o: SidebarLayoutOptions, in layout: inout SidebarLayout) -> (before: [SidebarRowKey], after: [SidebarRowKey])? {
        guard let start = layout.position(of: .group(group.id)) else { return nil }
        var end = start + 1
        while end < layout.rows.count, layout.rows[end].group == group.id, !layout.rows[end].key.isGroupHeader { end += 1 }
        let m = base.resolved(for: o)
        let header = layout.rows[start], last = layout.rows[end - 1]
        var block: [SidebarRow] = []
        var y = header.y
        var gapY: CGFloat?
        SidebarLayout.appendGroup(group, children: group.workspaces.filter(o.visible), index: header.siblingIndex, section: section.id,
                                  hasSubgroups: hasSubgroups, filtering: false, machine: SidebarLayout.machineLabel(section, options: o),
                                  options: o, metrics: m, gapHeight: 0, to: &block, y: &y, gapY: &gapY)
        let before = layout.rows[start..<end].map(\.key)
        // Every row of a block ends one row spacing above the next (`appendGroup`, `appendFold`).
        layout.replaceRows(start..<end, with: block, shiftingFollowingBy: y - (last.y + last.height + m.rowSpacing))
        SidebarPerfCounters.add(.layoutRows, block.count)
        return (before, block.map(\.key))
    }
}
