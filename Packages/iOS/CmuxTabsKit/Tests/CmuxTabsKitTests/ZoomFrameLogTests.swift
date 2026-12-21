@testable import CmuxTabsKit
import Testing

struct ZoomFrameLogTests {
    /// A callback that carries a frame from before the tap is no frame of the zoom (2026-12-14:
    /// a card tap logged a first frame of 0 ms and a second of 421 ms for a real wait of 136 ms).
    @Test func aFrameFromBeforeTheTapIsNotLogged() throws {
        var log = ZoomFrameLog()
        log.begin(at: 10, toOverview: false)
        log.frame(at: 10 - 0.285)
        log.frame(at: 10.136)
        log.moved()
        log.frame(at: 10.136 + 1.0 / 60)
        // `end` is mutating: called outside `#require`, whose expansion takes the value immutably.
        let ended = log.end(maxFPS: 60)
        let summary = try #require(ended)
        #expect(summary.frames == 2)
        #expect(abs(summary.firstFrameMs - 136) < 0.01)
        #expect(abs(summary.startMs - 136) < 0.01)
        #expect(summary.motionOver16ms == 0)
    }

    @Test func countsLongFramesFromTheTap() {
        var log = ZoomFrameLog()
        log.begin(at: 10, toOverview: true)
        // Tap to first frame 30 ms (a hitch), then 120 Hz frames, one missed.
        var t = 10.030
        log.frame(at: t)
        for i in 0..<20 {
            t += i == 7 ? 2.0 / 120 : 1.0 / 120
            log.frame(at: t)
        }
        let summary = log.end(maxFPS: 120)
        let s = try! #require(summary)
        #expect(s.toOverview && s.frames == 21)
        #expect(abs(s.firstFrameMs - 30) < 0.01 && abs(s.worstMs - 30) < 0.01)
        #expect(s.over8ms == 2 && s.over16ms == 1)
        // The leading intervals, for a zoom that starts at half rate.
        #expect(s.firstMs.count == ZoomFrameLog.leading)
        #expect(s.firstMs.first == 30 && s.firstMs[1] == 8.3)
        let again = log.end(maxFPS: 120)
        #expect(!log.isRunning && again == nil)
    }

    /// Frames before the zoom moves (a start that waited) count toward its start, not
    /// its motion: a held start then frames at the display's rate is one motion.
    @Test func separatesTheHeldStartFromTheMotion() {
        var log = ZoomFrameLog()
        log.begin(at: 0, toOverview: false)
        var t = 0.0
        for step in [0.040, 0.033, 0.033] { t += step; log.frame(at: t) }   // held
        t += 1.0 / 120; log.frame(at: t); log.moved()                        // the first moving frame
        log.moved()                                                          // once only
        for _ in 0..<30 { t += 1.0 / 120; log.frame(at: t) }
        let summary = log.end(maxFPS: 120)
        let s = try! #require(summary)
        #expect(abs(s.startMs - (40 + 33 + 33 + 1000.0 / 120)) < 0.01)
        #expect(s.motionOver16ms == 0 && s.motionWorstMs < 8.4)
        #expect(s.over16ms == 3)
    }

    /// Missed frames are counted from the first moving frame to the settle, against 1.5 nominal
    /// frames: a 60 Hz display's 2-frame gap is missed, its jitter is not, and the held start
    /// is start latency, not a miss.
    @Test func countsMissedFramesAgainstTheNominalInterval() throws {
        var log = ZoomFrameLog()
        let frame = 1.0 / 60
        log.begin(at: 10, toOverview: true, kind: "tap", input: 9.990)
        var t = 10.0
        t += 0.050; log.frame(at: t, nominal: frame)                 // held start
        t += frame; log.frame(at: t, nominal: frame); log.moved()     // the first moving frame
        for i in 0..<20 {
            t += i == 5 ? 2 * frame : (i == 9 ? frame * 1.4 : frame)
            log.frame(at: t, nominal: frame)
        }
        let ended = log.end(maxFPS: 60, longTurns: [0.020, 0.031], endPhase: "overview")
        let s = try #require(ended)
        #expect(s.missed == 1)
        #expect(abs(s.missedWorstMs - 33.3) < 0.1)
        #expect(abs(s.nominalMs - 16.7) < 0.1)
        #expect(s.heldFrames == 1)
        // From the touch's lift (10 ms before the call) to the first moving frame on screen.
        #expect(abs(s.inputMs - (10 + 50 + 1000 * frame)) < 0.1)
        #expect(s.inputSource == "touch" && s.kind == "tap" && s.endPhase == "overview")
        #expect(s.longTurns == 2 && abs(s.longTurnWorstMs - 31) < 0.01 && abs(s.longTurnTotalMs - 51) < 0.01)
    }

