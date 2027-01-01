@testable import CmuxNextLayout
import QuartzCore
import Testing

@MainActor
@Suite(.serialized)
struct PaneHoleMaskLayerCacheTests {
    @Test func placeSkipsRedundantWritesAndRecoversFromExternalPartDrift() {
        let mask = PaneHoleMaskLayer()
        let bounds = CGRect(x: 0, y: 0, width: 400, height: 300)
        let hole = CGRect(x: 50, y: 40, width: 200, height: 150)
        let old = CGRect(x: 20, y: 20, width: 180, height: 140)

        mask.place(bounds, hole: hole, from: old)
        #expect(mask.placementApplyCount == 1)
        let expectedParts = PaneHoleMaskLayer.rects(around: hole, in: mask.extent)
        #expect(mask.sublayers?.map(\.frame) == expectedParts)

        // Repeat placement with identical inputs is a cache hit.
        mask.place(bounds, hole: hole, from: old)
        #expect(mask.placementApplyCount == 1)

        // External sublayer frame mutation invalidates the fast path and restores exact frames.
        mask.sublayers?[1].frame = .zero
        mask.place(bounds, hole: hole, from: old)
        #expect(mask.placementApplyCount == 2)
        #expect(mask.sublayers?.map(\.frame) == expectedParts)

        // Moving the hole invalidates the cache and updates parts.
        let nextHole = CGRect(x: 80, y: 60, width: 210, height: 160)
        mask.place(bounds, hole: nextHole, from: hole)
        #expect(mask.placementApplyCount == 3)
        #expect(mask.sublayers?.map(\.frame) == PaneHoleMaskLayer.rects(around: nextHole, in: mask.extent))
    }

    @Test func moveHoleMatchesRectsAroundOldWithoutChangingExtent() {
        let mask = PaneHoleMaskLayer()
        let bounds = CGRect(x: 0, y: 0, width: 400, height: 300)
        let old = CGRect(x: 20, y: 20, width: 120, height: 100)
        let hole = CGRect(x: 100, y: 60, width: 160, height: 120)

        mask.place(bounds, hole: hole, from: old)
        var movedCount = 0
        mask.moveHole(from: old) { _, origin, size in
            movedCount += 1
            #expect(origin != .zero || size != .zero)
        }
        #expect(movedCount == 4)

        // Identical old == hole emits zero moves.
        var zeroMoves = 0
        mask.moveHole(from: hole) { _, _, _ in zeroMoves += 1 }
        #expect(zeroMoves == 0)
    }
}
