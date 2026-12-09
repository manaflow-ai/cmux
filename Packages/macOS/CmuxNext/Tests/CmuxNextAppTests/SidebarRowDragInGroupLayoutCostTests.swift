import AppKit
@testable import CmuxNextSidebar
import CmuxNextTestSupport
import Testing

/// What a workspace row dragged among the members of a large open group lays out at each new slot.
/// User, 2026-12-07: "workspace dragging while scrolling fast is alright but there are still some lost frames ...
/// we need to make it perfectly smooth." A slot inside a group laid the whole group out again
/// (`SidebarDragLook.intoGroup`: every member's content made, the fold rule asked with every member), so a row dragged
/// inside a group of 1,000 stood still at each slot it took. The dragged rows now go in among the group's member rows
/// (`amongMembers`), whatever the group holds.
/// Counts of rows laid out (`layout_rows`), not times. Prints `ROW-IN-GROUP-LAYOUT` lines.
@MainActor @Suite(.serialized, .closesItsWindows, .timeLimit(.minutes(5))) struct SidebarRowDragInGroupLayoutCostTests {
    /// The third member of an open group of `members` dragged 450 pt down inside it: how many new targets the sweep
    /// reached after its first, and the most rows one of them laid out.
    static func sweep(members: Int) throws -> (targets: Int, perTarget: Int) {
        let (list, window) = SidebarGroupDragLiftCostTests.list(big: members)
        defer { window.close() }
        let row = try #require(list.displayed.row(for: .workspace(WorkspaceID("lc-big-2"))))
        let start = NSPoint(x: 80, y: row.y + row.height / 2)
        list.press = SidebarPress(key: row.key, point: start)
        list.beginDrag(try #require(list.press))
        let drag = try #require(list.drag)
        var changes = 0, most = 0
        for step in 1...150 {
            let shown = drag.target
            let laid = SidebarPerfCounters.count(.layoutRows)
            list.updateDrag(windowPoint: list.convert(NSPoint(x: start.x, y: start.y + 3 * CGFloat(step)), to: nil))
            guard drag.target != shown else { continue }
            changes += 1
            // The first move also makes the document's geometry (`SidebarRowDragLayoutCostTests` holds that one).
            if changes > 1 { most = max(most, SidebarPerfCounters.count(.layoutRows) - laid) }
        }
        list.cancelDrag()
        if let landing = list.landing { list.finishLand(landing, then: nil) }
        print("ROW-IN-GROUP-LAYOUT members=\(members) targets=\(changes - 1) per-target max=\(most)")
        return (changes - 1, most)
    }

    @Test func aRowDraggedInsideAGroupOfAThousandLaysOutNoMoreThanInOneOfAHundred() throws {
        let small = try Self.sweep(members: 100), large = try Self.sweep(members: 1000)
        #expect(small.targets >= 5 && large.targets >= 5, "the sweeps reach new targets: \(small.targets) and \(large.targets)")
        #expect(large.perTarget <= small.perTarget + 2,
                "a new slot laid out \(large.perTarget) rows inside a group of 1,000 and \(small.perTarget) inside one of 100")
        #expect(large.perTarget <= 40, "a new slot inside a group of 1,000 laid out \(large.perTarget) rows")
    }
}
