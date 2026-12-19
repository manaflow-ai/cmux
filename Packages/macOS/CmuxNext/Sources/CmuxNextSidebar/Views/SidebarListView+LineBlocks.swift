import AppKit
import CmuxNextDesign

// A GROUP'S PLACES AMONG A RUN'S ROWS (2026-12-07: "amongst pinned workspaces and workspace groups at the top i
// should be able to reorder the pinned rows amongst each other in any way i want"). A dragged group stands between
// the list's top-level blocks (`SidebarGroupDragSlots`), and a run of pinned workspaces is one block row, so a pinned
// group had two places around three pinned workspaces: above them all, or under them all. From a group's lift until
// its card has landed the list draws each run of item rows in lines (`SidebarListBlocks.lined`): the run's first item
// in the run's own block, each later one in a block row of its own under it. The group's slots, its drops and the
// rows' step out of the card's way are then the ones a group drag has between any two blocks; the document already
// keeps a band's items and groups in one order (`SidebarBandRuns`), so the drop needs no new rule.
//
// The lines take the run's place at the lift and give it back at the landing with no layout of the list: the run's
// block row is replaced by its lines at the same frames (and back), so no other row is read or moved, and a row
// that is on its way somewhere keeps going. The swap is made only when the lines add up to the run's block (a
// region's row gap is the list's row spacing); when they do not, nothing changes and the group has the places it
// had before.
extension SidebarListViewComponents {
    /// The sections the list draws in their own arrangement, as the list draws them now: the sidebar's own
    /// (`givenBlocks`), or those with their runs of item rows cut into lines while a group is dragged (`lineBlocks`).
    /// Set: the sidebar's own.
    var blocks: SidebarListBlocks? {
        get { lineBlocks ?? givenBlocks }
        set { givenBlocks = newValue }
    }

    /// The sidebar gave other blocks (`givenBlocks` was set to blocks that differ).
    func givenBlocksChanged() {
        // Lines are cut from the blocks they came with: new blocks are cut again while the group's drag lasts.
        if lineBlocks != nil { lineBlocks = holdsGroupLines ? givenBlocks?.lined(skipping: lineSkips) : nil }
        // A held drag hit-tests a geometry built at its begin: new blocks rebuild it at the next move, on a base laid
        // out with them (the drag's kept base holds the old blocks' heights, and no reload has to follow new blocks).
        drag?.docGeometry = nil
        drag?.base = nil
    }

    /// Whether a group's drag is on screen: held, its drop settling, or its card on the way to its slot.
    var holdsGroupLines: Bool {
        if case .group? = shownDrag?.payload { return true }
        if case .group? = landing?.payload { return true }
        return false
    }

    /// A group lifts (`beginDrag`, before the drag is set): each run of item rows draws in lines from here.
    func holdLines() {
        guard lineBlocks == nil, let given = givenBlocks else { return }
        lineSkips = []
        // A section whose rows do not add up to its block stays one block; the others still go into lines. A turn
        // that goes on has skipped one more section, so the sections bound the turns.
        for _ in 0...given.sectionIDs.count {
            let lines = given.lined(skipping: lineSkips)
            guard lines != given, let failed = drawBlocks(lined: lines), lineSkips.insert(failed).inserted else { return }
        }
    }

    /// No group's drag is on screen any more (`finishLand`; a new drag's begin): the runs draw in their own blocks.
    /// Lines that cannot give their place back in place stay until the sidebar's next blocks, which are laid out anew.
    func releaseLines() {
        guard lineBlocks != nil, !holdsGroupLines, drag == nil, external == nil else { return }
        drawBlocks(lined: nil)
    }

    /// Draws the blocks as `new` (the sidebar's blocks in lines; nil: as it gave them) in place of the ones drawn
    /// now. Returns nil when it did; else, changing nothing, the section whose rows do not add up to the same place
    /// either way.
    @discardableResult
    private func drawBlocks(lined new: SidebarListBlocks?) -> String? {
        let old = lineBlocks
        // The runs that are cut, whichever way the swap goes.
        guard let cut = new ?? old else { return nil }
        lineBlocks = new
        let swap: (layout: SidebarLayout, redrawn: [SidebarRowKey], gone: [SidebarRowKey])
        switch withRowGeometry({ lineSwap(of: cut, lined: new != nil) }) {
        case let .made(layout, redrawn, gone): swap = (layout, redrawn, gone)
        case let .odd(section):
            lineBlocks = old
            return section
        }
        if !swap.redrawn.isEmpty || !swap.gone.isEmpty {
            displayed = swap.layout
            withRowGeometry {
                Motion.withoutAnimation { showLineSwap(redrawn: swap.redrawn, gone: swap.gone) }
            }
        }
        // What the next in-place change starts from is the layout shown now (`patchBlocks`, the splices' base).
        if drawnBlockHeights != nil || spliceBase != nil {
            let heights = blockHeights(includeGap: true)
            if drawnBlockHeights != nil { drawnBlockHeights = heights }
            if var base = spliceBase {
                base.options.blockHeights = heights
                base.options.blockRuns = blocks.flatMap { $0.bands.isEmpty ? nil : $0.blockRuns } ?? [:]
                spliceBase = base
            }
        }
        return nil
    }

