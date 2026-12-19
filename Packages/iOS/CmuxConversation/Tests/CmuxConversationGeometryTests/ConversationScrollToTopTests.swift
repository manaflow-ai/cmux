#if canImport(CoreGraphics)
import CoreGraphics
#endif
import Testing
@testable import CmuxConversationGeometry

/// A status-bar tap scrolls to the top of what is loaded and no further. The scroll used to
/// count as over within half a point of the top, frames of UIKit's animation still to come:
/// the page above was asked for there, landed, and the animation's next frames scrolled the
/// transcript on into it (phone, 2026-12-09).
@Suite struct ConversationScrollToTopTests {
    @Test func theScrollRunsFromTheTapUntilItEnds() {
        var scroll = ConversationScrollToTop()
        #expect(!scroll.isRunning)
        scroll.begin(at: 10, offsetY: 4000)
        #expect(scroll.isRunning)
        scroll.end()
        #expect(!scroll.isRunning)
    }

    @Test func itReachesTheTopWithinHalfAPoint() {
        var scroll = ConversationScrollToTop()
        scroll.begin(at: 10, offsetY: 4000)
        #expect(!scroll.hasReachedTop(offsetY: 900, topInset: 157))
        #expect(!scroll.hasReachedTop(offsetY: -156, topInset: 157))
        #expect(scroll.hasReachedTop(offsetY: -156.67, topInset: 157))
        #expect(scroll.hasReachedTop(offsetY: -157, topInset: 157))
    }

    @Test func aScrollThatIsNotRunningReachesNothing() {
        let scroll = ConversationScrollToTop()
        #expect(!scroll.hasReachedTop(offsetY: -157, topInset: 157))
    }

    /// An animation something else cancelled reports nothing: the scroll is over once the
    /// offset has stayed put, so pages and history are not held back for good.
    @Test func aScrollThatStoppedMovingIsOver() {
        var scroll = ConversationScrollToTop()
        scroll.begin(at: 10, offsetY: 4000)
        let rested1 = scroll.hasRested(at: 10.008, offsetY: 3990)
        #expect(!rested1)
        let rested2 = scroll.hasRested(at: 10.016, offsetY: 3990)
        #expect(!rested2)
        let rested3 = scroll.hasRested(at: 10.2, offsetY: 3990)
        #expect(!rested3)
        let rested4 = scroll.hasRested(at: 10.018 + ConversationScrollToTop.restSeconds, offsetY: 3990)
        #expect(rested4)
    }

    /// The animation's first pixels take longer than a frame each: it has not rested yet.
    @Test func aSlowStartIsNotARest() {
        var scroll = ConversationScrollToTop()
        scroll.begin(at: 10, offsetY: 4000)
        let rested5 = scroll.hasRested(at: 10.1, offsetY: 4000)
        #expect(!rested5)
        let rested6 = scroll.hasRested(at: 10.11, offsetY: 3999.67)
        #expect(!rested6)
        let rested7 = scroll.hasRested(at: 10.2, offsetY: 3999.67)
        #expect(!rested7)
        let rested8 = scroll.hasRested(at: 10.3, offsetY: 3999.67)
        #expect(!rested8)
        let rested9 = scroll.hasRested(at: 10.12 + ConversationScrollToTop.restSeconds, offsetY: 3999.67)
        #expect(rested9)
    }

    /// The main thread stalled mid-scroll: the first frame after it shows no movement yet,
    /// and the scroll goes on.
    @Test func aStalledFrameIsNotARest() {
        var scroll = ConversationScrollToTop()
        scroll.begin(at: 10, offsetY: 4000)
        let rested10 = scroll.hasRested(at: 10.008, offsetY: 3990)
        #expect(!rested10)
        let rested11 = scroll.hasRested(at: 10.6, offsetY: 3990)
        #expect(!rested11)
        let rested12 = scroll.hasRested(at: 10.608, offsetY: 3700)
        #expect(!rested12)
        #expect(scroll.isRunning)
    }

    @Test func aScrollThatIsNotRunningHasNotRested() {
        var scroll = ConversationScrollToTop()
        let rested13 = scroll.hasRested(at: 100, offsetY: 0)
        #expect(!rested13)
    }
}
