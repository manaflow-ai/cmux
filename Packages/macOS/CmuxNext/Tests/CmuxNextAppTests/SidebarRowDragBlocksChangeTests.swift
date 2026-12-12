import AppKit
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
import Testing

/// A held row drag hit-tests the list as it is drawn after the pinned blocks change under it. The drag keeps one base
/// layout for its looks and its hit geometry (`SidebarListView.dragBase`), and the base's key does not name the
/// blocks: new blocks reach the list with no reload when the list holds the change back under the pointer, so the
/// geometry made at the next move stood on the old blocks' heights, and a drop under the Pinned block was hit-tested
/// that far off. Before the drag kept its base, every new geometry laid the list out again.
///
/// The real list with Home's block, three pinned rows and three loose rows (`SidebarHomePinnedDragHarness`).
@MainActor @Suite(.serialized, .closesItsWindows)
struct SidebarRowDragBlocksChangeTests {
    typealias Harness = SidebarHomePinnedDragHarness

    init() { Motion.reduceMotionOverride = true }

    @Test func aHeldRowDragsGeometryIsLaidOutWithTheNewBlocks() throws {
        let h = Harness()
        defer { h.close() }
        let list = h.list
        // Pinned with one of its three pins, as the document has it after the other two leave.
        let fewer = SidebarLayoutDocument.pinnedSection(items: [Harness.pins[0]])
        let pinned = fewer.id.rawValue
        let row = try #require(list.displayed.row(for: .workspace(Harness.loose[2])))
        let start = NSPoint(x: 80, y: row.y + row.height / 2)
        list.press = SidebarPress(key: row.key, point: start)
        list.beginDrag(try #require(list.press))
        list.updateDrag(windowPoint: list.convert(NSPoint(x: start.x, y: start.y - 2), to: nil))
        let held = try #require(list.drag)
        #expect(held.docItems != nil, "the drag runs on the document")
        let before = try #require(held.docGeometry?.layout.row(for: .block(pinned)), "the geometry's base draws the Pinned block")

        // Two of the three pins leave Pinned under the held drag; nothing reloads the list.
        var blocks = try #require(list.blocks)
        blocks.sections[pinned] = fewer
        list.blocks = blocks
        list.updateDrag(windowPoint: list.convert(NSPoint(x: start.x, y: start.y - 4), to: nil))

        let geometry = try #require(list.drag?.docGeometry, "the next move makes the geometry again")
        let after = try #require(geometry.layout.row(for: .block(pinned)))
        #expect(after.height < before.height - 1, "the geometry's base holds the new Pinned block (\(before.height) -> \(after.height))")
        // The rows under the block are where a layout of the list as it is now puts them.
        let fresh = SidebarLayout.make(sections: list.listSections, metrics: list.metrics, options: list.options(includeGap: false))
        let loose = SidebarRowKey.workspace(Harness.loose[0])
        #expect(geometry.layout.row(for: loose)?.y == fresh.row(for: loose)?.y, "a row under the block is hit-tested where it is drawn")
        list.cancelDrag()
        h.finishFlights()
    }
}
