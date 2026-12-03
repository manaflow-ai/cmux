// DEBUG only: the shift probe's judge of a decelerating Feed (FeedShiftProbe, FEED-15).
#if DEBUG && os(iOS)
import CoreFoundation
import CoreGraphics

/// Each decelerating frame's move against UIKit's deceleration (``FeedShiftProbe``). Pure: the probe
/// feeds it what a frame saw, so a run's frames replay in a test (``FeedShiftProbeStallTests``).
///
/// What it is for: a deceleration that undoes something the list did (its correction of the offset, an
/// apply, a content height change) reads as the scroll's own move, so the read row's on-screen check
/// sees no shift. Deceleration is smooth and one-way (UIKit slows it by `decelerationRate` each
/// millisecond): a frame that moves back against it (at any speed, the tail too), drops below half the
/// last frame's speed, or moves 2 pt more than its speed gives once the list looks still (under
/// `stillSpeed`) is a jump against the deceleration.
///
/// Only after something moved the list: a frame is judged so only when something other than UIKit's
/// deceleration step moved the list in it or in the `movedFrames` frames before it (the list applied,
/// re-measured or corrected the offset, an offset set that is not the step, a content height change).
/// UIKit's step alone moves every row with the content, so the read row's own check judges it; what the
/// step's speed does then is UIKit's clock, not a shift. runE 86379e81 (RestAfterFling, 20 flings) failed
/// on 6 such frames and runD c436a380 on 1, each with the row moving with the scroll and no correction or
/// other set in the motion log: UIKit's step made up a missed vsync (11.3 = 2 x 5.7) and was judged in a
/// 17 ms frame, so the next ordinary step read as a drop below half; or the step came 40 ms after the last
/// and moved one interval's worth (88.87). The window covers the step that undoes a correction either
/// way UIKit's step and the probe's frame fall in a display cycle: judged in the frame after the
/// correction, or the one after that.
///
/// Timed by UIKit's steps: each step's move is timed from UIKit's previous step, not from the probe's
/// last frame, since the probe's frame can run before UIKit's step in a cycle and judge a move in the
/// frame after the one it was made in (runD 87.87: UIKit's first step, +34.0, 36 ms after the lift, read
/// as 2000 pt/s in the 17 ms frame after it). The deceleration's first step has no step before it:
/// UIKit times it from a start the probe does not see (runE 177.546: +12.0, 4 ms after the pan ended),
/// so its speed is no reference and its frame is not judged against the deceleration.
///
/// A stall is not a jump: a decelerating frame at least `stallFrames` display intervals long, in which
/// the list did nothing (no apply, no correction), is judged with the frame after it, as one span (its
/// move and its time added). A held main thread can only delay the deceleration's motion, never add to
/// it, so over such a span a move back or a move 2 pt past what the speed gives is a jump, as in any
/// frame, and falling short of the speed is the stall's.
struct FeedDecelerationJudge {
    /// Under this speed (pt/s: a point a frame at 60 Hz) the list looks still.
    static let stillSpeed: CGFloat = 60
    /// A frame this many display intervals long or longer is a stall (two frames or more dropped).
    static let stallFrames: Double = 3
    /// A frame is judged against the deceleration when something other than UIKit's step moved the list
    /// in it or in this many frames before it.
    static let movedFrames = 2

    /// What a frame read.
    struct Verdict: Equatable {
        /// The frame's move against the deceleration; nil when it is none.
        var against: CGFloat?
        /// The scroll's move the frame judged (pt).
        var move: CGFloat = 0
        /// The time the move was judged over, the speed it read (pt/s) and the speed it was judged against;
        /// nil when the frame was not judged (the deceleration's first frame, a stall, or none).
        var seconds: CFTimeInterval?
        var velocity: CGFloat?
        var previousVelocity: CGFloat?
        /// The frame was a stall (its length), judged with the next; and what it read alone (a size, or nil).
        var stall: CFTimeInterval?
        var alone: CGFloat?
        /// Something other than UIKit's step moved the list in this frame or the `movedFrames` before it:
        /// the frame was judged against the deceleration.
        var gated = false
        /// What the frame was judged with, so it can be judged again on what the reader saw
        /// (``seenAgainst(rowScroll:)``): the deceleration's way, whether the list looked still, and whether
        /// the span held a stall.
        var direction: CGFloat = 0
        var calm = false
        var span = false

        /// The frame judged again on the read row's own move on screen (`rowScroll`: the row's move as an offset
        /// move, the negative of its on-screen move), not the scroll's: what the reader saw go against the
        /// deceleration, else nil. Only a move back, or once the list looks still a move 2 pt past its speed,
        /// counts, and only past half a point: a frame that only ran slower than the last (UIKit's clock, a
        /// short frame, a dropped one) moved no row against the reader. Used once PagedList reports its own
        /// moves of the offset (`PagedListProbe.offsetCorrected`, I8-10): then a correction a step undoes shows
        /// as the row's own move.
        func seenAgainst(rowScroll: CGFloat) -> CGFloat? {
            guard against != nil, let seconds else { return nil }
            let given = (previousVelocity ?? 0) * CGFloat(seconds)
            let reversed = direction != 0 && rowScroll * direction < -0.5
            let jumped = calm && (span ? abs(rowScroll) - abs(given) > 2 : abs(rowScroll - given) > 2)
            guard reversed || jumped else { return nil }
            let seen = reversed ? abs(rowScroll) : abs(rowScroll - given)
            return seen > 0.5 ? seen : nil
        }
    }

