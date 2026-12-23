import Foundation

/// Frame times of one transition (a zoom between page and grid, a grid reflow after a close),
/// from the input that started it to the frame it settles in: the first interval is the start to
/// the first frame the transition draws, the rest are display frame to display frame (a frame the
/// main thread missed shows as a longer interval).
///
/// Times are seconds on the media clock (`CACurrentMediaTime`, the clock `UITouch.timestamp` and
/// `CADisplayLink` use). A frame's time is when it is shown (`targetTimestamp`).
struct ZoomFrameLog: Equatable, Sendable {
    struct Summary: Equatable, Sendable, Codable {
        var toOverview: Bool
        var frames: Int
        var durationMs: Double
        var firstFrameMs: Double
        var worstMs: Double
        /// Intervals longer than a 120 Hz frame (8.3 ms) and a 60 Hz frame
        /// (16.7 ms), each with 0.5 ms of vsync jitter allowed.
        var over8ms: Int
        var over16ms: Int
        var maxFPS: Int
        /// The first frames' intervals (ms, 0.1 ms steps): a zoom that starts at half rate shows
        /// here as 33 ms steps before the curve's frames run at the display's rate.
        var firstMs: [Double] = []
        /// From the tap to the first frame that moves (ms): the frames held still before it
        /// (none since the first step is taken in the call that starts it, `TabZoomDriver`) included.
        var startMs: Double = 0
        /// The moving frames only (after the first one): the longest interval and the intervals
        /// over a 60 Hz frame. A zoom that moves as one motion has none over.
        var motionWorstMs: Double = 0
        var motionOver16ms: Int = 0
        /// What started it: `tap` (a control or a card, from rest), `release` (a pinch or a bar
        /// swipe let go), `newTab`, `close` (a grid card's ✕), `swipeClose`.
        var kind: String = ""
        /// The display's frame interval while it ran (ms): the shortest frame the display link
        /// reported (`targetTimestamp - timestamp`).
        var nominalMs: Double = 0
        /// Missed frames: intervals from the first moving frame to the settle longer than 1.5
        /// nominal frames, and the longest of them (0 when none).
        var missed: Int = 0
        var missedWorstMs: Double = 0
        /// The moving frames' intervals over a 120 Hz frame (information on a 60 Hz display).
        var motionOver8ms: Int = 0
        /// From the input (the touch that lifted, or the call when no touch led to it) to the
        /// first moving frame on screen (ms), the held start included.
        var inputMs: Double = 0
        /// `touch` when a touch's lift started it, `call` otherwise (a programmatic start).
        var inputSource: String = "call"
        /// Reversals mid-flight (a second input turned it), and the longest from such an input
        /// to the next frame on screen (ms).
        var retargets: Int = 0
        var retargetMs: Double = 0
        /// Main-thread run-loop turns longer than one nominal frame between the input and the
        /// settle, the longest (ms), and their sum (ms).
        var longTurns: Int = 0
        var longTurnWorstMs: Double = 0
        var longTurnTotalMs: Double = 0
        /// Frames held still at the start.
        var heldFrames: Int = 0
        /// Where it ended: `page`, `overview`, `grid` (a reflow), or `aborted` (grabbed by a
        /// gesture or cut).
        var endPhase: String = ""
    }

    /// How many leading intervals `Summary.firstMs` keeps.
    static let leading = 8

    static let jitter = 0.0005
    /// A frame interval longer than this many nominal frames is a missed frame.
    static let missFactor = 1.5

    private(set) var intervals: [Double] = []
    private(set) var toOverview = false
    private var last: Double?
    /// The index into `intervals` where the moving frames' intervals start (nil: not moved yet).
    private var motionStart: Int?
    private var kind = ""
    private var began = 0.0
    private var input: Double?
    private var movedAt: Double?
    /// It moved before any frame was logged (its first step was taken in the call): the next
    /// frame logged is its first moving frame.
    private var movesAtNextFrame = false
    private var nominal: Double?
    private var pendingRetarget: Double?
    private var retargets = 0
    private var retargetWorst = 0.0

    var isRunning: Bool { last != nil }
    /// The input time when a touch started it, else the start.
    var windowStart: Double { input ?? began }

