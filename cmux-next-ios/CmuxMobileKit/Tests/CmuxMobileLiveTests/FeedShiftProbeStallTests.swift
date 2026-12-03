#if DEBUG && os(iOS)
@testable import CmuxMobileFeed
import CoreGraphics
import Testing

/// The shift probe judges a decelerating frame against the deceleration (FeedArrivalShiftUITests,
/// ``FeedDecelerationJudge``).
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

    // MARK: Replays through FeedDecelerationJudge, from runD c436a380 and runE 86379e81's motion logs

    /// One display frame of a replay: UIKit's deceleration steps since the last frame (move, time), and
    /// whether anything else moved the list in it (`moved`; `listActed` for the list's own correction).
    struct Frame {
        var at: CFTimeInterval
        var steps: [(CGFloat, CFTimeInterval)] = []
        var moved = false
        var listActed = false
    }

    /// Each frame's verdict, every frame decelerating, at 60 Hz.
    static func replay(_ frames: [Frame], dragDirection: CGFloat = 1) -> [FeedDecelerationJudge.Verdict] {
        var judge = FeedDecelerationJudge()
        var previous: CFTimeInterval = 0
        return frames.map { frame in
            for (move, time) in frame.steps { judge.step(move, at: time) }
            defer { previous = frame.at }
            return judge.frame(at: frame.at, previousFrame: previous, nominal: 1.0 / 60, decelerating: true,
                               listActed: frame.listActed, moved: frame.moved || frame.listActed, dragDirection: dragDirection)
        }
    }

    /// runD 87.87: the lift at 87.819, a 36 ms frame that saw no move, UIKit's first step +34.0 at 87.855
    /// (for the 36 ms since the lift), judged in the 17 ms frame after it, then +10.7 at 87.872. Timed by
    /// the probe's frames the first step read 2000 pt/s and the second a drop below half: 21.3 pt "against"
    /// with the row moving with the scroll (23.3 in the run, timed by the display link). The first step's
    /// time is UIKit's: no reference. Nothing else moved the list, and the same holds if something had.
    @Test(arguments: [false, true])
    func theDecelerationsFirstStepIsNoSpeedReference(somethingElseMoved: Bool) {
        let verdicts = Self.replay([
            Frame(at: 87.819),
            Frame(at: 87.855, moved: somethingElseMoved),
            Frame(at: 87.872, steps: [(34.0, 87.855)], moved: somethingElseMoved),
            Frame(at: 87.888, steps: [(10.7, 87.872)], moved: somethingElseMoved),
        ])
        #expect(verdicts.allSatisfy { $0.against == nil })
    }

    /// runE 89.04: UIKit's step made up a missed vsync (+11.3 at 89.025, 34 ms after the last), judged in a
    /// 17 ms frame (665 pt/s), so the next ordinary step (+5.3) read as a drop below half: 6.0 "against".
    /// Timed by UIKit's steps they are 332 and 331 pt/s. Judged even with the list moved in every frame.
    @Test func aStepThatMakesUpAMissedFrameIsTimedByTheSteps() {
        let verdicts = Self.replay([
            Frame(at: 88.941, steps: [(6.7, 88.925)], moved: true),
            Frame(at: 88.958, steps: [(6.7, 88.941)], moved: true),
            Frame(at: 88.974, steps: [(6.0, 88.958)], moved: true),
            Frame(at: 88.991, steps: [(6.3, 88.975)], moved: true),
            Frame(at: 89.024, steps: [(5.7, 88.991)], moved: true),
            Frame(at: 89.041, steps: [(11.3, 89.025)], moved: true),
            Frame(at: 89.058, steps: [(5.3, 89.041)], moved: true),
        ])
        #expect(verdicts.allSatisfy { $0.against == nil })
    }

    /// runE 177.59: the pan ended at 177.542; UIKit's first step moved +12.0 at 177.546, 4 ms later (its own
    /// clock started before), then +22.3 at 177.575 and +10.7 at 177.591. Timed by the frames the third read
    /// as a drop below half of the second: 11.6 "against". Untimed first step, then 769 and 669 pt/s.
    @Test func aStepRightAfterTheLiftIsNoSpeedReference() {
        let verdicts = Self.replay([
            Frame(at: 177.542, moved: true),
            Frame(at: 177.546, moved: true),
            Frame(at: 177.574, steps: [(12.0, 177.546)], moved: true),
            Frame(at: 177.591, steps: [(22.3, 177.575)], moved: true),
            Frame(at: 177.608, steps: [(10.7, 177.591)], moved: true),
        ])
        #expect(verdicts.allSatisfy { $0.against == nil })
    }

    /// runE 88.87: UIKit's step came 40 ms after the last and moved one interval's worth (+8.0 at 88.865), then
    /// made it up (+15.0 at 88.879). No timing reads that as UIKit's own motion; nothing else moved the list,
    /// so it is not judged against the deceleration (13.0 "against" timed by the frames, 15.0 in the run).
    /// Had the list moved, it would be judged, and read as a drop.
    @Test func aLateStepWithNothingElseMovingTheListIsNotJudged() {
        func run(moved: Bool) -> [FeedDecelerationJudge.Verdict] {
            Self.replay([
                Frame(at: 88.774, steps: [(9.0, 88.758)], moved: moved),
                Frame(at: 88.791, steps: [(9.0, 88.774)], moved: moved),
                Frame(at: 88.808, steps: [(9.0, 88.791)], moved: moved),
                Frame(at: 88.824, steps: [(8.3, 88.808)], moved: moved),
                Frame(at: 88.865, steps: [(8.3, 88.825)], moved: moved),
                Frame(at: 88.877, steps: [(8.0, 88.865)], moved: moved),
                Frame(at: 88.891, steps: [(15.0, 88.879)], moved: moved),
                Frame(at: 88.908, steps: [(7.3, 88.891)], moved: moved),
            ])
        }
        #expect(run(moved: false).allSatisfy { $0.against == nil })
        #expect(run(moved: true).contains { $0.against != nil })
    }

    /// The case the rule is for: the list corrects the offset +40 mid-fling (the row kept), and UIKit's next
    /// step, from its own position, undoes it: -30 against a deceleration of +10 a frame. A jump, judged in
    /// the frame after the correction and in the frame after that (UIKit's step and the probe's frame fall
    /// either way in a display cycle).
    @Test(arguments: [1, 2])
    func aStepThatUndoesTheListsCorrectionIsAJump(framesAfter: Int) {
        var frames = (0..<6).map { Frame(at: 10 + Double($0) / 60, steps: [(10, 10 + Double($0) / 60 - 0.001)]) }
        frames[3].listActed = true
        frames[3 + framesAfter].steps = [(-30, frames[3 + framesAfter].at - 0.001)]
        let verdicts = Self.replay(frames)
        #expect(verdicts[3 + framesAfter].against != nil)
        // The deceleration before it is not a jump.
        #expect(verdicts[...3].allSatisfy { $0.against == nil })
    }

    /// runE 194.86: mid-fling, UIKit's step moved +4.7 at 194.855 and a table layout pass set the offset back
    /// -4.7 at 194.859, no content height change; the row stood still on screen for the frame. The layout
    /// pass's set is not UIKit's step: not the scroll's (the probe's decelerating callbacks credit only the
    /// step), so the scroll moved +4.7 and the row did not, a 4.7 pt shift by the row's own check; and it
    /// moved the list, so the frame is judged against the deceleration too. Not passed silently.
    @Test func aLayoutSetThatUndoesAStepIsAShiftAndOpensTheGate() {
        let step = FeedShiftProbe.decelerationCredit(move: 4.7, step: true)
        let layout = FeedShiftProbe.decelerationCredit(move: -4.7, step: false)
        let explained = step.explained + layout.explained
        #expect(explained == 4.7)
        #expect(layout.unexplained == -4.7)
        // The row's on-screen move (169.7 to 169.7) against the scroll's (-4.7 on screen).
        #expect(abs(FeedShiftFinger.shift(screenMove: 169.7 - 169.7, scrollOnScreen: -explained) - 4.7) < 0.01)
        let verdicts = Self.replay([
            Frame(at: 194.791, steps: [(5.0, 194.775)]),
            Frame(at: 194.808, steps: [(5.0, 194.792)]),
            Frame(at: 194.825, steps: [(4.7, 194.808)]),
            Frame(at: 194.855, steps: [(4.7, 194.825)]),
            Frame(at: 194.874, steps: [(4.7, 194.855)], moved: true),
        ])
        #expect(verdicts[4].gated)
    }

    // MARK: Judged on what the reader saw (PagedList reports its own offset moves, I8-10)

    /// A step that undoes the list's correction moves the read row back on screen, against the fling: still a
    /// jump when judged on the row (it moved 30 pt the wrong way).
    @Test func aStepThatUndoesTheCorrectionMovesTheRowBackAndStaysAJump() {
        var frames = (0..<6).map { Frame(at: 10 + Double($0) / 60, steps: [(10, 10 + Double($0) / 60 - 0.001)]) }
        frames[3].listActed = true
        frames[4].steps = [(-30, frames[4].at - 0.001)]
        let verdict = Self.replay(frames)[4]
        #expect(verdict.against != nil)
        let seen = verdict.seenAgainst(rowScroll: -30)
        #expect(seen.map { abs($0 - 30) < 0.01 } == true, "seen \(String(describing: seen))")
    }

    /// I13's scratch run (FEED-15 with the hook, Fling pressure84, 5.68): mid-fling, a content change, and a
    /// step slower than half the last frame's speed (+11.1 after 60 pt frames). The read row moved with the
    /// scroll (-11.0 on screen): the reader saw it slow, not jump. Judged on the row it is no shift.
    @Test func aSlowerStepWithTheRowMovingWithTheScrollIsNoShift() {
        var frames = (0..<6).map { Frame(at: 10 + Double($0) / 60, steps: [(60, 10 + Double($0) / 60 - 0.001)]) }
        frames[4].moved = true
        frames[5].steps = [(11.1, frames[5].at - 0.001)]
        let verdict = Self.replay(frames)[5]
        #expect(verdict.against != nil, "the step's own speed reads as a drop")
        #expect(verdict.seenAgainst(rowScroll: 11.0) == nil)
    }

    /// A 33 ms frame with no move at all after a content change (I13's run, 9.95 and 13.61): a dropped frame,
    /// no row moved.
    @Test func aFrameWithNoMoveIsNoShift() {
        var frames = (0..<6).map { Frame(at: 10 + Double($0) / 60, steps: [(20, 10 + Double($0) / 60 - 0.001)]) }
        frames[4].moved = true
        frames[5] = Frame(at: frames[4].at + 0.033, steps: [], moved: true)
        let verdict = Self.replay(frames)[5]
        #expect(verdict.seenAgainst(rowScroll: 0) == nil)
    }

    /// The half-point bar holds on the row: a row back by 0.3 pt is not a shift; by 0.8 pt it is.
    @Test func theHalfPointBarHoldsOnTheRow() {
        var frames = (0..<6).map { Frame(at: 10 + Double($0) / 60, steps: [(10, 10 + Double($0) / 60 - 0.001)]) }
        frames[3].listActed = true
        frames[4].steps = [(-30, frames[4].at - 0.001)]
        let verdict = Self.replay(frames)[4]
        #expect(verdict.seenAgainst(rowScroll: -0.3) == nil)
        #expect(verdict.seenAgainst(rowScroll: -0.8) != nil)
    }

    /// The window's edge: a step that undoes a correction three frames after it is not judged against the
    /// deceleration (``FeedDecelerationJudge/movedFrames``); the row's own check is all that judges it.
    @Test func aStepThreeFramesAfterTheCorrectionIsPastTheWindow() {
        var frames = (0..<8).map { Frame(at: 10 + Double($0) / 60, steps: [(10, 10 + Double($0) / 60 - 0.001)]) }
        frames[3].listActed = true
        frames[6].steps = [(-30, frames[6].at - 0.001)]
        #expect(Self.replay(frames)[6].against == nil)
    }

    /// The size stacks skip the list's own commits by FeedListController's mangled name, as `dladdr` names
    /// its methods; runF a3a5248b kept 6 commits because the plain type name never matched. On the main
    /// actor: the probe is, and so is its symbol.
    @MainActor @Test func theListsOwnCommitsAreToldApartByTheirMangledName() {
        let commit = "CmuxMobileKit $s14CmuxMobileFeed0C14ListControllerC12applyPending33_9000BD80D71BD0D2A1EA2B8B27E4F621LLyyF"
        #expect(FeedShiftProbe.listControllerSymbol == "14CmuxMobileFeed0C14ListControllerC")
        #expect(commit.contains(FeedShiftProbe.listControllerSymbol))
        #expect(!commit.contains("FeedListController"))
        #expect(!"CmuxMobileKit $s14CmuxMobileFeed0C14CollectionViewC6boundsSo6CGRectVvsTo".contains(FeedShiftProbe.listControllerSymbol))
    }
}
#endif