    /// A zoom started by a call, not a touch, is timed from the call.
    @Test func aCallIsItsOwnInput() throws {
        var log = ZoomFrameLog()
        log.begin(at: 5, toOverview: false)
        log.frame(at: 5.008, nominal: 1.0 / 120)
        log.moved()
        log.frame(at: 5.016, nominal: 1.0 / 120)
        let ended = log.end(maxFPS: 120)
        let s = try #require(ended)
        #expect(s.inputSource == "call" && abs(s.inputMs - 8) < 0.01 && s.missed == 0)
    }

    /// A zoom that moved in the call that started it (its first step taken there) is timed to
    /// the first frame that shows that step, not to the call (2026-12-20: a Done read 14 ms from
    /// the touch when its first frame came 71 ms after the call, and that 71 ms counted as a
    /// missed frame of its motion).
    @Test func aStartThatMovedInTheCallIsTimedToItsFirstFrame() throws {
        var log = ZoomFrameLog()
        log.begin(at: 2, toOverview: false, input: 1.986)
        log.moved()
        log.frame(at: 2.071, nominal: 1.0 / 60)
        log.moved()
        log.frame(at: 2.071 + 1.0 / 60, nominal: 1.0 / 60)
        log.frame(at: 2.071 + 2.0 / 60, nominal: 1.0 / 60)
        let ended = log.end(maxFPS: 60)
        let s = try #require(ended)
        #expect(abs(s.inputMs - 85) < 0.01)
        #expect(abs(s.startMs - 71) < 0.01)
        #expect(s.missed == 0 && s.heldFrames == 0)
    }

    /// A reversal mid-flight is timed from its input to the next frame shown.
    @Test func timesAReversalToItsNextFrame() throws {
        var log = ZoomFrameLog()
        log.begin(at: 1, toOverview: true, input: 1)
        log.frame(at: 1.0167, nominal: 1.0 / 60)
        log.moved()
        log.frame(at: 1.0334, nominal: 1.0 / 60)
        log.retargeted(input: 1.040)
        log.frame(at: 1.0501, nominal: 1.0 / 60)
        log.frame(at: 1.0668, nominal: 1.0 / 60)
        let ended = log.end(maxFPS: 60)
        let s = try #require(ended)
        #expect(s.retargets == 1 && abs(s.retargetMs - 10.1) < 0.05)
    }
}

/// The transition log's inputs (`TransitionInputs`): which touch started a transition, and the
/// main thread's long turns inside it.
struct TransitionInputsTests {
    /// A zoom's first step is committed in the call that starts it: it is on screen at the next
    /// display frame when the turn that committed it ended a render's lead before that frame, else
    /// one frame later.
    @Test func aCallsCommitIsShownAtTheFrameItMade() {
        let vsync = 5.0, next = 5.0 + 1.0 / 60
        #expect(TransitionInputs.shown(committed: vsync - 0.010, vsync: vsync, next: next) == vsync)
        #expect(TransitionInputs.shown(committed: vsync - 0.002, vsync: vsync, next: next) == next)
        #expect(TransitionInputs.shown(committed: vsync + 0.001, vsync: vsync, next: next) == next)
    }

    /// Every turn's end is kept as the last, short ones too (a tap's turn can be 2 ms).
    @Test func keepsTheLastTurnsEndHoweverShort() {
        var inputs = TransitionInputs()
        inputs.turn(from: 1.0, to: 1.020)
        inputs.turn(from: 1.030, to: 1.031)
        #expect(inputs.lastTurnEnd == 1.031)
        #expect(inputs.turns.count == 1)
    }

    /// The lift is claimed once, and only while it is recent.
    @Test func aLiftIsClaimedOnceWhileRecent() {
        var inputs = TransitionInputs()
        inputs.touchLifted(at: 10)
        #expect(inputs.claim(now: 10.05) == 10)
        #expect(inputs.claim(now: 10.06) == nil)
        inputs.touchLifted(at: 20)
        #expect(inputs.claim(now: 20 + TransitionInputs.inputWindow + 0.01) == nil)
    }

    /// Turns overlapping the window and longer than a frame count; short or outside ones do not.
    @Test func longTurnsInsideTheWindow() {
        var inputs = TransitionInputs()
        inputs.turn(from: 0.000, to: 0.030)   // before the window, overlapping its start
        inputs.turn(from: 0.100, to: 0.110)   // inside, shorter than a frame
        inputs.turn(from: 0.200, to: 0.240)   // inside
        inputs.turn(from: 0.500, to: 0.600)   // after the window
        inputs.turn(from: 0.700, to: 0.701)   // too short to keep
        let turns = inputs.longTurns(from: 0.020, to: 0.400, over: 1.0 / 60)
        #expect(turns.count == 2)
        #expect(inputs.turns.count == 4)
    }

    /// The kept turns are bounded.
    @Test func keepsABoundedNumberOfTurns() {
        var inputs = TransitionInputs()
        for i in 0..<(TransitionInputs.keptTurns + 50) {
            inputs.turn(from: Double(i), to: Double(i) + 0.01)
        }
        #expect(inputs.turns.count == TransitionInputs.keptTurns)
        #expect(inputs.turns.first?.start == 50)
    }
}