    /// A swap's rows (`lineSwap`), or the section whose rows and block do not stand in the same place.
    private enum LineSwap {
        case made(layout: SidebarLayout, redrawn: [SidebarRowKey], gone: [SidebarRowKey])
        case odd(section: String)
    }

    /// The layout shown with each of `cut`'s runs as the blocks drawn now have it (`lined`: its block row and its
    /// lines; else its block row alone), the rows to draw again and the rows that left. Every run keeps its bottom
    /// edge, so the rows under it stay; its top edge stays too, or steps by the list's row spacing where the block
    /// over it began or stopped ending in a run (`SidebarListBlocks.content`, `underRun`). The section of a run that
    /// does not is the failure.
    private func lineSwap(of cut: SidebarListBlocks, lined: Bool) -> LineSwap {
        var layout = displayed
        let spacing = layout.rowSpacing, width = bounds.width
        var redrawn: [SidebarRowKey] = [], gone: [SidebarRowKey] = []
        for id in cut.sectionIDs {
            // A later run with no line keeps its height (it has no padding of its own): only a section's leading
            // block and the runs in lines are read.
            for run in cut.lineRuns(of: id) where run.key == id || !run.lines.isEmpty {
                guard let first = layout.position(of: .block(run.key)) else { continue }
                let lines = Set(run.lines.map(SidebarRowKey.block))
                var end = first + 1
                while end < layout.rows.count, lines.contains(layout.rows[end].key) { end += 1 }
                let before = Array(layout.rows[first..<end]), head = before[0]
                var rows: [SidebarRow] = []
                var y = before[before.count - 1].maxY
                for key in (lined ? [run.key] + run.lines : [run.key]).reversed() {
                    guard let content = blockContent(key, includeGap: true) else { return .odd(section: id) }
                    var row = head
                    row.key = .block(key)
                    row.height = SidebarRegionView.layout(of: content, width: width, memo: regionLayouts).height
                    guard row.height > 0 else { return .odd(section: id) }
                    y -= row.height
                    row.y = y
                    rows.insert(row, at: 0)
                    y -= spacing
                }
                let step = abs(rows[0].y - head.y)
                guard step <= 0.5 || abs(step - spacing) <= 0.5 else { return .odd(section: id) }
                let same = rows.count == before.count && zip(rows, before).allSatisfy { new, old in
                    new.key == old.key && abs(new.y - old.y) <= 0.5 && abs(new.height - old.height) <= 0.5
                }
                if same { continue }
                let kept = Set(rows.map(\.key))
                gone += before.map(\.key).filter { !kept.contains($0) }
                redrawn += rows.map(\.key)
                layout.replaceRows(first..<end, with: rows, shiftingFollowingBy: 0)
            }
        }
        return .made(layout: layout, redrawn: redrawn, gone: gone)
    }

    /// The views of a swap, in one transaction with no motion: the rows that left give their views up, each row
    /// drawn again shows its block's content at its frame, and a row with no view yet gets one if it is in view.
    private func showLineSwap(redrawn: [SidebarRowKey], gone: [SidebarRowKey]) {
        for key in gone {
            if let view = rowViews.removeValue(forKey: key) { recycle(view) }
        }
        let realize = realizationRect()
        for key in redrawn {
            guard let row = displayed.row(for: key) else { continue }
            let target = frame(for: row)
            if let view = rowViews[key] {
                view.targetSize = target.size
                configure(view, row: row, animated: false)
                view.frame = target
            } else if target.intersects(realize) {
                let view = dequeue(key, rebinding: true)
                view.targetSize = target.size
                configure(view, row: row, animated: false)
                if view.superview !== self { addSubview(view, positioned: .above, relativeTo: decorations) }
                RowMotion.place(view, at: target, opening: nil, hidden: suppressed.contains(key), in: self)
                rowViews[key] = view
            }
        }
    }
}
