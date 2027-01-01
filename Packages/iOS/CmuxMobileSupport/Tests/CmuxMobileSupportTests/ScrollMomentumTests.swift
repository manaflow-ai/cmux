#if canImport(UIKit)
import Testing
import UIKit
@testable import CmuxMobileSupport

@MainActor
struct ScrollMomentumTests {
    @Test func activeMomentumForcesAnImmediateJump() {
        #expect(!ScrollMomentum.allowsAnimatedJump(requested: true, wasMoving: true))
        #expect(ScrollMomentum.allowsAnimatedJump(requested: true, wasMoving: false))
        #expect(!ScrollMomentum.allowsAnimatedJump(requested: false, wasMoving: false))
    }

    final class MovingScrollView: UIScrollView {
        var fakeDecelerating = false
        var fakeTracking = false
        private(set) var stops: [CGPoint] = []
        override var isDecelerating: Bool { fakeDecelerating }
        override var isTracking: Bool { fakeTracking }
        override var isDragging: Bool { fakeTracking }
        override func setContentOffset(_ offset: CGPoint, animated: Bool) {
            if !animated { stops.append(offset) }
            super.setContentOffset(offset, animated: animated)
        }
    }

    @Test func decelerationStopsAtTheCurrentOffset() {
        let view = MovingScrollView(frame: CGRect(x: 0, y: 0, width: 100, height: 100))
        view.contentSize = CGSize(width: 100, height: 1_000)
        view.contentOffset = CGPoint(x: 0, y: 400)
        view.fakeDecelerating = true
        #expect(ScrollMomentum.halt(view))
        #expect(view.stops == [CGPoint(x: 0, y: 400)])
    }

    @Test func aRestingPageIsLeftAlone() {
        let view = MovingScrollView(frame: .zero)
        #expect(!ScrollMomentum.halt(view))
        #expect(view.stops.isEmpty)
    }
}
#endif
