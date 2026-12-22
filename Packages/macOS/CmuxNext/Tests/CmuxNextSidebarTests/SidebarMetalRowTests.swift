import CoreGraphics
@testable import CmuxNextSidebar
import Testing

/// A Metal row is what a row draws in its slot: a row moved by an insert, a removal or a pin above it compares equal,
/// so it keeps its cached drawing; a change to what it draws does not.
///
/// Regression: the sibling indices were in the hash, so a pin laid out every row on screen again (list bench, n5000
/// pin: main thread 60 ms per frame at p95 against 24 ms for today's views, cmux23).
@MainActor
struct SidebarMetalRowTests {
    static func row(y: CGFloat, sibling: Int, parent: Int?, collapsed: Bool = false) -> SidebarRow {
        SidebarRow(key: .group(GroupID("g")), y: y, height: 28, section: .pinned, group: GroupID("g"), siblingIndex: sibling,
                   parentIndex: parent, isLastInGroup: false, isCollapsed: collapsed, childCount: 2, groupColor: nil)
    }

    @Test func aRowThatOnlyMovedKeepsItsDrawing() {
        let frame = CGRect(x: 8, y: 100, width: 200, height: 28)
        let before = SidebarMetalRow(layoutRow: Self.row(y: 100, sibling: 3, parent: 1), frame: frame, slot: 32)
        let moved = SidebarMetalRow(layoutRow: Self.row(y: 132, sibling: 4, parent: 2), frame: frame.offsetBy(dx: 0, dy: 32), slot: 32)
        #expect(before == moved)
        #expect(before.hashValue == moved.hashValue)
    }

    @Test func aRowWhoseDrawingChangedDoesNot() {
        let frame = CGRect(x: 8, y: 100, width: 200, height: 28)
        let before = SidebarMetalRow(layoutRow: Self.row(y: 100, sibling: 3, parent: 1), frame: frame, slot: 32)
        let folded = SidebarMetalRow(layoutRow: Self.row(y: 100, sibling: 3, parent: 1, collapsed: true), frame: frame, slot: 32)
        let taller = SidebarMetalRow(layoutRow: Self.row(y: 100, sibling: 3, parent: 1), frame: frame, slot: 40)
        #expect(before != folded)
        #expect(before != taller)
    }
}
