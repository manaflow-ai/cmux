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

    /// A row just inserted has no layout until a frame lays it out, but its slot is there: the slots stay edge to edge
    /// right after the apply. They took the height from the layout cache, so the new row read 0 pt and the iPhone
    /// bench counted a blank run on every insert (n50 insert-remove: 20 frames, none drawn with a gap, 2026-12-22).
    @MainActor @Test func aRowNotLaidOutYetStillHasItsSlot() {
        let fixture = ListFixture.make(count: 50)
        let engine = makeEngine(fixture, height: 2_000)
        _ = engine.frame(at: 1)
        var snapshot = fixture.snapshot()
        let section = snapshot.sections.firstIndex { $0.rows.count > 3 }!
        var fresh = snapshot.sections[section].rows[1]
        fresh.id = "fresh.row"
        snapshot.sections[section].rows.insert(fresh, at: 1)
        engine.apply(snapshot, animated: true)
        let slots = engine.targetSlots()
        #expect(slots.count > 3)
        for slot in slots { #expect(slot.height > 0, "a slot at \(slot.minY) has no height") }
        for (above, below) in zip(slots, slots.dropFirst()) { #expect(abs(below.minY - above.maxY) < 0.01) }
    }

    /// A view applies its first rows before it has a width, then gets its window's scale and appearance, then its
    /// width: every row is estimated once, at that width, not once at each step (the iPhone list's open at 5000 rows
    /// estimated 9054 heights, 2026-12-22).
    @MainActor @Test func rowsBeforeTheFirstWidthAreEstimatedOnceItComes() {
        let fixture = ListFixture.make(count: 500)
        let engine = ListLayoutEngine(presenter: ListFixturePresenter(), motion: .none)
        engine.backgroundLayout = false
        engine.apply(fixture.snapshot(), animated: false)
        engine.setAppearance(ListAppearance(isDark: true))
        engine.setViewport(width: 0, height: 0, scale: 3)
        #expect(engine.counters.heightsEstimated == 0)
        engine.setViewport(width: 260, height: 600, scale: 3)
        let rows = engine.snapshot.flattened().count
        #expect(engine.counters.heightsEstimated == rows)
        #expect(engine.counters.relayoutsAfterFirstFrame == 0)
        _ = engine.frame(at: 1)
        let slots = engine.targetSlots()
        #expect(!slots.isEmpty)
        for slot in slots { #expect(slot.height > 0) }
    }

    /// An apply finds rows where they were (a row went, one moved far) and keeps their heights without looking them
    /// up: the list's heights are still the rows' laid-out heights, and no row is estimated again.
    @MainActor @Test func rowsWhereTheyWereKeepTheirLaidOutHeights() {
        let fixture = ListFixture.make(count: 2_000)
        let engine = makeEngine(fixture, height: 2_000)
        _ = engine.frame(at: 1)
        var snapshot = fixture.snapshot()
        let section = snapshot.sections.firstIndex { $0.rows.count > 10 }!
        let moved = snapshot.sections[section].rows.remove(at: 3)
        snapshot.sections[section].rows.remove(at: 0)
        snapshot.sections[snapshot.sections.count - 1].rows.append(moved)
        let estimated = engine.counters.heightsEstimated
        engine.apply(snapshot, animated: false)
        #expect(engine.counters.heightsEstimated == estimated, "rows estimated again")
        _ = engine.frame(at: 2)
        // A slot's height is its row's laid-out height; the next slot starts where the list's heights put it.
        let slots = engine.targetSlots()
        #expect(slots.count > 10)
        for (slot, next) in zip(slots, slots.dropFirst()) where slot.height > 0 {
            #expect(abs(next.minY - slot.minY - slot.height) < 0.01, "row at \(slot.minY): \(next.minY - slot.minY) vs \(slot.height)")
        }
    }
}
