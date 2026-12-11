import AppKit
import CmuxNextCompat
@testable import CmuxNextSidebar
import CmuxNextTestSupport
import Testing

/// What a held workspace row's drag asks of the reducer on the document, the path every row drag in the app's own
/// sidebar takes. Each pointer move asked the drag's geometry three or four questions (`edgeY`, `hit`), and each
/// question carried a slot for every row of the list and the whole acceptance table as JSON, so a move's cost grew
/// with the list (Aziz 2026-12-07, about 1,400 workspaces: "workspace dragging while scrolling fast is alright but
/// there are still some lost frames"). The geometry now sends the rows near the card (`SidebarDocDragGeometry`).
/// Counts of calls and bytes, not times. Prints `ROW-DRAG-REDUCER` lines, one per op.
@MainActor @Suite(.serialized, .closesItsWindows, .timeLimit(.minutes(5))) struct SidebarRowDragReducerCostTests {
    /// The drag geometry's op as the byte meter names it (`RustSidebarClient.call`).
    static let geometryOp = "sidebar.sidebar_drag_geometry"

    /// What 60 pointer moves of a held row drag send the reducer in a list of `count` workspaces.
    static func moves(_ count: Int) throws -> BridgeByteMeter.Reading {
        let (list, window) = SidebarGroupDragLiftCostTests.list(count, big: 12)
        defer { window.close() }
        let row = try #require(list.displayed.row(for: .workspace(WorkspaceID("lc-big-2"))))
        let start = NSPoint(x: 80, y: row.y + row.height / 2)
        let press = SidebarPress(key: row.key, point: start)
        list.press = press
        list.beginDrag(press)
        #expect(list.drag?.docItems != nil, "the drag runs on the document")
        let reading = SidebarGroupDragLiftCostTests.measure {
            for step in 1...60 { list.updateDrag(windowPoint: list.convert(NSPoint(x: start.x, y: start.y + 3 * CGFloat(step)), to: nil)) }
        }
        list.cancelDrag()
        if let landing = list.landing { list.finishLand(landing, then: nil) }
        return reading
    }

    @Test func aRowDragsMovesAskTheGeometryNoMoreInALongerList() throws {
        _ = try Self.moves(100) // the reducer's first call
        let small = try Self.moves(200), large = try Self.moves(1000)
        for (rows, reading) in [(200, small), (1000, large)] {
            for (op, cost) in reading.ops.sorted(by: { $0.value.sent > $1.value.sent }) {
                print("ROW-DRAG-REDUCER rows=\(rows) moves=60 \(op) calls=\(cost.calls) sent=\(cost.sent) received=\(cost.received)")
            }
        }
        let few = small.ops[Self.geometryOp] ?? .init(), many = large.ops[Self.geometryOp] ?? .init()
        #expect(few.calls > 0, "the drag asks its geometry")
        #expect(many.calls <= few.calls + 8, "questions: \(many.calls) at 1,000 rows, \(few.calls) at 200")
        // The same rows near the card at both sizes; a longer list's numbers have more digits.
        #expect(many.sent <= few.sent * 3 / 2 + 8192, "bytes sent: \(many.sent) at 1,000 rows, \(few.sent) at 200")
    }
}
