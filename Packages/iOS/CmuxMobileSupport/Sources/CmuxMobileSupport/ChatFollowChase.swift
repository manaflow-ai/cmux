#if canImport(CoreGraphics)
public import CoreGraphics
#else
public import Foundation  // Linux: Foundation declares CGFloat, CGPoint, CGSize and CGRect
#endif
import Foundation

/// How a chat transcript that follows its newest row moves there (I57, I58).
///
/// I58 (Aziz, 2026-12-04: "a lot of the time the gui ui shakes near the bottom"): a chat following
/// its newest row while a reply streamed moved in steps. Each new line, block or row moved the whole
/// transcript up by its height in one frame (20 to 144 pt in the stress fleet's trace), a row that drew
/// shorter moved it back down (4 to 32 pt), and UIKit's own adjustment for a shorter content glided
/// the offset further down under the pin, frame by frame. I57 (Aziz: "jump to bottom must always work
/// animatedly, sometimes it just snaps to the bottom which is unsightly"): Jump to bottom resumed the
/// follow before its own animation, and the follow then snapped the offset to the newest row whenever
/// the content changed under the animation.
///
/// One motion serves both, as the Mac's transcript does (`followChase.ts`; the held room is
/// `roomUnder.ts` `tailHoldFor`, issue 66758 "the transcript keeps shifting up and down"):
/// - The drawn offset chases the newest row's offset on a critically damped spring (no overshoot),
///   written every display frame, so the list lays out the rows each frame shows. Content that grows
///   while it runs moves its target and the chase keeps its speed: a streaming reply rises at the
///   stream's pace instead of a line or a block in one frame.
/// - Rows that draw shorter leave their room under the last row (`Mode.rise` never moves down);
///   growth fills it first, and what is left goes in one glide (`Mode.settle`) once the content has
///   been still for `quietSeconds`.
/// - Jump to bottom is the same chase from where the reader was (`Mode.jump`), so the newest rows
///   arriving while it runs only move where it lands.
///
/// Reduce Motion: the host lands every move at once (no chase).
public struct ChatFollowChase: Sendable, Equatable {
    public enum Mode: Sendable, Equatable {
        /// Following the newest row: moves only toward rows that came in under the stack. A target
        /// above the drawn offset (rows drew shorter) stops it there, holding the room.
        case rise
        /// Gives back held room after the content was still: moves to the target either way.
        case settle
        /// Jump to bottom: moves to the target from wherever the reader was.
        case jump
        /// The person sent a message: the transcript moves to where the message rests (the top of
        /// the view, room for its answer under it: `ChatSendMotion`), either way, however far.
        case send
    }

    /// The follow's spring response, seconds: a line of streamed text rises in about a quarter of a
    /// second, at most 3.5 pt a 60 Hz frame for a 20 pt line.
    public static let riseResponse: Double = 0.22
    /// Held room's glide back down.
    public static let settleResponse: Double = 0.3
    /// Jump to bottom's spring (the 0.4 s spring the jump always had).
    public static let jumpResponse: Double = 0.4
    /// A sent message's scroll (`ChatSendMotion.scrollResponse`).
    public static let sendResponse: Double = ChatSendMotion.scrollResponse
    /// How long the content stays the same height before held room goes, seconds (the Mac's
    /// `HELD_ROOM_QUIET_MS`): past a tool row's swap for its result, short of a turn waiting.
    public static let quietSeconds: Double = 0.6
    /// How long after a chat is first placed on its newest row its rows land at once, seconds: the
    /// list measures the rows of a chat that opens (I36: drawn where it rests from its first frame).
    public static let openSeconds: Double = 0.5
    /// The most the follow trails its target, as a share of the viewport: a block landing further
    /// below (a whole screen of history arriving at once) moves the excess at once.
    public static let maxLagShare: CGFloat = 0.75
    /// The most room the follow holds under the last row, as a share of the viewport: more is rows
    /// above measured again (a reload), not a row drawing shorter, and lands at once.
    public static let maxHoldShare: CGFloat = 0.25
    /// A frame gap longer than this (a hitch) advances the chase as if it were this long, so the
    /// motion goes on from where it was drawn instead of jumping ahead.
    public static let maxFrameSeconds: Double = 1.0 / 30
    /// The most a move's first frame makes up for (`step`'s `late`), seconds.
    public static let maxLateSeconds: Double = 0.1
    /// At rest: within this of the target (points) and slower than `restSpeed` (points a second).
    public static let restDistance: CGFloat = 0.25
    public static let restSpeed: CGFloat = 4

