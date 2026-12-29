import CmuxAgentCursorKit
@testable import CmuxNextAgentCursor
import CoreGraphics
import Testing

@MainActor
@Suite(.serialized)
struct AgentCursorLayerCacheTests {
    @Test func layOutTagSkipsRedundantPlaceTagAndRecoversFromExternalDrift() {
        let layer = AgentCursorLayer(name: "Chief", scale: 2)
        var placeCount = 0
        layer.onPlaceTag = { placeCount += 1 }

        layer.confinement = CGRect(x: 0, y: 0, width: 800, height: 600)
        layer.layOutTag(tip: CGPoint(x: 120, y: 120))
        #expect(placeCount == 1)

        // Moving inside the interior keeps the exact same offset relative to tip: cache hit.
        layer.layOutTag(tip: CGPoint(x: 180, y: 150))
        #expect(placeCount == 1)

        // Moving near the right edge flips the tag side: cache miss.
        layer.layOutTag(tip: CGPoint(x: 790, y: 150))
        #expect(placeCount == 2)

        // External mutation of kite placement invalidates the fast path and restores placement.
        let expectedOrigin = layer.kite.tagFrameFromTip.origin
        layer.kite.placeTag(tag: CGPoint(x: 5, y: 5), chip: nil)
        layer.layOutTag(tip: CGPoint(x: 790, y: 150))
        #expect(placeCount == 3)
        #expect(abs(layer.kite.tagFrameFromTip.origin.x - expectedOrigin.x) < 0.001)
        #expect(abs(layer.kite.tagFrameFromTip.origin.y - expectedOrigin.y) < 0.001)

        // Dropping confinement resets to resting once and skips subsequent repeats.
        layer.confinement = nil
        layer.layOutTag(tip: CGPoint(x: 200, y: 200))
        #expect(placeCount == 4)
        layer.layOutTag(tip: CGPoint(x: 250, y: 250))
        #expect(placeCount == 4)
    }

    @Test func indicatorAndPausedSettersGuardRedundantMutations() {
        let layer = AgentCursorLayer(name: "Chief", scale: 2)
        layer.showsIndicator = true
        #expect(!layer.indicator.isHidden)
        #expect(layer.kite.body.isHidden)

        layer.placeIndicator(at: CGPoint(x: 42, y: 24))
        #expect(layer.indicator.position == CGPoint(x: 42, y: 24))
        layer.placeIndicator(at: CGPoint(x: 42, y: 24))
        #expect(layer.indicator.position == CGPoint(x: 42, y: 24))

        layer.isPaused = true
        #expect(layer.kite.standingAlert == .paused)
        layer.isPaused = false
        #expect(layer.kite.standingAlert == nil)
    }
}
