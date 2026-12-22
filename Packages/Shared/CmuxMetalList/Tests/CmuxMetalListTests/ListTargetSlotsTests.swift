@testable import CmuxMetalListCore
import CoreGraphics
import Foundation
import Testing

/// `targetSlots` is the target layout a bench compares with a UICollectionView's `visibleCells`: mid-animation the
/// slots already sit where the rows are going, edge to edge, while the drawn rows are still on their way.
@Suite struct ListTargetSlotsTests {
    @MainActor @Test func midCollapseTheSlotsAreTheSettledLayout() {
        let fixture = ListFixture.make(count: 50)
        let engine = makeEngine(fixture, motion: .default, height: 2_000)
        let group = fixture.groups.first { !$0.collapsed }!
        _ = engine.frame(at: 1)
        var collapsed = Set(fixture.groups.filter(\.collapsed).map(\.id))
        collapsed.insert(group.id)
        engine.apply(fixture.snapshot(collapsed: collapsed), animated: true)
        _ = engine.frame(at: 1.05)
        #expect(engine.hasMotion)
        let mid = engine.targetSlots()
        #expect(!mid.isEmpty)
        // Edge to edge: no run between slots, whatever the drawn rows are doing.
        for (above, below) in zip(mid, mid.dropFirst()) { #expect(abs(below.minY - above.maxY) < 0.01) }
        var time = 1.05
        while engine.hasMotion, time < 4 { time += 1.0 / 120; _ = engine.frame(at: time) }
        let settled = engine.lastFrame.rows.filter { $0.index != nil }.map(\.frame).sorted { $0.minY < $1.minY }
        let slots = engine.targetSlots()
        #expect(slots.count == mid.count)
        for (slot, row) in zip(slots, settled) { #expect(abs(slot.minY - row.minY) < 0.01) }
        for (slot, early) in zip(slots, mid) { #expect(abs(slot.minY - early.minY) < 0.01) }
    }
}