    public private(set) var mode: Mode
    /// The drawn offset's speed, points a second (positive: moving down the content).
    public private(set) var velocity: CGFloat = 0

    public init(mode: Mode) {
        self.mode = mode
    }

    /// The spring's response for this chase's mode, seconds.
    public var response: Double {
        switch mode {
        case .rise: Self.riseResponse
        case .settle: Self.settleResponse
        case .jump: Self.jumpResponse
        case .send: Self.sendResponse
        }
    }

    /// Moves on to `mode` keeping the speed it has (content coming in during a settle rises on).
    public mutating func switchMode(to mode: Mode) {
        self.mode = mode
    }

    /// One display frame of `dt` seconds: the drawn offset `y` moves toward `target`.
    /// - Parameters:
    ///   - maxLag: the most the drawn offset may trail the target after this frame (points); a
    ///     larger trail moves the excess at once. Jump to bottom passes `.infinity`.
    /// - Returns: the offset to draw this frame.
    ///   - late: the move began this long before its first drawn frame (a sent message's rows land a
    ///     frame or two after the tap): the frame is drawn where the move would be by now. Only for the
    ///     first step of a move from rest.
    public mutating func step(from y: CGFloat, toward target: CGFloat, dt: Double, maxLag: CGFloat = .infinity,
                              late: Double = 0) -> CGFloat {
        var x = Double(y - target)
        // A follow never moves down: rows that drew shorter keep their room until it is given back.
        if mode == .rise, x >= 0 {
            velocity = 0
            return y
        }
        if abs(x) > Double(maxLag) { x = x < 0 ? -Double(maxLag) : Double(maxLag) }
        let dt = min(max(dt, 0), Self.maxFrameSeconds) + min(max(late, 0), Self.maxLateSeconds)
        let omega = 2 * Double.pi / response
        // A target that moved back behind the drawn offset (rows measured shorter under a jump) leaves
        // the speed pointing away from it. Carried on, it moved the drawn offset further past the target
        // for a few frames before the spring turned it back: the overshoot this spring exists to avoid.
        // The move starts over from rest there instead.
        let v0 = Double(velocity) * x > 0 ? 0 : Double(velocity)
        let b = v0 + omega * x
        let decay = exp(-omega * dt)
        var next = (x + b * dt) * decay
        var speed = (v0 - omega * b * dt) * decay
        // Never past the target: a target that moved back toward the drawn offset ends the move
        // there instead of carrying the speed through it.
        if next * x < 0 {
            next = 0
            speed = 0
        }
        if abs(next) < Double(Self.restDistance), abs(speed) < Double(Self.restSpeed) {
            next = 0
            speed = 0
        }
        velocity = CGFloat(speed)
        return target + CGFloat(next)
    }

    /// Whether a drawn offset `y` has come to rest at `target`.
    public func isAtRest(_ y: CGFloat, target: CGFloat) -> Bool {
        abs(y - target) < Self.restDistance && abs(velocity) < Self.restSpeed
    }
}

/// What the follow does with the room under the last row (`ChatFollowChase`), from the drawn offset
/// and the newest row's offset: rows that came in under the stack rise into view; room that rows
/// gave back by drawing shorter is held until the content is still.
public enum ChatFollowStep: Sendable, Equatable {
    /// At the newest row.
    case rests
    /// The newest rows are under the stack by this much: the follow rises to them.
    case rises(CGFloat)
    /// The newest row sits this far above the stack: the room is held (no move down).
    case holds(CGFloat)

    /// - Parameters:
    ///   - y: the drawn offset.
    ///   - target: the offset that puts the newest row on the stack.
    public init(y: CGFloat, target: CGFloat) {
        let gap = y - target
        if gap < -ChatFollowChase.restDistance {
            self = .rises(-gap)
        } else if gap > ChatFollowChase.restDistance {
            self = .holds(gap)
        } else {
            self = .rests
        }
    }
}

/// The transcript's own follow motion in a frame, for the DEBUG trace (`ChatBottomPinSource`).
public enum ChatFollowMotion: String, Sendable {
    case none
    /// The follow rises to the newest rows or gives held room back (`ChatFollowChase`).
    case follow
    /// Jump to bottom runs.
    case jump
}

