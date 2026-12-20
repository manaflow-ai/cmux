// How `run` times a plan's steps (Tests/PacingTests.swift). Each event costs the phone round trip (about 30-45 ms over
// the cable, the first one more), so sleeping a step's whole `after_ms` after it made a gesture last the plan plus the
// cost of every event: a flick planned at 650 ms took 2.2 s. Step i is due `start + sum(after_ms before i)`; the
// helper sleeps only what is left until then, never a negative time, so a run lasts max(plan, event cost).

/// The due times of one run, in ms from its start.
struct Pacing {
    /// When the next step is due, from the run's start.
    private(set) var dueMs: Double = 0

    /// After a step: adds its wait to the schedule and answers how long to sleep now, `elapsedMs` after the start.
    mutating func sleepMs(after waitMs: Double, elapsedMs: Double) -> Double {
        dueMs += max(waitMs, 0)
        return max(dueMs - elapsedMs, 0)
    }

    /// Whether a touch event flushes the phone's input queue (`sendBarrier`) behind it: a finger's down and up, and
    /// the last step of a run, always; a move only when the plan holds still after it (a wait of at least
    /// `holdMs`), so a pause or a hold reaches the phone before the pause starts. Phases: 0 down, 1 move, 2 up.
    static func barrier(phase: Int32, isLast: Bool, waitMs: Double, holdMs: Double = 40) -> Bool {
        phase != 1 || isLast || waitMs >= holdMs
    }
}
