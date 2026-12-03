#if DEBUG && os(iOS)
@testable import CmuxMobileFeed
import CoreGraphics
import Testing

/// FEED-15's probe on PagedList: a frame its deceleration rule flags (a reversal, or a drop below half the
/// last frame's speed) counts only when the read row moved more than half a point on screen in it. A
/// deceleration that only ran slower (UIKit's clock, a short or dropped frame, a held main thread) with the
/// row still is not a shift the reader saw.
@Suite struct FeedShiftProbeAgainstTests {
    @Test func aFlaggedFrameWithTheRowStillIsNotCounted() {
        #expect(FeedShiftProbe.againstSeen(3.2, rowMove: 0) == 0)
        #expect(FeedShiftProbe.againstSeen(3.2, rowMove: 0.5) == 0)
        #expect(FeedShiftProbe.againstSeen(3.2, rowMove: -0.5) == 0)
    }

    @Test func aFlaggedFrameWithTheRowMovedPastHalfAPointCounts() {
        #expect(FeedShiftProbe.againstSeen(3.2, rowMove: 0.6) == 3.2)
        #expect(FeedShiftProbe.againstSeen(3.2, rowMove: -12) == 3.2)
    }

    @Test func anUnflaggedFrameNeverCounts() {
        #expect(FeedShiftProbe.againstSeen(0, rowMove: 40) == 0)
    }
}
#endif
