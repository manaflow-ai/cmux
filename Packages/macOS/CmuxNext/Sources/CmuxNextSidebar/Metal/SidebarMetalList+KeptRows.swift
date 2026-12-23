import AppKit

// The row views the list keeps while the Metal list draws (what a person can touch now, and the live rows), and which
// of the two draws each slot: a row view or the Metal list, never both, never neither (`hideRowViews`, `viewOwns`).
extension SidebarMetalList {
    /// The rows that keep a view while the Metal list draws: what a person can touch now.
    func keptKeys(_ list: SidebarListView) -> [SidebarRowKey] {
        [list.hoveredKey, list.selectedRowKey, list.inlineRename.session?.key,
         list.groupEditor.shownGroup.map(SidebarRowKey.group), list.stuckHeader?.key].compactMap { $0 } + blockKeys
            + liveInReach(list)
    }

    func keeps(_ key: SidebarRowKey) -> Bool { list.map { keptKeys($0).contains(key) } ?? false }

    /// Views for the kept rows that have none (`realizeVisibleRows`, whose rect is empty while Metal draws).
    func realizeKept() {
        guard let list else { return }
        for key in keptKeys(list) where !realizesRows && list.rowViews[key] == nil {
            guard let row = list.displayed.row(for: key) else { continue }
            let target = list.frame(for: row)
            let view = list.dequeue(key, rebinding: true)
            view.targetSize = target.size
            // At its size before it is configured: a hover starts the title's marquee in `configure`, and the title
            // measures its clip from the view's width (`MarqueeLabel.startMarquee`). Today's views have their frame
            // when the pointer reaches them; a view made for the hover had none, so a clipped title never scrolled.
            if view.frame.size != target.size { view.frame = target }
            // A hover a scroll moved takes its view as the list's views take it in the scroll's tick: lit at once, no
            // fade and no marquee (`drawRow`). The hovered row's own view draws it (`drawsHoverWithItsView`).
            let followed = list.hoverFollowsScroll
            list.hoverFollowsScroll = followed || (key == list.hoveredKey && list.hoverSetByScroll)
            list.configure(view, row: row, animated: false)
            list.hoverFollowsScroll = followed
            if view.superview !== list { list.addSubview(view, positioned: .above, relativeTo: list.decorations) }
            RowMotion.place(view, at: target, opening: nil, hidden: list.suppressed.contains(key), in: list)
            list.rowViews[key] = view
        }
        hideRowViews(list)
    }

    /// The list's own row and line views draw nothing: the Metal list draws them. A view the drag lifted into its card,
    /// the stuck header (at its stuck place, over the rows) and anything not a row or a line still draw.
    func hideRowViews(_ list: SidebarListView) {
        let stuck = list.stuckHeader?.key
        for sub in list.subviews {
            let hide: Bool
            if let row = sub as? SidebarRowView {
                hide = row.key != stuck && !Self.drawsItself(row.key)
                    && (!liveRows.contains(row.key) || drawnByMetal.contains(row.key))
            } else if sub is GroupLineView {
                hide = true
            } else {
                continue
            }
            if sub.layer?.isHidden != hide { sub.layer?.isHidden = hide }
        }
    }

    /// Whether the Metal list leaves `key`'s whole slot empty: a block, a row the drag carries, the stuck header. A
    /// live row leaves only its row to its view; its group line slices draw (`SidebarMetalList+LiveRows`).
    func leavesSlot(_ key: SidebarRowKey, in list: SidebarListView) -> Bool {
        Self.drawsItself(key) || list.suppressed.contains(key) || list.ridesUnderCard(key) || list.stuckHeader?.key == key
    }

    /// A block (the top band, Pinned) keeps drawing with its own views: its tiles' active, hover and press looks live
    /// in its region, which takes their presses and drags itself.
    static func drawsItself(_ key: SidebarRowKey) -> Bool {
        if case .block = key { return true }
        return false
    }
}
