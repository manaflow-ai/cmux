// DEBUG and Demo builds only: the scroll probe is never compiled into Production.
#if os(iOS) && DEBUG
import CmuxMobileDesign
import Foundation
import QuartzCore

/// DEBUG only. What a person sees while they scroll a terminal that streams (`TerminalFloodBench`
/// with `-CmuxMobileFloodBenchScroll`, `TerminalScrollWhileStreamingUITests`,
/// verify/terminal-scroll-flood.md), measured once per display frame, right before Core
/// Animation commits it:
///
/// - **Hitches.** The display link's interval per phase of the page (following, reading, a
///   finger or a fling), with and without the flood: an interval over 1.5 frames missed one.
/// - **Misplaced frames.** Rows in the scrollback never change, so a row's pixels (its
///   signature in the frame on screen) must be the ones first seen for that row. A frame placed
///   where its rows do not belong, or drawn for another viewport, shows other pixels there.
/// - **A reader's rows moving.** While the page rests on rows the person scrolled to, those
///   rows stay at the same place on screen whatever arrives.
/// - **Blank rows.** The page shows rows the frame on screen does not cover.
/// - **Following.** How far the page is behind the newest row while it follows, and whether it
///   rests on the last row once the output stops.
///
/// Counters the screen reports besides (`count`): what it did on the main thread per frame
/// while a finger or a fling owned the page.
@MainActor
public final class TerminalScrollProbe {
    public static var shared: TerminalScrollProbe?

    public enum Phase: String, Sendable, CaseIterable {
        case following, reading, interacting
    }

    /// The page as it is about to be committed.
    public struct Sample {
        public var phase: Phase
        /// A full-screen app or a held still: nothing here applies.
        public var skip: Bool
        public var offsetY: CGFloat
        public var bottomY: CGFloat
        public var cellHeight: CGFloat
        /// The absolute row of the surface's first row, and the surface's top in content points.
        public var presentedTop: Int
        public var surfaceMinY: CGFloat
        /// The band a person reads (under the top bar, above the composer), in content points.
        public var legibleTop: CGFloat
        public var legibleBottom: CGFloat
        /// Absolute rows below this never change (rows above the Mac's screen).
        public var immutableBelow: Int
        public var blank: Bool
        /// One hash per surface row of the frame on screen; `TerminalPresentMatch.unread` outside the legible band.
        public var signatures: [UInt64]?
        /// The screen's own state for the frames around a blank one (`trace`).
        public var note = ""

        public init(phase: Phase, skip: Bool, offsetY: CGFloat, bottomY: CGFloat, cellHeight: CGFloat, presentedTop: Int,
                    surfaceMinY: CGFloat, legibleTop: CGFloat, legibleBottom: CGFloat, immutableBelow: Int, blank: Bool,
                    signatures: [UInt64]?) {
            self.phase = phase
            self.skip = skip
            self.offsetY = offsetY
            self.bottomY = bottomY
            self.cellHeight = cellHeight
            self.presentedTop = presentedTop
            self.surfaceMinY = surfaceMinY
            self.legibleTop = legibleTop
            self.legibleBottom = legibleBottom
            self.immutableBelow = immutableBelow
            self.blank = blank
            self.signatures = signatures
        }
    }

    /// The screen being measured hands over its state (nil before it has a grid).
    public var sample: (@MainActor () -> Sample?)?
    /// The flood is on: frames count under `<phase>+flood`.
    public var flooding = false
    /// What the person is doing (the bench's step), for the logs.
    public var step = ""

    private struct Bucket {
        var intervals: [Double] = []
        var hitches = 0
        /// Milliseconds past the frame's own duration, over the frames that missed one.
        var hitchMs = 0.0
        var seconds = 0.0
        var misplaced = 0
        var readerMoved = 0
        var readerMovedMaxPt = 0.0
        var blank = 0
        var followLagRows: [Double] = []
        /// Frames in which a following page went back up by more than a row and a half.
        var followBack = 0
        var followBackMaxPt = 0.0
        var compared = 0
        /// CPU time of the whole process and of the main thread over the bucket's frames.
        var processCPU = 0.0
        var mainCPU = 0.0
    }

