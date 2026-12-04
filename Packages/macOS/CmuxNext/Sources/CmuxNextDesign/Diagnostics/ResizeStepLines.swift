import CmuxNextCompat
import Darwin
import Dispatch
import Foundation
import os

/// The live-resize log's lines (``ResizeStepLog``), written to the unified log off the main thread.
///
/// A `log stream` client makes each debug line a write the logging daemon has to take. On a loaded Mac the daemon
/// falls behind, and a write then waits for it: a resize bench measured the main thread spending most of a long step
/// inside its own step-log calls, about 20 ms a call, so every streamed run measured the logging as well as the app.
/// Now the main thread only queues a line's fields (its `detail` text is still built there; the line itself is
/// formatted and written here), and one serial queue writes the lines in order. A line that waits keeps its own time:
/// each one ends in ` at=<ticks>`, its `mach_continuous_time` when the main thread queued it (the clock `log stream`
/// gives as `machTimestamp`), which a reader takes as the line's time.
///
/// At most ``capacity`` lines wait to be taken (and one batch of as many can be in the writer's hands, so at most twice
/// that is held). Past that a line is dropped and counted; the dropped lines all came after the batch then waiting,
/// so right after that batch the writer says how many went and which steps they spanned
/// (`log_dropped lines=<n> first_step=<s> last_step=<s> first_at=<ticks> at=<ticks>`, `at` the last one's). Queuing
/// waits at most for the writer's O(1) swap of the batch: the lock is held only to append one line or to take them all.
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

        /// The log line: `<kind> step=<n> <phase> ms=<ms>[ detail] at=<ticks>`.
        var text: String {
            "\(kind) step=\(step) \(phase) ms=\(String(format: "%.3f", ms))\(detail) at=\(at)"
        }
    }

    /// The lines dropped since the last batch was taken: how many, and the first and last one's step and time.
    nonisolated struct Dropped: Sendable {
        var lines = 0
        var firstStep: UInt64 = 0
        var firstAt: UInt64 = 0
        var lastStep: UInt64 = 0
        var lastAt: UInt64 = 0

        var text: String {
            "log_dropped lines=\(lines) first_step=\(firstStep) last_step=\(lastStep) first_at=\(firstAt) at=\(lastAt)"
        }

        mutating func count(_ line: Line) {
            if lines == 0 { (firstStep, firstAt) = (line.step, line.at) }
            (lastStep, lastAt) = (line.step, line.at)
            lines += 1
        }
    }

    private nonisolated struct Queued: Sendable {
        var lines: [Line] = []
        var dropped = Dropped()
        /// A drain is scheduled or running: the next line rides on it.
        var draining = false
    }

    /// Lines waiting at most, by default: about 7 s of a window drag's lines (about 1,200 a second).
    static let defaultCapacity = 8_192

    let capacity: Int
    private let queued = Mutex(Queued())
    private let writer = DispatchQueue(label: "com.cmuxterm.next.live-resize-log", qos: .utility)
    private let sink: @Sendable (String) -> Void

    /// - Parameters:
    ///   - capacity: Lines waiting at most before one is dropped (at least 1: a queue that held none would drop every
    ///     line unreported).
    ///   - sink: Writes one line.
    init(capacity: Int, sink: @escaping @Sendable (String) -> Void) {
        self.capacity = max(1, capacity)
        self.sink = sink
    }

    /// The lines written as `logger`'s debug messages, with ``defaultCapacity`` or a bench's own (``benchCapacity``).
    static func logging(to logger: Logger) -> ResizeStepLines {
        ResizeStepLines(capacity: benchCapacity ?? defaultCapacity) { text in
            logger.debug("\(text, privacy: .public)")
        }
    }

    /// DEBUG and bench builds: `CMUX_NEXT_RESIZE_LOG_CAPACITY` (a positive line count) sets a small queue, so a
    /// streamed drag on a loaded Mac shows its drops and their `log_dropped` marker; nil otherwise, and in Release.
    static var benchCapacity: Int? {
        #if DEBUG || CMUX_BENCH_HOOKS
        guard let value = ProcessInfo.processInfo.environment["CMUX_NEXT_RESIZE_LOG_CAPACITY"].flatMap(Int.init),
              value > 0 else { return nil }
        return value
        #else
        return nil
        #endif
    }

    /// Queues one line, stamped now. Returns at once: the write happens on the writer queue.
    func post(kind: String, step: UInt64, phase: String, ms: Double, detail: String) {
        let line = Line(kind: kind, step: step, phase: phase, ms: ms, detail: detail, at: mach_continuous_time())
        let schedule = queued.withLock { state -> Bool in
            guard state.lines.count < capacity else {
                state.dropped.count(line)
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
    /// of its own. Each batch's drops follow it: they all came after the lines it holds.
    private func drain() {
        while let batch = take() {
            for line in batch.lines { sink(line.text) }
            if batch.dropped.lines > 0 { sink(batch.dropped.text) }
        }
    }

    /// The queued lines and the drops since the last batch, or nil with the drain marked over when none is left (in the
    /// same lock, so a line queued after it schedules a new drain).
    private func take() -> (lines: [Line], dropped: Dropped)? {
        queued.withLock { state -> (lines: [Line], dropped: Dropped)? in
            guard !state.lines.isEmpty else {
                state.draining = false
                return nil
            }
            let taken = (lines: state.lines, dropped: state.dropped)
            state.lines = []
            state.dropped = Dropped()
            return taken
        }
    }
}
