import AppKit
import CmuxNextDesign
import QuartzCore

// A group's fold (Lawrence 2026-10-20: "opening and closing sidebar workspace groups still lags too much ... users
// will have thousands"). The fold is view state the sidebar owns (plans/cmux-next/state-ownership-DESIGN.md): the
// model writes the one group (`SidebarModel.setGroupCollapsed`), and the list splices that group's rows into the
// layout it shows (`SidebarLayout.folding`) and moves only the row views it has (the visible ones). Nothing here
// visits every row, so a fold costs the same with 10,000 workspaces as with 100.
extension SidebarListViewComponents {
    /// The rows the list draws are of an earlier set than the model holds: a change that waits for the pointer to leave
    /// the rows (`showModelChange`), or a set whose reload has not run yet. Until that reload the list's own sections
    /// and groups say what it drew: a fold splices those, and a row patch leaves their arrangement (`patchRowsNow`).
    var drawsEarlierSet: Bool { spacePages.shownStructure != model.structureRevision }

    /// Draws group `id`'s fold as the model now holds it: the group's rows spliced, the realized rows moved. Falls
    /// back to a full reload when a drag, a filter or another layout mode owns the rows.
    ///
    /// Over rows of an earlier set (`drawsEarlierSet`) the fold is of the group as the list drew it, and that set still
    /// shows with its own reload (when the pointer leaves, for one that waits). The model's group there has the set's
    /// members: spliced into the rows from before it, a row that joined the group as another left was listed twice or
    /// not at all; and when the count of members changed, the rule refused and every row was laid out again, which
    /// showed the waiting set under the pointer at a click on one header.
    func foldGroup(_ id: GroupID) {
        guard let now = model.group(id), drag == nil, settling == nil, landing == nil, external == nil, !isShiftingViewport,
              !displayed.rows.isEmpty else {
            return reload(animated: true)
        }
        let earlier = drawsEarlierSet
        // Nil over an earlier set's rows: a group that set made, which has no row to fold yet.
        guard let (group, section) = earlier ? drawnGroup(id, collapsed: now.isCollapsed) : model.groupSection(id).map({ (now, $0) }) else {
            return reload(animated: true)
        }
        var o = model.listOptions()
        o.pullRequests = SidebarSessionTree.shared.pullRequests
        o.excludedWorkspaces.formUnion(leaving)
        // A collapse of the stuck group keeps its header where it draws: at its own place, now at the top.
        keepStuckHeaderForFold(of: id, collapsing: group.isCollapsed)
        // What the animation needs of the rows before the fold: the realized ones and the group's block. The rest of
        // the layout is spliced in place (no copy of every row).
        let old = displayed.excerpt(rowViews.keys, group: id)
        guard displayed.fold(group, collapsed: group.isCollapsed, in: section, metrics: metrics, options: o) else {
            return reload(animated: true)
        }
        SidebarPerfCounters.add(.groupFolds)
        if earlier { SidebarPerfCounters.add(.groupFoldsAsDrawn) }
        groups[id] = group
        // The row caches hold what the layout shows: a space page kept from them (`SidebarSpacePage`) is compared with
        // the model, so its sections have this fold as its layout has.
        spacePages.cachesTookChange(at: model.structureRevision)
        sections[section.id] = section
        deltaFollowsFold()
        applyFold(from: old, group: id)
    }

    /// Group `id` and the section that lists it as the list drew them, the group with the fold `collapsed` and each
    /// member with its last patch (`workspaces`, by id: a patch may not have found the member's place here, in rows of
    /// another set than the model's). Nil when the list draws no such group.
    private func drawnGroup(_ id: GroupID, collapsed: Bool) -> (SidebarGroup, SidebarSection)? {
        guard var group = groups[id], let header = displayed.row(for: .group(id)), var section = sections[header.section],
              let node = section.nodes.firstIndex(where: { $0.id == .group(id) }) else { return nil }
        group.isCollapsed = collapsed
        group.workspaces = group.workspaces.map { member in workspaces[member.id].map { SidebarRowIndex.row($0, at: member) } ?? member }
        section.nodes[node] = .group(group)
        return (group, section)
    }

