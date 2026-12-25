import AppKit
import CmuxNextDesign

/// Single-pass block layout evaluation for `SidebarListView` (`blockHeights`, `blockItemFrames`, `patchBlocks`).
/// Avoids laying out the preceding block a second time in `blockAbove` and computes heights, item frames, and
/// block contents once per pass instead of 2-4 times.
extension SidebarListViewComponents {
    /// Computes each block's content and layout in one pass, memoizing `hasBlock` in document order so adjacent
    /// blocks do not re-run `SidebarRegionView.layout` to check whether the section above them is non-empty.
    func blockLayouts(includeGap: Bool) -> [String: (content: SidebarRegionView.Content, layout: SidebarRegionLayout)] {
        guard let blocks else { return [:] }
        let hidden = Set(shownDrag?.docItems ?? [])
        let sections = model.sections
        let matches = model.filterMatches
        let collapsed = model.collapsedLayoutSections
        var excludedGroup: GroupID?
        if case let .group(group)? = shownDrag?.payload { excludedGroup = group }

        var indexByDocID: [String: Int] = [:]
        var orderedIDs: [String] = []
        orderedIDs.reserveCapacity(blocks.sections.count)
        for (i, section) in sections.enumerated() {
            if case let .custom(custom) = section.kind {
                indexByDocID[custom.id] = i
                if blocks.sections[custom.id] != nil { orderedIDs.append(custom.id) }
            }
        }
        for id in blocks.sections.keys where indexByDocID[id] == nil { orderedIDs.append(id) }

        var nonEmpty: [String: Bool] = [:]
        var result: [String: (content: SidebarRegionView.Content, layout: SidebarRegionLayout)] = [:]
        result.reserveCapacity(orderedIDs.count)

        func listsNoRows(_ section: SidebarSection, id: String) -> Bool {
            if collapsed.contains(LayoutSectionID(id)) { return true }
            return !section.nodes.contains { node in
                guard case let .group(group) = node, group.id != excludedGroup else { return false }
                return matches.map { matches in group.workspaces.contains { matches.contains($0.id) } } ?? true
            }
        }

        func aboveID(for id: String) -> String? {
            guard let index = indexByDocID[id], index > 0, case let .custom(prev) = sections[index - 1].kind,
                  listsNoRows(sections[index - 1], id: prev.id) else { return nil }
            if let known = nonEmpty[prev.id] { return known ? prev.id : nil }
            guard let prevContent = blocks.content(prev.id, hiding: hidden, gap: nil) else {
                nonEmpty[prev.id] = false
                return nil
            }
            let has = SidebarRegionView.layout(of: prevContent, width: bounds.width).height > 0
            nonEmpty[prev.id] = has
            return has ? prev.id : nil
        }

        func sectionEndsInRun(_ id: String) -> Bool {
            guard !collapsed.contains(LayoutSectionID(id)) else { return false }
            return (blocks.bands[id]?.laterKeys ?? []).contains { key in
                blocks.sections[key]?.items.contains { !hidden.contains($0.id.rawValue) } == true
            }
        }

        for id in orderedIDs {
            let gap = includeGap ? shownDrag?.blockTarget.flatMap { $0.section == id ? $0.index : nil } : nil
            let above = aboveID(for: id)
            guard let content = blocks.content(id, hiding: hidden, gap: gap, joinsAbove: above != nil,
                                               joinsHome: above == SidebarLayoutDocument.topSectionID.rawValue,
                                               underRun: above.map(sectionEndsInRun) ?? false) else { continue }
            let layout = SidebarRegionView.layout(of: content, width: bounds.width)
            nonEmpty[id] = layout.height > 0
            result[id] = (content, layout)
        }
        return result
    }

    /// Configures a realized block row with precomputed `content` (from `patchBlocks`), preserving all counters and state.
    func configureBlock(_ view: SidebarBlockRowView, row: SidebarRow, content: SidebarRegionView.Content, animated: Bool) {
        SidebarPerfCounters.add(.rowConfigures)
        listWork.configured()
        view.isHovered = hoveredKey == row.key && drag == nil
        view.isSelected = selectedRowKey == row.key
        view.region.activeItem = activeTopItem
        view.region.selectedWorkspaces = selectedWorkspaces
        if springsRows, animated { view.springShow(content, width: bounds.width) } else { view.show(content, width: bounds.width, animated: animated) }
    }
}