    /// Starts a log at `time` (the call that started the transition). `input`: when the touch
    /// that led to it lifted, if one did.
    mutating func begin(at time: Double, toOverview: Bool, kind: String = "", input: Double? = nil) {
        intervals = []
        last = time
        began = time
        motionStart = nil
        movedAt = nil
        movesAtNextFrame = false
        nominal = nil
        pendingRetarget = nil
        retargets = 0
        retargetWorst = 0
        self.input = input.map { min($0, time) }
        self.kind = kind
        self.toOverview = toOverview
    }

    /// The frame just logged is the zoom's first moving frame. Before any frame is logged, the
    /// first frame to come is: a start is never on screen before a frame shows it.
    mutating func moved() {
        guard last != nil, motionStart == nil else { return }
        guard !intervals.isEmpty else {
            movesAtNextFrame = true
            return
        }
        motionStart = intervals.count
        movedAt = last
    }

    /// A second input turned the running transition (`input`: its touch's lift, else now).
    mutating func retargeted(input: Double) {
        guard last != nil else { return }
        retargets += 1
        pendingRetarget = input
    }

    /// A display frame shown at `time`; `nominal` the display's frame interval (0: unknown).
    mutating func frame(at time: Double, nominal: Double = 0) {
        guard let last else { return }
        // A display link's first callback can carry the frame the display showed before the tap
        // (the simulator sends one at once when the screen had been still: 300 ms old, 2026-12-14).
        // It is no frame of this zoom: logged, it read as a first frame of 0 ms and a second of
        // the stale frame's age plus the real wait (421 ms for a real 136).
        guard time > last else { return }
        if nominal > 0 { self.nominal = min(self.nominal ?? nominal, nominal) }
        intervals.append(time - last)
        self.last = time
        if movesAtNextFrame {
            movesAtNextFrame = false
            motionStart = intervals.count
            movedAt = time
        }
        if let pending = pendingRetarget {
            retargetWorst = max(retargetWorst, time - pending)
            pendingRetarget = nil
        }
    }

    /// Ends the log and returns its summary (nil when none was running). `longTurns`: the
    /// main thread's turns (seconds) longer than a frame between `windowStart` and now.
    mutating func end(maxFPS: Int, longTurns: [Double] = [], endPhase: String = "") -> Summary? {
        guard last != nil else { return nil }
        last = nil
        let ms = intervals.map { $0 * 1000 }
        let start = min(ms.count, motionStart ?? 0)
        let motion = ms[start...]
        let nominalMs = (nominal ?? (maxFPS > 0 ? 1.0 / Double(maxFPS) : 1.0 / 60)) * 1000
        let missLimit = nominalMs * Self.missFactor
        let misses = motion.filter { $0 > missLimit }
        let inputMs = movedAt.map { ($0 - (input ?? began)) * 1000 } ?? 0
        let turns = longTurns.map { $0 * 1000 }
        func r(_ v: Double) -> Double { (v * 10).rounded() / 10 }
        return Summary(toOverview: toOverview, frames: ms.count, durationMs: ms.reduce(0, +), firstFrameMs: ms.first ?? 0,
                       worstMs: ms.max() ?? 0,
                       over8ms: intervals.filter { $0 > 1.0 / 120 + Self.jitter }.count,
                       over16ms: intervals.filter { $0 > 1.0 / 60 + Self.jitter }.count,
                       maxFPS: maxFPS, firstMs: ms.prefix(Self.leading).map(r),
                       startMs: ms[..<start].reduce(0, +), motionWorstMs: motion.max() ?? 0,
                       motionOver16ms: motion.filter { $0 > 1000.0 / 60 + Self.jitter * 1000 }.count,
                       kind: kind, nominalMs: r(nominalMs), missed: misses.count, missedWorstMs: r(misses.max() ?? 0),
                       motionOver8ms: motion.filter { $0 > 1000.0 / 120 + Self.jitter * 1000 }.count,
                       inputMs: r(inputMs), inputSource: input == nil ? "call" : "touch",
                       retargets: retargets, retargetMs: r(retargetWorst * 1000),
                       longTurns: turns.count, longTurnWorstMs: r(turns.max() ?? 0), longTurnTotalMs: r(turns.reduce(0, +)),
                       heldFrames: max(0, start - 1), endPhase: endPhase)
    }
}