/// Measures the transcript's own motion (`ChatFollowMotion`) frame by frame (DEBUG trace, UI tests).
///
/// The rows' position is read where the reader sees them move: the content's y at the composer's top
/// edge (`ChatBottomPin.contentY`) when a composer shows, so the keyboard carrying the content with
/// the composer is not counted as the follow's own motion.
///
/// - A jump snapped when one frame moved it more than `jumpSnap` and more than `jumpShare` of the
///   whole jump: the old jump landed in one or two frames; the chase spreads it over tens. Its first
///   frame is not judged (a long jump cuts to one screen short of the newest row by design, and the
///   source reports the frames before the cut is drawn as `.none`). It is judged when it ends.
/// - A follow frame snapped when it moved more than `snap`, measured as the mean of it and the frame
///   before: a main thread late for a frame draws two chase steps in the next one (a loaded
///   simulator alternates 33 and 17 ms frames), where a snap moves the rows in one frame among still
///   ones (I58's 20 to 144 pt steps).
public struct ChatFollowStepMeter: Sendable {
    /// The most a follow may move the rows over a frame (the mean of two frames), in points: a 20 pt
    /// line rises under 4 pt a 60 Hz frame, and a 144 pt block under 26 pt.
    public static let snap: CGFloat = 60
    /// The most a jump frame may move them, in points: the jump's spring moves a screen (874 pt) at
    /// most about 84 pt in a 60 Hz frame, where a snap moves all of it.
    public static let jumpSnap: CGFloat = 140
    /// The most of a jump's travel one frame may take: the chase's largest 60 Hz frame takes about a
    /// tenth of it (a fifth when frames take 33 ms).
    public static let jumpShare: CGFloat = 0.4

    /// Jump to bottom runs seen.
    public private(set) var jumps = 0
    /// Frames of the latest jump (a jump that snaps lands in one or two).
    public private(set) var jumpFrames = 0
    /// The largest step of the latest jump, its first frame aside.
    public private(set) var jumpLargest: CGFloat = 0
    /// The latest jump's travel, its first frame aside.
    public private(set) var jumpTravel: CGFloat = 0
    /// Follow frames judged, and the largest step among them.
    public private(set) var followFrames = 0
    public private(set) var followLargest: CGFloat = 0
    /// Frames, follow or jump, that snapped.
    public private(set) var snaps = 0
    /// The latest snaps, `time:step`.
    public private(set) var log: [String] = []
    private var last: (motion: ChatFollowMotion, offset: CGFloat)?
    private var lastFollowStep: CGFloat?
    private var jumpLargestAt: Double = 0

    public init() {}

    /// One drawn frame: the transcript's motion this frame and where its rows are drawn (the content's
    /// y at the composer's top edge, or the offset when no composer shows).
    public mutating func add(time: Double, motion: ChatFollowMotion, offset: CGFloat) {
        defer { last = (motion, offset) }
        if motion != .jump, last?.motion == .jump { judgeJump() }
        guard motion != .none else {
            lastFollowStep = nil
            return
        }
        let previous = last
        if motion == .jump, previous?.motion != .jump {
            jumps += 1
            jumpFrames = 1
            jumpLargest = 0
            jumpTravel = 0
            return
        }
        guard let previous else { return }
        let step = abs(offset - previous.offset)
        switch motion {
        case .jump:
            jumpFrames += 1
            jumpTravel += step
            if step > jumpLargest {
                jumpLargest = step
                jumpLargestAt = time
            }
        case .follow:
            guard previous.motion != .none else { return }
            followFrames += 1
            followLargest = max(followLargest, step)
            let judged = lastFollowStep.map { min(step, (step + $0) / 2) } ?? step
            lastFollowStep = step
            if judged > Self.snap { note(time: time, kind: "f", step: step) }
        case .none:
            return
        }
    }

    /// The latest jump, judged once it ended.
    private mutating func judgeJump() {
        defer { jumpTravel = 0 }
        guard jumpTravel > 0, jumpLargest > Self.jumpSnap, jumpLargest > jumpTravel * Self.jumpShare else { return }
        note(time: jumpLargestAt, kind: "j", step: jumpLargest)
    }

    private mutating func note(time: Double, kind: String, step: CGFloat) {
        snaps += 1
        log.append("\((time * 100).rounded() / 100):\(kind)\(Int(step.rounded()))")
        if log.count > 8 { log.removeFirst(log.count - 8) }
    }
}
