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
/// - **A mirror rebuilt under the page.** A reset and its replay (older rows fetched, a resize,
///   a reattach) rebuild every row. The frames that pass meanwhile are counted: under a still
///   of the page as it was (`heldFrames`), or with nothing over the rows being rebuilt
///   (`bareFrames`, and `bareBlankFrames` of them mostly empty: what a person sees as a blink).
/// - **Empty rows where the document has rows.** `emptyFrames`: over half of the rows a person
///   reads are background; `leadingEmptyRowsMax`: the longest run of them from the top of the
///   page; `topGapMaxPt`: how far below the top bar the document's first row rested; `topHeldFrames`: a
///   finger held it there.
///
/// - **How long the main thread is held.** Every step the screen times (`worked`: the main
///   thread's, and the parse on the output queue) by name: how often, its longest run and that
///   run's CPU time (a wait for a lock is the difference). A watchdog pings the main queue from
///   another thread every 5 ms: a ping answered late is a stall, kept with the steps that ran
///   in it. Each rebuild of the mirror (`rebuild`: reset, parsed, placed, still released) gets
///   its own row: rows held, bytes replayed, its longest stall and display frame, its steps.
///
/// - **A fling that crosses a rebuild.** With `tracksTop`, the line at the top of the page is
///   read on every frame of a deceleration (the fake Mac's history lines are numbered, one a
///   row), so where the page is does not depend on the screen's own row numbers, which a
///   rebuild replaces. `fling`: frames in which the rows went back the way they came
///   (`backFrames`), moved further than a decelerating page can (`jumpFrames`), or were
///   elsewhere once the page rested (`endJumps`), and the rebuilds placed mid-deceleration
///   (`rebuildsCrossed`). `placed`: how far the line at the top was from where it had been, for
///   each rebuild read on both sides (a jump when further than the page moves meanwhile).
///
/// - **A bounce past the oldest row.** `topBounce`: how far UIKit took the page past the first row and
///   how far below the top of the band the rows were drawn (`TerminalTopBounce`: never the whole band).
///
/// - **A real session.** `-CmuxMobileTerminalLiveProbe rows|frames` turns the probe on for the terminal
///   on screen and writes every frame, stall, timed step, note and rebuild to
///   `Documents/live-probe.ndjson` as it happens (`LiveLog`).
///
/// Counters the screen reports besides (`count`): what it did on the main thread per frame
/// while a finger or a fling owned the page. `note` keeps a timeline of what the screen did
/// (a fetch asked, a reset, a replay parsed, a place restored), in the report's `timeline`.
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
        /// A reset's replay is being parsed (the layout waits for it).
        public var replaying = false
        /// A still of the page as it was stands over the rows.
        public var held = false
        /// The document's height in content points (its first row is at 0).
        public var contentHeight: CGFloat = 0
        /// The frame stands off its rows' place, with a page that was moved past them.
        public var displaced = false
        /// The rows a frame holds beyond the page, on each side.
        public var spareRows = 0
        /// It stands off its rows by fewer than those, with its last row at the document's end:
        /// under a finger at the newest rows, the page shows the rows drawn so far above the
        /// composer while the ones just parsed are drawn (what a following page waits for).
        public var displacedToEnd = false
        /// UIKit's rubber band has a page that follows past the last row drawn, and rows parsed
        /// since are in the document a display frame before they are drawn: the gap under the
        /// last row is the band's, as it was the frame before the document had those rows.
        public var bandAtEnd = false
        /// UIKit's deceleration moves the page (no finger on it).
        public var decelerating = false
        /// A finger is on the page (it holds the page where it caught it, a bounce past the top too).
        public var fingerDown = false
        /// Draws since the frame on screen (three: its buffer is drawn into again), and whether the
        /// pixels on screen are other rows than the ones the frame was placed by (cleared: one colour).
        public var drawsSinceShown = 0
        public var pictureChanged = false
        public var pictureCleared = false
        /// A rebuild's still is gone and the page shows other rows than it did.
        public var otherRows = false
        /// The frame on screen was drawn before the viewport it is placed at was asked for.
        public var olderFrame = false
        /// How far up the rows are drawn from where UIKit has the page (a bounce past the oldest row).
        public var topLift: CGFloat = 0
        /// How far above the bar's bottom edge the scroll indicator's thumb is drawn (negative: below
        /// it, where it belongs); nil with no thumb on screen.
        public var thumbOverBar: CGFloat?
        /// The page is away from the prompt and Jump to bottom is not in the stack.
        public var jumpRowMissing = false
        /// How many times that row was taken away so far, and whether it shows now.
        public var jumpRowHides = 0
        public var jumpRowShows = false
        /// A mirror is being rebuilt and its rows are not placed yet: no row is where its number says.
        public var rebuilding = false
        /// How far rebuilds have moved the content under the page so far (points, summed).
        public var contentMoved: CGFloat = 0
        /// `tracksTop`: the number of the line at the top of the band a person reads, and that row's
        /// top below the band's (points). Nil when that row is not a numbered line.
        public var topLine: (number: Int, below: CGFloat)?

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
        var empty = 0
        var leadingEmptyMax = 0
        var topGapFrames = 0
        var topHeldFrames = 0
        var topGapMaxPt = 0.0
        /// The most rows the page moved between two frames.
        var pageRowsPerFrameMax = 0.0
        /// Frames whose frame stood off its rows' place.
        var displaced = 0
        /// Frames of UIKit's rubber band at the newest rows with rows parsed and not drawn under it.
        var bandAtEnd = 0
        /// CPU time of the whole process and of the main thread over the bucket's frames.
        var processCPU = 0.0
        var mainCPU = 0.0
    }

    /// Frames while a mirror was rebuilt under the page.
    private struct Swap {
        var frames = 0, heldFrames = 0, bareFrames = 0, bareBlankFrames = 0
        var ms = 0.0, bareMs = 0.0, longestBareMs = 0.0, bareRunMs = 0.0
    }
    private var swap = Swap()
    /// The page past the oldest row: frames, how far UIKit had it and how far the rows were drawn
    /// from the top of the band a person reads (`TerminalTopBounce`), and that band's height.
    private var topBounce = (frames: 0, pagePt: 0.0, shownPt: 0.0, bandPt: 0.0, thumbFrames: 0, thumbOverBarPt: -Double.infinity)
    /// The page at rest at the first row: how many times it came to rest there (20 frames in a row), and the frames it stayed.
    private var firstRow = (rests: 0, restFrames: 0, run: 0)
    /// Frames without Jump to bottom on a page away from the prompt, past the first 30 in a row
    /// (SwiftUI says a show a frame or two after the screen decided it).
    private var jumpRowMissing = (frames: 0, run: 0)
    /// Frames that took the row away and have it again (a hide and a show in one step), and the hides heard of.
    private var jumpRowBlinks = (frames: 0, hides: 0)
    /// Frames that left the screen, by how many draws came since theirs (`bufferReplaced`), the same at each
    /// commit, and the commits whose pixels changed after the frame was placed.
    private var replacedAges: [String: Int] = [:]
    private var commitAges: [String: Int] = [:]
    private var pictures: [String: Int] = [:]
    private var pictureLog: [String] = []
    private var phaseNow = "following"

    /// The frame on screen is replaced; `drawsSince` draws came since its own.
    public func bufferReplaced(drawsSince: Int) {
        replacedAges["\(phaseNow)\(flooding ? "+flood" : "") \(min(drawsSince, 9))", default: 0] += 1
    }

    private func trackBuffers(_ sample: Sample) {
        phaseNow = sample.phase.rawValue
        let key = "\(phaseNow)\(flooding ? "+flood" : "")"
        if sample.olderFrame {
            olderFrames += 1
            if olderFramesLog.count < 24 {
                olderFramesLog.append(String(format: "%.3f %@ [%@] off=%.1f top=%d %@", CACurrentMediaTime() - startedAt, key, step,
                                             sample.offsetY, sample.presentedTop, sample.note))
            }
        }
        if sample.otherRows {
            otherRows += 1
            if otherRowsLog.count < 24 {
                otherRowsLog.append(String(format: "%.3f %@ [%@] off=%.1f top=%d %@", CACurrentMediaTime() - startedAt, key, step,
                                           sample.offsetY, sample.presentedTop, sample.note))
            }
        }
        commitAges["\(key) \(min(sample.drawsSinceShown, 9))", default: 0] += 1
        guard sample.pictureChanged else { return }
        pictures[key + (sample.pictureCleared ? " cleared" : " other rows"), default: 0] += 1
        if pictureLog.count < 40 {
            pictureLog.append(String(format: "%.3f %@ [%@] draws since shown %d%@ %@", CACurrentMediaTime() - startedAt, key, step,
                                     sample.drawsSinceShown, sample.pictureCleared ? " cleared" : "", sample.note))
        }
    }
    private var timeline: [String] = []
    private var startedAt: CFTimeInterval = 0
    private var buckets: [String: Bucket] = [:]
    /// Frames while a finger or a fling owned the page, by the bench's step.
    private var gestures: [String: Bucket] = [:]
    private var counters: [String: Int] = [:]
    /// Output waited for a reader on a full copy's oldest rows (`reader-hold`) in this run.
    public private(set) var heldOutput = false
    /// The page came to rest on the oldest row after that.
    public private(set) var restedAtHeldFirstRow = false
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
    private var lastReading: (row: Int, y: CGFloat, offsetY: CGFloat)?
    /// The absolute row at the page's top edge in the last frame, and that frame as text.
    private var lastTopRow: Double?
    /// The page's offset in the last frame (nil across a renumbering of the rows).
    private var lastOffsetY: CGFloat?
    /// The rows the page moved in each of the last frames.
    private var recentMoves: [Double] = []
    private static let recentFrames = 4
    private var lastFrame = ""
    private var followBackLog: [String] = []
    private var readerMovedLog: [String] = []
    private var topGapLog: [String] = []
    /// Frames in which a following page was more than 20 rows above the newest row.
    private var followLagLog: [String] = []
    private var misplacedLog: [String] = []
    /// The frames before a misplaced one, as the screen accounted for them, and whether the last one was misplaced.
    private var recentTexts: [String] = []
    private var lastMisplaced = false
    private var blankLog: [String] = []
    private var hitchLog: [String] = []
    /// The frames before and after a blank one, as the screen described them (`Sample.note`).
    private var recent: [String] = []
    private var traceLog: [String] = []
    private var traceAfter = 0
    /// `-CmuxMobileFloodBenchScrollTrackTop`: the screen reads the line at the top of the page on
    /// every frame of a deceleration (`Sample.topLine`).
    public var tracksTop = false
    /// `-CmuxMobileFloodBenchMidReplayReport`: once a replay's rows are read (off the main thread,
    /// behind its last batch) the screen hears a row count taken inside the replay before the
    /// replay's own. Ghostty reports from its renderer's thread, in no order with the feed's
    /// batches: seen once in thirty rebuilds.
    public var midReplayReports = false
    /// `-CmuxMobileFloodBenchReportsFirst`: after a rebuild the frames of the viewport before the
    /// reader's come behind the reader's report (`TerminalViewController.benchReportsFirst`).
    public var reportsFirst = false
    /// `-CmuxMobileFloodBenchPrunesLate`: rows dropped under a page away from the prompt are heard of 60 ms late.
    public var prunesLate = false
    /// Frames of other rows than the still's after a rebuild.
    private var otherRows = 0
    private var otherRowsLog: [String] = []
    /// Frames placed at a viewport asked for after they were drawn.
    private var olderFrames = 0
    private var olderFramesLog: [String] = []
    private var replaysHeld = 0

    /// Whether this replay's count is one from inside it (`midReplayReports`). Not the first
    /// replay's: its rows come under a finger at the top of a screen's worth of rows, and no
    /// deceleration is read before them.
    public func handsMidReplayReport() -> Bool {
        guard midReplayReports else { return false }
        replaysHeld += 1
        return replaysHeld > 1
    }

    /// Decelerations as a person sees them, by the numbered line at the top of the page.
    private struct Fling {
        var frames = 0, backFrames = 0, jumpFrames = 0, endJumps = 0, rebuildsCrossed = 0
        var backMaxPt = 0.0, jumpMaxPt = 0.0, endJumpMaxPt = 0.0
    }
    private var fling = Fling()
    private var flingLog: [String] = []
    /// The deceleration in progress: where the page was in its last tracked frame (points down
    /// the numbered lines), that frame's move and how long it took, the time since, the way
    /// the page goes (+1: toward newer rows), how far it has been past an edge and how far it
    /// has come back.
    private var flingNow: (at: Double, move: Double, seconds: Double, since: Double, way: Double, past: Double, back: Double, suspect: Bool)?
    /// Where the last deceleration left the page, until the page is seen at rest.
    private var flingEnded: (at: Double, frames: Int, step: Double, suspect: Bool)?
    private var flingMoved: CGFloat = 0
    /// The last line read at the top of the page (under a finger too), and when: what the first
    /// line read after a rebuild's rows are placed is held against.
    private var topRead: (at: Double, clock: Double, moved: CGFloat, past: Double)?
    /// A rebuild's rows were placed between two reads: where the page was before, where the first
    /// read after found it, and how long lay between them.
    private var topPlaced: (before: Double, at: Double, clock: Double, seconds: Double, past: Double, moved: CGFloat, suspect: Bool)?
    private var flingClock = 0.0
    private var placedLog: [String] = []
    /// Callers waiting for the gesture in progress to end (`settled`).
    private var settleWaiters: [CheckedContinuation<Void, Never>] = []

    /// One step of the screen's work, by name.
    private struct Work {
        var thread: String
        var count = 0
        var totalMs = 0.0
        var maxMs = 0.0
        /// The thread's own CPU time in the longest run.
        var maxCPUMs = 0.0
        /// Rows held when the longest one ran (a parse: its bytes).
        var maxAt = 0
    }
    private var work: [String: Work] = [:]
    /// The steps timed last on the main thread, for naming what a stall ran.
    private var recentWork: [(start: CFTimeInterval, end: CFTimeInterval, name: String, depth: Int)] = []
    /// One rebuild of the mirror, from its reset until the still over it goes.
    private struct Rebuild {
        var at: Double
        var began: CFTimeInterval
        var how: String
        var rowsBefore: Int
        var rowsAfter = 0
        var bytes = 0
        var parsedMs = -1.0, placedMs = -1.0, releasedMs = -1.0
        /// The longest the main queue waited and the longest display frame while it was open.
        var stallMs = 0.0, frameMs = 0.0
        /// Milliseconds per step while it was open (a step inside another is in both).
        var steps: [String: Double] = [:]
        /// The main thread's longest step that no other timed step was around: its CPU time.
        var stepCPUMs = 0.0
        var stepName = ""
    }
    private var rebuilds: [Rebuild] = []
    private var openRebuild: Int?
    private var closedRebuild: (index: Int, at: CFTimeInterval)?
    private var stalls: [(at: Double, ms: Double, rebuild: Int, ran: String)] = []
    private var stallMaxMs = 0.0
    private var lastStallEnd: CFTimeInterval = 0
    private var watchdog: DispatchSourceTimer?
    /// A ping answered this late is kept as a stall.
    private static let stallFloorMs = 25.0

    public init() {}

    /// A flight recorder for a real session (`-CmuxMobileTerminalLiveProbe`): every display frame, stall,
    /// timed step, note and rebuild as one line of JSON, in order, written off the main thread to a
    /// file that starts empty at each launch. It stops at `limit` bytes (an hour or more of frames)
    /// and at the first write that fails.
    public final class LiveLog: @unchecked Sendable {
        public static let limit = 256 << 20
        private let queue = DispatchQueue(label: "cmuxMobile.terminal.scroll-probe.live", qos: .utility)
        private let handle: FileHandle?
        /// Bytes written, or `limit` once a write failed (the queue's alone).
        private var written = 0
        public init(url: URL) {
            FileManager.default.createFile(atPath: url.path, contents: nil)
            handle = try? FileHandle(forWritingTo: url)
        }
        public func line(_ text: String) {
            queue.async { [self] in
                guard let handle, written < Self.limit else { return }
                let data = Data((text + "\n").utf8)
                do {
                    try handle.write(contentsOf: data)
                    written += data.count
                } catch {
                    written = Self.limit
                }
            }
        }
    }
    public var live: LiveLog?
    private var liveCountersAt: CFTimeInterval = 0
    private func liveQuoted(_ text: String) -> String {
        // (A control character would end the line's JSON.)
        var clean = String.UnicodeScalarView()
        for scalar in text.unicodeScalars { clean.append(scalar.value < 0x20 || scalar.value == 0x7f ? " " : scalar) }
        return "\"" + String(clean).replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    public func start() {
        guard token == nil else { return }
        startedAt = CACurrentMediaTime()
        token = FrameClock.shared.subscribe { [weak self] tick in self?.tick(tick) }
        // After the surface's own present handling (1_999_000) and before Core Animation's
        // commit (2_000_000): the frame and its place are the ones this commit shows.
        let observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue | CFRunLoopActivity.exit.rawValue,
                                                          true, 1_999_500) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.commit() }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        self.observer = observer
        watchdog = Self.makeWatchdog { [weak self] sent in self?.pinged(sent: sent) }
    }

    /// A timer on its own queue that asks the main queue for a turn every 5 ms, and says when it asked.
    private nonisolated static func makeWatchdog(_ pinged: @escaping @MainActor @Sendable (CFTimeInterval) -> Void) -> DispatchSourceTimer {
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "cmuxMobile.terminal.scroll-probe.watchdog", qos: .userInteractive))
        timer.schedule(deadline: .now(), repeating: .milliseconds(5))
        timer.setEventHandler {
            let sent = CACurrentMediaTime()
            DispatchQueue.main.async { MainActor.assumeIsolated { pinged(sent) } }
        }
        timer.resume()
        return timer
    }

    public func stop() {
        if let token { FrameClock.shared.unsubscribe(token) }
        token = nil
        if let observer { CFRunLoopObserverInvalidate(observer) }
        observer = nil
        watchdog?.cancel()
        watchdog = nil
        for waiter in settleWaiters { waiter.resume() }
        settleWaiters.removeAll()
    }

    /// Something the screen did, for the report's timeline (seconds since the probe started).
    public func note(_ text: String) {
        if let live { live.line(String(format: "{\"k\":\"note\",\"t\":%.4f,\"text\":%@}", CACurrentMediaTime() - startedAt, liveQuoted(text))) }
        guard timeline.count < 600 else { return }
        timeline.append(String(format: "%.3f %@%@ %@", CACurrentMediaTime() - startedAt, flooding ? "F" : "-", step.isEmpty ? "" : " [\(step)]", text))
    }

    /// A step of the screen's work ran from `start` to `end` (`TerminalViewController.measured`, the
    /// surface's feed): `cpuMs` of its thread's own time, `at` the rows held (a parse: its bytes),
    /// `depth` 0 when no other timed step was around it.
    public func worked(_ name: String, start: CFTimeInterval, end: CFTimeInterval, cpuMs: Double, at: Int, depth: Int = 0,
                       thread: String = "main") {
        let ms = (end - start) * 1000
        if let live, ms >= (thread == "main" ? 2 : 6), name != "probe-sample" || ms >= 4 {
            live.line(String(format: "{\"k\":\"work\",\"t\":%.4f,\"name\":%@,\"ms\":%.2f,\"cpu\":%.2f,\"at\":%d,\"depth\":%d,\"thread\":%@}",
                             start - startedAt, liveQuoted(name), ms, cpuMs, at, depth, liveQuoted(thread)))
        }
        var entry = work[name] ?? Work(thread: thread)
        entry.count += 1
        entry.totalMs += ms
        if ms > entry.maxMs {
            entry.maxMs = ms
            entry.maxCPUMs = cpuMs
            entry.maxAt = at
        }
        work[name] = entry
        if let open = openRebuild {
            rebuilds[open].steps[name, default: 0] += ms
            if thread == "main", depth == 0, cpuMs > rebuilds[open].stepCPUMs {
                rebuilds[open].stepCPUMs = cpuMs
                rebuilds[open].stepName = name
            }
        }
        guard thread == "main" else { return }
        recentWork.append((start, end, name, depth))
        if recentWork.count > 96 { recentWork.removeFirst(recentWork.count - 64) }
    }

    /// A rebuild's milestone: `reset` opens one, `parsed` and `placed` mark it, `released` (the
    /// still over it went) closes it. One that is never released closes at the next reset, or 3 s on.
    public func rebuild(_ step: String, rows: Int, bytes: Int = 0, how: String = "") {
        let now = CACurrentMediaTime()
        if let live {
            live.line(String(format: "{\"k\":\"rebuild\",\"t\":%.4f,\"step\":%@,\"rows\":%d,\"bytes\":%d,\"how\":%@}",
                             now - startedAt, liveQuoted(step), rows, bytes, liveQuoted(how)))
        }
        if step == "reset" {
            closeRebuild(at: now)
            guard rebuilds.count < 24 else { return }
            rebuilds.append(Rebuild(at: now - startedAt, began: now, how: how, rowsBefore: rows))
            openRebuild = rebuilds.count - 1
            return
        }
        guard let open = openRebuild else { return }
        let ms = (now - rebuilds[open].began) * 1000
        switch step {
        case "parsed":
            rebuilds[open].parsedMs = ms
            rebuilds[open].bytes = bytes
            rebuilds[open].rowsAfter = rows
        case "placed":
            rebuilds[open].placedMs = ms
            rebuilds[open].rowsAfter = rows
        default:
            rebuilds[open].releasedMs = ms
            rebuilds[open].rowsAfter = max(rows, rebuilds[open].rowsAfter)
            closeRebuild(at: now)
        }
    }

    private func closeRebuild(at now: CFTimeInterval) {
        guard let open = openRebuild else { return }
        openRebuild = nil
        closedRebuild = (open, now)
    }

    /// The main queue answered the watchdog's ping of `sent`.
    private func pinged(sent: CFTimeInterval) {
        let now = CACurrentMediaTime()
        let ms = (now - sent) * 1000
        stallMaxMs = max(stallMaxMs, ms)
        if let live, ms >= 12, sent >= lastStallEnd {
            let ran = recentWork.filter { $0.end > sent && $0.start < now }.sorted { $0.start < $1.start }
                .map { String(repeating: ">", count: $0.depth) + String(format: "%@ %.1f", $0.name, ($0.end - $0.start) * 1000) }
            live.line(String(format: "{\"k\":\"stall\",\"t\":%.4f,\"ms\":%.1f,\"ran\":%@}", sent - startedAt, ms, liveQuoted(ran.joined(separator: ", "))))
            if ms < Self.stallFloorMs { lastStallEnd = now }
        }
        // The rebuild the wait was in: the open one, or one that closed inside the wait.
        var rebuild = openRebuild ?? -1
        if rebuild < 0, let closed = closedRebuild, closed.at >= sent { rebuild = closed.index }
        if rebuild >= 0 { rebuilds[rebuild].stallMs = max(rebuilds[rebuild].stallMs, ms) }
        if let open = openRebuild, now - rebuilds[open].began > 3 { closeRebuild(at: now) }
        // One stall answers every ping sent during it, the longest first.
        guard ms >= Self.stallFloorMs, sent >= lastStallEnd else { return }
        lastStallEnd = now
        let ran = recentWork.filter { $0.end > sent && $0.start < now }.sorted { $0.start < $1.start }
            .map { String(repeating: ">", count: $0.depth) + String(format: "%@ %.1f", $0.name, ($0.end - $0.start) * 1000) }
        stalls.append((sent - startedAt, ms, rebuild, ran.joined(separator: ", ")))
        if stalls.count > 16, let least = stalls.indices.min(by: { stalls[$0].ms < stalls[$1].ms }) { stalls.remove(at: least) }
    }

    /// How many of the timeline's notes hold `text`.
    public func notes(containing text: String) -> Int {
        timeline.filter { $0.contains(text) }.count
    }

    /// The newest of the timeline's notes that holds one of `texts`.
    public func lastNote(containingAnyOf texts: [String]) -> String? {
        timeline.last { note in texts.contains { note.contains($0) } }
    }

    /// Returns once the page is committed with no finger, fling or glide on it.
    public func settled() async {
        await withCheckedContinuation { settleWaiters.append($0) }
    }

    /// Something the screen did (a pixel read, a lock taken on the main thread), by name and phase.
    public func count(_ name: String, phase: Phase, _ n: Int = 1) {
        counters["\(name).\(phase.rawValue)\(flooding ? "+flood" : "")", default: 0] += n
        if name == "reader-hold" { heldOutput = true }
    }

    /// Ghostty pruned or the screen renumbered its rows by `rows` (negative: up). `exact` false:
    /// a viewport at the end reports how much the total shrank, not the page it dropped (the rows
    /// written meanwhile are missing from it), so no row's number is known any more. Kept, the
    /// numbers were off by those rows after each such prune, and a page that came back to rows
    /// seen before it counted as misplaced for as long as it stayed.
    public func rowsShifted(by rows: Int, exact: Bool = true) {
        guard rows != 0 else { return }
        if !exact { known.removeAll(keepingCapacity: true) }
        var moved: [Int: UInt64] = [:]
        moved.reserveCapacity(known.count)
        for (row, signature) in known where row + rows >= 0 { moved[row + rows] = signature }
        known = moved
        bounds = bounds.map { $0 + rows }
        if let reading = lastReading { lastReading = (reading.row + rows, reading.y, reading.offsetY) }
        if let row = lastTopRow { lastTopRow = row + Double(rows) }
        lastOffsetY = nil
    }

    /// The mirror was reset and replayed: no row is the one it was.
    public func rowsReset() {
        known.removeAll(keepingCapacity: true)
        bounds.removeAll(keepingCapacity: true)
        lastReading = nil
        lastTopRow = nil
        lastOffsetY = nil
    }

    private func tick(_ tick: FrameClock.Tick) {
        defer { lastTick = tick.timestamp }
        guard lastTick > 0 else { return }
        pending = (tick.timestamp - lastTick, tick.nominal)
        if let open = openRebuild { rebuilds[open].frameMs = max(rebuilds[open].frameMs, (tick.timestamp - lastTick) * 1000) }
    }

    private func commit() {
        guard let frame = pending else { return }
        pending = nil
        // The probe's own read of the page is main-thread work too: named, so a stall's account shows it.
        let began = CACurrentMediaTime()
        defer { worked("probe-sample", start: began, end: CACurrentMediaTime(), cpuMs: 0, at: 0) }
        let sample = self.sample?()
        if let sample { trackBuffers(sample) }
        if sample?.phase != .interacting, !settleWaiters.isEmpty {
            let waiters = settleWaiters
            settleWaiters.removeAll()
            for waiter in waiters { waiter.resume() }
        }
        if let sample, sample.replaying || sample.held {
            let ms = frame.interval * 1000
            swap.frames += 1
            swap.ms += ms
            if sample.held {
                swap.heldFrames += 1
                swap.bareRunMs = 0
            } else {
                swap.bareFrames += 1
                swap.bareMs += ms
                swap.bareRunMs += ms
                swap.longestBareMs = max(swap.longestBareMs, swap.bareRunMs)
                if let empty = Self.emptyRows(sample), empty.rows > 0, empty.empty * 2 > empty.rows { swap.bareBlankFrames += 1 }
            }
        } else {
            swap.bareRunMs = 0
        }
        if let live {
            let now = CACurrentMediaTime()
            if let sample {
                let empty = Self.emptyRows(sample)
                live.line(String(format: "{\"k\":\"f\",\"t\":%.4f,\"ms\":%.2f,\"nom\":%.2f,\"ph\":\"%@\",\"skip\":%d,\"blank\":%d,\"held\":%d,\"replay\":%d,\"rebuild\":%d,\"disp\":%d,\"dispEnd\":%d,\"band\":%d,\"finger\":%d,\"decel\":%d,\"off\":%.1f,\"bottom\":%.1f,\"content\":%.1f,\"legTop\":%.1f,\"legBot\":%.1f,\"surfY\":%.1f,\"top\":%d,\"cell\":%.2f,\"rows\":%d,\"empty\":%d,\"lead\":%d,\"moved\":%.1f,\"lift\":%.1f,\"note\":%@}",
                                 now - startedAt, frame.interval * 1000, frame.nominal * 1000, sample.phase.rawValue, sample.skip ? 1 : 0,
                                 sample.blank ? 1 : 0, sample.held ? 1 : 0, sample.replaying ? 1 : 0, sample.rebuilding ? 1 : 0,
                                 sample.displaced ? 1 : 0, sample.displacedToEnd ? 1 : 0, sample.bandAtEnd ? 1 : 0, sample.fingerDown ? 1 : 0,
                                 sample.decelerating ? 1 : 0, sample.offsetY, sample.bottomY, sample.contentHeight, sample.legibleTop,
                                 sample.legibleBottom, sample.surfaceMinY, sample.presentedTop, sample.cellHeight,
                                 empty?.rows ?? -1, empty?.empty ?? -1, empty?.leading ?? -1, sample.contentMoved, sample.topLift, liveQuoted(sample.note)))
            } else {
                live.line(String(format: "{\"k\":\"f\",\"t\":%.4f,\"ms\":%.2f,\"nom\":%.2f,\"ph\":\"none\"}", now - startedAt, frame.interval * 1000, frame.nominal * 1000))
            }
            if now - liveCountersAt >= 2 {
                liveCountersAt = now
                let all = counters.sorted { $0.key < $1.key }.map { "\(liveQuoted($0.key)):\($0.value)" }.joined(separator: ",")
                live.line(String(format: "{\"k\":\"counters\",\"t\":%.4f,\"c\":{%@}}", now - startedAt, all))
            }
        }
        if tracksTop, let sample { trackFling(sample, seconds: frame.interval) }
        guard let sample, !sample.skip, sample.cellHeight > 0 else {
            lastReading = nil
            lastTopRow = nil
            lastOffsetY = nil
            lastCPU = nil
            return
        }
        if abs(sample.legibleTop) <= 0.5, !sample.fingerDown, !sample.decelerating {
            firstRow.run += 1
            firstRow.restFrames += 1
            if firstRow.run == 20 { firstRow.rests += 1 }
            if firstRow.run >= 20, heldOutput { restedAtHeldFirstRow = true }
        } else {
            firstRow.run = 0
        }
        jumpRowMissing.run = sample.jumpRowMissing ? jumpRowMissing.run + 1 : 0
        if jumpRowMissing.run > 30 { jumpRowMissing.frames += 1 }
        if sample.jumpRowHides > jumpRowBlinks.hides, sample.jumpRowShows { jumpRowBlinks.frames += 1 }
        jumpRowBlinks.hides = sample.jumpRowHides
        if sample.legibleTop < 0 {
            topBounce.frames += 1
            topBounce.pagePt = max(topBounce.pagePt, Double(-sample.legibleTop))
            topBounce.shownPt = max(topBounce.shownPt, Double(-sample.legibleTop - sample.topLift))
            topBounce.bandPt = Double(sample.legibleBottom - sample.legibleTop)
            if let over = sample.thumbOverBar {
                topBounce.thumbFrames += 1
                topBounce.thumbOverBarPt = max(topBounce.thumbOverBarPt, Double(over))
            }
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
        // A frame may stand off its rows only while the page outruns it (moved further in a display
        // frame than the rows a frame holds beyond the page) or at the document's end, ahead of
        // rows not drawn yet. Anywhere else it counts as blank.
        let moved = lastOffsetY.map { Double(abs(sample.offsetY - $0) / sample.cellHeight) } ?? 0
        recentMoves.append(moved)
        if recentMoves.count > Self.recentFrames { recentMoves.removeFirst(recentMoves.count - Self.recentFrames) }
        let strayed = sample.displaced && !sample.displacedToEnd && (recentMoves.max() ?? 0) <= Double(sample.spareRows)
        if sample.displaced { bucket.displaced += 1 }
        if sample.blank, sample.bandAtEnd { bucket.bandAtEnd += 1 }
        if (sample.blank && !sample.bandAtEnd) || strayed {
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
        // Background where the document has rows, and the document's first row resting below the top bar.
        if let empty = Self.emptyRows(sample), empty.rows > 0 {
            if empty.empty * 2 > empty.rows { bucket.empty += 1 }
            bucket.leadingEmptyMax = max(bucket.leadingEmptyMax, empty.leading)
        }
        // Held there by a finger is not at rest there: one that lands on the bounce ends UIKit's deceleration,
        // so the page's phase is a rest for the frames until its touch is a drag, and nothing but the finger
        // moves the page meanwhile (`applyScroll`). Counted apart.
        if sample.phase != .interacting, sample.fingerDown, -sample.legibleTop > 1.5 * sample.cellHeight {
            bucket.topHeldFrames += 1
        } else if sample.phase != .interacting, -sample.legibleTop > 1.5 * sample.cellHeight {
            bucket.topGapFrames += 1
            bucket.topGapMaxPt = max(bucket.topGapMaxPt, Double(-sample.legibleTop))
            if topGapLog.count < 12 {
                topGapLog.append(String(format: "%.3f %@ [%@] off=%.1f gap=%.1f finger=%@ decelerating=%@ %@", CACurrentMediaTime() - startedAt, key, step,
                                        sample.offsetY, -sample.legibleTop, sample.fingerDown ? "down" : "up", sample.decelerating ? "y" : "n", sample.note))
            }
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
        recentTexts.append(frameText)
        if recentTexts.count > 4 { recentTexts.removeFirst() }
        if let lastOffsetY { bucket.pageRowsPerFrameMax = max(bucket.pageRowsPerFrameMax, Double(abs(sample.offsetY - lastOffsetY) / sample.cellHeight)) }
        lastOffsetY = sample.offsetY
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
            let misplaced = compared >= 4 && differs * 10 > compared * 3
            if misplaced {
                bucket.misplaced += 1
                if misplacedLog.count < 24 {
                    // With how the screen placed it, and the frames before the first of a run.
                    let before = lastMisplaced ? "" : " after: " + recentTexts.dropLast().joined(separator: " / ")
                    // Which rows it shows, by the ones seen before (rows further down; "-": none of them).
                    var votes: [Int: Int] = [:]
                    let shown = rows.compactMap { signatures[$0] == blank || signatures[$0] == TerminalPresentMatch.unread ? nil : (signatures[$0], $0) }
                    let byRow = Dictionary(shown, uniquingKeysWith: { first, _ in first })
                    for (absolute, signature) in known { if let row = byRow[signature] { votes[absolute - sample.presentedTop - row, default: 0] += 1 } }
                    let shows = votes.max { $0.value < $1.value }.map { String(format: " shows%+d(%d)", $0.key, $0.value) } ?? " shows-"
                    misplacedLog.append(String(format: "%@ top=%d rows=%d..<%d differs=%d/%d off=%.1f%@%@ %@%@", key, sample.presentedTop,
                                               rows.lowerBound, rows.upperBound, differs, compared, sample.offsetY,
                                               shows, sample.displaced ? " off its rows" : "", sample.note, before))
                }
            }
            lastMisplaced = misplaced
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
                    if readerMovedLog.count < 12 {
                        readerMovedLog.append(String(format: "%.3f %@ [%@] moved=%.1f row=%d>%d off=%.1f>%.1f finger=%@ decelerating=%@ %@",
                                                     CACurrentMediaTime() - startedAt, key, step, moved, lastReading.row, row, lastReading.offsetY,
                                                     sample.offsetY, sample.fingerDown ? "down" : "up", sample.decelerating ? "y" : "n", sample.note))
                    }
                }
            }
            lastReading = (row, y, sample.offsetY)
        } else {
            lastReading = nil
        }
    }

    /// One frame of a deceleration, or the first frames at rest after one (`tracksTop`).
    private func trackFling(_ sample: Sample, seconds: Double) {
        defer { flingMoved = sample.contentMoved }
        let height = Double(sample.cellHeight)
        guard height > 0 else { return }
        // Where the page is, in points down the numbered lines: the same line is the same place
        // before a rebuild and after it.
        let at = sample.rebuilding ? nil : sample.topLine.map { Double($0.number) * height - Double($0.below) }
        flingClock += seconds
        if let at {
            trackPlaced(sample, at: at, height: height)
        } else if !sample.rebuilding, !sample.decelerating, sample.phase != .reading {
            // The page went elsewhere unread (following, or a fling of the bench's own).
            topRead = nil
            topPlaced = nil
        }
        guard sample.decelerating else {
            flingNow = nil
            // At rest on the rows the fling reached: they are where its last frame left them.
            guard var ended = flingEnded else { return }
            flingEnded = nil
            guard sample.phase == .reading else { return }
            guard let at else {
                ended.frames += 1
                if ended.frames < 20 { flingEnded = ended }
                return
            }
            // (The deceleration's last step is made in the frame that finds it over: at most the
            // step before it.)
            let moved = abs(at - ended.at)
            // (Read again in the next frame before it counts, as an odd frame mid-fling is.)
            if moved > 1.6 * ended.step + 1, !ended.suspect {
                ended.suspect = true
                flingEnded = ended
                return
            }
            if moved > 1.6 * ended.step + 1 {
                fling.endJumps += 1
                fling.endJumpMaxPt = max(fling.endJumpMaxPt, moved)
                if flingLog.count < 24 { flingLog.append(String(format: "[%@] at rest %.1f pt from where the fling ended (off=%.1f)", step, at - ended.at, sample.offsetY)) }
            }
            return
        }
        fling.frames += 1
        if sample.contentMoved != flingMoved { fling.rebuildsCrossed += 1 }
        // Past an edge the page is on its rubber band: it comes back by as much as it went out.
        let past = max(0, Double(-sample.legibleTop), Double(sample.offsetY - sample.bottomY))
        guard var now = flingNow else {
            if let at { flingNow = (at, 0, 0, 0, 0, past, 0, false) }
            return
        }
        now.since += seconds
        now.past = max(now.past, past)
        guard let at else {
            flingNow = now
            // The page went on unread: where it rests is not compared with a frame before that.
            flingEnded = nil
            return
        }
        let move = at - now.at
        if now.way == 0, abs(move) > 2 { now.way = move > 0 ? 1 : -1 }
        // What this frame did that a decelerating page does not: gone back the way it came by more
        // than it had been past an edge, or moved further than it could (1.6 times the last
        // frame's speed, a late frame being timed by the display link and the move by UIKit's own
        // clock, and three rows; on its rubber band, as far as it had been past the edge too).
        var odd: (back: Bool, over: Double, text: String)?
        if now.way != 0, move * now.way < -1 {
            if now.back + abs(move) > now.past + 1 {
                odd = (true, now.back + abs(move) - now.past,
                       String(format: "[%@] back %.1f pt mid-fling (off=%.1f, %.1f past an edge before)", step, abs(move), sample.offsetY, now.past))
            }
        } else if now.seconds > 0 {
            let most = 1.6 * abs(now.move) / now.seconds * now.since + 3 * height + now.past
            if abs(move) > most {
                odd = (false, abs(move) - most,
                       String(format: "[%@] moved %.1f pt in %.0f ms mid-fling, %.1f at most (off=%.1f)", step, move, now.since * 1000, most, sample.offsetY))
            }
        }
        // One odd frame is not counted until the next one agrees with it: the line at the top is
        // read through Ghostty's viewport as last reported, which is a row or two behind for a
        // frame while output arrives near the newest rows. A page that jumped is still there.
        if odd != nil, !now.suspect {
            now.suspect = true
            flingNow = now
            return
        }
        if let odd {
            if odd.back {
                fling.backFrames += 1
                fling.backMaxPt = max(fling.backMaxPt, odd.over)
            } else {
                fling.jumpFrames += 1
                fling.jumpMaxPt = max(fling.jumpMaxPt, odd.over)
            }
            if flingLog.count < 24 { flingLog.append(odd.text) }
        }
        if now.way != 0, move * now.way < -1 { now.back += abs(move) }
        flingNow = (at, move, now.since, 0, now.way, now.past, now.back, false)
        flingEnded = (at, 0, abs(move), false)
    }

    /// The lines read after a rebuild's rows were placed under a page that decelerates or rests:
    /// the page is where it was before the rebuild, give or take what it moved meanwhile (twice
    /// its speed after, three rows, and as far as it was past an edge). The deceleration's own
    /// frames cannot tell when the rows were asked for under the finger and came as it lifted: no
    /// frame of it was read before them.
    private func trackPlaced(_ sample: Sample, at: Double, height: Double) {
        let past = max(0, Double(-sample.legibleTop), Double(sample.offsetY - sample.bottomY))
        let last = topRead
        topRead = (at, flingClock, sample.contentMoved, past)
        guard let placed = topPlaced else {
            // (Within half a second: the speed after stands for the one before.)
            if let last, last.moved != sample.contentMoved, sample.decelerating || sample.phase == .reading, flingClock - last.clock < 0.5 {
                topPlaced = (last.at, at, flingClock, flingClock - last.clock, max(last.past, past), sample.contentMoved, false)
            }
            return
        }
        topPlaced = nil
        // Another rebuild's rows went under the page before this one's were read twice.
        guard placed.moved == sample.contentMoved else { return }
        // (No finger flings a page faster than 20,000 pt a second: a read further off is not the page's speed.)
        let speed = min(20_000, abs(at - placed.at) / max(flingClock - placed.clock, 0.001))
        let most = 2 * speed * placed.seconds + 3 * height + max(placed.past, past)
        let off = placed.at - placed.before
        // The first line read after the rows are placed can be read through a viewport that is
        // not theirs yet: an odd one counts when the next read, held against the same line
        // before, is odd too. A page that was put elsewhere is still there.
        if abs(off) > most, !placed.suspect {
            topPlaced = (placed.before, at, flingClock, placed.seconds + flingClock - placed.clock, placed.past, placed.moved, true)
            return
        }
        if placedLog.count < 24 {
            placedLog.append(String(format: "[%@] %.1f pt in the %.0f ms across a rebuild, %.1f at most (off=%.1f)", step, off, placed.seconds * 1000, most, sample.offsetY))
        }
        if abs(off) > most {
            fling.jumpFrames += 1
            fling.jumpMaxPt = max(fling.jumpMaxPt, abs(off) - most)
            if flingLog.count < 24 {
                flingLog.append(String(format: "[%@] the rows were %.1f pt from where they were before a rebuild, %.1f at most (off=%.1f)", step, off, most, sample.offsetY))
            }
        }
    }

    /// Of the legible rows inside the document: how many, how many show only background, and the
    /// run of those from the top. Nil without a pixel read.
    private static func emptyRows(_ sample: Sample) -> (rows: Int, empty: Int, leading: Int)? {
        guard let signatures = sample.signatures, sample.cellHeight > 0 else { return nil }
        let top = max(sample.legibleTop, 0), bottom = min(sample.legibleBottom, sample.contentHeight)
        let first = max(0, Int(ceil((top - sample.surfaceMinY) / sample.cellHeight)))
        let last = min(signatures.count, Int(floor((bottom - sample.surfaceMinY) / sample.cellHeight)))
        guard last > first else { return (0, 0, 0) }
        let read = signatures[first..<last].filter { $0 != TerminalPresentMatch.unread }
        guard read.count >= 6 else { return (0, 0, 0) }
        let background = mostCommon(signatures[first..<last])
        let empty = read.filter { $0 == background }.count
        // One row alone is the most common of rows that all differ: not background.
        guard empty > 1 else { return (read.count, 0, 0) }
        var leading = 0
        for signature in signatures[first..<last] {
            guard signature == background else { break }
            leading += 1
        }
        return (read.count, empty, leading)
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
                "emptyFrames": bucket.empty,
                "leadingEmptyRowsMax": bucket.leadingEmptyMax,
                "topGapFrames": bucket.topGapFrames,
                "topHeldFrames": bucket.topHeldFrames,
                "topGapMaxPt": round1(bucket.topGapMaxPt),
                "pageRowsPerFrameMax": round1(bucket.pageRowsPerFrameMax),
                "displacedFrames": bucket.displaced,
                "bandAtEndFrames": bucket.bandAtEnd,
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
        let rebuilt: [String: Any] = [
            "frames": swap.frames, "heldFrames": swap.heldFrames, "bareFrames": swap.bareFrames,
            "bareBlankFrames": swap.bareBlankFrames, "ms": swap.ms.rounded(), "bareMs": swap.bareMs.rounded(),
            "longestBareMs": swap.longestBareMs.rounded(),
        ]
        func tenth(_ value: Double) -> Double { (value * 10).rounded() / 10 }
        let workRows = work.mapValues { entry -> [String: Any] in
            ["thread": entry.thread, "n": entry.count, "totalMs": tenth(entry.totalMs), "maxMs": tenth(entry.maxMs),
             "maxCPUms": tenth(entry.maxCPUMs), "maxAt": entry.maxAt]
        }
        let rebuildRows = rebuilds.map { run -> [String: Any] in
            ["t": (run.at * 1000).rounded() / 1000, "how": run.how, "rowsBefore": run.rowsBefore, "rowsAfter": run.rowsAfter,
             "bytes": run.bytes, "parsedMs": tenth(run.parsedMs), "placedMs": tenth(run.placedMs), "releasedMs": tenth(run.releasedMs),
             "stallMs": tenth(run.stallMs), "frameMs": tenth(run.frameMs), "stepCPUms": tenth(run.stepCPUMs), "step": run.stepName,
             "steps": run.steps.mapValues { tenth($0) }]
        }
        let stallRows = stalls.sorted { $0.ms > $1.ms }.map { stall in
            String(format: "%.3f s: %.0f ms%@: %@", stall.at, stall.ms, stall.rebuild >= 0 ? " in rebuild \(stall.rebuild)" : "", stall.ran)
        }
        let flung: [String: Any] = [
            "frames": fling.frames, "backFrames": fling.backFrames, "jumpFrames": fling.jumpFrames, "endJumps": fling.endJumps,
            "rebuildsCrossed": fling.rebuildsCrossed, "backMaxPt": (fling.backMaxPt * 10).rounded() / 10,
            "jumpMaxPt": (fling.jumpMaxPt * 10).rounded() / 10, "endJumpMaxPt": (fling.endJumpMaxPt * 10).rounded() / 10,
            "log": flingLog, "placed": placedLog,
        ]
        return ["phases": phases, "gestures": byGesture, "counters": counters, "misplaced": misplacedLog, "blank": blankLog,
                "rebuilt": rebuilt, "timeline": timeline, "work": workRows, "rebuilds": rebuildRows, "stalls": stallRows,
                "stallMaxMs": tenth(stallMaxMs), "fling": flung,
                "topBounce": ["frames": topBounce.frames, "pageMaxPt": tenth(topBounce.pagePt), "shownMaxPt": tenth(topBounce.shownPt),
                              "bandPt": tenth(topBounce.bandPt), "thumbFrames": topBounce.thumbFrames,
                              "thumbOverBarMaxPt": topBounce.thumbFrames > 0 ? tenth(topBounce.thumbOverBarPt) : 0] as [String: Any],
                "firstRow": ["rests": firstRow.rests, "restFrames": firstRow.restFrames],
                "jumpRowMissingFrames": jumpRowMissing.frames, "jumpRowBlinks": jumpRowBlinks.frames,
                "otherRowsAfterRebuild": otherRows, "otherRows": otherRowsLog,
                "olderFramesShown": olderFrames, "olderFrames": olderFramesLog,
                "buffers": ["replaced": replacedAges, "commit": commitAges, "pictures": pictures, "log": pictureLog] as [String: Any],
                "hitched": hitchLog, "trace": traceLog, "followBack": followBackLog, "readerMoved": readerMovedLog, "topGap": topGapLog,
                "followLag": followLagLog]
    }
}
#endif