    private var buckets: [String: Bucket] = [:]
    /// Frames while a finger or a fling owned the page, by the bench's step.
    private var gestures: [String: Bucket] = [:]
    private var counters: [String: Int] = [:]
    private var token: FrameClock.Token?
    private var observer: CFRunLoopObserver?
    private var lastTick: CFTimeInterval = 0
    private var lastCPU: (process: Double, main: Double)?
    /// The frame's interval and duration, waiting for its commit.
    private var pending: (interval: Double, nominal: Double)?
    /// The signature first seen for an absolute row.
    private var known: [Int: UInt64] = [:]
    /// `immutableBelow` of the last samples: a row counts as settled once it was below it this long.
    private var bounds: [Int] = []
    private static let boundLag = 30
    private var lastReading: (row: Int, y: CGFloat)?
    /// The absolute row at the page's top edge in the last frame, and that frame as text.
    private var lastTopRow: Double?
    private var lastFrame = ""
    private var followBackLog: [String] = []
    /// Frames in which a following page was more than 20 rows above the newest row.
    private var followLagLog: [String] = []
    private var misplacedLog: [String] = []
    private var blankLog: [String] = []
    private var hitchLog: [String] = []
    /// The frames before and after a blank one, as the screen described them (`Sample.note`).
    private var recent: [String] = []
    private var traceLog: [String] = []
    private var traceAfter = 0
    /// Callers waiting for the gesture in progress to end (`settled`).
    private var settleWaiters: [CheckedContinuation<Void, Never>] = []

    public init() {}

