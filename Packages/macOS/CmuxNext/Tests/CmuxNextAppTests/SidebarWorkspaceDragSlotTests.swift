import AppKit
@testable import CmuxNextSidebar
import CmuxNextTestSupport
import Testing

/// A workspace row carried over a sidebar by the window drag (after it left its sidebar sideways) is drawn by the
/// list's external drag, the same path a tab dragged in from a pane takes. Two marks were a tab's only:
/// - over the middle of a row the list outlined that row, as for a tab that goes into the workspace. A workspace cannot
///   go into a workspace: the drop there appended it to the window's end, or did nothing in the drag's own window. Its
///   place is a slot between rows, as the list's own drag opens.
/// - a row that came under the pointer while the list moved (its gap opening, a scroll) took the hover ground and the
///   hover buttons, and kept them while the pointer went on.
/// The list (`SidebarPointerGestureTests.list`): loose `x`, `y`; group `g1` (`a`, `b`); collapsed group `g2` (`c`, `d`).
@MainActor @Suite(.serialized, .closesItsWindows) struct SidebarWorkspaceDragSlotTests {
    @Test func aWorkspaceOverTheMiddleOfARowOpensASlotBetweenRowsAndOutlinesNoRow() throws {
        let (list, window) = SidebarPointerGestureTests.list()
        defer { window.close() }
        for (key, dy) in [("y", -2.0), ("y", 2.0), ("a", -2.0), ("a", 2.0)] {
            let middle = try SidebarPointerGestureTests.point(list, .workspace(WorkspaceID(key)), dy: dy)
            let hit = list.externalDragMoved(windowPoint: list.convert(middle, to: nil), sourceMachine: nil, betweenRows: true)
            let (drop, rect) = try #require(hit, "no drop over the middle of \(key)")
            guard case .newWorkspace = drop else {
                Issue.record("a workspace over the middle of \(key) proposed \(drop), not a slot between rows")
                continue
            }
            let row = try #require(list.displayed.row(for: .workspace(WorkspaceID(key))))
            #expect(rect.height == list.displayed.gapHeight && rect != list.drawnFrame(for: row),
                    "the mark over \(key) is not the gap: \(rect)")
            list.externalDragExited()
        }
    }

    @Test func aTabOverTheMiddleOfARowStillGoesIntoThatWorkspace() throws {
        let (list, window) = SidebarPointerGestureTests.list()
        defer { window.close() }
        let middle = try SidebarPointerGestureTests.point(list, .workspace(WorkspaceID("y")))
        let hit = list.externalDragMoved(windowPoint: list.convert(middle, to: nil), sourceMachine: nil)
        #expect(hit?.0 == .intoWorkspace(WorkspaceID("y")), "a tab over y's middle proposed \(String(describing: hit?.0))")
        list.externalDragExited()
    }

    @Test func aRowThatComesUnderThePointerDuringACarriedDragTakesNoHover() throws {
        let (list, window) = SidebarPointerGestureTests.list()
        defer { window.close() }
        let over = try SidebarPointerGestureTests.point(list, .workspace(WorkspaceID("x")), dy: -10)
        _ = list.externalDragMoved(windowPoint: list.convert(over, to: nil), sourceMachine: nil, betweenRows: true)
        try #require(list.external != nil, "no carried drag over the list")
        // The rows moved under the still pointer (the gap opened, the list scrolled): the hover is read again.
        for key in ["x", "y", "a"] {
            let point = try SidebarPointerGestureTests.point(list, .workspace(WorkspaceID(key)))
            list.updateHover(list.convert(point, to: nil))
            #expect(list.hoveredKey == nil, "\(key) took the hover during the drag")
            let lit = list.rowViews.compactMap { key, view in view.isHovered ? key : nil }
            #expect(lit.isEmpty, "rows drawn hovered during the drag: \(lit)")
        }
        list.externalDragExited()
    }
}
