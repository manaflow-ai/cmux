import AppKit
import CmuxNextDesign
@testable import CmuxNextOnboarding
import Testing

@MainActor
@Suite(.serialized) struct HelperPanelArrowBounceFastPathTests {
    @Test func steadyStateBouncePreservesRunningAnimationAndRespondsToMotionGate() throws {
        let arrow = HelperPanelArrow()
        defer { Motion.reduceMotionOverride = nil }
        Motion.reduceMotionOverride = false

        arrow.bounce(true)
        let expectedPeriod = Motion.indicators.period(.nudge)
        #expect(arrow.activeBouncePeriod == expectedPeriod)
        let firstAnimation = arrow.layer?.animation(forKey: HelperPanelArrow.bounceKey)

        // Repeated steady-state bounce(true) keeps the existing CAAnimation without tearing it down.
        arrow.bounce(true)
        #expect(arrow.activeBouncePeriod == expectedPeriod)
        let secondAnimation = arrow.layer?.animation(forKey: HelperPanelArrow.bounceKey)
        #expect((firstAnimation != nil) == (secondAnimation != nil))
        if let firstAnimation, let secondAnimation {
            #expect(firstAnimation === secondAnimation)
        }

        // Turning Reduce Motion on stops the bounce and clears activeBouncePeriod.
        Motion.reduceMotionOverride = true
        arrow.bounce(true)
        #expect(!arrow.isBouncing)
        #expect(arrow.activeBouncePeriod == nil)

        // Turning Reduce Motion back off restores the bounce.
        Motion.reduceMotionOverride = false
        arrow.bounce(true)
        #expect(arrow.activeBouncePeriod == Motion.indicators.period(.nudge))

        arrow.bounce(false)
        #expect(!arrow.isBouncing)
        #expect(arrow.activeBouncePeriod == nil)
    }
}