    public func start() {
        guard token == nil else { return }
        token = FrameClock.shared.subscribe { [weak self] tick in self?.tick(tick) }
        // After the surface's own present handling (1_999_000) and before Core Animation's
        // commit (2_000_000): the frame and its place are the ones this commit shows.
        let observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue | CFRunLoopActivity.exit.rawValue,
                                                          true, 1_999_500) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.commit() }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        self.observer = observer
    }

    public func stop() {
        if let token { FrameClock.shared.unsubscribe(token) }
        token = nil
        if let observer { CFRunLoopObserverInvalidate(observer) }
        observer = nil
        for waiter in settleWaiters { waiter.resume() }
        settleWaiters.removeAll()
    }

    /// Returns once the page is committed with no finger, fling or glide on it.
    public func settled() async {
        await withCheckedContinuation { settleWaiters.append($0) }
    }

    /// Something the screen did (a pixel read, a lock taken on the main thread), by name and phase.
    public func count(_ name: String, phase: Phase, _ n: Int = 1) {
        counters["\(name).\(phase.rawValue)\(flooding ? "+flood" : "")", default: 0] += n
    }

    /// Ghostty pruned or the screen renumbered its rows by `rows` (negative: up).
    public func rowsShifted(by rows: Int) {
        guard rows != 0 else { return }
        var moved: [Int: UInt64] = [:]
        moved.reserveCapacity(known.count)
        for (row, signature) in known where row + rows >= 0 { moved[row + rows] = signature }
        known = moved
        bounds = bounds.map { $0 + rows }
        if let reading = lastReading { lastReading = (reading.row + rows, reading.y) }
        if let row = lastTopRow { lastTopRow = row + Double(rows) }
    }

    /// The mirror was reset and replayed: no row is the one it was.
    public func rowsReset() {
        known.removeAll(keepingCapacity: true)
        bounds.removeAll(keepingCapacity: true)
        lastReading = nil
        lastTopRow = nil
    }

    private func tick(_ tick: FrameClock.Tick) {
        defer { lastTick = tick.timestamp }
        guard lastTick > 0 else { return }
        pending = (tick.timestamp - lastTick, tick.nominal)
    }

    private func commit() {
        guard let frame = pending else { return }
        pending = nil
        let sample = self.sample?()
        if sample?.phase != .interacting, !settleWaiters.isEmpty {
            let waiters = settleWaiters
            settleWaiters.removeAll()
            for waiter in waiters { waiter.resume() }
        }
        guard let sample, !sample.skip, sample.cellHeight > 0 else {
            lastReading = nil
            lastTopRow = nil
            lastCPU = nil
            return
        }
        let key = sample.phase.rawValue + (flooding ? "+flood" : "")
        var bucket = buckets[key] ?? Bucket()
        defer { buckets[key] = bucket }
        let ms = frame.interval * 1000
        bucket.intervals.append(ms)
        bucket.seconds += frame.interval
        // What the frame cost: every thread (Ghostty's parser and renderer too), and the main thread.
        let cpu = Self.cpuSeconds()
        if let lastCPU {
            bucket.processCPU += cpu.process - lastCPU.process
            bucket.mainCPU += cpu.main - lastCPU.main
        }
        lastCPU = cpu
        if sample.phase == .interacting {
            var gesture = gestures[step + (flooding ? "+flood" : "")] ?? Bucket()
            gesture.intervals.append(ms)
            gesture.seconds += frame.interval
            if frame.nominal > 0, frame.interval > frame.nominal * 1.5 {
                gesture.hitches += 1
                gesture.hitchMs += (frame.interval - frame.nominal) * 1000
            }
            if sample.blank { gesture.blank += 1 }
            gestures[step + (flooding ? "+flood" : "")] = gesture
        }
        if frame.nominal > 0, frame.interval > frame.nominal * 1.5 {
            bucket.hitches += 1
            bucket.hitchMs += (frame.interval - frame.nominal) * 1000
            if hitchLog.count < 40 { hitchLog.append(String(format: "%@ [%@] %.1f ms", key, step, ms)) }
        }
        if !sample.note.isEmpty {
            let line = String(format: "%@ [%@] off=%.1f bottom=%.1f frameTop=%.0f top=%d%@ %@", key, step, sample.offsetY,
                              sample.bottomY, sample.surfaceMinY, sample.presentedTop, sample.blank ? " BLANK" : "", sample.note)
            if sample.blank, traceLog.count < 160 {
                traceLog.append(contentsOf: recent)
                traceLog.append(line)
                recent.removeAll()
                traceAfter = 4
            } else if traceAfter > 0 {
                traceLog.append(line)
                traceAfter -= 1
            } else {
                recent.append(line)
                if recent.count > 10 { recent.removeFirst() }
            }
        }
        if sample.blank {
            bucket.blank += 1
            if blankLog.count < 24 {
                // Rows of background above the frame (+) or below it (-) inside the band a person reads.
                let above = (sample.surfaceMinY - sample.legibleTop) / sample.cellHeight
                blankLog.append(String(format: "%@ [%@] off=%.0f bottom=%.0f frameTop=%.0f top=%d rowsAbove=%.1f", key, step,
                                       sample.offsetY, sample.bottomY, sample.surfaceMinY, sample.presentedTop, above))
            }
        }
        if sample.phase == .following {
            bucket.followLagRows.append(Double(max(0, sample.bottomY - sample.offsetY) / sample.cellHeight))
        }
        // A page that follows only goes down: its top edge is on the last frame's row or a newer one
        // (a Jump to bottom that ended short of the newest rows went back up by the composer's height).
        let topRow = Double(sample.presentedTop) + Double((sample.offsetY - sample.surfaceMinY) / sample.cellHeight)
        let frameText = String(format: "%@ [%@] off=%.1f bottom=%.1f band=%.0f top=%d %@", key, step, sample.offsetY, sample.bottomY,
                               sample.legibleBottom - sample.legibleTop, sample.presentedTop, sample.note)
        if sample.phase == .following, let lastTopRow, lastTopRow - topRow > 1.5 {
            bucket.followBack += 1
            bucket.followBackMaxPt = max(bucket.followBackMaxPt, (lastTopRow - topRow) * Double(sample.cellHeight))
            if followBackLog.count < 12 { followBackLog.append(lastFrame + " => " + frameText) }
        }
        if sample.phase == .following, sample.bottomY - sample.offsetY > 20 * sample.cellHeight, followLagLog.count < 40 {
            followLagLog.append(frameText)
        }
        lastTopRow = topRow
        lastFrame = frameText
        // Rows that have been above the Mac's screen for a while: a frame rendered a moment
        // ago may still show a newer row as it was before its last write.
        bounds.append(sample.immutableBelow)
        if bounds.count > Self.boundLag { bounds.removeFirst(bounds.count - Self.boundLag) }
        let settledBelow = bounds.count == Self.boundLag ? (bounds.min() ?? 0) : 0
        let first = Int(floor((sample.legibleTop - sample.surfaceMinY) / sample.cellHeight))
        let last = Int(ceil((sample.legibleBottom - sample.surfaceMinY) / sample.cellHeight))
        if let signatures = sample.signatures, min(signatures.count, last) > max(0, first) {
            let rows = max(0, first)..<min(signatures.count, last)
            let blank = Self.mostCommon(signatures[rows])
            var compared = 0, differs = 0
            for row in rows {
                let signature = signatures[row]
                let absolute = sample.presentedTop + row
                guard signature != TerminalPresentMatch.unread, absolute < settledBelow else { continue }
                if let seen = known[absolute] {
                    guard seen != blank || signature != blank else { continue }
                    compared += 1
                    if seen != signature { differs += 1 }
                } else {
                    known[absolute] = signature
                }
            }
            bucket.compared += compared
            if compared >= 4, differs * 10 > compared * 3 {
                bucket.misplaced += 1
                if misplacedLog.count < 12 {
                    misplacedLog.append(String(format: "%@ top=%d rows=%d..<%d differs=%d/%d off=%.1f", key, sample.presentedTop,
                                               rows.lowerBound, rows.upperBound, differs, compared, sample.offsetY))
                }
            }
        }
        // A reader's rows: the first legible row keeps its place on screen.
        if sample.phase == .reading {
            let row = sample.presentedTop + max(0, first)
            let y = CGFloat(max(0, first)) * sample.cellHeight + sample.surfaceMinY - sample.offsetY
            if let lastReading {
                // Another row at the top (the frame was placed again): where the last one would be now.
                let moved = abs(Double(y - lastReading.y) - Double(row - lastReading.row) * Double(sample.cellHeight))
                if moved > 0.5 {
                    bucket.readerMoved += 1
                    bucket.readerMovedMaxPt = max(bucket.readerMovedMaxPt, moved)
                }
            }
            lastReading = (row, y)
        } else {
            lastReading = nil
        }
    }

    /// CPU seconds used so far by the process and by the calling (main) thread.
    private static func cpuSeconds() -> (process: Double, main: Double) {
        var usage = rusage()
        var process = 0.0
        if getrusage(RUSAGE_SELF, &usage) == 0 {
            process = Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec)
                + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1_000_000
        }
        return (process, Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)) / 1_000_000_000)
    }

    private static func mostCommon(_ values: ArraySlice<UInt64>) -> UInt64 {
        var sorted = values.filter { $0 != TerminalPresentMatch.unread }
        guard !sorted.isEmpty else { return TerminalPresentMatch.unread }
        sorted.sort()
        var best = sorted[0], bestCount = 0, run = 0
        for index in sorted.indices {
            run = index > 0 && sorted[index] == sorted[index - 1] ? run + 1 : 1
            if run > bestCount { bestCount = run; best = sorted[index] }
        }
        return best
    }

    /// Everything measured so far, by `<phase>` and `<phase>+flood`.
    public func report() -> [String: Any] {
        var phases: [String: Any] = [:]
        for (key, bucket) in buckets {
            let sorted = bucket.intervals.sorted()
            let lag = bucket.followLagRows.sorted()
            func round1(_ value: Double) -> Double { (value * 10).rounded() / 10 }
            var row: [String: Any] = [
                "frames": sorted.count,
                "intervalP50ms": round1(TerminalFrameStats.percentile(sorted, 0.5)),
                "intervalP95ms": round1(TerminalFrameStats.percentile(sorted, 0.95)),
                "intervalP99ms": round1(TerminalFrameStats.percentile(sorted, 0.99)),
                "intervalMaxms": round1(sorted.last ?? 0),
                "hitches": bucket.hitches,
                "hitchMsPerS": bucket.seconds > 0 ? round1(bucket.hitchMs / bucket.seconds) : 0,
                "misplacedFrames": bucket.misplaced,
                "rowsCompared": bucket.compared,
                "blankFrames": bucket.blank,
                "processCPUmsPerS": bucket.seconds > 0 ? round1(bucket.processCPU * 1000 / bucket.seconds) : 0,
                "mainCPUmsPerS": bucket.seconds > 0 ? round1(bucket.mainCPU * 1000 / bucket.seconds) : 0,
            ]
            if key.hasPrefix(Phase.reading.rawValue) {
                row["readerMovedFrames"] = bucket.readerMoved
                row["readerMovedMaxPt"] = round1(bucket.readerMovedMaxPt)
            }
            if !lag.isEmpty {
                row["followLagRowsP95"] = round1(TerminalFrameStats.percentile(lag, 0.95))
                row["followBackFrames"] = bucket.followBack
                row["followBackMaxPt"] = round1(bucket.followBackMaxPt)
                row["followLagRowsMax"] = round1(lag.last ?? 0)
            }
            phases[key] = row
        }
        var byGesture: [String: Any] = [:]
        for (key, bucket) in gestures {
            let sorted = bucket.intervals.sorted()
            byGesture[key] = [
                "frames": sorted.count,
                "intervalP50ms": (TerminalFrameStats.percentile(sorted, 0.5) * 10).rounded() / 10,
                "intervalP99ms": (TerminalFrameStats.percentile(sorted, 0.99) * 10).rounded() / 10,
                "intervalMaxms": ((sorted.last ?? 0) * 10).rounded() / 10,
                "hitches": bucket.hitches,
                "hitchMsPerS": bucket.seconds > 0 ? (bucket.hitchMs / bucket.seconds * 10).rounded() / 10 : 0,
                "blankFrames": bucket.blank,
            ] as [String: Any]
        }
        return ["phases": phases, "gestures": byGesture, "counters": counters, "misplaced": misplacedLog, "blank": blankLog,
                "hitched": hitchLog, "trace": traceLog, "followBack": followBackLog,
                "followLag": followLagLog]
    }
}
#endif
