#if DEBUG && os(iOS)
@testable import CmuxMobileFeed
import CoreGraphics
import Testing
import UIKit

/// The shift probe judges a frame under a finger on screen alone (``FeedShiftFinger``): the read row's
/// on-screen move against the finger's travel over the frame, read from the pan. 12158532
/// (RestAfterFling, 717e81c4): three drags' pan began after UIKit moved the offset and the content
/// height together by 146-154 pt with no scroll callback, the read row still on screen. The old drag
/// accounting took the offset's move since the last callback (-136.7: the silent -150 and the finger's
/// +13.3), clamped it to the finger's travel (0 to 13.3), credited 0, and the row's 13.3 pt move with
/// the finger read as a 13.33 pt shift. These replay those frames through the probe's own accounting.
@Suite struct FeedShiftFingerTests {
    /// 12158532 at 123.39: the pan's translation before it begins is the last gesture's (-159).
    static let staleTranslation: CGFloat = -159
    /// The translation at the pan's first callback, its slop catch-up included (all three frames).
    static let firstTranslation: CGFloat = -13.3

    /// One frame: the finger's travel the probe reads, and the shift of a row that moved `screenMove` on screen.
    private static func judge(_ finger: inout FeedShiftFinger, tracking: Bool, decelerating: Bool = false,
                              panState: UIGestureRecognizer.State, translation: CGFloat, screenMove: CGFloat) -> (travel: CGFloat?, shift: CGFloat?) {
        let read = FeedShiftFinger.translation(tracking: tracking, panState: panState, translation: translation)
        guard let travel = finger.tick(tracking: tracking, decelerating: decelerating, translation: read) else { return (nil, nil) }
        return (travel, FeedShiftFinger.shift(screenMove: screenMove, scrollOnScreen: travel))
    }

    /// The frames before the pan began: at rest, then a finger down with its pan not yet begun.
    private static func fingerDown() -> FeedShiftFinger {
        var finger = FeedShiftFinger()
        // At rest: no finger, the frame is the scroll callbacks'.
        #expect(judge(&finger, tracking: false, panState: .possible, translation: staleTranslation, screenMove: 0).travel == nil)
        // Finger down, pan not begun: the finger has not moved the list, the stale translation is not read.
        let down = judge(&finger, tracking: true, panState: .possible, translation: staleTranslation, screenMove: 0)
        #expect(down.travel == 0)
        #expect(down.shift == 0)
        return finger
    }

    /// 12158532: UIKit moved the offset -150 with the content (nothing on screen moved) between frames, then the
    /// pan began and the row moved 13.3 pt with the finger. No shift in either frame.
    @Test func aSilentMoveBeforeThePanBeginsIsNotAShift() {
        var finger = Self.fingerDown()
        // The silent -150: offset and content together, the row still on screen.
        let silent = Self.judge(&finger, tracking: true, panState: .possible, translation: Self.staleTranslation, screenMove: 0)
        #expect(silent.shift == 0)
        // The pan begins: the row moves up with the finger by its first travel.
        let begin = Self.judge(&finger, tracking: true, panState: .changed, translation: Self.firstTranslation, screenMove: -13.3)
        #expect(begin.travel == -13.3)
        #expect(begin.shift.map { $0 <= 0.5 } == true)
    }

    /// The same silent move and the pan's first callback between the same two ticks: one frame, the row moved
    /// with the finger. A rule that remembers the offset reads -150 in it; the finger's travel does not.
    @Test func aSilentMoveInThePanBeginsFrameIsNotAShift() {
        var finger = Self.fingerDown()
        let begin = Self.judge(&finger, tracking: true, panState: .changed, translation: Self.firstTranslation, screenMove: -13.3)
        #expect(begin.travel == -13.3)
        #expect(begin.shift.map { $0 <= 0.5 } == true)
    }

    /// The mutant: the list nudges the offset 13 pt in the pan's first callback, so the row moves 13 pt past the
    /// finger on screen. Caught at 13.
    @Test func aNudgeOnTheFirstDragCallbackIsAShift() {
        var finger = Self.fingerDown()
        let nudged = Self.judge(&finger, tracking: true, panState: .changed, translation: Self.firstTranslation, screenMove: -13.3 - 13)
        #expect(nudged.shift.map { abs($0 - 13) < 0.01 } == true)
    }

    /// The same nudge after a silent move in the same frame: still 13. (The offset first moves in `.changed`:
    /// runD and runF's first drag callbacks all read pan 2.)
    @Test func aNudgeAfterASilentMoveInTheSameFrameIsAShift() {
        var finger = Self.fingerDown()
        _ = Self.judge(&finger, tracking: true, panState: .possible, translation: Self.staleTranslation, screenMove: 0)
        let nudged = Self.judge(&finger, tracking: true, panState: .changed, translation: Self.firstTranslation, screenMove: -13.3 - 13)
        #expect(nudged.shift.map { abs($0 - 13) < 0.01 } == true)
    }

