#if canImport(CoreGraphics)
import CoreGraphics
#else
import Foundation  // Linux: Foundation declares CGFloat, CGPoint, CGSize and CGRect
#endif
import Testing
@testable import CmuxMobileSupport

/// `ChatSendMotion` (Aziz, 2026-12-11, with a 60 Hz recording of ChatGPT sending three messages: "make
/// sure the animation matches it perfectly in duration, curve, and everything"): the curves are held
/// to what the recording measured, frame by frame.
struct ChatSendMotionTests {
    /// The third send of the recording ("love y xoxo"), every frame its text was tracked cleanly:
    /// (60 Hz frames after the last still frame, share of the way across, share of the way up).
    /// The first moved frame is drawn a part of a frame after the tap, so the samples are compared
    /// at the offset that fits them best, within one frame.
    private static let recorded: [(frame: Double, across: Double, up: Double)] = [
        (1, 0.1845, 0.0150), (2, 0.3926, 0.0675), (3, 0.5579, 0.1483), (4, 0.7008, 0.2625), (5, 0.7998, 0.3808),
        (6, 0.8673, 0.4892), (7, 0.9145, 0.5917), (8, 0.9438, 0.6708), (11, 0.9820, 0.8258), (12, 0.9876, 0.8567),
        (13, 0.9910, 0.8825), (14, 0.9944, 0.9025), (16, 0.9966, 0.9333), (18, 0.9989, 0.9542), (20, 0.9989, 0.9683),
        (24, 1.0, 0.9867), (28, 1.0, 0.9958), (33, 1.0, 1.0),
    ]
    /// The message's travel in that send, points: 889 px across and 1,200 px up at 3 px a point.
    private static let travel = CGSize(width: 889.0 / 3, height: 1200.0 / 3)

    /// The largest distance between the curve and the recording over its frames, points, at the
    /// sub-frame offset (0 to one frame) that fits best.
    private static func deviation(_ easing: ChatSendMotion.Easing, _ share: KeyPath<(frame: Double, across: Double, up: Double), Double>,
                                  travel: Double) -> Double {
        var best = Double.infinity
        for step in 0...32 {
            let offset = Double(step) / 32 / 60
            let worst = recorded.map { abs(easing.progress(at: $0.frame / 60 - offset) - $0[keyPath: share]) * travel }.max() ?? 0
            best = min(best, worst)
        }
        return best
    }

    @Test func theFlightAcrossIsTheRecordedCurve() {
        let off = Self.deviation(ChatSendMotion.flightX, \.across, travel: Self.travel.width)
        #expect(off < 2.5, "across: \(off) pt from the recording at its worst frame")
    }

    @Test func theFlightUpIsTheRecordedCurve() {
        // The flight's fastest frames move 46 pt: 6.5 pt is a seventh of a frame.
        let off = Self.deviation(ChatSendMotion.flightY, \.up, travel: Self.travel.height)
        #expect(off < 6.5, "up: \(off) pt from the recording at its worst frame")
    }

    @Test func itLeavesSidewaysAndArrivesFromBelow() {
        // A tenth of a second in: most of the way across, under a third of the way up.
        #expect(ChatSendMotion.flightX.progress(at: 0.1) > 0.85)
        #expect(ChatSendMotion.flightY.progress(at: 0.1) < 0.6)
        let start = CGPoint(x: 40, y: 560), end = CGPoint(x: 340, y: 160)
        let early = ChatSendMotion.position(at: 0.05, from: start, to: end)
        #expect(early.x > 190 && early.y > 470, "\(early)")
        #expect(ChatSendMotion.position(at: 0, from: start, to: end) == start)
        #expect(ChatSendMotion.position(at: ChatSendMotion.flightSeconds, from: start, to: end) == end)
        #expect(ChatSendMotion.position(at: 5, from: start, to: end) == end)
    }

    @Test func everyCurveStartsAtRestEndsExactlyAndNeverGoesBack() {
        for easing in [ChatSendMotion.flightX, ChatSendMotion.flightY, ChatSendMotion.bubbleFade] {
            #expect(easing.progress(at: -1) == 0)
            #expect(easing.progress(at: easing.delay) == 0)
            #expect(easing.progress(at: easing.end) == 1)
            #expect(easing.progress(at: easing.end + 1) == 1)
            var last = 0.0
            for step in 0...600 {
                let now = easing.progress(at: easing.delay + easing.duration * Double(step) / 600)
                #expect(now >= last - 1e-6, "back at step \(step): \(now) after \(last)")
                // The flight never passes where the message rests by more than a hair.
                #expect(now <= 1.002, "past the end at step \(step): \(now)")
                last = now
            }
        }
    }

