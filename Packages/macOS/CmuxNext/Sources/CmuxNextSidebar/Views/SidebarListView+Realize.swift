import AppKit
import CmuxNextDesign

// Which rows get views and which row a point hits: the rows near the viewport get views (`realizationRect`), or, while
// the Metal list draws the rows (`SidebarMetalList`), only the rows a person touches; a point hits rows by the layout,
// never by a view.
extension SidebarListViewComponents {
    /// Whether `group` sits somewhere under `ancestor`, by the groups' parent links (cycle-safe).
    static func isNested(_ group: SidebarGroup, under ancestor: GroupID, in groups: [GroupID: SidebarGroup]) -> Bool {
        var current = group.parent
        var seen = Set<GroupID>()
        while let id = current, seen.insert(id).inserted {
            if id == ancestor { return true }
            current = groups[id]?.parent
        }
        return false
    }
    func realizationRect() -> NSRect {
        // The Metal list draws every row: views only for the rows a person touches (`SidebarMetalList.realizeKept`).
        if let metal, !metal.realizesRows { return .null }
        // A space page never scrolls: the rows in its frame, no overscan.
        if enclosingScrollView == nil, let pageViewport { return pageViewport }
        // A clip with no height shows nothing yet (a sidebar made before its window's frame): no row is realized until it
        // has one, and the first one goes to the selection (`revealFirstViewport`, REOPEN-F7).
        if let clip = enclosingScrollView?.contentView, clip.bounds.height <= 0 { return .null }
        let visible = enclosingScrollView?.contentView.bounds ?? bounds
        return visible.insetBy(dx: 0, dy: -SidebarStyle.overscan)
    }
    /// Whether realized row `key` is out of `keepRect` and free to give its view up (not stuck, renamed or edited).
    func leaves(_ key: SidebarRowKey, _ keepRect: NSRect) -> Bool {
        guard let row = displayed.row(for: key), !frame(for: row).intersects(keepRect), key != stuckHeader?.key,
              inlineRename.session?.key != key, key != groupEditor.shownGroup.map(SidebarRowKey.group),
              metal?.keeps(key) != true else { return false }
        return true
    }
    /// The row the pointer at `point` hovers (`SidebarLayout.hoverRow`). The
    /// hover pill sits inside the drawn fill: `Metrics.space1` in from its top
    /// and bottom, corners rounded `Metrics.space1` more (Leo 2026-10-19).
    func hoverHit(at point: CGPoint) -> SidebarRow? {
        // The stuck header covers the rows under it (`SidebarListView+StickyHeader`).
        if let stuck = stuckHit(at: point) { return stuck }
        return displayed.hoverRow(at: point, current: hoveredKey, frame: frame(for:),
                           cornerRadius: Metrics.cornerRadius(nestedIn: SidebarStyle.rowCornerRadius, inset: -Metrics.space1),
                           inset: Metrics.space1, horizontalInset: SidebarStyle.horizontalInset)
    }
    func clickHit(at point: CGPoint) -> SidebarRow? {
        hoverHit(at: point) ?? displayed.row(at: point.y)
    }
    /// An accessibility client reading the rows: while the Metal list draws them, the list makes their views from now on
    /// (`SidebarMetalList.accessibilityRead`), so it reads the same elements as without Metal.
    override func accessibilityChildren() -> [Any]? {
        metal?.accessibilityRead()
        return super.accessibilityChildren()
    }
}
