import AppKit
import CmuxNextDesign
@testable import CmuxNextSidebar
import Testing

/// A steady scroll shows and hides no row view. Each row that scrolled out was parked hidden and each row that
/// scrolled in took a parked view and showed it: two flips of `isHidden` per row crossed, each an AppKit walk of the
/// row's subtree with the row's spinner stopped or restarted and its hover buttons' icon sides read again (98 of 185
/// realize samples while Aziz scrolled 1,450 workspaces, 2026-12-07). The leaving row's view now goes straight to
/// the entering row (`SidebarListView.scrollView(for:leavers:)`).
@MainActor @Suite struct SidebarScrollHandoverTests {
    private typealias Harness = SidebarRowGeometryTests.Harness

    private func move(_ h: Harness, to y: CGFloat) {
        let clip = h.sidebar.scrollView.contentView
        clip.scroll(to: NSPoint(x: 0, y: y))
        h.sidebar.scrollView.reflectScrolledClipView(clip)
    }

    /// The row views in the list that are hidden now.
    private func hidden(_ list: SidebarListView) -> Set<ObjectIdentifier> {
        Set(list.subviews.compactMap { ($0 as? SidebarRowView).flatMap { $0.isHidden ? ObjectIdentifier($0) : nil } })
    }

    /// Every row in the realization rect has one view of its own, at its frame, showing its workspace's title.
    private func check(_ list: SidebarListView, _ when: String) {
        let realize = list.realizationRect()
        var seen = Set<ObjectIdentifier>()
        for row in list.displayed.rows where realize.intersects(list.frame(for: row)) {
            guard let view = list.rowViews[row.key] else {
                Issue.record("\(when): \(row.key) has no view")
                continue
            }
            #expect(seen.insert(ObjectIdentifier(view)).inserted, "\(when): two rows share a view (\(row.key))")
            #expect(view.key == row.key, "\(when): \(row.key)'s view stands for \(view.key)")
            #expect(!view.isHidden && view.superview === list, "\(when): \(row.key)'s view is hidden or out of the list")
            #expect(view.frame == list.drawnFrame(for: row), "\(when): \(row.key) at \(view.frame)")
            if case let .workspace(id) = row.key, let workspace = view as? WorkspaceRowView {
                #expect(workspace.title.stringValue == id.rawValue, "\(when): \(id.rawValue) shows \(workspace.title.stringValue)")
            }
        }
        for (key, view) in list.rowViews { #expect(view.key == key, "\(when): rowViews[\(key)] holds \(view.key)'s view") }
    }

    @Test func aSteadyScrollFlipsNoRowViewsHiddenState() throws {
        let h = SidebarRowGeometryTests.make(400)
        defer { h.window.close() }
        let list = h.list
        // Past the groups at the top and far enough that rows leave as fast as they come: loose rows only.
        var y: CGFloat = 0
        for _ in 0..<60 { y += 40; move(h, to: y) }
        check(list, "after the run-in")
        var flips = 0, before = hidden(list)
        for step in 0..<60 {
            y += 40
            move(h, to: y)
            let now = hidden(list)
            flips += now.symmetricDifference(before).count
            before = now
            if step % 20 == 0 { check(list, "step \(step)") }
        }
        check(list, "after the scroll")
        #expect(flips == 0, "a steady scroll of 2,400 pt changed isHidden on row views \(flips) times")
    }

    /// A scroll that turns back, a jump and a scroll over group headers still show every row in its own view.
    @Test func turnsJumpsAndHeadersKeepEveryRowInItsOwnView() throws {
        let h = SidebarRowGeometryTests.make(400)
        defer { h.window.close() }
        let list = h.list
        var y: CGFloat = 0
        for _ in 0..<50 { y += 37; move(h, to: y) }
        check(list, "down")
        for _ in 0..<50 { y -= 37; move(h, to: y) } // back over the groups at the top
        check(list, "back up")
        move(h, to: 6_000)
        check(list, "after a jump down")
        move(h, to: 0)
        check(list, "after a jump to the top")
        for _ in 0..<30 { y += 300; move(h, to: y) } // faster than the overscan: every row in range is new
        check(list, "after fast steps")
    }

    /// The pool is as it was: a handover parks nothing and evicts nothing, so a long scroll makes no new row view
    /// once the rows on screen and the pool exist.
    @Test func aLongScrollMakesNoNewRowViews() throws {
        let h = SidebarRowGeometryTests.make(400)
        defer { h.window.close() }
        var y: CGFloat = 0
        for _ in 0..<60 { y += 40; move(h, to: y) }
        for _ in 0..<30 { y -= 40; move(h, to: y) }
        let made = SidebarPerfCounters.count(.rowViewsMade)
        for _ in 0..<80 { y += 40; move(h, to: y) }
        for _ in 0..<80 { y -= 40; move(h, to: y) }
        #expect(SidebarPerfCounters.count(.rowViewsMade) == made, "a scroll made \(SidebarPerfCounters.count(.rowViewsMade) - made) new row views")
    }
}
