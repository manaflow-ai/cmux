#if DEBUG || CMUX_BENCH_HOOKS
import Foundation

/// A gesture's skipped frames, counted as the in-tree benches count them (cmuxterm-hq `rc_skip.py`, `vw_skip.py`): a
/// skipped frame is a display frame in which the pointer moved but the edge or divider did not, after shifting the
/// pointer by the gesture's steady lag (a constant delay is not a skip; a stall is). Here the frame grid is known: the
/// gesture's own display ticks give each vsync, so no phase is guessed.
///
/// - Pointer frames: between two ticks, the pointer (sampled at each tick) moved at least 0.5 pt along the gesture's
///   axes (the axes whose path is at least a quarter of the longer one); the frames from the earlier sample's time to
///   the later one's, each shifted by the lag, are pointer frames, as many as the move covers at 0.5 pt a frame.
/// - Edge frames: the frame in which each committed step reaches glass: its commit (or its resize fence's release, if
///   later) plus one refresh.
/// - Lag: the median of (glass time - the step's pointer event time) over the steps that know their event.
///
/// `cmuxterm-hq tools/perf-recorder/perf_pull.py` computes the same numbers from the jsonl (keep the two in step).
nonisolated struct PerfSkippedFrames {
    private(set) var pointerFrames = 0
    private(set) var skipped = 0
    private(set) var edgeFrames = 0
    private(set) var longestRun = 0
    private(set) var lagMilliseconds: Double?
    private(set) var periodMilliseconds: Double?
    private(set) var ticks = 0

    init(ticks events: [PerfEvent], steps: [PerfSummary.Step]) {
        let ticks = events.sorted { $0.time < $1.time }
        self.ticks = ticks.count
        guard ticks.count >= 2 else { return }
        let periods = ticks.map(\.a).filter { $0 > 0 }.sorted()
        guard !periods.isEmpty else { return }
        let period = periods[periods.count / 2] * 1_000_000
        periodMilliseconds = period / 1_000_000
        let origin = Double(ticks[0].time)
        func frame(_ time: Double) -> Int { Int(((time - origin) / period).rounded(.down)) }
        // When each step reached glass, and its lag behind its pointer event.
        var glass: [Double] = [], lags: [Double] = []
        for step in steps {
            guard let commit = step.commitAt else { continue }
            let shown = Double(max(commit, step.fenceReleasedAt ?? 0)) + period
            glass.append(shown)
            if step.inputMilliseconds >= 0 {
                lags.append(shown - (Double(step.start) - step.inputMilliseconds * 1_000_000))
            }
        }
        lags.sort()
        let lag = lags.isEmpty ? period : lags[lags.count / 2]
        lagMilliseconds = lag / 1_000_000
        let edges = Set(glass.map(frame))
        // The axes the pointer moves the edge along: those whose path is at least a quarter of the longer one.
        var pathX = 0.0, pathY = 0.0
        for index in 1..<ticks.count {
            pathX += abs(ticks[index].b - ticks[index - 1].b)
            pathY += abs(ticks[index].c - ticks[index - 1].c)
        }
        let longer = max(pathX, pathY)
        let useX = pathX >= longer / 4, useY = pathY >= longer / 4
        var moved = Set<Int>()
        for index in 1..<ticks.count {
            let before = ticks[index - 1], after = ticks[index]
            let move = max(useX ? abs(after.b - before.b) : 0, useY ? abs(after.c - before.c) : 0)
            guard move >= 0.5 else { continue }
            let from = frame(Double(before.id) + lag), to = frame(Double(after.id) + lag)
            guard to > from else {
                moved.insert(to)
                continue
            }
            // A gap of several frames (the main thread was busy): the pointer moved through each, at 0.5 pt a frame.
            let frames = min(to - from, max(1, Int(move / 0.5)))
            for offset in 0..<frames { moved.insert(to - offset) }
        }
        guard let low = moved.min(), let high = moved.max() else { return }
        pointerFrames = moved.count
        edgeFrames = edges.filter { $0 >= low && $0 <= high }.count
        var run = 0, previous = Int.min
        for index in moved.sorted() where !edges.contains(index) {
            skipped += 1
            run = previous == index - 1 ? run + 1 : 1
            previous = index
            longestRun = max(longestRun, run)
        }
    }

    func json() -> [String: Any] {
        ["ticks": ticks, "pointer_frames": pointerFrames, "edge_frames": edgeFrames, "skipped": skipped,
         "skipped_per_1000": pointerFrames > 0 ? PerfLine.round3(1_000 * Double(skipped) / Double(pointerFrames)) as Any : NSNull(),
         "longest_skip_run": longestRun, "lag_ms": lagMilliseconds.map { PerfLine.round3($0) as Any } ?? NSNull(),
         "period_ms": periodMilliseconds.map { PerfLine.round3($0) as Any } ?? NSNull()]
    }
}
#endif