    /// The scroll's move since the last judged frame (a stall's is carried into the next).
    private var move: CGFloat = 0
    private var last: (move: CGFloat, at: CFTimeInterval, velocity: CGFloat?)?
    /// The way this deceleration moves the offset (+1, -1; 0 until known).
    private var direction: CGFloat = 0
    /// The last decelerating frames' speeds (pt/s), newest last, at most 3.
    private var recentSpeeds: [CGFloat] = []
    /// The span being judged holds a stall (its move and time carried into this frame's).
    private var stallSpan = false
    /// UIKit's steps since the last judged frame: how many, the time they took (each from the step
    /// before it), and whether one had no step before it (the deceleration's first: its time unknown).
    private var steps = 0
    private var stepTime: CFTimeInterval = 0
    private var untimed = false
    private var lastStepAt: CFTimeInterval?
    /// Frames since something other than UIKit's step moved the list (nil: nothing has yet).
    private var sinceMoved: Int?

    /// The last decelerating frames all moved under `stillSpeed`: the list looks still.
    var calm: Bool { recentSpeeds.count >= 2 && recentSpeeds.allSatisfy { abs($0) < Self.stillSpeed } }

    /// UIKit's deceleration step moved the offset by `move` (pt), at `time` (``FeedShiftProbe/isDecelerationStep(_:)``).
    mutating func step(_ move: CGFloat, at time: CFTimeInterval) {
        self.move += move
        steps += 1
        if let lastStepAt, time > lastStepAt { stepTime += time - lastStepAt } else { untimed = true }
        lastStepAt = time
    }

    /// A display frame at `now`; the last frame was at `previousFrame` (0: none), `nominal` the display's
    /// interval. `decelerating`: UIKit decelerates and no finger is down. `listActed`: the list applied,
    /// re-measured or corrected the offset since the last frame. `moved`: that, or anything else but UIKit's
    /// step moved the list since the last frame (an offset set that is not the step, a content height
    /// change). `dragDirection`: the way the last drag moved the offset (+1, -1, 0).
    mutating func frame(at now: CFTimeInterval, previousFrame: CFTimeInterval, nominal: CFTimeInterval,
                        decelerating: Bool, listActed: Bool, moved: Bool, dragDirection: CGFloat) -> Verdict {
        sinceMoved = moved ? 0 : sinceMoved.map { $0 + 1 }
        // A stall's move is judged with the next frame's (``stallFrames``).
        var carried = false
        defer {
            if !carried {
                move = 0
                steps = 0
                stepTime = 0
                untimed = false
            }
        }
        guard decelerating else {
            last = nil
            stallSpan = false
            direction = 0
            recentSpeeds = []
            lastStepAt = nil
            return Verdict()
        }
        let move = self.move
        // Which way it goes: the drag's way (a fling carries on), else its first move's.
        if direction == 0 { direction = dragDirection != 0 ? dragDirection : abs(move) > 0.5 ? (move > 0 ? 1 : -1) : 0 }
        let wasCalm = calm
        var verdict = Verdict(move: move)
        verdict.direction = direction
        verdict.calm = wasCalm
        if let previous = last, now > previous.at {
            // This frame's own length (the span below may include a stall before it).
            let length = now - previousFrame
            if previousFrame > 0, length >= Self.stallFrames * nominal, !listActed {
                // What the frame alone read as before stalls were told apart, so a run shows both.
                verdict.stall = length
                verdict.previousVelocity = previous.velocity
                verdict.alone = Self.against(move: move, seconds: now - previous.at, previousVelocity: previous.velocity,
                                             direction: direction, calm: wasCalm, stall: false)
                carried = true
                stallSpan = true
                return verdict
            }
            let span = stallSpan
            stallSpan = false
            // Per second, so a long frame (two intervals' move in one) is not taken for a jump: over the
            // time UIKit's steps took, else (no step moved it) over the frames since the last judged one.
            let dt = steps > 0 && stepTime > 0 ? stepTime : now - previous.at
            verdict.seconds = dt
            verdict.previousVelocity = previous.velocity
            // The deceleration's first step: its time, and so its speed, is UIKit's alone.
            if !untimed {
                verdict.velocity = move / CGFloat(dt)
                if let sinceMoved, sinceMoved <= Self.movedFrames {
                    verdict.gated = true
                    verdict.span = span
                    verdict.against = Self.against(move: move, seconds: dt, previousVelocity: previous.velocity,
                                                   direction: direction, calm: wasCalm, stall: span)
                }
            }
        }
        if let velocity = verdict.velocity {
            recentSpeeds.append(velocity)
            if recentSpeeds.count > 3 { recentSpeeds.removeFirst() }
        }
        last = (move, now, verdict.velocity)
        return verdict
    }

    /// A decelerating frame's move (or a span with a stall in it, ``stallFrames``) against the
    /// deceleration, else nil: a move back at any speed, a drop below half the last frame's speed, or,
    /// once the list looks still (`calm`), a move 2 pt off what that speed gives over `seconds`. Over a
    /// span with a stall only a move back or 2 pt past the speed counts: a held main thread delays the
    /// deceleration's motion, never adds to it.
    static func against(move: CGFloat, seconds: CFTimeInterval, previousVelocity: CGFloat?, direction: CGFloat,
                        calm: Bool, stall: Bool) -> CGFloat? {
        let velocity = move / CGFloat(seconds)
        let given = (previousVelocity ?? 0) * CGFloat(seconds)
        let reversed = direction != 0 && move * direction < -0.5
        let dropped = !stall && (previousVelocity.map { abs($0) > 240 && abs(velocity) < abs($0) * 0.5 } ?? false)
        let jumped = calm && (stall ? abs(move) - abs(given) > 2 : abs(move - given) > 2)
        return reversed || dropped || jumped ? abs(move - given) : nil
    }
}
#endif
