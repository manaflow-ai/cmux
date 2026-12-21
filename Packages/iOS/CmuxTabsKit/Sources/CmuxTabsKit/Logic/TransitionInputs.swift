import Foundation

/// The inputs a transition log is timed from (`ZoomFrameLog`), decided without UIKit: the last
/// touch that lifted and was not yet claimed by a transition, and the main thread's long run-loop
/// turns. Times are seconds on the media clock (`UITouch.timestamp`, `CACurrentMediaTime`).
struct TransitionInputs: Equatable, Sendable {
    /// A touch older than this when a transition starts did not start it.
    static let inputWindow = 1.0
    /// Turns kept (the newest), enough for any transition's window.
    static let keptTurns = 512
    /// Turns shorter than this are not kept (none of them can be longer than a frame).
    static let shortestKept = 0.004

    struct Turn: Equatable, Sendable {
        var start: Double
        var end: Double
        var duration: Double { end - start }
    }

    private(set) var lift: Double?
    private(set) var turns: [Turn] = []
    /// When the last turn ended (after Core Animation's commit in it), however short.
    private(set) var lastTurnEnd: Double?

    /// The time a render server takes from a commit to the frame that shows it, at the least.
    static let renderLead = 0.004

    /// When a commit made in a turn that ended at `committed` is on screen: at the display frame
    /// `vsync` (the display link's `timestamp`) when it came a render's lead before it, else at the
    /// frame after it (`next`, its `targetTimestamp`).
    static func shown(committed: Double, vsync: Double, next: Double) -> Double {
        committed <= vsync - renderLead ? vsync : next
    }

    /// A touch lifted at `time`.
    mutating func touchLifted(at time: Double) { lift = time }

    /// The input that started a transition at `now`: the last touch that lifted within
    /// `inputWindow` and that no transition claimed yet (claimed by this call), else nil (the
    /// transition was started by a call, not a touch).
    mutating func claim(now: Double) -> Double? {
        guard let lift, lift <= now, now - lift <= Self.inputWindow else { return nil }
        self.lift = nil
        return lift
    }

    /// A main run-loop turn ran from `start` to `end`.
    mutating func turn(from start: Double, to end: Double) {
        lastTurnEnd = end
        guard end - start >= Self.shortestKept else { return }
        turns.append(Turn(start: start, end: end))
        if turns.count > Self.keptTurns { turns.removeFirst(turns.count - Self.keptTurns) }
    }

    /// The durations of the turns longer than `over` that ran (in part) between `from` and `to`.
    func longTurns(from: Double, to: Double, over: Double) -> [Double] {
        turns.filter { $0.end > from && $0.start < to && $0.duration > over }.map(\.duration)
    }
}