    /// 71f0642d (every drag start in Fling, HeaderDuringDrag, RestAfterFling, SettleFrame): the pan began with
    /// its translation at -11.3, the slop past the threshold, and the offset did not move; UIKit then zeroed the
    /// translation, still `.began`, and the first `.changed` callback moved the offset by the translation from
    /// zero (runD 101.5: from down -33.7, tr -12.3, offset +12.3). Read as the finger's travel, the two `.began`
    /// frames were a pair of 11.3 pt shifts with the row still on screen.
    @Test func aBeganPanWhoseTranslationUIKitZeroesIsAStillFinger() {
        var finger = Self.fingerDown()
        let began = Self.judge(&finger, tracking: true, panState: .began, translation: -11.3, screenMove: 0)
        #expect(began.travel == 0)
        #expect(began.shift == 0)
        let zeroed = Self.judge(&finger, tracking: true, panState: .began, translation: 0, screenMove: 0)
        #expect(zeroed.shift == 0)
        let first = Self.judge(&finger, tracking: true, panState: .changed, translation: -12.3, screenMove: -12.3)
        #expect(first.travel == -12.3)
        #expect(first.shift.map { $0 <= 0.5 } == true)
    }

    /// 71f0642d, the other way: the pan began at -7.3 with the offset still, and its first `.changed` callback
    /// moved the offset by all of the translation, -20.7 (the row with it); read as travel, 7.3 and 7.3.
    @Test func aBeganTranslationTheOffsetCatchesUpWithIsNotAShift() {
        var finger = Self.fingerDown()
        #expect(Self.judge(&finger, tracking: true, panState: .began, translation: -7.3, screenMove: 0).shift == 0)
        let first = Self.judge(&finger, tracking: true, panState: .changed, translation: -20.7, screenMove: -20.7)
        #expect(first.travel == -20.7)
        #expect(first.shift.map { $0 <= 0.5 } == true)
    }

    /// A real shift under a finger stays one: rows that move on screen while the finger holds still mid-drag
    /// (`.changed`, the translation unchanged), and rows that move while the pan is `.began`.
    @Test func rowsMovingUnderAStillFingerAreAShift() {
        var finger = Self.fingerDown()
        _ = Self.judge(&finger, tracking: true, panState: .changed, translation: -20, screenMove: -20)
        let still = Self.judge(&finger, tracking: true, panState: .changed, translation: -20, screenMove: -9)
        #expect(still.travel == 0)
        #expect(still.shift.map { abs($0 - 9) < 0.01 } == true)
        var began = Self.fingerDown()
        let moved = Self.judge(&began, tracking: true, panState: .began, translation: -11.3, screenMove: 14)
        #expect(moved.shift.map { abs($0 - 14) < 0.01 } == true)
    }

    /// A correction while the finger rests before its pan begins moves the row on screen with no travel: a shift
    /// (FingerResting), at its size.
    @Test func aCorrectionWhileTheFingerRestsIsAShift() {
        var finger = Self.fingerDown()
        let moved = Self.judge(&finger, tracking: true, panState: .possible, translation: Self.staleTranslation, screenMove: 140)
        #expect(moved.shift.map { abs($0 - 140) < 0.01 } == true)
    }

    /// During the pan each frame's travel is the translation's change since the last frame, never since touch-down.
    @Test func aDragIsJudgedFrameByFrame() {
        var finger = Self.fingerDown()
        _ = Self.judge(&finger, tracking: true, panState: .changed, translation: -13.3, screenMove: -13.3)
        let next = Self.judge(&finger, tracking: true, panState: .changed, translation: -40, screenMove: -26.7)
        #expect(next.travel.map { abs($0 + 26.7) < 0.01 } == true)
        #expect(next.shift.map { $0 <= 0.5 } == true)
        // A row that moved 6 pt past the finger in that frame is a shift of 6.
        let past = Self.judge(&finger, tracking: true, panState: .changed, translation: -50, screenMove: -16)
        #expect(past.shift.map { abs($0 - 6) < 0.01 } == true)
    }

    /// A finger that lands on a deceleration, and the frame after, are the scroll callbacks' (UIKit's deceleration
    /// moved the list in them, which the pan does not show); then the finger's again. A finger that lifts: callbacks.
    @Test func catchingADecelerationAndLiftingAreTheCallbacks() {
        var finger = FeedShiftFinger()
        #expect(Self.judge(&finger, tracking: false, decelerating: true, panState: .possible, translation: Self.staleTranslation, screenMove: -9).travel == nil)
        #expect(Self.judge(&finger, tracking: true, decelerating: true, panState: .possible, translation: Self.staleTranslation, screenMove: -3).travel == nil)
        #expect(Self.judge(&finger, tracking: true, panState: .possible, translation: Self.staleTranslation, screenMove: 0).travel == nil)
        #expect(Self.judge(&finger, tracking: true, panState: .changed, translation: -8, screenMove: -8).shift.map { $0 <= 0.5 } == true)
        #expect(Self.judge(&finger, tracking: false, panState: .ended, translation: -8, screenMove: -4).travel == nil)
    }

    /// A new drag's travel starts from zero, not from the last drag's translation (green-43: 290 pt read in Drag).
    @Test func aNewDragStartsFromZero() {
        var finger = Self.fingerDown()
        _ = Self.judge(&finger, tracking: true, panState: .changed, translation: -300, screenMove: -300)
        _ = Self.judge(&finger, tracking: false, panState: .ended, translation: -300, screenMove: 0)
        _ = Self.judge(&finger, tracking: true, panState: .possible, translation: -300, screenMove: 0)
        let first = Self.judge(&finger, tracking: true, panState: .changed, translation: -10, screenMove: -10)
        #expect(first.travel == -10)
        #expect(first.shift.map { $0 <= 0.5 } == true)
    }
}
#endif