    /// Shows `layout` (the displayed one with group `id` spliced): the views of rows still listed move to their
    /// frames, the rows the fold hid stay put and fade as the group's slot closes over them, the rows it showed fade in
    /// at their places as it opens (`clipFold`), and rows the move brought into view get views. Only realized views and the rows in the viewport are visited.
    private func applyFold(from old: SidebarLayout, group id: GroupID) {
        let previousHoverSuppression = suppressHoverEffects
        suppressHoverEffects = true
        defer {
            suppressHoverEffects = previousHoverSuppression
            updateHover()
        }
        let layout = displayed
        selectedRowKey = layout.selectedRowKey(for: model.selectedItem, in: model.sections)
        updateDocumentHeight()
        // The header that sticks over the folded rows draws there; the one that let go moves home.
        let wasStuck = stuckHeader
        stuckHeader = findStuckHeader(in: layout)
        defer { endStuckPass(from: wasStuck) }
        let realize = realizationRect()
        let range = layout.rowIndices(from: realize.minY, to: realize.maxY)
        // An opened group adds workspace rows: they open only with ui.animations.newWorkspace on, as in `apply` (hq-1d).
        let opensWorkspaces = range.contains { index in
            if case .workspace = layout.rows[index].key { old.row(for: layout.rows[index].key) == nil } else { false }
        }
        // Only the user's own fold moves on the spring; another client's shows in one step (calm-sidebar-movement).
        let animate = model.followsUserIntent && (!opensWorkspaces || Motion.sidebar.animates(.newWorkspace, in: window))
        var targets: [(SidebarRowView, NSRect)] = []
        var appearing: [(SidebarRowView, NSRect)] = []
        var leavingRows: [(SidebarRowView, NSRect)] = []
        // The slot the fold closes or opens under the group's header: its members, nested groups' rows included.
        let slot = foldSlot(old: old, new: layout, group: id)
        let collapses = layout.totalHeight < old.totalHeight
        let closing = collapses ? slot : nil, opening = collapses ? nil : slot
        // The realized rows: kept ones move, ones the fold hid leave (first, so a new row can take a parked view).
        for (key, view) in Array(rowViews) {
            if let row = layout.row(for: key) {
                let target = drawnFrame(for: row)
                view.targetSize = target.size
                if key == .group(id) { configure(view, row: row, animated: animate) } // the chevron, count and activity
                view.isSelected = selectedRowKey == key // a row the fold keeps shows the selection as it is now
                targets.append((view, target))
                continue
            }
            rowViews[key] = nil
            if key == hoveredKey {
                hoveredKey = nil
                view.clearHoverImmediately()
            }
            guard animate, let was = old.row(for: key) else {
                recycle(view)
                continue
            }
            view.isSelected = false
            view.clipsToBounds = true
            // A folded member stays where it is and fades as the group's slot closes over it (`clipFold`); a row
            // outside the group's block slides up under its header as before.
            let folds = closing?.contains(view.frame.origin) == true
            // An open still running on this row ends without unclipping it: the close owns the row now.
            if folds { view.opens += 1 }
            leavingRows.append((view, folds ? view.frame : SidebarRowTransition.removeFrame(was, current: view.frame, runTop: nil, from: old, to: layout)))
        }
        // The rows in view without a view: an opened member comes out from under its header, a row the move
        // brought into view starts where it was.
        let now = CACurrentMediaTime()
        for index in range {
            let row = layout.rows[index]
            guard rowViews[row.key] == nil else { continue }
            let target = frame(for: row)
            guard target.intersects(realize) else { continue }
            let was = old.row(for: row.key)
            let view = dequeue(row.key, rebinding: !animate)
            view.targetSize = target.size
            configure(view, row: row, animated: false)
            view.layer?.removeAllAnimations()
            let opens = animate && was == nil
            Motion.withoutAnimation {
                if opens {
                    // An opened member shows at its own place as the group's slot opens down over it (`clipFold`).
                    let member = opening?.contains(target.origin) == true
                    view.frame = member ? target : SidebarRowTransition.insertFrame(row, target: target, runTop: nil, from: old, to: layout)
                    view.alphaValue = 0
                    view.clipsToBounds = true
                    view.opens += 1
                } else {
                    view.frame = animate ? was.map { frame(for: $0) } ?? target : target
                    view.alphaValue = 1
                }
            }
            if opens { openingRows[row.key] = SidebarRowOpening(until: now + Motion.sidebar.spring(.move).settlingTime()) }
            addSubview(view, positioned: .above, relativeTo: decorations)
            rowViews[row.key] = view
            if opens { appearing.append((view, target)) } else { targets.append((view, target)) }
        }
        let (lines, start) = foldLines(old: old, new: layout, group: id)
        let lineMotion = groupLineViews.update(lines, from: animate ? start : [], in: self, above: decorations, animated: animate)
        // A collapse's rows fade out on the short fade, ahead of the slot closing over them (`RowMotion.folding`).
        RowMotion(targets: targets, appearing: appearing, leaving: leavingRows, lines: lineMotion, folding: collapses ? leavingRows.map(\.0) : [])
            .run(in: self, from: old, to: layout, animated: animate)
        if animate, let slot {
            // The members' slot closes (or opens) on the rows' spring, its bottom edge with the rows below it.
            let members = (collapses ? leavingRows : appearing).map(\.0).filter { slot.contains($0.frame.origin) }
            clipFold(members, under: slot.minY, from: collapses ? slot.height : 0, to: collapses ? 0 : slot.height)
            // Opening, the group's line starts whole at its end (its new members' frames): the same clip uncovers it with
            // them, so no rail shows below a row not yet uncovered. Its top (a block's header) stays uncovered.
            if !collapses {
                for line in groupLineViews.views(for: id) {
                    let top = min(line.frame.minY, slot.minY), above = slot.minY - top
                    clipFold([line], under: top, from: above, to: above + slot.height)
                }
            }
        }
        inlineRename.follow()
        groupEditor.follow(groups)
        if let shown = groupEditor.shownGroup { (rowViews[.group(shown)] as? GroupHeaderRowView)?.isEditing = true }
    }

