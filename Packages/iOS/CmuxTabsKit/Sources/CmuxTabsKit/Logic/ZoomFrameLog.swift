import Foundation

/// Frame times of one tap-started zoom, from the tap to the frame it settles
/// in: the first interval is the tap to the first frame the zoom draws, the
/// rest are display frame to display frame (a frame the main thread missed
/// shows as a longer interval).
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
        /// (`ZoomStartHold`) included.
        var startMs: Double = 0
        /// The moving frames only (after the first one): the longest interval and the intervals
        /// over a 60 Hz frame. A zoom that moves as one motion has none over.
        var motionWorstMs: Double = 0
        var motionOver16ms: Int = 0
    }

    /// How many leading intervals `Summary.firstMs` keeps.
    static let leading = 8

    static let jitter = 0.0005

    private(set) var intervals: [Double] = []
    private(set) var toOverview = false
    private var last: Double?
    /// The index into `intervals` where the moving frames' intervals start (nil: not moved yet).
    private var motionStart: Int?

    var isRunning: Bool { last != nil }

    mutating func begin(at time: Double, toOverview: Bool) {
        intervals = []
        last = time
        motionStart = nil
        self.toOverview = toOverview
    }

    /// The frame just logged is the zoom's first moving frame.
    mutating func moved() {
        guard last != nil, motionStart == nil else { return }
        motionStart = intervals.count
    }

    mutating func frame(at time: Double) {
        guard let last else { return }
        // A display link's first callback can carry the frame the display showed before the tap
        // (the simulator sends one at once when the screen had been still: 300 ms old, 2026-12-14).
        // It is no frame of this zoom: logged, it read as a first frame of 0 ms and a second of
        // the stale frame's age plus the real wait (421 ms for a real 136).
        guard time > last else { return }
        intervals.append(time - last)
        self.last = time
    }

    /// Ends the log and returns its summary (nil when none was running).
    mutating func end(maxFPS: Int) -> Summary? {
        guard last != nil else { return nil }
        last = nil
        let ms = intervals.map { $0 * 1000 }
        let start = min(ms.count, motionStart ?? 0)
        let motion = ms[start...]
        return Summary(toOverview: toOverview, frames: ms.count, durationMs: ms.reduce(0, +), firstFrameMs: ms.first ?? 0,
                       worstMs: ms.max() ?? 0,
                       over8ms: intervals.filter { $0 > 1.0 / 120 + Self.jitter }.count,
                       over16ms: intervals.filter { $0 > 1.0 / 60 + Self.jitter }.count,
                       maxFPS: maxFPS, firstMs: ms.prefix(Self.leading).map { ($0 * 10).rounded() / 10 },
                       startMs: ms[..<start].reduce(0, +), motionWorstMs: motion.max() ?? 0,
                       motionOver16ms: motion.filter { $0 > 1000.0 / 60 + Self.jitter * 1000 }.count)
    }
}
