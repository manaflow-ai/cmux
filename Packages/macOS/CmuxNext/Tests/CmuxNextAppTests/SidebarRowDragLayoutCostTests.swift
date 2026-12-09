import AppKit
@testable import CmuxNextSidebar
import CmuxNextTestSupport
import Testing

/// What a workspace row's drag lays out on the document, the path every drag in the app's own sidebar takes.
/// Aziz 2026-12-07: "workspace dragging while scrolling fast is alright but there are still some lost frames ...
/// we need to make it perfectly smooth." The drag had no base (`SidebarListView.dragBase` was made only for the older
/// resolver), so its lift laid the whole list out three times and every new target once more. With the base, the
/// lift lays it out once and a new target splices the rows around the slot (`SidebarDragLook`).
/// Counts of rows laid out (`layout_rows`), not times. Prints `ROW-DRAG-LAYOUT` lines.
@MainActor @Suite(.serialized, .closesItsWindows) struct SidebarRowDragLayoutCostTests {
    @Test func aRowDragOnTheDocumentLaysTheListOutOnce() throws {
        let (list, window) = SidebarGroupDragLiftCostTests.list(big: 12)
        defer { window.close() }
        let rows = list.displayed.rows.count
        let row = try #require(list.displayed.row(for: .workspace(WorkspaceID("lc-big-2"))))
        let start = NSPoint(x: 80, y: row.y + row.height / 2)
        list.press = SidebarPress(key: row.key, point: start)
        let before = SidebarPerfCounters.count(.layoutRows)
        list.beginDrag(try #require(list.press))
        let drag = try #require(list.drag)
        #expect(drag.docItems != nil, "the drag runs on the document")
        let lift = SidebarPerfCounters.count(.layoutRows) - before
        var targets = 0
        var perTarget: [Int] = []
        for step in 1...150 {
            let shown = drag.target
            let laid = SidebarPerfCounters.count(.layoutRows)
            list.updateDrag(windowPoint: list.convert(NSPoint(x: start.x, y: start.y + 3 * CGFloat(step)), to: nil))
            guard drag.target != shown else { continue }
            targets += 1
            // The first move also makes the document's geometry: it reads the base the lift made.
            perTarget.append(SidebarPerfCounters.count(.layoutRows) - laid)
        }
        print("ROW-DRAG-LAYOUT rows=\(rows) lift=\(lift) targets=\(targets) per-target max=\(perTarget.max() ?? 0)")
        list.cancelDrag()
        if let landing = list.landing { list.finishLand(landing, then: nil) }
        #expect(targets >= 5, "the sweep reaches new targets: \(targets)")
        #expect(lift <= rows + rows / 4, "the lift laid out \(lift) rows of a list of \(rows)")
        #expect((perTarget.max() ?? 0) <= rows / 4, "a new target laid out \(perTarget.max() ?? 0) rows of a list of \(rows)")
    }
}
