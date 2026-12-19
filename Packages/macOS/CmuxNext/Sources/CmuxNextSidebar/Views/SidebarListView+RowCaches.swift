import AppKit
import CmuxNextDesign

// The list's caches of what it draws, by id: every one is taken again from the sections on a reload that lays out
// every row (`SidebarListView.reload`); a splice changes them for its own rows alone.
extension SidebarListViewComponents {
    /// The rows' caches (workspaces, groups and their subtrees, sections, listed items) from the sections the list draws.
    func rebuildRowCaches() {
        workspaces = [:]
        groups = [:]
        var ordered: [SidebarGroup] = []
        groupSubtrees = [:]
        sections = [:]
        listItems = [:]
        // The sections the layout draws: a workspace id two machines list is the first one's row, content and place alike.
        for section in SidebarLayout.listingEachWorkspaceOnce(listSections) {
            SidebarPerfCounters.add(.rowCacheRows, section.nodes.count)
            sections[section.id] = section
            for node in section.nodes {
                switch node {
                case let .workspace(ws): workspaces[ws.id] = ws
                case let .group(group):
                    if groups[group.id] == nil { ordered.append(group) }
                    groups[group.id] = group
                    if groupSubtrees[group.id] == nil { groupSubtrees[group.id] = [group.id] }
                    var ancestor = group.parent, seen: Set<GroupID> = [group.id]
                    // A malformed parent chain (a cycle) stops at the first group seen again.
                    while let id = ancestor, groupSubtrees[id] != nil, seen.insert(id).inserted {
                        groupSubtrees[id]?.append(group.id)
                        ancestor = groups[id]?.parent
                    }
                    for ws in group.workspaces { workspaces[ws.id] = ws }
                    for member in group.items { listItems[member.item.id] = member.item } // a group's link, tab or app member row
                case let .item(item): listItems[item.id] = item
                }
            }
        }
        setDrawnTints(ordered)
    }
    /// What the placed groups draw in (`drawnTints`), from the groups in the order the sections list them.
    func setDrawnTints(_ ordered: [SidebarGroup]) {
        let sections = DesignSettings.shared.sidebarSections
        drawnTints = SidebarGroup.drawnTints(ordered, palette: sections.groupPalette, gradient: sections.groupGradient,
                                             wallpaper: DesignSettings.shared.groupWallpaperTint?.bands ?? [])
    }
}