    /// The rect under group `id`'s header (list coordinates) its fold takes out or puts in: from the header's bottom edge,
    /// the height the layout lost or gained. Nil when the header is not listed or nothing changed height.
    private func foldSlot(old: SidebarLayout, new: SidebarLayout, group id: GroupID) -> NSRect? {
        guard let header = new.row(for: .group(id)) else { return nil }
        let height = abs(new.totalHeight - old.totalHeight)
        guard height > 0 else { return nil }
        return NSRect(x: bounds.minX, y: frame(for: header).maxY, width: bounds.width, height: height)
    }

    /// The group lines after group `id`'s fold: its own line from its rows (and where its rows are now, the
    /// animation's start), every line below it moved by the height change, the lines above it as they are.
    private func foldLines(old: SidebarLayout, new: SidebarLayout, group id: GroupID) -> (lines: [SidebarGroupLine], start: [SidebarGroupLine]) {
        guard let headerIndex = new.position(of: .group(id)) else { return (groupLines(new), groupLines(new, current: true)) }
        let header = new.rows[headerIndex]
        var end = headerIndex + 1
        while end < new.rows.count, new.rows[end].group == id, !new.rows[end].key.isGroupHeader { end += 1 }
        let block = Array(new.rows[headerIndex..<end])
        let own = styled(SidebarGroupLine.lines(block, colors: lineColors, style: model.groupHeaderDetails.background) { frame(for: $0) })
        let start = styled(SidebarGroupLine.lines(block, colors: lineColors, style: model.groupHeaderDetails.background) { self.rowViews[$0.key]?.drawnFrame ?? self.frame(for: $0) })
        let dy = new.totalHeight - old.totalHeight
        var lines = groupLineViews.lines.filter { $0.group != id }
        if dy != 0 {
            for index in lines.indices where lines[index].frame.minY > header.y {
                lines[index].frame.origin.y += dy
                lines[index].rail?.origin.y += dy
            }
            // An uncolored parent's block holds the folded group: its bottom, and its rail's, moves with the fold.
            for index in lines.indices where lines[index].isBlock && lines[index].frame.minY <= header.y
                && lines[index].frame.maxY > header.y {
                lines[index].frame.size.height += dy
                lines[index].rail?.size.height += dy
            }
        }
        // In list order, top to bottom, as a full rebuild lists them.
        lines.insert(contentsOf: own, at: lines.firstIndex { $0.frame.minY > header.y } ?? lines.count)
        // A group the fold brings near the visible rows had no line yet (the lines are made near them, `groupLines`).
        let listed = Set(lines.map(\.group))
        let near = groupLines(new).filter { !listed.contains($0.group) }
        guard !near.isEmpty else { return (lines, start) }
        let groups = Set(near.map(\.group))
        for line in near { lines.insert(line, at: lines.firstIndex { $0.frame.minY > line.frame.minY } ?? lines.count) }
        return (lines, start + groupLines(new, current: true).filter { groups.contains($0.group) })
    }
}
