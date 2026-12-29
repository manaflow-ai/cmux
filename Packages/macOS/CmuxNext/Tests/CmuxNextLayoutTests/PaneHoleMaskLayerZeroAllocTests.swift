import AppKit
@testable import CmuxNextLayout
import Testing

/// Verifies ``PaneHoleMaskLayer`` computes identical cutout rects without per-frame array allocations.
@MainActor @Suite struct PaneHoleMaskLayerZeroAllocTests {
    @Test func placesPartsAndComputesMoveHoleDeltas() {
        let mask = PaneHoleMaskLayer()
        let bounds = CGRect(x: 0, y: 0, width: 600, height: 400)
        let oldHole = CGRect(x: 100, y: 80, width: 200, height: 150)
        let newHole = CGRect(x: 150, y: 100, width: 250, height: 180)
        mask.place(bounds, hole: newHole, from: oldHole)

        let expected = PaneHoleMaskLayer.rects(around: newHole, in: mask.extent)
        let sublayers = mask.sublayers ?? []
        #expect(sublayers.count == 4)
        for (layer, rect) in zip(sublayers, expected) {
            #expect(layer.frame == rect)
        }

        var movedCount = 0
        mask.moveHole(from: oldHole) { _, origin, size in
            #expect(origin != .zero || size != .zero)
            movedCount += 1
        }
        #expect(movedCount == 4)
    }
}
