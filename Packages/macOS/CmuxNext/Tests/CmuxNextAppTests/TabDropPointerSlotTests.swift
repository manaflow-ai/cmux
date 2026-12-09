import CoreGraphics
@testable import CmuxNextTabs
import Testing

/// Where a dragged tab's gap opens: at the slot edge nearest the probe, also beside a narrow tab (a one-letter tab
/// used to need the probe past its trailing edge, so 85% of the way along it still landed before it).
///
/// The probe was the pointer for a tab dragged in from another strip: past a tab's midpoint the drop landed after
/// it. That is no longer what the strip asks. A dragged tab's card stands in the row now, as wide as the row's tabs
/// and held somewhere along its width, so the strip passes the card's leading edge (`TabStripView.resolvePhantom`):
/// the gap opens where the card stands and a drop lands where the gap shows, as in the common browsers. With the
/// pointer as the probe the card stood beside its own gap, on the tab that had just made room for it
/// (`TabDragIsATabOfItsStripTests`). The cost: for the same pointer a drop can land one place earlier than before.
///
/// This row is the math alone, which did not change: of the edges, the nearest to the probe wins.
@Suite struct TabDropPointerSlotTests {
    @Test(arguments: [(0.15, 0), (0.85, 1)])
    func theGapOpensAtTheEdgeNearestTheProbe(fraction: Double, expectedIndex: Int) {
        let width: CGFloat = 48
        let entries = [
            TabLayoutSlot(id: TabID("narrow"), x: 0, width: width, isPinned: false),
            TabLayoutSlot(id: TabID("next"), x: width, width: 180, isPinned: false),
        ]
        let resolved = TabGroupDropMath.resolveTab(
            entries: entries,
            start: 0,
            draggedMinX: width * fraction,
            currentGroup: nil,
            hysteresis: 0.3 * 180
        )
        #expect(resolved == TabGroupDropResolution(index: expectedIndex, groupID: nil))
    }
}
