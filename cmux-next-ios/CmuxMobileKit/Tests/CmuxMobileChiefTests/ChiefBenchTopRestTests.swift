#if os(iOS) && DEBUG
import CoreGraphics
import Testing
@testable import CmuxMobileChief

/// What the bench holds a transcript to after a status-bar tap's scroll (`ChiefBenchTopRest`).
@Suite struct ChiefBenchTopRestTests {
    typealias Rest = ChiefBenchTopRest

    /// The usual end: a frame shows the top, the page above lands later and moves nothing.
    @Test func theRowsAreThoseOfTheFirstFrameAtTheTop() {
        var rest = Rest()
        #expect(rest.frame(tops: ["a": 300, "b": 500], topGap: 4000, away: true, steady: true) == .notJudged)
        #expect(rest.frame(tops: ["a": 210.67, "b": 410.67], topGap: 0.67, away: true, steady: true) == .notJudged)
        #expect(rest.frame(tops: ["a": 211.5, "b": 411.5], topGap: 0, away: true, steady: true) == .notJudged)
        #expect(rest.rows == ["a": 211.5, "b": 411.5])
        // The page lands above: the rows are far from the top of what is loaded now, and where they were.
        #expect(rest.frame(tops: ["a": 211.5, "b": 411.5], topGap: 8766, away: true, steady: true) == .held(furthest: 0))
        #expect(rest.frame(tops: ["a": 214.5, "b": 411.5], topGap: 8766, away: true, steady: true) == .held(furthest: 3))
        #expect(rest.frame(tops: ["z": 100], topGap: 20, away: true, steady: true) == .held(furthest: nil), "none of the rows is on screen")
    }

    /// The page landed in the frame of the scroll's last step (the run of 2026-12-10): the
    /// frame before, 0.67 pt short of the top, gives the rows, each where that step puts it.
    @Test func aPageThatLandsWithTheLastStepIsHeldToTheFrameBefore() {
        var rest = Rest()
        #expect(rest.frame(tops: ["a": 210.33, "b": 410.33], topGap: 1, away: true, steady: true) == .notJudged)
        #expect(rest.frame(tops: ["a": 210.67, "b": 410.67], topGap: 0.67, away: true, steady: true) == .notJudged)
        let landed = rest.frame(tops: ["a": 211.33, "b": 411.33], topGap: 8766, away: true, steady: true)
        guard case let .held(furthest?) = landed else {
            Issue.record("the frame after the landing is judged, got \(landed)")
            return
        }
        #expect(furthest < 0.05)
        // A landing that showed other rows instead is the fault the tap test is for.
        var lost = Rest()
        _ = lost.frame(tops: ["a": 210.67], topGap: 0.67, away: true, steady: true)
        #expect(lost.frame(tops: ["q": 500], topGap: 300, away: true, steady: true) == .held(furthest: nil))
    }

    /// A scroll that only passes far from the top gives no rows, nor one under a finger, nor a
    /// transcript still on its newest message.
    @Test func nothingIsHeldBeforeTheTopWasNear() {
        var rest = Rest()
        #expect(rest.frame(tops: ["a": 300], topGap: 600, away: true, steady: true) == .notJudged)
        #expect(rest.frame(tops: ["a": 400], topGap: 500, away: true, steady: true) == .notJudged)
        #expect(rest.rows == nil)
        // Near the top under a finger, then away: the finger's frames are not the scroll's last steps.
        #expect(rest.frame(tops: ["a": 210.67], topGap: 0.67, away: true, steady: false) == .notJudged)
        #expect(rest.frame(tops: ["a": 300], topGap: 90, away: true, steady: true) == .notJudged)
        #expect(rest.frame(tops: ["a": 210.67], topGap: 0.67, away: true, steady: true) == .notJudged)
        #expect(rest.frame(tops: ["a": 300], topGap: 90, away: true, steady: false) == .notJudged)
        #expect(rest.frame(tops: ["a": 300], topGap: 90, away: true, steady: true) == .notJudged, "a finger took the scroll in between")
        #expect(rest.frame(tops: ["a": 211.33], topGap: 0, away: false, steady: true) == .notJudged, "a short transcript on its newest message")
        #expect(rest.rows == nil)
    }

    /// With the rows known, a finger's frames are not judged and do not forget them.
    @Test func aFingerAfterTheTopIsNotJudged() {
        var rest = Rest()
        _ = rest.frame(tops: ["a": 211.33], topGap: 0, away: true, steady: true)
        #expect(rest.frame(tops: ["a": 400], topGap: 0, away: true, steady: false) == .notJudged)
        #expect(rest.frame(tops: ["a": 211.33], topGap: 0, away: true, steady: true) == .held(furthest: 0))
    }

    /// The first frame after a fling's flags clear shows the scroll's last step (the run of
    /// 2026-12-10: 1.0 pt after a dropped frame). It is the scroll's own motion; anything else
    /// that moves a row in that frame is still judged.
    @Test func aFlingsLastStepIsNotAStillReadersShift() {
        typealias Recorder = ChiefBenchRecorder
        #expect(Recorder.isScrollTail(afterTouched: true, touched: false, updated: false, low: 1, high: 1, offsetStep: -1))
        #expect(Recorder.isScrollTail(afterTouched: true, touched: false, updated: false, low: -0.33, high: -0.33, offsetStep: 0.33))
        // The reader was already still the frame before: nothing may move.
        #expect(!Recorder.isScrollTail(afterTouched: false, touched: false, updated: false, low: 1, high: 1, offsetStep: -1))
        // A transcript update ran in the frame: its movement is the update's to answer for.
        #expect(!Recorder.isScrollTail(afterTouched: true, touched: false, updated: true, low: 1, high: 1, offsetStep: -1))
        // The rows moved and the scroll's offset did not, or not by that distance.
        #expect(!Recorder.isScrollTail(afterTouched: true, touched: false, updated: false, low: 1, high: 1, offsetStep: 0))
        #expect(!Recorder.isScrollTail(afterTouched: true, touched: false, updated: false, low: 3, high: 3, offsetStep: -1))
        // Rows moved against each other.
        #expect(!Recorder.isScrollTail(afterTouched: true, touched: false, updated: false, low: 0.33, high: 1, offsetStep: -1))
    }
}
#endif
