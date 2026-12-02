import Darwin
import Dispatch
import os

/// The live-resize log's lines (``ResizeStepLog``), written to the unified log off the main thread.
///
/// A `log stream` client makes each debug line a write the logging daemon has to take. On a loaded Mac the daemon
/// falls behind, and a write then waits for it: the main thread's own log calls took 20 ms and more in a step (f4m on
/// the other Mac, 2026-12-02: 55 of a 108 ms step), so every streamed run measured the rig as well as the app, and
/// NIGHTLY, which streams nothing, did not pay it. Now the main thread only queues a line's fields (no formatting, no
/// write), and one serial queue writes them in order. A line that waits there keeps its own time: each one ends in
/// ` at=<ticks>`, its `mach_continuous_time` when the main thread queued it (the clock `log stream` gives as
/// `machTimestamp`), which a reader takes as the line's time.
///
/// The queue holds at most ``capacity`` lines. Past that, a line is dropped and counted, and the next write says how
/// many went (`log_dropped lines=<n>`), so a reader sees a hole rather than a short step. Queuing never waits on the
/// writer: the lock is held only to append a line or to take the whole batch.
nonisolated final class ResizeStepLines: Sendable {
    /// One line's fields, as ``ResizeStepLog/log(_:_:_:step:detail:)`` had them.
    nonisolated struct Line: Sendable {
        let kind: String
        let step: UInt64
        let phase: String
        let ms: Double
        let detail: String
        /// `mach_continuous_time()` when it was queued.
        let at: UInt64
    }

    private nonisolated struct Queued: Sendable {
        var lines: [Line] = []
        var dropped = 0
        /// A drain is scheduled or running: the next line rides on it.
        var draining = false
    }

    /// Lines waiting at most: about 7 s of a window drag's lines (about 1,200 a second).
    static let capacity = 8_192

    private let logger: Logger
    private let queued = OSAllocatedUnfairLock(initialState: Queued())
    private let writer = DispatchQueue(label: "com.cmuxterm.next.live-resize-log", qos: .utility)

    init(logger: Logger) {
        self.logger = logger
    }

    /// Queues one line, stamped now. Returns at once: the write happens on the writer queue.
    func post(kind: String, step: UInt64, phase: String, ms: Double, detail: String) {
        let line = Line(kind: kind, step: step, phase: phase, ms: ms, detail: detail, at: mach_continuous_time())
        let schedule = queued.withLock { state -> Bool in
            guard state.lines.count < Self.capacity else {
                state.dropped += 1
                return false
            }
            state.lines.append(line)
            guard !state.draining else { return false }
            state.draining = true
            return true
        }
        if schedule { writer.async { self.drain() } }
    }

    /// Writes every queued line, oldest first, until none is left; the next line queued after that schedules a drain
    /// of its own.
    private func drain() {
        while true {
            let (lines, dropped) = queued.withLock { state -> ([Line], Int) in
                guard !state.lines.isEmpty else {
                    state.draining = false
                    return ([], 0)
                }
                let taken = (state.lines, state.dropped)
                state.lines = []
                state.dropped = 0
                return taken
            }
            guard !lines.isEmpty else { return }
            if dropped > 0 { logger.debug("log_dropped lines=\(dropped, privacy: .public)") }
            for line in lines {
                logger.debug("\(line.kind, privacy: .public) step=\(line.step, privacy: .public) \(line.phase, privacy: .public) ms=\(line.ms, format: .fixed(precision: 3), privacy: .public)\(line.detail, privacy: .public) at=\(line.at, privacy: .public)")
            }
        }
    }
}
