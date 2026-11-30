#if DEBUG && os(iOS)
@testable import CmuxMobileFeed
import CoreGraphics
import Testing

/// The shift probe judges a decelerating frame against the deceleration (FeedArrivalShiftUITests).
/// A frame the main thread held (a stall) is judged with the frame after it, and only a move back or
/// past the speed counts over that span: a held thread delays the deceleration, never moves it on.
/// a21175ed's Fling pressure84 failed on three tail frames that moved 0 to 0.3 pt where the last
/// speed (under 60 pt/s) gave 2.1 to 4.2 pt, the read row unmoved: frames of 53 ms or more.
@Suite struct FeedShiftProbeStallTests {
    /// 10.69 s in that run: the list looked still at about 50 pt/s, and a 64 ms frame moved nothing.
    @Test func aStalledFrameThatFallsShortOfTheSpeedIsNotAJump() {
        #expect(FeedDecelerationJudge.against(move: 0, seconds: 0.064, previousVelocity: 50, direction: 1, calm: true, stall: true) == nil)
        // The same frame read as an ordinary frame is the old verdict: 3.2 pt against.
        let old = FeedDecelerationJudge.against(move: 0, seconds: 0.064, previousVelocity: 50, direction: 1, calm: true, stall: false)
        #expect(abs((old ?? 0) - 3.2) < 0.01)
    }

    @Test func aStalledSpanThatMovesBackIsAJump() {
        #expect(FeedDecelerationJudge.against(move: -1, seconds: 0.08, previousVelocity: 50, direction: 1, calm: true, stall: true) != nil)
    }

    @Test func aStalledSpanThatMovesPastTheSpeedIsAJump() {
        // 50 pt/s over 80 ms gives 4 pt; 8 pt is 4 pt past it.
        let size = FeedDecelerationJudge.against(move: 8, seconds: 0.08, previousVelocity: 50, direction: 1, calm: true, stall: true)
        #expect(abs((size ?? 0) - 4) < 0.01)
    }

    @Test func anOrdinaryFrameOffItsSpeedIsAJump() {
        // 50 pt/s over 8 ms gives 0.4 pt; 3 pt is a jump, and so is a drop below half a fast speed.
        #expect(FeedDecelerationJudge.against(move: 3, seconds: 0.008, previousVelocity: 50, direction: 1, calm: true, stall: false) != nil)
        #expect(FeedDecelerationJudge.against(move: 1, seconds: 0.008, previousVelocity: 600, direction: 1, calm: false, stall: false) != nil)
        #expect(FeedDecelerationJudge.against(move: 4.6, seconds: 0.008, previousVelocity: 600, direction: 1, calm: false, stall: false) == nil)
    }
}
#endif
