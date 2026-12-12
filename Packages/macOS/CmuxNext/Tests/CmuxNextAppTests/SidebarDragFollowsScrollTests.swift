import AppKit
@testable import CmuxNextSidebar
import CmuxNextTestSupport
import Testing

/// The list scrolls under a held drag with no move of the pointer (a wheel, a trackpad, a key). The card is a view
/// of the scrolled list and the gap is among its rows, so both went with the content, away from the pointer, until
/// the pointer's next move: the card trailed the hand and the gap stood rows away from it. The drag is read again
/// at each move of the clip now (`SidebarListView.dragFollowsScroll`), as the edge autoscroll's own tick reads it.
///
/// The list is `SidebarGroupDragLiftCostTests`' (300 workspaces in groups, the document of a scroll view 600 pt
/// tall, on the document's drag). The count: how far the card's top is from the pointer's place in it after the
/// clip moved with no pointer event; no times.
@MainActor @Suite(.serialized, .closesItsWindows) struct SidebarDragFollowsScrollTests {
    typealias Lists = SidebarGroupDragLiftCostTests

    /// A workspace row is lifted and carried 12 pt, then the list scrolls 120 pt under the still pointer. The card's
    /// place equals the pointer's after the clip's move: the pointer is as far under the card's top as it was.
    @Test func theCardStaysUnderThePointerWhenTheListScrollsUnderAHeldDrag() throws {
        let (list, window) = Lists.list(300, big: 10)
        defer { window.close() }
        list.pointerIsOverList = { _ in false }
        let scroll = try #require(list.enclosingScrollView, "fixture: the list is in no scroll view")
        let row = try #require(list.displayed.rows.first { row in
            if case .workspace = row.key { return row.y > 150 }
            return false
        }, "fixture: no workspace row 150 pt down the list")
        let press = SidebarPress(key: row.key, point: NSPoint(x: 80, y: row.y + row.height / 2))
        list.press = press
        list.beginDrag(press)
        let drag = try #require(list.drag, "the row did not lift")
        let pointer = list.convert(NSPoint(x: press.point.x, y: press.point.y + 12), to: nil)
        list.updateDrag(windowPoint: pointer)
        let under = list.convert(pointer, from: nil).y - drag.lift.frame.minY

        // The list scrolls under the still pointer, as a wheel scrolls it: no pointer event.
        let clip = scroll.contentView
        let top = clip.bounds.minY
        clip.scroll(to: NSPoint(x: clip.bounds.minX, y: top + 120))
        scroll.reflectScrolledClipView(clip)
        try #require(clip.bounds.minY == top + 120, "fixture: the list did not scroll: \(clip.bounds.minY - top) pt")
        list.clipMoved() // as the sidebar hears the clip's bounds change (`SidebarView`)

        let off = drag.lift.frame.minY - (list.convert(pointer, from: nil).y - under)
        print("DRAG-FOLLOWS-SCROLL the card's top off the pointer's place after a 120 pt scroll with no pointer event: \(off) pt")
        #expect(abs(off) < 0.5, "the card is \(off) pt from the pointer after the list scrolled under the held drag")
        #expect(list.drag === drag, "the scroll ended the drag")
    }
}
