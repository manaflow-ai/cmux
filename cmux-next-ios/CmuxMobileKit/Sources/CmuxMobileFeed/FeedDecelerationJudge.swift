// DEBUG only: the shift probe's judge of a decelerating Feed (FeedShiftProbe, FEED-15).
#if DEBUG && os(iOS)
import CoreFoundation
import CoreGraphics

/// Each decelerating frame's move against UIKit's deceleration (``FeedShiftProbe``). Pure: the probe
/// feeds it what a frame saw, so a run's frames replay in a test (``FeedShiftProbeStallTests``).
///
/// Deceleration is smooth and one-way (UIKit slows it by `decelerationRate` each millisecond): a frame
/// that moves back against it (at any speed, the tail too), drops below half the last frame's speed, or
/// moves 2 pt more than its speed gives once the list looks still (under `stillSpeed`) is a jump
/// against the deceleration. A stall is not a jump: a decelerating frame at least `stallFrames` display
/// intervals long, in which the list did nothing (no apply, no correction), is judged with the frame
/// after it, as one span (its move and its time added). A held main thread can only delay the
/// deceleration's motion, never add to it, so over such a span a move back or a move 2 pt past what
/// the speed gives is a jump, as in any frame, and falling short of the speed is the stall's.
struct FeedDecelerationJudge {
    /// Under this speed (pt/s: a point a frame at 60 Hz) the list looks still.
    static let stillSpeed: CGFloat = 60
    /// A frame this many display intervals long or longer is a stall (two frames or more dropped).
    static let stallFrames: Double = 3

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

    /// The last decelerating frames all moved under `stillSpeed`: the list looks still.
    var calm: Bool { recentSpeeds.count >= 2 && recentSpeeds.allSatisfy { abs($0) < Self.stillSpeed } }

    /// A scroll callback while decelerating credited the scroll with `move` (pt), at `time`.
    mutating func step(_ move: CGFloat, at time: CFTimeInterval) {
        self.move += move
    }

    /// A display frame at `now`; the last frame was at `previousFrame` (0: none), `nominal` the display's
    /// interval. `decelerating`: UIKit decelerates and no finger is down. `listActed`: the list applied,
    /// re-measured or corrected the offset since the last frame. `moved`: that, or anything else but UIKit's
    /// step moved the list since the last frame (an offset set that is not the step, a content height
    /// change); not read yet. `dragDirection`: the way the last drag moved the offset (+1, -1, 0).
    mutating func frame(at now: CFTimeInterval, previousFrame: CFTimeInterval, nominal: CFTimeInterval,
                        decelerating: Bool, listActed: Bool, moved: Bool, dragDirection: CGFloat) -> Verdict {
        // A stall's move is judged with the next frame's (``stallFrames``).
        var carried = false
        defer { if !carried { move = 0 } }
        guard decelerating else {
            last = nil
            stallSpan = false
            direction = 0
            recentSpeeds = []
            return Verdict()
        }
        let move = self.move
        // Which way it goes: the drag's way (a fling carries on), else its first move's.
        if direction == 0 { direction = dragDirection != 0 ? dragDirection : abs(move) > 0.5 ? (move > 0 ? 1 : -1) : 0 }
        let wasCalm = calm
        var verdict = Verdict(move: move)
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
            // Per second, so a long frame (two intervals' move in one) is not taken for a jump.
            let dt = now - previous.at
            let v = move / CGFloat(dt)
            verdict.seconds = dt
            verdict.velocity = v
            verdict.previousVelocity = previous.velocity
            verdict.against = Self.against(move: move, seconds: dt, previousVelocity: previous.velocity,
                                           direction: direction, calm: wasCalm, stall: span)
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