    @Test func theBubbleFadesInAfterTheTextHasLeft() {
        // The recording's bubble was still clear four frames in and three quarters there at 0.2 s.
        #expect(ChatSendMotion.bubbleFade.progress(at: 0.06) == 0)
        let at200 = ChatSendMotion.bubbleFade.progress(at: 0.2)
        #expect(at200 > 0.6 && at200 < 0.85, "\(at200)")
        #expect(ChatSendMotion.flightSeconds < 0.53)
    }

    @Test func theRoomUnderASentMessageLetsItRestUnderTheHeader() {
        // A one-line message and its working row (90 pt) in a 600 pt view: the rest is room.
        #expect(ChatSendMotion.room(viewport: 600, turn: 90) == 600 - ChatSendMotion.restGap - 90)
        // The room shrinks by what the turn grows: the content keeps its height, nothing moves.
        let before = 90 + ChatSendMotion.room(viewport: 600, turn: 90)
        let after = 340 + ChatSendMotion.room(viewport: 600, turn: 340)
        #expect(before == after)
        // A turn taller than the view has no room: the chat follows its newest row as before.
        #expect(ChatSendMotion.room(viewport: 600, turn: 700) == 0)
    }

    @Test func theSendScrollIsTheRecordedSpring() {
        // The recording's older turns, third send: 171 pt up, critically damped at 0.303 s. Shares of
        // the way at 60 Hz frames 2, 4, 6, 8, 12 and 20 after the tap.
        let recorded: [(Int, Double)] = [(2, 0.125), (4, 0.372), (6, 0.591), (8, 0.749), (12, 0.914), (20, 0.992)]
        var chase = ChatFollowChase(mode: .send)
        var y: CGFloat = 0
        var path: [CGFloat] = [0]
        // The recording's first moved frame is drawn 13 ms after the spring begins (3.7 ms short of a frame).
        for frame in 1...60 {
            y = chase.step(from: y, toward: 171, dt: frame == 1 ? 1.0 / 60 - 0.0037 : 1.0 / 60)
            path.append(y)
        }
        for (frame, share) in recorded {
            let drawn = Double(path[frame]) / 171
            #expect(abs(drawn - share) < 0.02, "frame \(frame): \(drawn) against the recording's \(share)")
        }
        #expect(path.last == 171)
        #expect(zip(path, path.dropFirst()).allSatisfy { $0 <= $1 }, "no overshoot, never back")
    }

    @Test func theSendScrollGoesEitherWayHoweverFar() {
        // Down the content from a reader scrolled far up, with no cap on how far it trails.
        var down = ChatFollowChase(mode: .send)
        let first = down.step(from: 0, toward: 4000, dt: 1.0 / 60, maxLag: .infinity)
        #expect(first > 0 && first < 400, "the first frame moves part of the way: \(first)")
        // Up the content (the newest turn rests above where the reader was).
        var up = ChatFollowChase(mode: .send)
        var y: CGFloat = 300
        for _ in 0..<120 { y = up.step(from: y, toward: 100, dt: 1.0 / 60) }
        #expect(y == 100)
    }

    @Test func aSendScrollThatStartsLateIsDrawnWhereItWouldBe() {
        // The message's row is laid out two frames after the tap: the scroll's first frame is drawn
        // where a scroll begun at the tap would be by then.
        var onTime = ChatFollowChase(mode: .send)
        var y: CGFloat = 0
        for _ in 0..<3 { y = onTime.step(from: y, toward: 171, dt: 1.0 / 60) }
        var late = ChatFollowChase(mode: .send)
        let caughtUp = late.step(from: 0, toward: 171, dt: 1.0 / 60, late: 2.0 / 60)
        #expect(abs(caughtUp - y) < 0.01, "\(caughtUp) against \(y)")
        // Never more than a tenth of a second made up for.
        var veryLate = ChatFollowChase(mode: .send)
        #expect(veryLate.step(from: 0, toward: 171, dt: 1.0 / 60, late: 5) < 171 * 0.75)
    }
}
