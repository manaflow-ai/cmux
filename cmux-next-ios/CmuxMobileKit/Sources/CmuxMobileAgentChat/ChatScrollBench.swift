// DEBUG and Demo builds only (compiled out of Release): the agent chat transcript's scroll bench.
#if DEBUG && os(iOS)
import CmuxAgentQuestion
import Darwin
import Foundation
import QuartzCore
import UIKit

/// Scrolls an open chat's transcript the same way on every run and reports what a reader would see
/// go wrong: rows that move on screen by more than the scroll, slow frames, blank bands, waits at
/// the end of the loaded history, and how long the jumps take.
///
/// `CMUX_MOBILE_CHAT_BENCH=1` starts it from the first `ChatTranscriptController` that appears,
/// once its transcript has loaded (`cmux-next-ios/scripts/chat-scroll-bench.sh` launches the app
/// that way, on a long stress chat). It moves the real scroll view on a display link: each frame
/// it adds that frame's share of a speed to `contentOffset`, with the collection view reporting
/// the tracking and decelerating state a finger or a fling gives it, and calls the drag and
/// deceleration ends the list spills and pages on. The jumps go through the jump button's action
/// and the transcript's own jump-to-top entry point.
///
/// Each phase prints one `CHATBENCH {json}` line (the system log, `Documents/chat-bench.log`, and
/// the live code log when there is one), the whole run is `Documents/chat-bench.json`, and the
/// last line is `CHATBENCH done`.
///
/// What it sets (all optional): `CMUX_MOBILE_CHAT_BENCH_SPEED` (a fling's points a second, 8000),
/// `CMUX_MOBILE_CHAT_BENCH_EDGE_S` (the most seconds a fling to the chat's top or bottom takes, 45),
/// `CMUX_MOBILE_CHAT_BENCH_PASSES` (`topwait,idle,stream`; `longstream` is a reader beside one long fast answer;
/// `stream4k`, `stream4kabove` and `stream4kburst` are one 4,000-word answer followed, read two screens above, and
/// streamed 2,000 characters a delta, a phase per tenth of it;
/// `giantstream` is one answer of giant blocks, followed and then read beside: each phase's `counts` say
/// what showing more of it cost, `reloadMs` over `reloads`;
/// `topwait` is a reader who drags to the top of what is loaded and waits there for each older page
/// (`topwaitstream`: beside a streaming turn; `topwaitband`: pulled past the top; each first in a launch of its own): its `topWait` says how many pages went in above them and whether the chat follows at
/// the end, and every phase's `grab` counts the times the chat took up following with the reader far from the
/// newest row (`CMUX_MOBILE_STRESS_PAGE_MS` makes the stress Mac's older pages slow);
/// `toptap` is a tap on the status bar, from the newest row, from the middle of the history and while a
/// turn streams: its `jump` says whether the tap reached the list's first row (`landed`), how often the
/// rows turned back on the way (`turns`), and when they last moved (`lastMoveMs`); with `CMUX_MOBILE_CHAT_BENCH_UIKIT_TOP=1` the tap is UIKit's
/// own scroll to the top, as before the fix;
/// `overpull` is a finger that pulls the page past the top of the rows held, into the room the `length`
/// indicator keeps for older turns, and lets go while it still moves, six times, then once more letting go
/// at rest (run it with `CMUX_MOBILE_CHAT_INDICATOR=length`): its `pull` says how deep the page went and how
/// long the rows took to come back, as drawn).
///
/// `laterows` is a chat whose rows go in past the list's measure bound (run it first in a launch, with
/// `CMUX_MOBILE_CHAT_SYNC_ROWS` small, and once with `CMUX_MOBILE_CHAT_LATE_ROWS=near`): the open, a drag
/// into the rows above, a jump to the top and back; the run's `counts` say how many rows went in at
/// estimates (`lateRows`), how many of them took their height while on screen (`lateLanded`,
/// `resizedOnScreenPt`), and `truth` what moved;
/// `lateseek` drags the indicator to four far places, each a page opened at its first turns;
/// `disclose` taps disclosures of rows on screen (a "Worked for" line, a tool row, a group, a thought)
/// open and closed again, following and reading above, idle and beside a stream; `showall` taps
/// "Show all N lines" on code cards (run it with `CMUX_MOBILE_STRESS_RICH=1`); each such phase's
/// `watch` says how far the tapped row, the row above it and the rows under it moved, as laid out
/// and as drawn;
/// `foldturn` is a turn that ends and folds its tool calls into "Worked for Ns", under a reader who
/// follows and one who reads a third of a screen above; `followfine` follows a stream (`follow`,
/// `followMoves`: every move back down, and `leftPin`: the page leaving its pin with nothing growing);
/// `textsize` changes the chat's text size and back, and `width` turns the window to landscape and
/// back, each following, two screens above and far above: `watch` is the reader's first row.
///
/// The `ev…` passes are one thing arriving in the middle of a streaming answer (`StressCodexMac.eventTurn`), once
/// under a reader who follows and once under one half a screen above: `evperm` (an approval asked and allowed),
/// `evquestion` (a question asked and answered), `evsteer` (a message steered in), `evsubagent` (a subagent that
/// starts, works and ends), `evstop` (Stop), `evfail` (retries, then a failed turn), `evfind` (Find in Chat opened,
/// stepped and closed) and `evimage` (a prompt's image that loads two seconds late). Each phase's `event` says
/// when the thing came, `watch` how far the reader's first row moved, `follow` whether the newest row left its pin.
/// The `worst…` passes are the chat's worst cases, each ending in a memory warning under a reader above the
/// newest row: `worstlong` (a long chat: a minute's drag through its pages, a jump to each end, a seek to the
/// middle), `worstbig200k`, `worstcode5k`, `worsttable60`, `worstedits40` (one giant block or forty edit cards in
/// one answer), `worstfast` (2,000 characters a second for two minutes) and `worstflings` (four flings up and back).
/// `sendturn` is a person's own turns, sent from the composer as the send button sends them (a draft put in
/// the field, then sent; the stress Mac answers `bench:N` with its recorded turn N, `CMUX_MOBILE_CHAT_BENCH_TURNS`
/// lists them, `4,10,5` by default): each `turn-N` phase runs from the send to a second and a half after the
/// turn ended, and its `trace` has every frame's main-thread CPU (`f`: ms since the send, the frame's CPU ms,
/// the bench's own share of it), when the turn's parts came (`ev`: `turn`, `running`, `first`, `text`, `last`,
/// `ended`, `primary:STATE`, `title`), and what the frames over 6 ms did (`heavy`: the list's counters, and the
/// stacks with `CMUX_MOBILE_CHAT_BENCH_SAMPLE=1`).
/// `retitle` is what a Mac does to the open workspace's tabs under a chat at rest and under one that streams,
/// five times two seconds apart each: another tab retitled (`retitle-other`: the workspace gets a second
/// agent tab first), the chat's own tab retitled (`retitle-own`), another tab's agent starting or stopping
/// (`status-other`); each phase's `trace` is as `sendturn`'s, with a `touch` event at each.
///
/// Each phase's `truth` is what the shift recorder (`ChatShiftRecorder`) saw in it: the rows as each
/// frame left them, against what the bench meant to move. `shift` is the bench's own, older measure,
/// which takes whatever its write to the offset left behind as the move it made.
@MainActor
final class ChatScrollBench: NSObject {
    /// The transcript the bench drives (`ChatTranscriptController.benchPort`).
    struct Port {
        weak var scrollView: ChatTranscriptCollectionView?
        weak var list: ChatTranscriptList?
        weak var surface: AgentChatSurface?
        /// The follow has placed the transcript once (it opened on its newest row).
        var isPositioned: () -> Bool
        /// The header's bottom and the composer stack's top, in the scroll view's frame.
        var headerBottom: () -> CGFloat
        var stackTop: () -> CGFloat
        /// Jump to top (true) or to bottom, as the person's tap does.
        var jump: (_ toTop: Bool) -> Void
        /// The slot simulators run with Reduce Motion on: the jumps animate anyway.
        var animateJumps: () -> Void
        /// A tap on the status bar, as UIKit handles one; returns the route it took (`uikit`: UIKit's
        /// own scroll to the top; `list`: the transcript took the tap itself).
        var statusBarTap: () -> String
        /// Jump to top is still going on to the chat's first turn: each older page that goes in
        /// above puts the reader on its first row.
        var goesToTop: () -> Bool
        /// Jump to top's one-screen motion is running, or the jump waits for the chat's first page.
        var topBusy: () -> Bool
        /// Text and Width's size for this chat goes to this step, through its stored preference
        /// (what the sheet's Zoom In and Zoom Out change).
        var setZoomStep: (Int) -> Void
        /// Asks the system to turn the window to landscape, or back to portrait.
        var rotate: (_ landscape: Bool) -> Void
    }

    /// The system's answer when it refused to turn the window (`Port.rotate`).
    static var rotateRefused: String?

    static var isRequested: Bool { ProcessInfo.processInfo.environment["CMUX_MOBILE_CHAT_BENCH"] == "1" }
    /// The `sendturn` pass to the composer (`ChatComposer`): `text` puts a draft in the field; none sends it.
    static let composeNotification = Notification.Name("cmux.chat.bench.compose")
    /// The `retitle` pass to the shell (CmuxMobileShell `ChatBenchLaunch`): `kind` is `tabs` (the open
    /// workspace gets a second agent tab), `title`, `ownTitle` or `status`.
    static let touchNotification = Notification.Name("cmux.chat.bench.touch")

    /// The `followfine` pass runs: the collection view notes each write that moved the page back this
    /// frame, with its callers (`backWrites`), and the transcript controller its chase's steps.
    static var tracesFollow = false
    static var backWrites: [String] = []
    static var chaseStep: CGFloat = 0
    static var chaseTicks = 0
    static var chaseDtMs = 0.0

    /// The follow chase since the last reported step (quiet steps count into the next one): its ticks,
    /// those that drew more than one 60 Hz frame of time, and the largest step of each sort.
    static var chaseLog = (ticks: 0, late: 0, worst: 0.0, worstLate: 0.0)

    static func noteChaseStep(_ step: CGFloat, seconds: Double) {
        chaseLog.ticks += 1
        chaseLog.worst = max(chaseLog.worst, abs(Double(step)))
        if seconds > 0.025 {
            chaseLog.late += 1
            chaseLog.worstLate = max(chaseLog.worstLate, abs(Double(step)))
        }
        guard tracesFollow else { return }
        chaseStep += step
        chaseTicks += 1
        chaseDtMs = max(chaseDtMs, seconds * 1000)
    }

    /// An exception no one catches (UIKit's assertions): its reason, as a line of the run's log.
    static func logCrashes() {
        NSSetUncaughtExceptionHandler { exception in
            NSLog("%@", "CHATBENCH {\"crash\":\"\(exception.name.rawValue): \((exception.reason ?? "").prefix(600))\"}")
        }
    }

    /// The `kinds` pass taps each kind of disclosure this many times (open and shut each count).
    static let kindTaps = max(2, Int(ProcessInfo.processInfo.environment["CMUX_MOBILE_CHAT_BENCH_KIND_TAPS"] ?? "") ?? 12)

    /// `CMUX_MOBILE_CHAT_BENCH_IDLE_TAIL`: a step that waits for the turn's end runs at least this long
    /// after it (seconds; 0: the step's own time).
    static let idleTail = Double(ProcessInfo.processInfo.environment["CMUX_MOBILE_CHAT_BENCH_IDLE_TAIL"] ?? "") ?? 0
    private static var current: ChatScrollBench?

    /// Once per launch: the first transcript shown.
    static func start(_ port: Port) {
        guard current == nil else { return }
        logCrashes()
        let bench = ChatScrollBench(port: port)
        current = bench
        ChatFrameSampler.startIfRequested()
        bench.begin()
    }

    // MARK: Plan

    private enum Drive {
        /// Nothing moves the offset.
        case rest
        /// A finger drags at `velocity` (points a second; negative is toward older turns).
        case drag(velocity: CGFloat)
        /// A fling at `velocity`.
        case fling(velocity: CGFloat)
        /// A fling until the chat's first turn (`up`) or its newest is on screen.
        case flingToEdge(up: Bool)
        /// A fling up that turns back down every 0.6 s for a quarter of a second (about ten screens
        /// up in the step's six seconds), the same length each run.
        case zigzag
        /// Jump to top or bottom (tapped while the step before it still flings, when that step keeps its momentum).
        case jump(toTop: Bool)
        /// A tap on the status bar (the system's scroll to the top).
        case statusBar
        /// Jump to top, and a finger that touches the list 0.12 s into the jump and holds it for 0.6 s.
        case jumpTouched
        /// The stress Mac streams turns into the chat (or stops): waits for the first one.
        case stream(on: Bool)
        /// The stress Mac streams one long answer after another (`StressCodexMac.Stream.long`).
        case streamLong
        /// The stress Mac streams one answer of giant blocks (`StressCodexMac.Stream.giant`).
        case streamGiant
        /// The stress Mac streams one answer of about 4,000 words and no turn after it
        /// (`StressCodexMac.Stream.fourK`; `burst`: 2,000 characters a delta): waits for it to start.
        case streamFourK(burst: Bool)
        /// Older pages are read, one after another, until the list holds `rows` rows or the chat has
        /// no more (`CMUX_MOBILE_CHAT_BENCH_ROWS`): the passes after it run in a list that long.
        case grow(rows: Int)
        /// The page before the oldest turn held is asked for once, and the step ends when it is in the list.
        case page
        /// The newest finished turn's first fold ("Worked for") is opened, or closed again.
        case fold
        /// Nothing moves the offset until the store has that answer's part `index` of ten (the sizes
        /// its prompt lists), or the step's time is up.
        case part(Int)
        /// A finger beside a streaming answer: up at 2,400 pt/s for half a second, back down for
        /// 0.45 s, and again, a screen or two off the newest row (the `longstream` pass).
        case sway
        /// A finger on the scroll indicator, dragged to `place` of the track (0 the top, 1 the
        /// bottom) in one frame and held there (the `knob` pass): the list is put at that share
        /// of its length, as the system's drag of the indicator does.
        case knob(place: CGFloat)
        /// A reader who drags to the top of what is loaded, lifts the finger and waits there for the
        /// older page (the `topwait` pass; Aziz on a phone, 2026-12-08: the chat went to its newest row
        /// when the page landed). When a page has gone in above and the rows have been still for half
        /// a second, up again, `pages` times or until the chat's first turn. `band`: they wait pulled 40 pt
        /// past the top, the page still gliding (the rubber band), not at rest on it.
        case restAtTop(pages: Int, band: Bool)
        /// A fling up to the top of the rows held, where room is kept above them for turns not held
        /// (the `length` indicator), or to the chat's first turn.
        case flingToRows
        /// A finger pulls the page at `velocity` for a tenth of a second and lets go, the page
        /// still moving, or (`rests`) holds it still for a fifth of a second first (the `overpull` pass).
        case flick(velocity: CGFloat, rests: Bool)
        /// The system's memory warning, posted once (the `textmem` pass): what the app gives back.
        case memoryWarning
        /// A tap on a disclosure of a native row on screen, through the row's own tap action: the one
        /// nearest `place` of the band (0 its top, 1 its bottom) among the kinds tapped least so far.
        /// `close`: the one opened last, closed again.
        case toggle(place: CGFloat, close: Bool)
        /// A slow drag toward older turns until a closed disclosure sits near `place` of the band.
        case findToggle(place: CGFloat)
        /// A slow drag toward older turns until a code card cut short ("Show all N lines") shows.
        case findCapped
        /// A tap on that card's "Show all N lines".
        case showAll
        /// Text and Width's size for this chat goes to `step` (0: Actual Size).
        case zoom(step: Int)
        /// The window turns to landscape, or back.
        case rotate(landscape: Bool)
        /// The stress Mac streams one event turn of this kind (`StressCodexMac.Stream.event`): waits for it to start.
        case streamEvent(String)
        /// Nothing moves the offset until `what` holds, and for `tail` seconds after it (or the step's time is up).
        case until(Await, tail: Double)
        /// One thing done through the chat's own entry points at the step's first frame; then nothing moves the offset.
        case act(Act)
        /// A draft goes into the composer's field (the `sendturn` pass).
        case compose(String)
        /// The draft is sent as the send button sends it; the step runs until the turn it started has ended
        /// and a second and a half more.
        case sendTurn
        /// The shell changes the open workspace's tabs as a Mac does (`touchNotification`), `times` times two
        /// seconds apart, the first a second into the step.
        case touches(kind: String, times: Int)
        /// Disclosures tapped open and shut one after another, by kind, until each kind has
        /// `kindTaps` taps or the step's time is up: reading up the chat (the steps under each
        /// "Worked for" line as it opens), or (`stream`) following a turn that streams.
        case tapKinds(stream: Bool)
    }

    /// What an `until` step waits for.
    private enum Await {
        /// An approval is asked, or a question.
        case ask, question
        /// No turn runs.
        case idle
        /// Nothing: the step runs its whole time.
        case never
        /// The newest subagent runs, or has ended.
        case subagent(running: Bool)
    }

    /// What an `act` step does.
    private enum Act {
        /// Allow on the approval asked; the first option of each of the question's items.
        case allow, answer
        /// A message steered into the running turn; Stop.
        case steer, stop
        /// Find in Chat: opened on a query, the next match, the one before, Done.
        case findOpen(String), findNext, findPrevious, findClose
        /// The system's memory warning.
        case memoryWarning
    }

    /// Every frame of a `sendTurn` step (`trace` in its line).
    private struct Trace {
        var frames: [[NSNumber]] = []
        var events: [[Any]] = []
        var heavy: [[String: Any]] = []
        var heavyRaw: [ChatFrameSampler.Raw?] = []
        var turnsBefore = 0
        var sawRunning = false, sawFirst = false, sawText = false
        var endedAt: CFTimeInterval?
        var lastBytes = 0, lastItems = 0
        var lastGrowMs = 0.0
        var title = ""
        var touched = 0
        /// With the sampler on: the turn's start (the send to half a second after the answer's first text)
        /// and its end (its last growth to a second after it ended), taken as each window closes.
        var sentWall: CFTimeInterval = 0
        var textWall: CFTimeInterval?
        var lastGrowWall: CFTimeInterval = 0
        var startRaw: ChatFrameSampler.Raw?
        var endRaw: ChatFrameSampler.Raw?
        var tookStart = false, tookEnd = false
    }

    /// A tap of the `kinds` pass while it is watched.
    private struct KindTap {
        var key: String
        var id: String
        var open: Bool
        var since: CFTimeInterval
        var route: String
        var following: Bool
        var content: CGFloat = 0
    }

    /// A row a step watches (the row tapped, or the reader's first row before the chat's size
    /// changes): where it was on screen as the step began, and how far it, the row above it and the
    /// rows under it went from there, as laid out and as drawn.
    private struct Watch {
        var id: String
        var y0: CGFloat
        var aboveID: String?
        var aboveY0: CGFloat
        var kind: String
        var height0: CGFloat
        var following0: Bool
        var route = ""
        var frames = 0, lostFrames = 0
        var end: CGFloat = 0, worst: CGFloat = 0, drawnWorst: CGFloat = 0, lineStep: CGFloat = 0
        var aboveWorst: CGFloat = 0, belowStep: CGFloat = 0
        /// The row above: the largest step it was drawn to take in a frame.
        var aboveStep: CGFloat = 0
        var aboveLast: CGFloat?
        var lastDrawn: CGFloat?
        var lastBelow: [String: CGFloat] = [:]
        /// The largest one-frame step of the row or of a row under it: when, and what the list said then.
        var stepAtMs = -1.0
        var why = ""
        var find = ""
        /// The cells under the row as the step began, each followed as a view (a row taken out of
        /// the list gives its place in the list to another the same frame): the largest step one
        /// of them was drawn to take in a frame.
        var cells: [(cell: UICollectionViewCell, last: CGFloat)] = []
        var cellStep: CGFloat = 0
        var cellStepAtMs = -1.0
    }

    private struct Step {
        var pass: String
        var name: String
        var drive: Drive
        /// The longest the step runs.
        var seconds: Double
        /// The fling goes on into the next step (a jump tapped mid-fling).
        var keepsMomentum = false
        /// Its line is not printed (moving between phases).
        var quiet = false
    }

    private struct ShiftRecord {
        var pt: Double
        var id: String
        var kind: String
        var phase: String
        var pass: String
        var atMs: Double
        var contentDelta: Double
        var paged: Bool
        var running: Bool
        var applied: Double
        var counts: [String: Double] = [:]

        var json: [String: Any] {
            var did: [String: Any] = [:]
            for (name, value) in counts { did[String(name.dropFirst(5))] = num(value, 1) }
            return ["did": did, "pt": num(pt), "row": id, "kind": kind, "phase": phase, "pass": pass, "atMs": num(atMs, 0),
             "contentDelta": num(contentDelta, 1), "paged": paged, "running": running, "applied": num(applied, 1)]
        }
    }

    private struct Stats {
        var frames = 0
        var seconds = 0.0
        var over20 = 0, over33 = 0, over100 = 0
        var worstFrameMs = 0.0
        var anchorFrames = 0, anchorLost = 0, followFrames = 0
        var shifts = 0
        var shiftTotal = 0.0, shiftWorst = 0.0
        var worstShifts: [ShiftRecord] = []
        var resizes = 0
        var resizeWorst = 0.0
        /// Frames where two drawn rows cover the same points (one row drawn over another).
        var overlapFrames = 0
        var overlapWorst = 0.0
        var overlapAt = ""
        var blankFrames = 0
        var blankWorst = 0.0
        var blankAt = ""
        /// Frames with the top or the bottom edge spinner drawn on screen (`ChatEdgeSpinners`).
        var spinnerTop = 0, spinnerBottom = 0
        var heightJumps = 0
        var heightJumpTotal = 0.0, heightJumpWorst = 0.0
        var heightPaged = 0, heightStream = 0
        var edgeWaitFrames = 0
        var edgeWaitMs = 0.0, edgeWaitLongestMs = 0.0
        var traveled = 0.0
        var pageEvents = 0
        var reversals = 0
        var reachedEdge: Bool?
        var stalled = false
        var landMs: Double?
        var topFollowFrames = 0
        /// The chat took up following with the reader more than 80 pt from the newest row and no jump
        /// asked for: times it did, and how far the reader was from the newest row at the worst.
        var grabs = 0, grabWorstPt = 0.0
        /// The `topwait` pass: pages that went in above the resting reader, the frames they rested, the
        /// longest wait for a page, and how far the offset is from the newest row at the end.
        var restPages = 0, restFrames = 0, restLongestMs = 0.0
        var endFromBottomPt: Double?
        /// The `knob` pass: where the indicator was put, and what showed there.
        var knob: [String: Any]?
        var landedOnFirstTurn: Bool?
        /// Where the chat's first page was when Jump to top was asked: `disk` (this phone's),
        /// `kept` (read ahead from the Mac), `wait` (still on the Mac), `memory` (in the list).
        var topRoute: String?
        /// After a jump or a status-bar tap, by the rows as drawn (a row on screen in two frames running):
        /// frames they moved, how far in all, the times they turned back, frames with no row in common
        /// (a cut), and when they last moved.
        var moveFrames = 0, movedPt = 0.0, turns = 0, cuts = 0, lastMoveMs = 0.0
        /// Where the step ended: the offset's distance from the top, and whether the chat follows.
        var endFromTopPt: Double?
        var endFollowing: Bool?
        var tapRoute: String?
        var measureMs = 0.0, heldPt = 0.0
        var counts: [String: Double] = [:]
        /// Following the newest row: frames the bottom was off its pin, the rows' largest move in a
        /// frame, moves over 40 pt (a snap), and moves back down right after a move up (a jitter).
        var pinFrames = 0, pinWorst = 0.0, followWorst = 0.0, followSnaps = 0, followJitters = 0, pinSeen = 0
        /// Following: frames the rows moved back down (and the most), frames by how far they moved
        /// (to 4 pt, to 12, to 40), the points they moved and the content grew, and the largest moves.
        var followBack = 0, followBackWorst = 0.0, followSmall = 0, followMid = 0, followLarge = 0
        var followMoved = 0.0, followGrew = 0.0
        var followBig: [[String: Any]] = []
        var followBacks: [[String: Any]] = []
        /// Following: frames the rows rose by more than the follow chase drew in them (and the most),
        /// chase ticks that drew more than 25 ms, the chase's largest step, the first such frames, and
        /// (`followFine`) frame by frame where the newest row's bottom was against the composer's top
        /// and how far the rows moved, in thirds of a point.
        var followOver = 0, followOverWorst = 0.0, chaseLate = 0, chaseStepWorst = 0.0, endRoomMax = 0.0
        var followOvers: [[String: Any]] = []
        var pinTrace: [Int] = [], moveTrace: [Int] = []
        /// An `until` step: when what it waited for came (ms into the step; nil: it never did). An `act`: what it did.
        var eventAtMs: Double?
        var eventDid = ""
        /// A step that waits for the turn's end, under a reader who follows: when the end was first seen,
        /// the frames from then on, those in which the rows moved (nothing arrives and no finger is down:
        /// each is a move the reader did not ask for), the largest, their sum, and the first of them
        /// (ms after the end, points).
        var endAt: CFTimeInterval?
        var endFrames = 0, endMoves = 0, endMoveWorst = 0.0, endMoveSum = 0.0, endSeen = 0
        var endMoveList: [[NSNumber]] = []
        /// The pictures of text kept (`chat.textPictureMB`) at their most in the step.
        var pictureMaxMB = 0.0
        /// The streaming answer's size in the store (UTF-8 bytes) when the step began, and the
        /// time on the wall then (`ChatFrameSampler` reads the step's samples by it).
        var bytesStart = 0
        var wallStart = 0.0
        /// The system's uptime when the step began (the stall-stack log's clock).
        var upStart = 0.0
        var seedMissKinds: [String: Int] = [:]
        var worstFrames: [[String: Any]] = []
        /// Frames by the main thread's own CPU time in them (what a loaded host cannot add to): a
        /// frame over 8 ms of it misses a 120 Hz frame, over 16 ms a 60 Hz one.
        var cpuOver8 = 0, cpuOver12 = 0, cpuOver16 = 0
        var worstCpuMs = 0.0
        /// The frame's two halves on the main thread, in ms over the step: the display link's tick (the
        /// bench's write, and the list's layout pass with its cells) and what follows it until the run
        /// loop sleeps (the frame's commit: drawing, backing stores, SwiftUI's update). Wall time and
        /// the thread's own CPU time: wall over CPU is time the thread waited inside its work.
        var tickMs = 0.0, tickCpuMs = 0.0, afterMs = 0.0, afterCpuMs = 0.0
        var afterOver4 = 0, afterOver8 = 0, afterOver16 = 0, afterWorstMs = 0.0
        var afterCpuOver4 = 0, afterCpuOver8 = 0, afterCpuWorstMs = 0.0
        var cpuFrames: [[String: Any]] = []
        /// Every frame over 16 ms of the main thread's CPU (the first 24): its tick and what followed
        /// it, the list's counters over it, and with the sampler on what ran.
        var cpu16Frames: [[String: Any]] = []
        var cpu16Raw: [ChatFrameSampler.Raw?] = []
        /// Picture mode's own main-thread work per frame (asks, landings, showing, drawing on the spot):
        /// the step's total, its worst frame, and the frames it took over 4 and over 8 ms of.
        var textMs = 0.0, textWorstMs = 0.0, textOver4 = 0, textOver8 = 0
        /// With `ChatFrameSampler` on: what the main thread ran in each frame over 33 ms (the first few).
        var sampledFrames: [[String: Any]] = []
        /// The samples of the frames above, by place in their list, named when the phase reports.
        var sampledRaw: [ChatFrameSampler.Raw] = []
        var cpuRaw: [Double: ChatFrameSampler.Raw] = [:]
        var memMaxMB = 0.0
        /// Frames over 33 ms: how many had a page come or go, and in how many the main thread worked
        /// for most of the frame (the rest waited: for the host's CPU, or on something else).
        var slowPaged = 0
        var slowWorking = 0
        /// Of the rest: the main thread was awake but not running (held up inside its work), or its
        /// run loop slept through the frame (the frame came late from outside the app's main thread).
        var slowHeld = 0
        var slowAsleep = 0
        /// The list's counters summed over the frames over 33 ms, and when in the step each came.
        var slowCounts: [String: Double] = [:]
        var slowAt: [Int] = []
        /// The most turns the chat held in memory at once (its window, however far the reader went).
        var turnsMax = 0
        var cpuStart = 0.0, mainCpuStart = 0.0
        /// What the shift recorder (`ChatShiftRecorder`) sent in the phase: its first events, and
        /// the largest shift in one frame.
        var truthEvents: [String] = []
        var truthWorst = 0.0, truthInWorst = 0.0
        /// The `overpull` pass: the room above the rows as the pull began, how far into it the page
        /// went, frames it was there, and how long after the finger let go the offset was back at the rows.
        var pullRoom = 0.0, pullMost = 0.0, pullBackMs: Double?
        var pullFrames = 0
        /// Following: frames the page went further from its pin with nothing growing, and the most.
        var pinLeft = 0, pinLeftWorst = 0.0

        mutating func note(_ shift: ShiftRecord) {
            shifts += 1
            shiftTotal += abs(shift.pt)
            shiftWorst = max(shiftWorst, abs(shift.pt))
            worstShifts.append(shift)
            worstShifts.sort { abs($0.pt) > abs($1.pt) }
            if worstShifts.count > 10 { worstShifts.removeLast() }
        }
    }

    /// A row's place on screen after the bench's write: where it must still be next frame.
    private struct Expect {
        var id: String
        var y: CGFloat
        var fromCenter: CGFloat
    }

    private let port: Port
    private var link: CADisplayLink?
    private var steps: [Step] = []
    private var passes: [String] = []
    private var stepIndex = -1
    private var stats = Stats()
    /// `store.isRunning` as last seen, and how often it and the composer's send button changed (the Stop blink).
    private var lastRunning: Bool?
    private var runningChanges = 0
    private var primaryChanges = 0
    private var stepStart: CFTimeInterval = 0
    private var stepFrames = 0
    private var pass = "idle"
    private var lastTimestamp: CFTimeInterval = 0
    private var startedAt: CFTimeInterval = 0
    private var readyFrames = 0
    private var offScreenFrames = 0
    private var expects: [Expect] = []
    private var expectApplied: CGFloat = 0
    private var lastHeight: CGFloat = 0
    private var lastCounts: [Int] = []
    private var lastDelta: CGFloat = 0
    private var edgeFrames = 0
    private var edgeWaitRun = 0.0
    private var landRun = 0
    private var landAt: Double?
    private var zigzagLeg = 0
    private var zigzagLegStart: CFTimeInterval = 0
    private var jumped = false
    private var jumpAt: CFTimeInterval = 0
    /// `jumpTouched`: when the finger came down (nil: not yet).
    private var touchAt: CFTimeInterval?
    /// Each row's place on screen last frame, and the rows' last move (`noteRowMotion`).
    private var drawnBefore: [String: CGFloat] = [:]
    private var lastRowMove: CGFloat = 0
    private var stillFrames = 0
    private var gauges: [String: Double] = [:]
    private static let runCounted: Set<String> = ["chat.reloads", "chat.reloadTail", "chat.reloadChecked", "chat.reloadMismatch", "chat.reloadCheckSkipped", "chat.tailDiffWhole", "chat.tailFoldWhole", "chat.tailEnvWhole", "chat.paceReleased", "chat.paceTwiceDiffers", "chat.paceSecondDiffered", "chat.reloadPlanted", "chat.reloadRowsChecked"]
    private var results: [[String: Any]] = []
    private var allShifts: [ShiftRecord] = []
    private var memMaxMB = 0.0
    /// The shift recorder's count over the whole run, quiet steps too.
    private var truthFrames = 0.0, truthPt = 0.0, truthWorst = 0.0
    private var truthInFrames = 0.0, truthInWorst = 0.0
    private var truthEvents: [String] = []
    private var openTraces: [String] = []
    private var letGoAt: CFTimeInterval?
    private var watch: Watch?
    /// The disclosure taps so far: by kind, and the ones still open (newest last).
    private var toggledKinds: [String: Int] = [:]
    private var openedKeys: [(key: String, id: String)] = []
    /// The `kinds` pass: the tap being watched, what it opened and has not shut yet, the keys it
    /// tapped, its taps by place and kind, when it may tap next, and whether it drags up the chat.
    private var kindTap: KindTap?
    private var kindOpened: [(key: String, id: String)] = []
    private var kindTapped: Set<String> = []
    private var kindTapCounts: [String: Int] = [:]
    private var kindSeen: [String: Int] = [:]
    private var kindSeenIDs: Set<String> = []
    private var kindSeenSaid: Set<String> = []
    private var kindWait: CFTimeInterval = 0
    private var kindDragging = false
    /// How far the lowest row both frames show moved this frame, following (`checkAnchors`).
    private var frameMoved = 0.0
    private var lastPinOff = 0.0
    private var trace: Trace?
    /// The step's start on `CACurrentMediaTime` (the display link's `stepStart` is the frame's target time).
    private var stepStartWall: CFTimeInterval = 0
    private var lastLayoutCpuMs = 0.0
    /// What the last find step came to (`findToggle`, `findCapped`).
    private var lastFind = ""
    /// The list's seed, sizing and shift counters over the whole run, the open and the quiet steps too.
    private var runCounts: [String: Double] = [:]
    private var runMissKinds: [String: Int] = [:]
    private let speed: CGFloat
    private let edgeSeconds: Double
    private let logURL: URL?
    private let jsonURL: URL?
    private let liveLog: String?
    /// The switches as the app read them when the bench was made (`ChatEventSwitches.benchRecord`).
    private let switchesAtStart = ChatEventSwitches.benchRecord()

    private init(port: Port) {
        self.port = port
        let environment = ProcessInfo.processInfo.environment
        speed = CGFloat(environment["CMUX_MOBILE_CHAT_BENCH_SPEED"].flatMap(Double.init) ?? 8000)
        edgeSeconds = environment["CMUX_MOBILE_CHAT_BENCH_EDGE_S"].flatMap(Double.init) ?? 45
        passes = (environment["CMUX_MOBILE_CHAT_BENCH_PASSES"] ?? "topwait,idle,stream").split(separator: ",").map(String.init)
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
        logURL = documents?.appending(path: "chat-bench.log")
        jsonURL = documents?.appending(path: "chat-bench.json")
        liveLog = environment["CMUX_LIVE_CODE_DIR"].map { $0 + "/live-code.log" }
        super.init()
    }

    private func begin() {
        if let logURL { try? Data().write(to: logURL) }
        if let jsonURL { try? FileManager.default.removeItem(at: jsonURL) }
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(perfGauge(_:)), name: ChatPerfSignal.gaugeName, object: nil)
        center.addObserver(self, selector: #selector(perfCount(_:)), name: ChatPerfSignal.countName, object: nil)
        center.addObserver(self, selector: #selector(perfEvent(_:)), name: ChatPerfSignal.eventName, object: nil)
        // How long the main run loop was awake in each frame.
        let observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue | CFRunLoopActivity.afterWaiting.rawValue,
                                                          true, 0) { [weak self] _, activity in
            MainActor.assumeIsolated {
                guard let self else { return }
                let now = CACurrentMediaTime()
                if activity == .afterWaiting {
                    self.awakeSince = now
                } else if self.awakeSince > 0 {
                    self.frameAwake += now - self.awakeSince
                    self.awakeSince = 0
                }
            }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        // Last before the run loop sleeps, after the frame's commit: the end of what followed the tick.
        let last = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, true, CFIndex.max) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.noteAfterTick() }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), last, .commonModes)
        let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
        link.add(to: .main, forMode: .common)
        self.link = link
        startedAt = CACurrentMediaTime()
        emit("waiting")
    }

    @objc private func perfGauge(_ note: Notification) {
        guard let name = note.userInfo?["name"] as? String, let value = note.userInfo?["value"] as? Double else { return }
        gauges[name] = value
        if name == "chat.textPictureMB" { stats.pictureMaxMB = max(stats.pictureMaxMB, value) }
    }

    /// What the main thread did from the last tick's end to now goes to the step's `after` numbers:
    /// called as the run loop goes to sleep, and by the next tick if it never slept between the two.
    private func noteAfterTick() {
        guard tickEnded > 0 else { return }
        let wall = (CACurrentMediaTime() - tickEnded) * 1000
        let cpu = (Self.cpuSeconds(CLOCK_THREAD_CPUTIME_ID) - tickEndedCpu) * 1000
        tickEnded = 0
        stats.afterMs += wall
        stats.afterCpuMs += cpu
        if wall > 4 { stats.afterOver4 += 1 }
        if wall > 8 { stats.afterOver8 += 1 }
        if wall > 16 { stats.afterOver16 += 1 }
        if cpu > 4 { stats.afterCpuOver4 += 1 }
        if cpu > 8 { stats.afterCpuOver8 += 1 }
        stats.afterWorstMs = max(stats.afterWorstMs, wall)
        stats.afterCpuWorstMs = max(stats.afterCpuWorstMs, cpu)
        lastAfterCpuMs = cpu
    }

    /// The last tick's CPU time and that of what followed it (a heavy frame's two halves).
    private var lastTickCpuMs = 0.0
    private var lastAfterCpuMs = 0.0

    private var frameCounts: [String: Double] = [:]
    /// When the last tick returned (0: what followed it is counted already), and the thread's CPU time then.
    private var tickEnded: CFTimeInterval = 0
    private var tickEndedCpu = 0.0
    private var frameCpuStart = 0.0
    private var frameWallStart: CFTimeInterval = 0
    private var awakeSince = 0.0
    private var frameAwake = 0.0
    private var lastFollowMove = 0.0
    private var seedMissRows: [[String: String]] = []
    private var lastFrameCounts: [String: Double] = [:]

    @objc private func perfEvent(_ note: Notification) {
        guard let name = note.userInfo?["name"] as? String, let detail = note.userInfo?["detail"] as? String else { return }
        if name == "chat.seedMiss" {
            stats.seedMissKinds[detail, default: 0] += 1
            runMissKinds[detail, default: 0] += 1
        }
        if name == "chat.edgeBlock" {
            emit(Self.line(["phase": "block", "change": detail, "step": stepIndex >= 0 ? steps[stepIndex].name : "",
                            "atMs": num((CACurrentMediaTime() - startedAt) * 1000, 0)]))
        }
        if name == "chat.composerPrimary" {
            if trace != nil { trace?.events.append([num((CACurrentMediaTime() - stepStartWall) * 1000, 1), "primary:" + detail]) }
            primaryChanges += 1
            emit(Self.line(["phase": "primary", "state": detail, "step": stepIndex >= 0 ? steps[stepIndex].name : "",
                            "atMs": num((CACurrentMediaTime() - startedAt) * 1000, 0)]))
        }
        if name == "chat.seedMissRow", seedMissRows.count < 8 {
            let parts = detail.split(separator: "|").map(String.init)
            let kind = parts.first.flatMap { port.list?.row($0) }.map { kind -> String in
                let text = String(describing: kind)
                return String(text.prefix(160)) + " … " + String(text.suffix(260))
            } ?? "?"
            let id = parts.first ?? ""
            let index = seedMissRows.count
            seedMissRows.append(["row": id, "seed": parts.dropFirst().first ?? "", "cell": parts.last ?? "", "kind": kind,
                                 "noted": port.list?.benchTrace(id) ?? "?"])
            // Measured off screen again, now and a moment later: whichever of the two it agrees with was right.
            Task { @MainActor [weak self] in
                guard let self, index < self.seedMissRows.count else { return }
                self.seedMissRows[index]["again"] = self.port.list?.benchMeasure(id).map { "\($0)" } ?? "?"
                self.seedMissRows[index]["cellNow"] = self.port.list?.cell(for: id).map { "\($0.frame.height)" } ?? "none"
                try? await Task.sleep(for: .milliseconds(600))
                guard index < self.seedMissRows.count else { return }
                self.seedMissRows[index]["againLater"] = self.port.list?.benchMeasure(id).map { "\($0)" } ?? "?"
                self.seedMissRows[index]["cellLater"] = self.port.list?.cell(for: id).map { "\($0.frame.height)" } ?? "none"
                self.seedMissRows[index]["kindLater"] = self.port.list?.row(id).map { String(String(describing: $0.kind).suffix(200)) } ?? "?"
            }
        }
        // Waiting turns put in as they were, and a SwiftUI row that took over 8 ms to measure: when, and which.
        if name == "chat.forced" || name == "chat.slowMeasure", stats.seedMissKinds.count < 60 {
            let at = Int((CACurrentMediaTime() - stepStart) * 1000)
            stats.seedMissKinds[(name == "chat.forced" ? "forced " : "slow ") + detail + " at \(at)ms", default: 0] += 1
        }
        if name == "chat.resized", stats.seedMissKinds.count < 60 {
            stats.seedMissKinds["r " + detail, default: 0] += 1
            runMissKinds["r " + detail, default: 0] += 1
        }
        // How the opening rows' hold ended (`chat.openLand`): by the stack's height, or by the frames.
        // What the chat did as it opened is printed as it comes: a chat that stays empty runs no phase, and a
        // chat opened again while the bench rests is not the bench's own.
        if name == "chat.openTrace" {
            openTraces.append(detail)
            emit("{\"openTrace\":\"" + detail + "\"}")
        }
        if name == "chat.openHold" { emit("{\"openHold\":\"" + detail + "\"}") }
        if name == "chat.mismatchDetail" {
            let step = stepIndex >= 0 && stepIndex < steps.count ? steps[stepIndex].pass + "/" + steps[stepIndex].name : ""
            emit("{\"mismatchDetail\":\"" + detail + "\",\"step\":\"" + step + "\"}")
        }
        if name == "chat.shift" {
            let step = stepIndex >= 0 && stepIndex < steps.count ? steps[stepIndex].name : ""
            emit("{\"shift\":\"" + detail + "\",\"step\":\"" + step + "\"}")
        }
        if name == "chat.openHold", runMissKinds.count < 60 {
            runMissKinds["open " + detail, default: 0] += 1
        }
        if name == "chat.fitMiss", runMissKinds.count < 60 {
            stats.seedMissKinds["fit " + detail, default: 0] += 1
            runMissKinds["fit " + detail, default: 0] += 1
        }
        if name == "chat.shift" || name == "chat.shift.anim" {
            let text = (name == "chat.shift" ? "" : "anim ") + detail
            if stats.truthEvents.count < 6 { stats.truthEvents.append(text) }
            if truthEvents.count < 24 { truthEvents.append((stepIndex >= 0 ? steps[stepIndex].name : "") + ": " + text) }
        }
    }

    @objc private func perfCount(_ note: Notification) {
        guard let name = note.userInfo?["name"] as? String, let by = note.userInfo?["by"] as? Double else { return }
        stats.counts[name, default: 0] += by
        frameCounts[name, default: 0] += by
        // The run's own counts, the steps that print no line included: the list's seed, sizing and
        // shift counters, and the reload check's (a new prompt arrives in such a step).
        if Self.runCounted.contains(name) || name.hasPrefix("chat.mismatch.") || name.hasPrefix("chat.seed") || name.hasPrefix("chat.sized")
            || name.hasPrefix("chat.resized") || name.hasPrefix("chat.shift.") || name.hasPrefix("chat.late") || name.hasPrefix("chat.near")
            || name == "chat.forcedIn" || name == "chat.opens" || name == "chat.measuredNow" || name == "chat.foldSpring" || name == "chat.relayoutHeldPt" {
            runCounts[String(name.dropFirst(5)), default: 0] += by
        }
        switch name {
        case "chat.measureMs": stats.measureMs += by
        case "chat.heldPt": stats.heldPt += by
        case "chat.shift.frames": truthFrames += by
        case "chat.shift.pt":
            // One post a shift frame: its size.
            truthPt += by
            truthWorst = max(truthWorst, by)
            stats.truthWorst = max(stats.truthWorst, by)
        case "chat.shift.inFrames": truthInFrames += by
        case "chat.shift.inPt":
            // One post a frame in which rows on screen were pushed apart: by how much.
            truthInWorst = max(truthInWorst, by)
            stats.truthInWorst = max(stats.truthInWorst, by)
        default: break
        }
    }

    private func plan(screen: CGFloat) {
        if let rows = Int(ProcessInfo.processInfo.environment["CMUX_MOBILE_CHAT_BENCH_ROWS"] ?? ""), rows > 0 {
            steps += [
                Step(pass: "grow", name: "growList", drive: .grow(rows: rows), seconds: 300),
                Step(pass: "grow", name: "grown", drive: .rest, seconds: 3),
            ]
        }
        for (index, name) in passes.enumerated() {
            func quiet(_ label: String, _ drive: Drive, _ seconds: Double) -> Step { Step(pass: name, name: label, drive: drive, seconds: seconds, quiet: true) }
            let toNewest = [quiet("toBottom", .jump(toTop: false), 8), quiet("settle", .rest, 1)]
            if name == "laterows" {
                // The rows a reload leaves at estimated heights (past the list's measure bound), where a
                // reader can see them: as the chat opens, a few screens above, at the chat's first turns
                // after a jump to the top, and back at the newest.
                steps += [
                    Step(pass: name, name: "afterOpen", drive: .rest, seconds: 2.5),
                    Step(pass: name, name: "dragUpThreeScreens", drive: .drag(velocity: -1.5 * screen), seconds: 2),
                    Step(pass: name, name: "restAbove", drive: .rest, seconds: 1.5),
                    Step(pass: name, name: "jumpToTop", drive: .jump(toTop: true), seconds: 12),
                    Step(pass: name, name: "afterJumpToTop", drive: .rest, seconds: 8),
                    Step(pass: name, name: "jumpToBottom", drive: .jump(toTop: false), seconds: 8),
                    Step(pass: name, name: "afterJumpToBottom", drive: .rest, seconds: 2.5),
                ]
                continue
            }
            if name == "lateseek" {
                // The indicator dragged to far places: each opens a page of the chat at its first turns
                // (a seek), and its rows go in past the measure bound when the bound is small.
                for place in [0.5, 0.15, 0.8, 0.35] {
                    steps.append(Step(pass: name, name: "seekTo\(Int(place * 100))", drive: .knob(place: place), seconds: 20))
                    steps.append(Step(pass: name, name: "restAt\(Int(place * 100))", drive: .rest, seconds: 2.5))
                }
                steps += toNewest
                continue
            }
            if name == "textsize" || name == "width" {
                // Every row is laid out again (a new text size, a new width): following, two screens
                // above, and far above, where the rows on screen are past the newest ones a reload measures.
                func change(_ label: String, _ on: Bool) -> Step {
                    Step(pass: name, name: label, drive: name == "textsize" ? .zoom(step: on ? 1 : 0) : .rotate(landscape: on), seconds: 3)
                }
                if index > 0 { steps += toNewest }
                steps += [
                    change("changeFollowing", true), change("backFollowing", false),
                    quiet("dragUpTwoScreens", .drag(velocity: -2 * screen / 0.8), 0.8), quiet("rest", .rest, 1),
                    change("changeAbove", true), change("backAbove", false),
                    quiet("flingUpFar", .fling(velocity: -speed), 1.2), quiet("rest", .rest, 1.5),
                    change("changeFar", true), change("backFar", false),
                ]
                continue
            }
            if name == "disclose" {
                func open(_ label: String, _ place: CGFloat) -> Step { Step(pass: name, name: "open" + label, drive: .toggle(place: place, close: false), seconds: 1.4) }
                func close(_ label: String) -> Step { Step(pass: name, name: "close" + label, drive: .toggle(place: 0, close: true), seconds: 1.4) }
                if index > 0 { steps += toNewest }
                func find(_ place: CGFloat) -> [Step] { [quiet("find", .findToggle(place: place), 25), quiet("rest", .rest, 0.6)] }
                // Following the newest row: each tap starts there.
                for (n, place) in [0.8, 0.5, 0.2].enumerated() {
                    steps += [open("Following\(n + 1)", place), close("Following\(n + 1)")] + toNewest
                }
                // Reading above: a disclosure near the top, the middle and the bottom of the screen, then
                // one of what it showed (a tool row, a thought, a group), then both closed, the last first.
                steps += [quiet("dragUp", .drag(velocity: -1.5 * screen / 0.8), 0.8), quiet("rest", .rest, 1)]
                for (n, place) in [0.15, 0.5, 0.85].enumerated() {
                    steps += find(place)
                    steps += [open("Above\(n + 1)", place), open("AboveInner\(n + 1)", min(0.9, place + 0.08)),
                              close("AboveInner\(n + 1)"), close("Above\(n + 1)")]
                }
                // The same beside a turn that streams, and following it.
                steps += [quiet("streamOn", .stream(on: true), 20), quiet("rest", .rest, 1.5)]
                steps += find(0.4)
                steps += [open("BesideStream", 0.4), open("BesideStreamInner", 0.5), close("BesideStreamInner"), close("BesideStream")]
                steps += toNewest
                for n in 1...2 { steps += [open("FollowingStream\(n)", 0.4), close("FollowingStream\(n)")] + toNewest }
                steps.append(quiet("streamOff", .stream(on: false), 0.2))
                continue
            }
            if name == "showall" {
                // "Show all N lines" on three code cards the reader comes to on the way up, the third
                // beside a turn that streams.
                if index > 0 { steps += toNewest }
                for n in 1...3 {
                    if n == 3 { steps.append(quiet("streamOn", .stream(on: true), 20)) }
                    steps += [quiet("findCard\(n)", .findCapped, 30), quiet("rest", .rest, 1)]
                    steps.append(Step(pass: name, name: n == 3 ? "showAllBesideStream" : "showAll\(n)", drive: .showAll, seconds: 2))
                }
                steps.append(quiet("streamOff", .stream(on: false), 0.2))
                continue
            }
            if name == "kinds" {
                // Each kind of disclosure tapped open and shut `kindTaps` times, a `tap` line each: reading
                // up the chat (a lone tool row, a group and an edit card are the steps under a finished
                // turn's "Worked for" line), then following a turn that streams.
                // The stream first: the turns it leaves are what the reader then goes up through.
                steps += toNewest
                steps.append(quiet("streamOn", .stream(on: true), 20))
                steps += toNewest
                steps.append(Step(pass: name, name: "tapKindsStream", drive: .tapKinds(stream: true), seconds: 100))
                steps.append(quiet("streamOff", .stream(on: false), 0.2))
                steps += [quiet("rest", .rest, 4)] + toNewest
                steps += [quiet("dragUp", .drag(velocity: -0.5 * screen / 0.5), 0.5), quiet("rest", .rest, 0.6)]
                steps.append(Step(pass: name, name: "tapKindsAbove", drive: .tapKinds(stream: false), seconds: 130))
                continue
            }
            if name == "foldturn" || name == "followfine" {
                // Turns stream, end and fold their tool calls into "Worked for Ns": under a reader who
                // follows, and (`foldturn`) under one who reads a third of a screen above the newest row.
                steps.append(quiet("streamOn", .stream(on: true), 20))
                steps += toNewest
                steps.append(Step(pass: name, name: name == "foldturn" ? "followFold" : "followFine", drive: .rest, seconds: 22))
                if name == "foldturn" {
                    // A reader a quarter of a screen above the newest row has the running turn's rows on
                    // screen for a few seconds, until what streams pushes them under it.
                    for n in 1...4 {
                        steps += toNewest
                        steps.append(quiet("dragUpABit", .drag(velocity: -0.25 * screen / 0.4), 0.4))
                        steps.append(Step(pass: name, name: "readFold\(n)", drive: .rest, seconds: 8))
                    }
                }
                steps.append(quiet("streamOff", .stream(on: false), 0.2))
                steps.append(Step(pass: name, name: "restAfterStream", drive: .rest, seconds: 3))
                continue
            }
            if name == "longstream" {
                // A reader scrolling beside a long answer that streams fast (Aziz's recording of
                // 2026-12-05: the page stood for 3 to 5 frames and caught up, again and again).
                steps += [
                    Step(pass: name, name: "longStreamOn", drive: .streamLong, seconds: 20, quiet: true),
                    Step(pass: name, name: "toBottom", drive: .jump(toTop: false), seconds: 8, quiet: true),
                    Step(pass: name, name: "letItGrow", drive: .rest, seconds: 6, quiet: true),
                    Step(pass: name, name: "swayBesideSlowStream", drive: .sway, seconds: 4),
                    Step(pass: name, name: "swayBesideFastStream", drive: .sway, seconds: 14),
                    Step(pass: name, name: "streamOff", drive: .stream(on: false), seconds: 0.2, quiet: true),
                ]
                continue
            }
            if name == "firstblock" {
                // A turn begins under a reader who follows: the 4,000-word answer's first block comes in
                // (159 pt in one reload) and the follow rises to it. Last in a run: the answer streams on.
                steps += [
                    Step(pass: name, name: "toBottom", drive: .jump(toTop: false), seconds: 8, quiet: true),
                    Step(pass: name, name: "settle", drive: .rest, seconds: 1.5, quiet: true),
                    Step(pass: name, name: "fourKOn", drive: .streamFourK(burst: false), seconds: 20, quiet: true),
                    Step(pass: name, name: "follow-p1", drive: .part(0), seconds: 40),
                    Step(pass: name, name: "follow-p2", drive: .part(1), seconds: 40),
                ]
                continue
            }
            if name == "stream4k" || name == "stream4kburst" || name == "stream4kabove" {
                // One answer of about 4,000 words whose first and last tenths are the same blocks
                // (`StressCodexMac.fourKAnswer`), a phase per tenth: what showing more of it costs the
                // main thread as it grows (`mainCpuPct`, `frameCpu`, `counts` over `stream.bytes`),
                // how the rows move while the chat follows (`follow`), whether anything moves or is
                // drawn again two screens above it (`shift`, `counts.cellNative`), and what the end of
                // the turn costs. `stream4kburst`: 2,000 characters a delta.
                steps += [
                    Step(pass: name, name: "toBottom", drive: .jump(toTop: false), seconds: 8, quiet: true),
                    Step(pass: name, name: "settle", drive: .rest, seconds: 1.5, quiet: true),
                    Step(pass: name, name: "fourKOn", drive: .streamFourK(burst: name == "stream4kburst"), seconds: 20, quiet: true),
                ]
                if name == "stream4kabove" {
                    steps.append(Step(pass: name, name: "follow-p1", drive: .part(0), seconds: 40))
                    steps.append(Step(pass: name, name: "dragUpTwoScreens", drive: .drag(velocity: -2 * screen / 0.8), seconds: 0.8, quiet: true))
                    for part in 1..<10 { steps.append(Step(pass: name, name: "above-p\(part + 1)", drive: .part(part), seconds: 40)) }
                    steps.append(Step(pass: name, name: "turnEndAbove", drive: .rest, seconds: 3))
                } else if name == "stream4kburst" {
                    for part in 0..<10 { steps.append(Step(pass: name, name: "burst-p\(part + 1)", drive: .part(part), seconds: 40)) }
                    steps.append(Step(pass: name, name: "turnEndBurst", drive: .rest, seconds: 3))
                } else {
                    for part in 0..<10 { steps.append(Step(pass: name, name: "follow-p\(part + 1)", drive: .part(part), seconds: 40)) }
                    steps.append(Step(pass: name, name: "turnEnd", drive: .rest, seconds: 3))
                }
                continue
            }
            if name == "streamedits" {
                // The stress Mac's recorded turns one after another, followed: they edit files, so each
                // ends with its edited-files card and the diff that fills it in (the 4,000-word answer
                // of the other stream passes edits nothing).
                steps += [
                    Step(pass: name, name: "streamOn", drive: .stream(on: true), seconds: 20, quiet: true),
                    Step(pass: name, name: "toBottom", drive: .jump(toTop: false), seconds: 8, quiet: true),
                    Step(pass: name, name: "followEdits1", drive: .rest, seconds: 30),
                    Step(pass: name, name: "followEdits2", drive: .rest, seconds: 30),
                    Step(pass: name, name: "streamOff", drive: .stream(on: false), seconds: 0.2, quiet: true),
                    Step(pass: name, name: "afterEdits", drive: .rest, seconds: 8),
                ]
                continue
            }
            if name == "streammix" {
                // The 4,000-word answer with what else happens to a list while one streams: an older
                // page lands, a fold opens and closes, the reader jumps to the top and back, the turn
                // ends (`ChatTranscriptList.reloadsTail`'s check: `counts.reloadMismatch`).
                steps += [
                    Step(pass: name, name: "toBottom", drive: .jump(toTop: false), seconds: 8, quiet: true),
                    Step(pass: name, name: "settle", drive: .rest, seconds: 1.5, quiet: true),
                    Step(pass: name, name: "fourKOn", drive: .streamFourK(burst: false), seconds: 20, quiet: true),
                    Step(pass: name, name: "mix-p1", drive: .part(0), seconds: 40),
                    Step(pass: name, name: "pageLands", drive: .page, seconds: 5),
                    Step(pass: name, name: "mix-p2", drive: .part(1), seconds: 40),
                    Step(pass: name, name: "foldOpens", drive: .fold, seconds: 1.5),
                    Step(pass: name, name: "mix-p3", drive: .part(2), seconds: 40),
                    Step(pass: name, name: "foldCloses", drive: .fold, seconds: 1.5),
                    Step(pass: name, name: "mix-p4", drive: .part(3), seconds: 40),
                    Step(pass: name, name: "jumpToTop", drive: .jump(toTop: true), seconds: 6),
                    Step(pass: name, name: "mix-p5", drive: .part(4), seconds: 40),
                    Step(pass: name, name: "jumpToBottom", drive: .jump(toTop: false), seconds: 8),
                    Step(pass: name, name: "pageLands2", drive: .page, seconds: 5),
                ]
                for part in 5..<10 { steps.append(Step(pass: name, name: "mix-p\(part + 1)", drive: .part(part), seconds: 40)) }
                steps.append(Step(pass: name, name: "turnEndMix", drive: .rest, seconds: 3))
                continue
            }
            if name == "sendturn" {
                let turns = (ProcessInfo.processInfo.environment["CMUX_MOBILE_CHAT_BENCH_TURNS"] ?? "4,10,5").split(separator: ",").map(String.init)
                steps += [
                    Step(pass: name, name: "toBottom", drive: .jump(toTop: false), seconds: 8, quiet: true),
                    Step(pass: name, name: "settle", drive: .rest, seconds: 1.5, quiet: true),
                ]
                for turn in turns {
                    steps.append(Step(pass: name, name: "compose", drive: .compose("bench:\(turn) What does the retry budget do when a host is slow?"), seconds: 1, quiet: true))
                    steps.append(Step(pass: name, name: "turn-\(turn)", drive: .sendTurn, seconds: 90))
                }
                continue
            }
            if name == "retitle" {
                func touch(_ label: String, _ kind: String) -> Step {
                    Step(pass: name, name: label, drive: .touches(kind: kind, times: 5), seconds: 12)
                }
                steps += [
                    Step(pass: name, name: "toBottom", drive: .jump(toTop: false), seconds: 8, quiet: true),
                    Step(pass: name, name: "secondTab", drive: .touches(kind: "tabs", times: 1), seconds: 5, quiet: true),
                    touch("retitle-other-rest", "title"), touch("retitle-own-rest", "ownTitle"), touch("status-other-rest", "status"),
                    Step(pass: name, name: "longStreamOn", drive: .streamLong, seconds: 20, quiet: true),
                    Step(pass: name, name: "toBottom", drive: .jump(toTop: false), seconds: 8, quiet: true),
                    touch("retitle-other-stream", "title"), touch("retitle-own-stream", "ownTitle"), touch("status-other-stream", "status"),
                    Step(pass: name, name: "streamOff", drive: .stream(on: false), seconds: 0.2, quiet: true),
                ]
                continue
            }
            if name == "giantstream" {
                // One answer whose last block keeps growing (a 20 KB paragraph, a 1,200-line code
                // block, a 240-row table, a 150-item list, a 60 KB paragraph), read at its end and
                // then beside it. A phone's stalls (Aziz's iPhone 16 Plus, 2026-12-07) were each one
                // stretch of such an answer shown: the phases' `reloadMs` over `reloads` is what one
                // costs the main thread as the block grows.
                steps += [
                    Step(pass: name, name: "giantStreamOn", drive: .streamGiant, seconds: 20, quiet: true),
                    Step(pass: name, name: "toBottom", drive: .jump(toTop: false), seconds: 8, quiet: true),
                ]
                for part in ["paragraph", "code", "table", "list", "longParagraph"] {
                    steps.append(Step(pass: name, name: "follow-\(part)", drive: .rest, seconds: 4))
                }
                steps += [
                    Step(pass: name, name: "swayBesideGiant", drive: .sway, seconds: 8),
                    Step(pass: name, name: "streamOff", drive: .stream(on: false), seconds: 0.2, quiet: true),
                ]
                continue
            }
            if name == "knobstream" {
                // The same drags beside a turn that streams, in a long chat (Aziz on a phone,
                // 2026-12-08, about 2,000 turns): the turns in memory, the wait for rows and the
                // indicator's place, during the drags and after them.
                steps += [
                    Step(pass: name, name: "streamOn", drive: .stream(on: true), seconds: 20, quiet: true),
                    Step(pass: name, name: "toBottom", drive: .jump(toTop: false), seconds: 8, quiet: true),
                    Step(pass: name, name: "settle", drive: .rest, seconds: 1, quiet: true),
                ]
                for place in [0.5, 0.1, 0.9, 0.3, 0.7, 0.02, 0.6, 0.25, 0.98] {
                    steps.append(Step(pass: name, name: "knobTo\(Int(place * 100))", drive: .knob(place: place), seconds: 20))
                    steps.append(Step(pass: name, name: "restAt\(Int(place * 100))", drive: .rest, seconds: 1.5))
                }
                steps += [
                    Step(pass: name, name: "jumpToTop", drive: .jump(toTop: true), seconds: 20),
                    Step(pass: name, name: "pauseAfterJumpToTop", drive: .rest, seconds: 1),
                    Step(pass: name, name: "jumpToBottom", drive: .jump(toTop: false), seconds: 8),
                    Step(pass: name, name: "streamOff", drive: .stream(on: false), seconds: 0.2, quiet: true),
                ]
                continue
            }
            if name == "knobfast" {
                // A phone's sequence (Aziz's iPhone 16 Plus, 2026-12-08: 1,517 turns in memory): a long
                // chat still streaming, fast drags of the indicator, each left before its rows
                // show, then a jump to the top. What counts is the most turns in memory.
                steps += [
                    Step(pass: name, name: "streamOn", drive: .stream(on: true), seconds: 20, quiet: true),
                    Step(pass: name, name: "toBottom", drive: .jump(toTop: false), seconds: 8, quiet: true),
                    Step(pass: name, name: "settle", drive: .rest, seconds: 1, quiet: true),
                ]
                for (index, place) in [0.6, 0.2, 0.8, 0.05, 0.5, 0.95, 0.3, 0.1, 0.7, 0.4].enumerated() {
                    steps.append(Step(pass: name, name: "fastKnob\(index)To\(Int(place * 100))", drive: .knob(place: place), seconds: 0.7))
                }
                steps += [
                    Step(pass: name, name: "jumpToTop", drive: .jump(toTop: true), seconds: 60),
                    Step(pass: name, name: "pauseAfterJumpToTop", drive: .rest, seconds: 2),
                    Step(pass: name, name: "jumpToBottom", drive: .jump(toTop: false), seconds: 8),
                    Step(pass: name, name: "streamOff", drive: .stream(on: false), seconds: 0.2, quiet: true),
                ]
                continue
            }
            if name == "still" || name == "stilltop" {
                // At rest on the chat's newest rows (or its first): the screen the run ends on is the
                // same every run, for a pixel comparison of two ways to draw the rows.
                steps += [
                    Step(pass: name, name: "toEdge", drive: .jump(toTop: name == "stilltop"), seconds: 12, quiet: true),
                    Step(pass: name, name: "settle", drive: .rest, seconds: 2, quiet: true),
                ]
                continue
            }
            if name == "knob" {
                // The scroll indicator dragged through the whole track (Aziz, 2026-12-07: the knob's
                // place against the place in the chat): the middle, near each end, and back.
                steps += [
                    Step(pass: name, name: "toBottom", drive: .jump(toTop: false), seconds: 8, quiet: true),
                    Step(pass: name, name: "settle", drive: .rest, seconds: 1, quiet: true),
                ]
                for place in [0.5, 0.1, 0.9, 0.3, 0.7, 0.02] {
                    steps.append(Step(pass: name, name: "knobTo\(Int(place * 100))", drive: .knob(place: place), seconds: 20))
                    steps.append(Step(pass: name, name: "restAt\(Int(place * 100))", drive: .rest, seconds: 1.5))
                }
                continue
            }
            if name == "overpull" {
                // A finger pulls the page past the top of the rows held, into the room kept for older
                // turns, and lets go while it still moves (Aziz's recording of 2026-12-09 21:42, at
                // 72.7 s: the room showed, up to 506 pt of it, and the rows were back in one frame).
                // Each pull starts at the rows' top (a page that landed since the last one put it a page away).
                for pull in 1...6 {
                    steps.append(Step(pass: name, name: "flingUpToRowsTop", drive: .flingToRows, seconds: edgeSeconds, quiet: true))
                    steps.append(Step(pass: name, name: "pullPastRows\(pull)", drive: .flick(velocity: -5000, rests: false), seconds: 1))
                }
                // And one let go with the page standing still in the room.
                steps.append(Step(pass: name, name: "flingUpToRowsTop", drive: .flingToRows, seconds: edgeSeconds, quiet: true))
                steps.append(Step(pass: name, name: "pullPastRowsAndRest", drive: .flick(velocity: -5000, rests: true), seconds: 1.5))
                continue
            }
            if name == "open" {
                // What the chat did as it opened (`chat.openTrace`, the recorder's events before the first phase):
                // one short rest, so a run is a launch and little more.
                steps.append(Step(pass: name, name: "restAfterOpen", drive: .rest, seconds: 2))
                continue
            }
            if name == "linger" {
                // The bench rests while whoever drives the simulator leaves the chat and opens it again: the page
                // that opens then says what it did (`chat.openTrace`, `chat.shift`).
                steps.append(Step(pass: name, name: "leaveAndComeBack", drive: .rest, seconds: 40))
                continue
            }
            if name == "reopen" {
                // Turns go to this phone's disk (to the chat's first turn and back), then the bench rests
                // while whoever drives the simulator leaves the chat and comes back: the list that opens
                // then prints its `block` line (what it opens with).
                steps += [
                    Step(pass: name, name: "flingUpToTop", drive: .flingToEdge(up: true), seconds: edgeSeconds),
                    Step(pass: name, name: "flingDownToBottom", drive: .flingToEdge(up: false), seconds: edgeSeconds),
                    Step(pass: name, name: "leaveAndComeBack", drive: .rest, seconds: 60),
                ]
                continue
            }
            if name == "textmem" {
                // What the chat's memory is at rest, in a long fling and after it, after a memory warning,
                // and in the fling after that (`chat.rowText`: the pictures of text drawn ahead).
                steps += [
                    Step(pass: name, name: "toBottom", drive: .jump(toTop: false), seconds: 8, quiet: true),
                    Step(pass: name, name: "restBefore", drive: .rest, seconds: 2),
                    Step(pass: name, name: "flingUpToTop", drive: .flingToEdge(up: true), seconds: edgeSeconds),
                    Step(pass: name, name: "restAfterFling", drive: .rest, seconds: 3),
                    Step(pass: name, name: "memoryWarning", drive: .memoryWarning, seconds: 0.5),
                    Step(pass: name, name: "restAfterWarning", drive: .rest, seconds: 4),
                    Step(pass: name, name: "flingDownAfterWarning", drive: .flingToEdge(up: false), seconds: edgeSeconds),
                    Step(pass: name, name: "restEnd", drive: .rest, seconds: 2),
                ]
                continue
            }
            if name == "jumptop" {
                // Jump to top from the newest row while older pages are still on the Mac: the jump goes on
                // through each page to the chat's first turn.
                steps.append(Step(pass: name, name: "jumpToTop", drive: .jump(toTop: true), seconds: 12))
                // The jump's own step ends when the list first comes to rest; the pages go on arriving.
                steps.append(Step(pass: name, name: "throughPagesToFirstTurn", drive: .rest, seconds: edgeSeconds))
                continue
            }
            if ["jumpmid", "jumpnear", "jumpdisk", "jumpkept", "jumpstream"].contains(name) {
                // One Jump to top per run, after the setup that makes its case, with a rest after it: what
                // the frame sheets read. `mid`: from the middle of the loaded rows. `near`: from a little
                // below the chat's top (a whole short chat is loaded: `--history 20`). `disk`: the first
                // page has gone to this phone's disk (a fling to the first turn and back). `kept`: the
                // first page was read ahead before the jump. `stream`: from the middle while a turn streams.
                func rest(_ seconds: Double) -> Step { Step(pass: name, name: "rest", drive: .rest, seconds: seconds, quiet: true) }
                let flingUp = Step(pass: name, name: "flingUp", drive: .fling(velocity: -speed), seconds: 1.2, quiet: true)
                switch name {
                case "jumpmid":
                    // Two screens up from the newest row, by a slow drag (a fling at the bench's speed ends at the loaded rows' top).
                    steps += [Step(pass: name, name: "dragUp", drive: .drag(velocity: -2 * screen / 3), seconds: 3, quiet: true), rest(1.5)]
                case "jumpnear":
                    steps += [Step(pass: name, name: "flingUpToTop", drive: .flingToEdge(up: true), seconds: edgeSeconds, quiet: true), rest(1),
                              Step(pass: name, name: "dragDown", drive: .drag(velocity: 0.8 * screen), seconds: 1.5, quiet: true), rest(1)]
                case "jumpdisk":
                    steps += [Step(pass: name, name: "flingUpToTop", drive: .flingToEdge(up: true), seconds: edgeSeconds, quiet: true),
                              Step(pass: name, name: "flingDownToBottom", drive: .flingToEdge(up: false), seconds: edgeSeconds, quiet: true), rest(1.5)]
                case "jumpkept": steps.append(rest(3))
                default:
                    steps += [Step(pass: name, name: "streamOn", drive: .stream(on: true), seconds: 20, quiet: true), flingUp, rest(1)]
                }
                steps.append(Step(pass: name, name: "jumpToTop", drive: .jump(toTop: true), seconds: 12))
                steps.append(Step(pass: name, name: "afterJump", drive: .rest, seconds: 2.5))
                if name == "jumpstream" { steps.append(Step(pass: name, name: "streamOff", drive: .stream(on: false), seconds: 0.2, quiet: true)) }
                continue
            }
            if name == "jumptouch" || name == "jumptouchkept" {
                // `jumptouchkept`: the same after a rest long enough for the first page to have been read ahead.
                if name == "jumptouchkept" { steps.append(Step(pass: name, name: "rest", drive: .rest, seconds: 3, quiet: true)) }
                // Jump to top, and a finger that touches the list in the middle of the jump: the list stays where
                // the finger holds it, and nothing moves under it after.
                steps.append(Step(pass: name, name: "jumpToTopTouched", drive: .jumpTouched, seconds: 4))
                steps.append(Step(pass: name, name: "afterTouch", drive: .rest, seconds: 3))
                continue
            }
            if name == "topwait" || name == "topwaitstream" || name == "topwaitband" {
                // A reader waits at the top of what is loaded for each older page. Each is a launch of its
                // own, on the chat as it opened (its smallest window: a page taller than all that is loaded
                // is the case that failed): idle, beside a streaming turn, and pulled past the top.
                if name == "topwaitstream" {
                    steps.append(Step(pass: name, name: "streamOn", drive: .stream(on: true), seconds: 20, quiet: true))
                }
                if index > 0 || name == "topwaitstream" {
                    steps.append(Step(pass: name, name: "toBottom", drive: .jump(toTop: false), seconds: 8, quiet: true))
                    steps.append(Step(pass: name, name: "settle", drive: .rest, seconds: 1, quiet: true))
                }
                steps.append(Step(pass: name, name: "waitAtTop", drive: .restAtTop(pages: 3, band: name == "topwaitband"), seconds: edgeSeconds))
                steps.append(Step(pass: name, name: "restAfterWait", drive: .rest, seconds: 1.5))
                if name == "topwaitstream" {
                    steps.append(Step(pass: name, name: "streamOff", drive: .stream(on: false), seconds: 0.2, quiet: true))
                }
                continue
            }
            if name == "toptap" {
                // A tap on the status bar (Aziz on a phone, 2026-12-05: the list bounced again and again
                // instead of landing on the first row): from the newest row with the chat following, from
                // the middle of the history, and both again while a turn streams.
                func toBottom() -> [Step] {
                    [Step(pass: name, name: "toBottom", drive: .jump(toTop: false), seconds: 8, quiet: true),
                     Step(pass: name, name: "settle", drive: .rest, seconds: 1, quiet: true)]
                }
                func up() -> Step { Step(pass: name, name: "flingUp", drive: .fling(velocity: -speed), seconds: 1.2, quiet: true) }
                if index > 0 { steps += toBottom() }
                steps.append(Step(pass: name, name: "tapTopFromNewest", drive: .statusBar, seconds: 20))
                steps += toBottom() + [up()]
                steps.append(Step(pass: name, name: "tapTopFromMiddle", drive: .statusBar, seconds: 20))
                steps.append(Step(pass: name, name: "streamOn", drive: .stream(on: true), seconds: 20, quiet: true))
                steps += toBottom()
                steps.append(Step(pass: name, name: "tapTopFromNewestStreaming", drive: .statusBar, seconds: 20))
                steps += toBottom() + [up()]
                steps.append(Step(pass: name, name: "tapTopFromMiddleStreaming", drive: .statusBar, seconds: 20))
                steps += toBottom() + [up()]
                steps.append(Step(pass: name, name: "jumpToTopStreaming", drive: .jump(toTop: true), seconds: 12))
                steps.append(Step(pass: name, name: "streamOff", drive: .stream(on: false), seconds: 0.2, quiet: true))
                continue
            }
            if name.hasPrefix("ev") {
                // One thing arrives in the middle of a streaming answer: under a reader who follows the
                // newest row, and under one half a screen above it.
                let kind = String(name.dropFirst(2))
                for place in ["Following", "Above"] {
                    let above = place == "Above"
                    func step(_ label: String, _ drive: Drive, _ seconds: Double) -> Step { Step(pass: name, name: label + place, drive: drive, seconds: seconds) }
                    let goUp = [quiet("dragUpHalf", .drag(velocity: -0.5 * screen / 0.4), 0.4), quiet("rest", .rest, 0.3)]
                    steps += toNewest
                    if kind == "find" {
                        steps.append(quiet("streamOn", .stream(on: true), 20))
                        steps += toNewest
                        if above { steps += goUp }
                        steps += [
                            step("streamBefore", .until(.never, tail: 0), 1.5),
                            step("findOpened", .act(.findOpen("the")), 2.5), step("findNext1", .act(.findNext), 1.2),
                            step("findNext2", .act(.findNext), 1.2), step("findPrevious", .act(.findPrevious), 1.2),
                            step("findClosed", .act(.findClose), 2),
                            quiet("streamOff", .stream(on: false), 0.2), quiet("turnEnds", .until(.idle, tail: 0.5), 40),
                        ]
                        continue
                    }
                    steps.append(quiet("eventOn", .streamEvent(kind), 20))
                    // The prompt's image stays on screen for the reader above: a third of a screen up.
                    if above { steps += kind == "image" ? [quiet("dragUpThird", .drag(velocity: -0.3 * screen / 0.4), 0.4)] : goUp }
                    switch kind {
                    case "perm":
                        steps += [step("permArrives", .until(.ask, tail: 1.5), 14), step("permAllowed", .act(.allow), 3)]
                    case "question":
                        steps += [step("questionArrives", .until(.question, tail: 1.5), 14), step("questionAnswered", .act(.answer), 3)]
                    case "steer":
                        steps += [step("streamBefore", .until(.never, tail: 0), 1.5), step("steerSent", .act(.steer), 3), quiet("stop", .act(.stop), 0.3)]
                    case "stop":
                        steps += [step("streamBefore", .until(.never, tail: 0), 1.5), step("stopped", .act(.stop), 3)]
                    case "fail":
                        steps.append(step("retriesAndFails", .until(.idle, tail: 2), 16))
                    case "subagent":
                        steps += [step("subagentStarts", .until(.subagent(running: true), tail: 1.5), 14),
                                  step("subagentEnds", .until(.subagent(running: false), tail: 1.5), 14)]
                    default:
                        // `image`: the bytes come two seconds after the row asks for them.
                        steps.append(step("imageLoads", .until(.never, tail: 0), 4.5))
                        steps.append(quiet("stop", .act(.stop), 0.3))
                    }
                    // The turn's end: its work folds into "Worked for Ns" under the same reader.
                    steps.append(step("turnEnds", .until(.idle, tail: 1.5), 40))
                }
                continue
            }
            if name.hasPrefix("worst") {
                let kind = String(name.dropFirst(5))
                func step(_ label: String, _ drive: Drive, _ seconds: Double) -> Step { Step(pass: name, name: label, drive: drive, seconds: seconds) }
                // The warning comes under a reader two screens above the newest row; then the chat is left at rest.
                let warned = [quiet("dragUpTwoScreens", .drag(velocity: -2 * screen / 0.8), 0.8), quiet("rest", .rest, 0.6),
                              step("memoryWarning", .act(.memoryWarning), 1), step("restAfterWarning", .rest, 4)] + toNewest
                switch kind {
                case "long":
                    steps += [
                        step("restAfterOpen", .rest, 2),
                        step("dragUpThroughPages", .drag(velocity: -2 * screen), 60),
                        step("restAfterDrag", .rest, 10),
                        step("jumpToTop", .jump(toTop: true), 30), step("restAtTop", .rest, 12),
                        step("jumpToBottom", .jump(toTop: false), 8), step("restAtBottom", .rest, 2),
                        step("seekToMiddle", .knob(place: 0.5), 20), step("restAtMiddle", .rest, 10),
                        step("memoryWarning", .act(.memoryWarning), 1), step("restAfterWarning", .rest, 4),
                    ] + toNewest + [step("restEnd", .rest, 10)]
                case "top":
                    // A memory warning under a reader at the chat's first turns, with every page the jump to
                    // the top read still in memory.
                    steps += [
                        step("restAfterOpen", .rest, 2),
                        step("jumpToTop", .jump(toTop: true), 30), step("restAtTop", .rest, 12),
                        step("memoryWarningAtTop", .act(.memoryWarning), 1), step("restAfterWarningAtTop", .rest, 6),
                    ] + toNewest + [step("restEnd", .rest, 10)]
                case "seek":
                    // The indicator's seek alone (run with `CMUX_MOBILE_CHAT_INDICATOR=length`: the default
                    // indicator has no place outside the turns the list holds).
                    steps += [
                        step("restAfterOpen", .rest, 2),
                        step("seekToMiddle", .knob(place: 0.5), 20), step("restAtMiddle", .rest, 10),
                        step("memoryWarning", .act(.memoryWarning), 1), step("restAfterWarning", .rest, 4),
                        step("jumpToBottom", .jump(toTop: false), 8), step("restEnd", .rest, 10),
                    ]
                case "fast":
                    steps += toNewest
                    steps += [
                        quiet("eventOn", .streamEvent("fast120"), 20),
                        step("followFast1", .rest, 30), step("followFast2", .rest, 30),
                        quiet("dragUpTwoScreens", .drag(velocity: -2 * screen / 0.8), 0.8),
                        step("aboveFast1", .rest, 25), step("memoryWarning", .act(.memoryWarning), 1),
                        step("aboveFast2", .until(.idle, tail: 2), 60),
                    ] + toNewest + [step("restEnd", .rest, 10)]
                case "flings":
                    steps += toNewest
                    steps.append(step("restBefore", .rest, 2))
                    for n in 1...4 {
                        steps += [step("flingUp\(n)", .fling(velocity: -speed), 3), step("flingDown\(n)", .fling(velocity: speed), 3)]
                    }
                    steps.append(step("restAfterFlings", .rest, 3))
                    steps += warned + [step("restEnd", .rest, 10)]
                default:
                    // One answer with a giant block (`big200k`, `code5k`, `table60`) or forty edit cards (`edits40`).
                    steps += toNewest
                    steps += [
                        quiet("eventOn", .streamEvent(kind), 20),
                        step("followGiant", .until(.idle, tail: 2), 90),
                        step("dragUpThroughIt", .drag(velocity: -2 * screen), 6),
                        step("flingDownToBottom", .flingToEdge(up: false), edgeSeconds),
                        step("restAfter", .rest, 3),
                    ]
                    steps += warned + [step("restEnd", .rest, 10)]
                }
                continue
            }
            let streams = name == "stream"
            if streams { steps.append(Step(pass: name, name: "streamOn", drive: .stream(on: true), seconds: 20, quiet: true)) }
            if index > 0 || streams {
                steps.append(Step(pass: name, name: "toBottom", drive: .jump(toTop: false), seconds: 8, quiet: true))
                steps.append(Step(pass: name, name: "settle", drive: .rest, seconds: 1, quiet: true))
            }
            steps += [
                Step(pass: name, name: "slowDragUp", drive: .drag(velocity: -2 * screen / 3), seconds: 3),
                Step(pass: name, name: "flingUpToTop", drive: .flingToEdge(up: true), seconds: edgeSeconds),
                Step(pass: name, name: "pauseAtTop", drive: .rest, seconds: 1.5),
                Step(pass: name, name: "flingDownToBottom", drive: .flingToEdge(up: false), seconds: edgeSeconds),
                Step(pass: name, name: "flingUpHalf", drive: .fling(velocity: -speed), seconds: 3, keepsMomentum: true),
                Step(pass: name, name: "jumpToBottomMidFling", drive: .jump(toTop: false), seconds: 8),
                Step(pass: name, name: "jumpToTop", drive: .jump(toTop: true), seconds: 12),
                Step(pass: name, name: "pauseAfterJumpToTop", drive: .rest, seconds: 1),
                Step(pass: name, name: "jumpToBottom", drive: .jump(toTop: false), seconds: 8),
                Step(pass: name, name: "zigzagUp", drive: .zigzag, seconds: 6),
            ]
            if streams {
                // At the newest row while turns stream and end: the follow, and a finished turn's fold.
                steps.append(Step(pass: name, name: "toBottomToFollow", drive: .jump(toTop: false), seconds: 8, quiet: true))
                steps.append(Step(pass: name, name: "followStream", drive: .rest, seconds: 20))
            }
            if streams { steps.append(Step(pass: name, name: "streamOff", drive: .stream(on: false), seconds: 0.2, quiet: true)) }
        }
    }

    // MARK: Frames

    @objc private func tick(_ link: CADisplayLink) {
        // The `reopen` pass's rest: the chat is left and opened again, so the transcript the bench
        // drove is gone or off screen. The bench only listens (the `block` lines) until the step's time is up.
        if stepIndex >= 0, steps[stepIndex].name == "leaveAndComeBack",
           port.scrollView?.window == nil, link.timestamp - stepStart < steps[stepIndex].seconds {
            return
        }
        guard let scrollView = port.scrollView, let list = port.list, let surface = port.surface else {
            return finish(error: stepIndex >= 0 && steps[stepIndex].name == "leaveAndComeBack" ? nil : "the transcript went away")
        }
        guard scrollView.window != nil else {
            if stepIndex >= 0, steps[stepIndex].name == "leaveAndComeBack" { return finish(error: nil) }
            offScreenFrames += 1
            if offScreenFrames > 600 { finish(error: "the transcript left the screen") }
            return
        }
        offScreenFrames = 0
        let now = link.timestamp
        let interval = lastTimestamp > 0 ? now - lastTimestamp : 0
        lastTimestamp = now
        guard stepIndex >= 0 else { return waitUntilLoaded(scrollView, list, now) }
        noteAfterTick()
        let tickBegan = CACurrentMediaTime(), tickBeganCpu = Self.cpuSeconds(CLOCK_THREAD_CPUTIME_ID)
        var tickLayoutCpuMs = 0.0
        defer {
            tickEnded = CACurrentMediaTime()
            tickEndedCpu = Self.cpuSeconds(CLOCK_THREAD_CPUTIME_ID)
            stats.tickMs += (tickEnded - tickBegan) * 1000
            stats.tickCpuMs += (tickEndedCpu - tickBeganCpu) * 1000
            lastTickCpuMs = (tickEndedCpu - tickBeganCpu) * 1000
            lastLayoutCpuMs = tickLayoutCpuMs
        }

        // What is pending is laid out first, as the frame's commit would: rows and offset agree.
        let layoutBegan = CACurrentMediaTime()
        scrollView.layoutIfNeeded()
        let layoutMs = (CACurrentMediaTime() - layoutBegan) * 1000
        tickLayoutCpuMs = (Self.cpuSeconds(CLOCK_THREAD_CPUTIME_ID) - tickBeganCpu) * 1000
        stats.counts["chat.benchLayoutMs", default: 0] += layoutMs
        let store = list.store
        // The composer's Stop follows `isRunning`: each change of it, with the newest turn it was read from.
        if lastRunning != store.isRunning {
            lastRunning = store.isRunning
            runningChanges += 1
            emit(Self.line(["phase": "running", "running": store.isRunning, "step": steps[stepIndex].name, "pass": pass,
                            "atMs": num((now - startedAt) * 1000, 0), "turns": store.turns.count,
                            "lastTurn": store.turns.last?.id ?? "", "lastStatus": store.turns.last.map { String(describing: $0.status) } ?? "",
                            "primaryChanges": primaryChanges]))
        }
        let offset = scrollView.contentOffset.y
        let bandTop = port.headerBottom() - scrollView.frame.minY
        let bandBottom = port.stackTop() - scrollView.frame.minY
        let rows = visibleRows(scrollView, list)
        // Turns that came or went, and rows the list took in or let go (a page's rows go in a few frames after its turns).
        let counts = [store.turns.count, store.turnsOnDisk, store.newerOnDisk, list.layout.items.count]
        let paged = counts != lastCounts
        let height = scrollView.contentSize.height
        let contentDelta = height - lastHeight
        let step = steps[stepIndex]

        // The frame that just ended.
        stats.frames += 1
        stats.seconds += interval
        let ms = interval * 1000
        if ms > 20 { stats.over20 += 1 }
        if ms > 33.4 {
            stats.over33 += 1
            if paged { stats.slowPaged += 1 }
            for (name, value) in frameCounts { stats.slowCounts[String(name.dropFirst(5)), default: 0] += value }
            if stats.slowAt.count < 40 { stats.slowAt.append(Int((now - stepStart) * 1000)) }
            // Awake up to now: this tick runs inside an awake stretch.
            let awakeMs = (frameAwake + (awakeSince > 0 ? CACurrentMediaTime() - awakeSince : 0)) * 1000
            if (Self.cpuSeconds(CLOCK_THREAD_CPUTIME_ID) - frameCpuStart) * 1000 > ms * 0.6 {
                stats.slowWorking += 1
            } else if awakeMs > ms * 0.6 {
                stats.slowHeld += 1
            } else {
                stats.slowAsleep += 1
            }
        }
        if ms > 100 { stats.over100 += 1 }
        stats.worstFrameMs = max(stats.worstFrameMs, ms)
        let cpuMs = (Self.cpuSeconds(CLOCK_THREAD_CPUTIME_ID) - frameCpuStart) * 1000
        let tickAt = CACurrentMediaTime()
        if cpuMs > 8 { stats.cpuOver8 += 1 }
        if cpuMs > 12 { stats.cpuOver12 += 1 }
        if cpuMs > 16 { stats.cpuOver16 += 1 }
        stats.worstCpuMs = max(stats.worstCpuMs, cpuMs)
        ChatTextCounts.flush()
        let textMs = (frameCounts["chat.textShowMs"] ?? 0) + (frameCounts["chat.textAskMs"] ?? 0) + (frameCounts["chat.textLandMs"] ?? 0)
        if textMs > 0 {
            stats.textMs += textMs
            stats.textWorstMs = max(stats.textWorstMs, textMs)
            if textMs > 4 { stats.textOver4 += 1 }
            if textMs > 8 { stats.textOver8 += 1 }
        }
        if cpuMs > 8, stats.cpuFrames.count < 5 || cpuMs > ((stats.cpuFrames.last?["cpuMs"] as? NSNumber)?.doubleValue ?? 0) {
            var frame: [String: Any] = ["cpuMs": num(cpuMs, 1), "ms": num(ms, 0), "paged": paged, "atMs": num((now - stepStart) * 1000, 0)]
            for (name, value) in frameCounts { frame[String(name.dropFirst(5))] = num(value, 1) }
            if cpuMs > 12, let raw = ChatFrameSampler.take(from: frameWallStart, to: tickAt) { stats.cpuRaw[(cpuMs * 10).rounded() / 10] = raw }
            stats.cpuFrames.append(frame)
            stats.cpuFrames.sort { (($0["cpuMs"] as? NSNumber)?.doubleValue ?? 0) > (($1["cpuMs"] as? NSNumber)?.doubleValue ?? 0) }
            if stats.cpuFrames.count > 5 { stats.cpuFrames.removeLast() }
        }
        if cpuMs > 16, stats.cpu16Frames.count < 24 {
            var frame: [String: Any] = ["cpuMs": num(cpuMs, 1), "ms": num(ms, 0), "paged": paged, "atMs": num((now - stepStart) * 1000, 0),
                                        "tickCpuMs": num(lastTickCpuMs, 1), "afterCpuMs": num(lastAfterCpuMs, 1)]
            for (name, value) in frameCounts { frame[String(name.dropFirst(5))] = num(value, 1) }
            stats.cpu16Frames.append(frame)
            stats.cpu16Raw.append(ChatFrameSampler.take(from: frameWallStart, to: tickAt))
        }
        if ms > 33.4, stats.sampledFrames.count < 8, let raw = ChatFrameSampler.take(from: frameWallStart, to: tickAt) {
            stats.sampledFrames.append(["ms": num(ms, 0), "cpuMs": num(cpuMs, 1), "atMs": num((now - stepStart) * 1000, 0)])
            stats.sampledRaw.append(raw)
        }
        // What the list did in the slowest frames (its own counters over the frame).
        if ms > 50 {
            // The main thread's own CPU time over the frame: far under the frame's length, the thread
            // was waiting (for the host's CPU, or on something else), not working.
            var frame: [String: Any] = ["ms": num(ms, 0), "paged": paged, "atMs": num((now - stepStart) * 1000, 0),
                                        "mainCpuMs": num((Self.cpuSeconds(CLOCK_THREAD_CPUTIME_ID) - frameCpuStart) * 1000, 0)]
            for (name, value) in frameCounts { frame[String(name.dropFirst(5))] = num(value, 1) }
            stats.worstFrames.append(frame)
            stats.worstFrames.sort { (($0["ms"] as? NSNumber)?.doubleValue ?? 0) > (($1["ms"] as? NSNumber)?.doubleValue ?? 0) }
            if stats.worstFrames.count > 5 { stats.worstFrames.removeLast() }
        }
        if trace != nil, stepFrames > 0 {
            // The bench's own share: its last tick, less the list's layout pass it ran (the app's work).
            let own = max(0, lastTickCpuMs - lastLayoutCpuMs)
            trace?.frames.append([num((now - stepStart) * 1000, 1), num(cpuMs, 2), num(own, 2)])
            if cpuMs - own > 6, (trace?.heavy.count ?? 0) < 60 {
                var frame: [String: Any] = ["atMs": num((now - stepStart) * 1000, 1), "cpuMs": num(cpuMs, 2), "ownMs": num(own, 2), "ms": num(ms, 1)]
                for (name, value) in frameCounts { frame[String(name.dropFirst(5))] = num(value, 1) }
                trace?.heavy.append(frame)
                trace?.heavyRaw.append(ChatFrameSampler.take(from: frameWallStart, to: tickAt))
            }
        }
        frameCpuStart = Self.cpuSeconds(CLOCK_THREAD_CPUTIME_ID)
        frameWallStart = CACurrentMediaTime()
        frameAwake = 0
        if awakeSince > 0 { awakeSince = CACurrentMediaTime() }
        lastFrameCounts = frameCounts
        frameCounts = [:]
        // This tick's own layout pass is part of the frame now starting.
        frameCounts["chat.benchLayoutMs"] = layoutMs
        if paged { stats.pageEvents += 1 }
        if stepFrames > 0, abs(contentDelta) > 1 {
            if paged {
                stats.heightPaged += 1
            } else if store.isRunning {
                stats.heightStream += 1
            } else {
                stats.heightJumps += 1
                stats.heightJumpTotal += Double(abs(contentDelta))
                stats.heightJumpWorst = max(stats.heightJumpWorst, Double(abs(contentDelta)))
            }
        }
        checkAnchors(rows, offset: offset, bandTop: bandTop, bandBottom: bandBottom, step: step, now: now,
                     contentDelta: contentDelta, paged: paged, running: store.isRunning, following: surface.following)
        checkBlank(rows, offset: offset, bandTop: bandTop, bandBottom: bandBottom, height: height)
        if surface.following, stepFrames > 0 {
            let pin = max(-scrollView.contentInset.top, height + scrollView.contentInset.bottom - scrollView.bounds.height)
            let off = Double(abs(offset - pin))
            stats.pinWorst = max(stats.pinWorst, off)
            stats.pinSeen += 1
            if off > 2 { stats.pinFrames += 1 }
            // Further from the pin than a frame ago with nothing growing: the follow let it go.
            if abs(contentDelta) < 0.5, off - lastPinOff > 1 {
                stats.pinLeft += 1
                stats.pinLeftWorst = max(stats.pinLeftWorst, off - lastPinOff)
            }
            lastPinOff = off
        } else {
            lastPinOff = 0
        }
        if Self.tracesFollow {
            if step.name == "followFine" || step.name == "follow-p1", stats.pinTrace.count < 2400 {
                var bottom = 0.0
                if let last = list.layout.items.last, let top = list.layout.top(of: last.id), let tall = list.layout.height(of: last.id) {
                    bottom = Double(top + tall - offset - bandBottom)
                }
                stats.pinTrace.append(Int((bottom * 3).rounded()))
                stats.moveTrace.append(Int((frameMoved * 3).rounded()))
            }
            stats.endRoomMax = max(stats.endRoomMax, Double(list.layout.endRoom))
            Self.backWrites = []
            Self.chaseStep = 0
            Self.chaseTicks = 0
            Self.chaseDtMs = 0
        }
        frameMoved = 0
        noteWatch(scrollView, list, offset: offset)
        stats.turnsMax = max(stats.turnsMax, store.turns.count)
        if stats.frames % 6 == 0 {
            let memory = Self.footprintMB()
            stats.memMaxMB = max(stats.memMaxMB, memory)
            memMaxMB = max(memMaxMB, memory)
        }
        lastCounts = counts
        lastHeight = height

        // This frame's move.
        let minOffset = -scrollView.contentInset.top
        let maxOffset = max(minOffset, height + scrollView.contentInset.bottom - scrollView.bounds.height)
        // The chat follows now, did not a frame ago, and the reader was then far from the newest row
        // with nothing asking for it: the follow took them there.
        var watchesGrab = false
        switch step.drive {
        case .rest, .restAtTop, .flingToEdge(up: true), .until: watchesGrab = true
        // A message sent is the reader's own way to the newest row: every other act is watched.
        case .act(let act):
            if case .steer = act {} else { watchesGrab = true }
        default: break
        }
        if watchesGrab, stepFrames > 0, surface.following, !lastFollowing, lastFromBottom > 80, !list.endsBeforeNewest {
            stats.grabs += 1
            stats.grabWorstPt = max(stats.grabWorstPt, Double(lastFromBottom))
        }
        lastFollowing = surface.following
        lastFromBottom = maxOffset - offset
        let elapsed = now - stepStart
        // A stalled frame moves the page as far as the time it took, as a fling does (a tenth of a second at most).
        let dt = CGFloat(min(max(interval, 0), 0.1))
        var velocity: CGFloat = 0
        var checksAnchors = true
        var done = elapsed >= step.seconds
        switch step.drive {
        case .rest:
            break
        case .compose(let text):
            checksAnchors = false
            if stepFrames == 0 { NotificationCenter.default.post(name: Self.composeNotification, object: nil, userInfo: ["text": text]) }
        case .touches(let kind, let times):
            checksAnchors = false
            if stepFrames == 0 { trace = Trace() }
            if let touched = trace?.touched, touched < times, elapsed >= 1 + 2 * Double(touched) {
                trace?.touched = touched + 1
                trace?.events.append([num(elapsed * 1000, 1), "touch"])
                DispatchQueue.main.async { NotificationCenter.default.post(name: Self.touchNotification, object: nil, userInfo: ["kind": kind]) }
            }
            if let touched = trace?.touched, touched >= times, elapsed >= 2 * Double(times) + 0.8 { done = true }
        case .sendTurn:
            checksAnchors = false
            let at = num(elapsed * 1000, 1)
            if stepFrames == 0 {
                var made = Trace()
                made.turnsBefore = store.turns.count
                made.lastBytes = 0
                made.title = store.sessionTitle ?? ""
                made.sentWall = CACurrentMediaTime()
                trace = made
                // After this tick, so the send's own work is the app's and not the bench's.
                DispatchQueue.main.async { NotificationCenter.default.post(name: Self.composeNotification, object: nil) }
                trace?.events.append([at, "send"])
            } else if var seen = trace {
                let isNew = store.turns.count > seen.turnsBefore || (store.isRunning && seen.sawRunning)
                if store.turns.count > seen.turnsBefore, !seen.events.contains(where: { ($0[1] as? String) == "turn" }) { seen.events.append([at, "turn"]) }
                if store.isRunning, !seen.sawRunning {
                    seen.sawRunning = true
                    seen.events.append([at, "running"])
                }
                if (store.sessionTitle ?? "") != seen.title {
                    seen.title = store.sessionTitle ?? ""
                    seen.events.append([at, "title"])
                }
                if isNew, let turn = store.turns.last {
                    let bytes = Self.answerBytes(store), items = turn.items.count
                    if items > 0, !seen.sawFirst {
                        seen.sawFirst = true
                        seen.events.append([at, "first"])
                    }
                    if bytes > 0, !seen.sawText {
                        seen.sawText = true
                        seen.textWall = CACurrentMediaTime()
                        seen.events.append([at, "text"])
                    }
                    if bytes != seen.lastBytes || items != seen.lastItems {
                        seen.lastBytes = bytes
                        seen.lastItems = items
                        seen.lastGrowMs = elapsed * 1000
                        seen.lastGrowWall = CACurrentMediaTime()
                    }
                }
                if !seen.tookStart, let text = seen.textWall, CACurrentMediaTime() - text >= 0.5 {
                    seen.tookStart = true
                    seen.startRaw = ChatFrameSampler.take(from: seen.sentWall, to: text + 0.5)
                }
                if !seen.tookEnd, let ended = seen.endedAt, now - ended >= 1 {
                    seen.tookEnd = true
                    seen.endRaw = ChatFrameSampler.take(from: seen.lastGrowWall - 0.02, to: CACurrentMediaTime())
                }
                if seen.sawRunning, !store.isRunning, seen.endedAt == nil {
                    seen.endedAt = now
                    seen.events.append([num(seen.lastGrowMs, 1), "last"])
                    seen.events.append([at, "ended"])
                }
                trace = seen
                if let ended = seen.endedAt, now - ended >= 1.5 { done = true }
                // No turn began: the send did not go through.
                if !seen.sawRunning, elapsed > 8 { done = true }
            }
        case .memoryWarning:
            if stepFrames == 0 {
                NotificationCenter.default.post(name: UIApplication.didReceiveMemoryWarningNotification, object: UIApplication.shared)
            }
        case .drag(let v):
            if stepFrames == 0 { beginDrag(scrollView, list) }
            velocity = v
        case .fling(let v):
            velocity = v
            flingFrame(scrollView, list)
        case .flingToEdge(let up):
            velocity = up ? -speed : speed
            flingFrame(scrollView, list)
            let atEdge = up ? offset <= minOffset + 0.5 : offset >= maxOffset - 0.5
            let more = up
                ? (store.hasEarlierHistory || store.turnsOnDisk > 0 || store.isLoadingEarlier || list.steadyWaitingTurns > 0)
                : (store.newerOnDisk > 0 || store.isLoadingNewer || list.steadyWaitingBelow > 0)
            if atEdge, more {
                stats.edgeWaitFrames += 1
                stats.edgeWaitMs += ms
                edgeWaitRun += ms
                stats.edgeWaitLongestMs = max(stats.edgeWaitLongestMs, edgeWaitRun)
                edgeFrames = 0
                // Nothing came for 8 s at the end of what is loaded: the paging stalled.
                if edgeWaitRun > 8000 {
                    stats.stalled = true
                    stats.reachedEdge = false
                    done = true
                }
            } else {
                edgeWaitRun = 0
                edgeFrames = atEdge ? edgeFrames + 1 : 0
                if edgeFrames >= 20 {
                    stats.reachedEdge = true
                    done = true
                }
            }
            if done, stats.reachedEdge == nil { stats.reachedEdge = false }
        case .restAtTop(let pages, let band):
            let more = store.hasEarlierHistory || store.turnsOnDisk > 0 || store.isLoadingEarlier || list.steadyWaitingTurns > 0
            if stepFrames == 0 {
                topResting = false
                topStill = 0
                topWaitMs = 0
            }
            if !topResting {
                // The finger takes the page up to the top of what is loaded, and lifts there.
                if !scrollView.benchTracking { beginDrag(scrollView, list) }
                velocity = -speed / 4
                if offset <= minOffset + 0.5 {
                    release(scrollView, list, decelerate: band)
                    velocity = 0
                    topResting = true
                    topStill = 0
                    topWaitMs = 0
                }
            } else {
                stats.restFrames += 1
                if offset > minOffset + 40 {
                    // A page went in above (the list held the reader's rows by its height), or the
                    // follow took them down: half a second to see where they are left.
                    if topStill == 0 { stats.restPages += 1 }
                    topStill += 1
                    if topStill >= 30 {
                        topResting = false
                        scrollView.benchDecelerating = false
                        if stats.restPages >= pages { done = true }
                    }
                } else {
                    if band, abs(offset - (minOffset - 40)) > 0.5 {
                        // The pull itself moves the rows: not a shift.
                        UIView.performWithoutAnimation { scrollView.contentOffset.y = minOffset - 40 }
                        checksAnchors = false
                    }
                    topWaitMs += ms
                    stats.restLongestMs = max(stats.restLongestMs, topWaitMs)
                    // Nothing more to come, or nothing came in 12 s.
                    if !more { edgeFrames += 1 } else { edgeFrames = 0 }
                    if edgeFrames >= 20 { done = true }
                    if topWaitMs > 12000 {
                        stats.stalled = true
                        done = true
                    }
                }
            }
            if done || elapsed >= step.seconds { stats.endFromBottomPt = Double(maxOffset - offset) }
        case .zigzag:
            if stepFrames == 0 {
                zigzagLeg = 0
                zigzagLegStart = now
                beginDrag(scrollView, list)
                release(scrollView, list, decelerate: true)
            }
            // Up for 0.6 s, back down for 0.25 s at three quarters of the speed, and again.
            let up = zigzagLeg % 2 == 0
            if now - zigzagLegStart >= (up ? 0.6 : 0.25) {
                zigzagLeg += 1
                zigzagLegStart = now
                stats.reversals += 1
                // A finger catches the fling and throws it the other way.
                beginDrag(scrollView, list)
                release(scrollView, list, decelerate: true)
            }
            velocity = zigzagLeg % 2 == 0 ? -speed : speed * 0.75
        case .sway:
            if stepFrames == 0 {
                zigzagLeg = 0
                zigzagLegStart = now
                beginDrag(scrollView, list)
            }
            if now - zigzagLegStart >= (zigzagLeg % 2 == 0 ? 0.5 : 0.45) {
                zigzagLeg += 1
                zigzagLegStart = now
                stats.reversals += 1
            }
            velocity = zigzagLeg % 2 == 0 ? -2400 : 2400
        case .streamFourK(let burst):
            checksAnchors = false
            if stepFrames == 0 {
                NotificationCenter.default.post(name: Self.streamNotification, object: nil, userInfo: ["on": true, "fourk": true, "burst": burst])
            }
            if store.isRunning, Self.partMarks(store) != nil {
                // The one answer is under way: no turn follows it.
                NotificationCenter.default.post(name: Self.streamNotification, object: nil, userInfo: ["on": false])
                done = true
            }
        case .grow(let rows):
            checksAnchors = false
            let more = store.hasEarlierHistory || store.turnsOnDisk > 0 || store.isLoadingEarlier || list.steadyWaitingTurns > 0
            if list.layout.items.count >= rows || !more {
                done = true
            } else if !store.isLoadingEarlier, list.steadyWaitingTurns == 0 {
                store.loadEarlier()
            }
        case .page:
            checksAnchors = false
            if stepFrames == 0 {
                store.loadEarlier()
                stats.counts["chat.benchPages", default: 0] += 1
            }
            if stepFrames > 30, !store.isLoadingEarlier, list.steadyWaitingTurns == 0 { done = true }
        case .fold:
            checksAnchors = false
            if stepFrames == 0 {
                for turn in store.turns.dropLast().reversed() {
                    guard let key = MacTurnFold.keys(turn).first else { continue }
                    surface.disclosures.set(key, !(surface.disclosures.isOpen(key) ?? false))
                    stats.counts["chat.benchFolds", default: 0] += 1
                    break
                }
            }
        case .part(let index):
            if let marks = Self.partMarks(store), index < marks.count {
                if Self.answerBytes(store) >= marks[index] { done = true }
            } else if stepFrames > 60 {
                done = true
            }
        case .streamEvent(let kind):
            checksAnchors = false
            if stepFrames == 0 {
                NotificationCenter.default.post(name: Self.streamNotification, object: nil, userInfo: ["on": true, "event": kind])
            }
            if store.isRunning, store.turns.last?.prompt.hasPrefix("bench: ") == true {
                // The one turn is under way: no turn follows it.
                NotificationCenter.default.post(name: Self.streamNotification, object: nil, userInfo: ["on": false])
                done = true
            }
        case .until(let what, let tail):
            if stepFrames == 0 { watchReader(rows, offset: offset, bandTop: bandTop, following: surface.following) }
            if stats.eventAtMs == nil {
                let met: Bool = switch what {
                case .ask: store.pendingPermission != nil
                case .question: store.pendingQuestion != nil
                case .idle: !store.isRunning
                case .never: false
                case .subagent(let running): store.subagents.last.map { ($0.state == .running) == running } ?? false
                }
                if met { stats.eventAtMs = elapsed * 1000 }
            }
            var endTail = tail
            if case .idle = what {
                endTail = max(tail, Self.idleTail)
                // Every frame from the end on, following or not (`endFrames` counts those that follow).
                if stats.eventAtMs != nil { stats.endSeen += 1 }
            }
            if let at = stats.eventAtMs, elapsed * 1000 >= at + endTail * 1000 { done = true }
        case .act(let act):
            if stepFrames == 0 {
                watchReader(rows, offset: offset, bandTop: bandTop, following: surface.following)
                switch act {
                case .allow:
                    if let asked = store.pendingPermission?.request, let option = asked.options.first(where: \.isAllow) {
                        store.respond(to: asked, option: option)
                        stats.eventDid = "allowed"
                    } else {
                        stats.eventDid = "no approval asked"
                    }
                case .answer:
                    if let question = store.pendingQuestion {
                        var picked: [String: AgentQuestionAnswer.Selection] = [:]
                        for item in question.items { picked[item.id] = .init(optionIDs: item.options.first.map { [$0.id] } ?? []) }
                        store.answer(question, with: AgentQuestionAnswer(selections: picked))
                        stats.eventDid = "answered \(question.items.count)"
                    } else {
                        stats.eventDid = "no question asked"
                    }
                case .steer:
                    stats.eventDid = store.isRunning ? "steered" : "sent with no turn running"
                    store.send(prompt: "Also keep the old timer for the relays, and say which file owns the backoff.", steer: true)
                case .stop:
                    stats.eventDid = store.isRunning ? "stopped" : "no turn running"
                    store.cancel()
                case .findOpen(let query):
                    surface.openFind()
                    surface.find?.query = query
                    stats.eventDid = "find " + query
                case .findNext:
                    surface.find?.next()
                    stats.eventDid = surface.find?.countText ?? "find closed"
                case .findPrevious:
                    surface.find?.previous()
                    stats.eventDid = surface.find?.countText ?? "find closed"
                case .findClose:
                    stats.eventDid = "closed at " + (surface.find?.countText ?? "none")
                    surface.closeFind()
                case .memoryWarning:
                    stats.eventDid = "warned"
                    NotificationCenter.default.post(name: UIApplication.didReceiveMemoryWarningNotification, object: UIApplication.shared)
                }
            }
        case .streamLong:
            checksAnchors = false
            if stepFrames == 0 {
                NotificationCenter.default.post(name: Self.streamNotification, object: nil, userInfo: ["on": true, "long": true])
            }
            if store.isRunning, elapsed > 1 { done = true }
        case .streamGiant:
            checksAnchors = false
            if stepFrames == 0 {
                NotificationCenter.default.post(name: Self.streamNotification, object: nil, userInfo: ["on": true, "giant": true])
            }
            if store.isRunning, elapsed > 1 { done = true }
        case .jump(let toTop):
            checksAnchors = false
            if !jumped {
                jumped = true
                jumpAt = now
                landRun = 0
                landAt = nil
                if toTop {
                    stats.topRoute = store.oldestOnDisk ? "disk" : store.firstPageHeld ? "kept" : store.hasEarlierHistory ? "wait" : "memory"
                }
                // Tapped while the fling before it still runs, when there was one.
                port.jump(toTop)
                scrollView.benchTracking = false
                scrollView.benchDecelerating = false
            } else {
                if lastDelta != 0, (offset - lastOffset) * lastDelta < 0, abs(offset - lastOffset) > 0.5 { stats.reversals += 1 }
                if abs(offset - lastOffset) > 0.01 { lastDelta = offset - lastOffset }
                noteRowMotion(rows, offset: offset, elapsedMs: (now - jumpAt) * 1000)
                let landed = toTop
                    ? !port.topBusy() && firstRowOnScreen(rows, list, offset: offset, bandTop: bandTop, bandBottom: bandBottom)
                    // A streaming answer grows under the reader, and the follow rises to it over a few
                    // frames: within a line or two of the end is landed.
                    : (surface.following && abs(offset - maxOffset) < (store.isRunning ? 60 : 1) && !list.endsBeforeNewest)
                if landed {
                    if landRun == 0 { landAt = (now - jumpAt) * 1000 }
                    landRun += 1
                } else {
                    landRun = 0
                    landAt = nil
                }
                if landRun >= 12 {
                    stats.landMs = landAt
                    if toTop { stats.landedOnFirstTurn = !store.hasEarlierHistory && store.turnsOnDisk == 0 }
                    done = true
                }
            }
        case .jumpTouched:
            if !jumped {
                checksAnchors = false
                jumped = true
                jumpAt = now
                stats.topRoute = store.oldestOnDisk ? "disk" : store.firstPageHeld ? "kept" : store.hasEarlierHistory ? "wait" : "memory"
                port.jump(true)
                scrollView.benchTracking = false
                scrollView.benchDecelerating = false
            } else if touchAt == nil {
                checksAnchors = false
                noteRowMotion(rows, offset: offset, elapsedMs: (now - jumpAt) * 1000)
                if now - jumpAt >= 0.12 {
                    touchAt = now
                    beginDrag(scrollView, list)
                }
            } else if let touchAt, now - touchAt >= 0.6, scrollView.benchTracking {
                release(scrollView, list, decelerate: false)
            }
        case .statusBar:
            checksAnchors = false
            if !jumped {
                jumped = true
                jumpAt = now
                landRun = 0
                landAt = nil
                stillFrames = 0
                scrollView.benchTracking = false
                scrollView.benchDecelerating = false
                stats.tapRoute = port.statusBarTap()
            } else {
                if lastDelta != 0, (offset - lastOffset) * lastDelta < 0, abs(offset - lastOffset) > 0.5 { stats.reversals += 1 }
                if abs(offset - lastOffset) > 0.01 { lastDelta = offset - lastOffset }
                let moved = noteRowMotion(rows, offset: offset, elapsedMs: (now - jumpAt) * 1000)
                stillFrames = moved ? 0 : stillFrames + 1
                // The list's first row came on screen under the header: the tap reached the top of what was
                // loaded (older pages that go in above it after that, held, move nothing).
                if stats.landMs == nil, firstRowOnScreen(rows, list, offset: offset, bandTop: bandTop, bandBottom: bandBottom) {
                    stats.landMs = (now - jumpAt) * 1000
                    stats.landedOnFirstTurn = !store.hasEarlierHistory && store.turnsOnDisk == 0
                }
                // Done once the rows have stood still for a second and a half (or the step's time is up:
                // they never did).
                if stillFrames >= 90 { done = true }
            }
        case .stream(let on):
            checksAnchors = false
            if stepFrames == 0 {
                NotificationCenter.default.post(name: Self.streamNotification, object: nil, userInfo: ["on": on])
            }
            if on, store.isRunning, elapsed > 1 { done = true }
        case .knob(let place):
            // Rows drawn between the header and the composer: the place shows.
            let shown = rows.filter { $0.drawn && $0.frame.maxY - offset > bandTop + 1 && $0.frame.minY - offset < bandBottom - 1 }
            if !jumped {
                jumped = true
                jumpAt = now
                landRun = 0
                landAt = nil
                checksAnchors = false
                beginDrag(scrollView, list)
                ChatShiftRecorder.cause("knob", readerAsked: true)
                if let knob = list.knob, knob.isOn {
                    // The indicator cmux draws: the bench's finger takes it and holds it at the
                    // place, and the list goes where a finger on it sends it (`ListScrollKnob.pressed`).
                    knob.holdForBench(at: place)
                } else {
                    let target = minOffset + (maxOffset - minOffset) * place
                    UIView.performWithoutAnimation { scrollView.contentOffset.y = target }
                    stats.traveled += Double(abs(target - offset))
                }
            } else {
                if shown.isEmpty || !list.placeSettled {
                    // Nothing to hold in place yet (or the rows on screen are the ones the reader
                    // left, kept until the page at the place is in).
                    checksAnchors = false
                    landRun = 0
                    landAt = nil
                } else {
                    if landRun == 0 { landAt = (now - jumpAt) * 1000 }
                    landRun += 1
                }
                // Shown for three quarters of a second: the pages that follow have had time to move it.
                if landRun >= 45 {
                    stats.landMs = landAt
                    done = true
                }
            }
            if done {
                list.knob?.releaseForBench()
                // The indicator's place on its track, and the place of the turn at the top of the
                // screen among all the chat's turns.
                // The system's is at the list's place in its own scroll range. The one cmux draws
                // is at the place among all the chat's turns (`placeGeometry`), where it rests
                // once the finger lifts.
                let track = Double(maxOffset - minOffset)
                var at = track > 0 ? Double(offset - minOffset) / track : 0
                if list.knob?.isOn == true, let geometry = list.placeGeometry() { at = Double(min(max(geometry.place, 0), 1)) }
                var knob: [String: Any] = ["asked": num(Double(place), 3), "indicator": num(at, 4), "landed": stats.landMs != nil,
                                           "contentHeight": num(Double(height), 0),
                                           "roomBefore": num(Double(list.layout.room.before), 0), "roomAfter": num(Double(list.layout.room.after), 0),
                                           "turnPt": num(Double(list.placeMeasure?.turn ?? 0), 0), "onMac": list.placeMeasure?.onMac ?? 0,
                                           "mode": Self.indicatorName(list), "turnsBefore": list.placeTurns.older, "turnsAfter": list.placeTurns.newer,
                                           "diskOlder": store.turnsOnDisk, "diskNewer": store.newerOnDisk, "inList": list.layout.items.count,
                                           "length": list.length != nil]
                if let ms = stats.landMs { knob["landMs"] = num(ms, 0) }
                let history = Int(ProcessInfo.processInfo.environment["CMUX_MOBILE_STRESS_HISTORY"] ?? "") ?? 0
                if history > 0, let top = shown.min(by: { $0.frame.minY < $1.frame.minY }), let turnID = list.row(top.id)?.turnID {
                    // A turn after the seeded history is one of the chat's newest.
                    let number = Self.historyNumber(turnID) ?? history
                    let turnPlace = Double(min(number, history)) / Double(history)
                    knob["turn"] = number
                    knob["turnPlace"] = num(turnPlace, 4)
                    knob["errorPct"] = num(abs(turnPlace - at) * 100, 2)
                }
                stats.knob = knob
            }
        case .flingToRows:
            velocity = -speed
            flingFrame(scrollView, list)
            // Held at the rows' top by the list (`holdFlingAtRows`), with room for older turns above
            // them (more than the paging block's: the turns' own, once their mean is taken), or at
            // the chat's first turn.
            let room = list.layout.room.before
            let more = store.hasEarlierHistory || store.turnsOnDisk > 0 || store.isLoadingEarlier || list.steadyWaitingTurns > 0
            let atRows = room > scrollView.bounds.height
                ? abs(offset - (room - scrollView.adjustedContentInset.top)) < 1
                : !more && offset <= minOffset + 0.5
            edgeFrames = atRows ? edgeFrames + 1 : 0
            if edgeFrames >= 6 {
                stats.reachedEdge = room > 0
                done = true
            }
        case .flick(let v, let rests):
            let room = list.layout.room.before
            if stepFrames == 0 {
                beginDrag(scrollView, list)
                stats.pullRoom = Double(room)
                letGoAt = nil
            } else if scrollView.benchTracking, elapsed >= (rests ? 0.3 : 0.1) {
                release(scrollView, list, decelerate: !rests)
                letGoAt = now
            }
            // How far past the rows' top the page is, as drawn: that much of the room shows above them.
            let drawnOffset = (scrollView.layer.presentation() ?? scrollView.layer).bounds.minY
            let past = room > 0 ? Double(room - scrollView.adjustedContentInset.top - drawnOffset) : 0
            if past > 0.5 {
                stats.pullFrames += 1
                stats.pullMost = max(stats.pullMost, past)
            } else if let letGoAt, stats.pullBackMs == nil {
                stats.pullBackMs = (now - letGoAt) * 1000
            }
            // The finger moves for a tenth of a second; the glide goes on until the list ends it
            // (`holdFlingAtRows`, or `endFling` when it brings the rows back on a spring).
            if scrollView.benchTracking ? elapsed < 0.1 : scrollView.benchDecelerating { velocity = v }
        case .toggle(let place, let close):
            checksAnchors = false
            if stepFrames == 0 {
                var pick: (key: String, id: String)?
                if close {
                    pick = openedKeys.popLast()
                } else {
                    let wanted = offset + bandTop + (bandBottom - bandTop) * place
                    let open = Set(openedKeys.map(\.key))
                    let shown = list.benchDisclosures().filter { $0.y - offset > bandTop + 4 && $0.y - offset < bandBottom - 30 && !open.contains($0.key) }
                    let around = shown.filter { abs($0.y - wanted) < 110 }
                    let nearest = (around.isEmpty ? shown : around).min { a, b in
                        let tapsA = toggledKinds[Self.kind(of: a.key), default: 0], tapsB = toggledKinds[Self.kind(of: b.key), default: 0]
                        return tapsA != tapsB ? tapsA < tapsB : abs(a.y - wanted) < abs(b.y - wanted)
                    }
                    if let nearest {
                        pick = (nearest.key, nearest.id)
                        toggledKinds[Self.kind(of: nearest.key), default: 0] += 1
                        openedKeys.append((nearest.key, nearest.id))
                    }
                }
                if let pick, let row = rows.first(where: { $0.id == pick.id }) {
                    beginWatch(row, among: rows, offset: offset, base: 0, kind: Self.kind(of: pick.key), following: surface.following)
                    watch?.route = list.benchToggle(pick.key, row: pick.id)
                }
            }
        case .tapKinds(let stream):
            checksAnchors = false
            if stepFrames == 0 {
                kindTap = nil
                kindOpened = []
                kindDragging = false
                kindWait = now
            }
            let when = stream ? "stream" : "above"
            for row in rows where kindSeenIDs.insert(row.id).inserted {
                kindSeen[when + " " + (list.row(row.id)?.costKind ?? "?"), default: 0] += 1
            }
            if done || elapsed >= step.seconds - 0.05, !kindSeenSaid.contains(when) {
                kindSeenSaid.insert(when)
                let line: [String: Any] = ["phase": "kindsSeen", "pass": "kinds", "step": step.name, "rows": kindSeen, "taps": kindTapCounts]
                results.append(line)
                emit(Self.line(line))
            }
            let inner: Set<String> = ["tool", "group", "diff", "thought"]
            let wanted = Self.kindTaps
            if let tap = kindTap {
                // Each tap is watched for 1.3 s, then reported.
                if now - tap.since >= 1.3 {
                    emitTap(tap, when: when, step: step.name)
                    kindTap = nil
                    watch = nil
                    kindWait = now
                }
            } else if now - kindWait >= 0.3 {
                if stream, !surface.following, kindOpened.isEmpty {
                    // Back on the newest row before the next tap.
                    port.jump(false)
                    kindWait = now + 0.7
                } else {
                    let counts = kindTapCounts
                    func taps(_ kind: String) -> Int { counts[when + " " + kind, default: 0] }
                    let needsInner = inner.contains { taps($0) < wanted }
                    let tapped = kindTapped
                    let shown = list.benchDisclosures().filter { $0.y - offset > bandTop + 4 && $0.y - offset < bandBottom - 40 && !tapped.contains($0.key) }
                    let nothingOpen = kindOpened.isEmpty
                    // With one open (a "Worked for" line), only what it showed; else whatever kind is short of its taps.
                    let fresh = shown.filter { found in
                        let kind = Self.kind(of: found.key)
                        if nothingOpen { return taps(kind) < wanted || (!inner.contains(kind) && needsInner) }
                        return inner.contains(kind) && taps(kind) < wanted
                    }
                    let middle = offset + bandTop + (bandBottom - bandTop) * 0.45
                    let pick = kindOpened.count >= 3 ? nil : fresh.min { a, b in
                        let tapsA = taps(Self.kind(of: a.key)), tapsB = taps(Self.kind(of: b.key))
                        return tapsA != tapsB ? tapsA < tapsB : abs(a.y - middle) < abs(b.y - middle)
                    }
                    if let pick {
                        if kindDragging {
                            // The finger lets go first; the tap comes once the page is still.
                            release(scrollView, list, decelerate: false)
                            kindDragging = false
                            kindWait = now
                        } else {
                            kindTapCounts[when + " " + Self.kind(of: pick.key), default: 0] += 1
                            kindTapped.insert(pick.key)
                            kindOpened.append((pick.key, pick.id))
                            beginTap(pick.key, pick.id, open: true, rows: rows, offset: offset, list: list, now: now)
                        }
                    } else if let last = kindOpened.popLast() {
                        kindTapCounts[when + " " + Self.kind(of: last.key), default: 0] += 1
                        beginTap(last.key, last.id, open: false, rows: rows, offset: offset, list: list, now: now)
                    } else if !needsInner {
                        done = true
                    } else if !stream {
                        // Nothing left to tap here: on up the chat, to its first row at most.
                        if offset <= minOffset + 1 {
                            done = true
                        } else {
                            if !kindDragging {
                                beginDrag(scrollView, list)
                                kindDragging = true
                            }
                            velocity = -900
                        }
                    }
                }
            }
            if done, kindDragging {
                release(scrollView, list, decelerate: false)
                kindDragging = false
            }
        case .findToggle(let place):
            if stepFrames == 0 { beginDrag(scrollView, list) }
            let wanted = offset + bandTop + (bandBottom - bandTop) * place
            let open = Set(openedKeys.map(\.key))
            if list.benchDisclosures().contains(where: { !open.contains($0.key) && abs($0.y - wanted) < 70 }) {
                lastFind = "found \(Int(elapsed * 1000))ms"
                done = true
            } else {
                velocity = -700
                if done { lastFind = "none" }
            }
        case .findCapped:
            if stepFrames == 0 { beginDrag(scrollView, list) }
            velocity = -3000
            // A card cut short whose top is in the upper half of the band.
            if list.benchCappedRows().contains(where: { $0.y - offset > bandTop + 20 && $0.y - offset < (bandTop + bandBottom) / 2 }) {
                stats.reachedEdge = true
                lastFind = "found \(Int(elapsed * 1000))ms"
                done = true
            }
            if done, stats.reachedEdge == nil {
                stats.reachedEdge = false
                lastFind = "none"
            }
        case .showAll:
            checksAnchors = false
            if stepFrames == 0, let card = list.benchCappedRows().first(where: { $0.y - offset > bandTop - 200 && $0.y - offset < bandBottom - 60 }),
               let row = rows.first(where: { $0.id == card.id }) {
                beginWatch(row, among: rows, offset: offset, base: 0, kind: "code", following: surface.following)
                watch?.route = list.benchShowAll(card.id) ? "native" : "none"
            }
        case .zoom, .rotate:
            checksAnchors = false
            if stepFrames == 0 {
                // The reader's row: the first that starts under the header.
                if let reader = rows.filter({ $0.frame.minY - offset >= bandTop - 0.5 }).min(by: { $0.frame.minY < $1.frame.minY }) {
                    beginWatch(reader, among: rows, offset: offset, base: bandTop, kind: "reader", following: surface.following)
                }
                if case .zoom(let to) = step.drive { port.setZoomStep(to) }
                if case .rotate(let landscape) = step.drive {
                    Self.rotateRefused = nil
                    port.rotate(landscape)
                }
            }
        }
        if done {
            stats.endFromTopPt = Double(offset - minOffset)
            stats.endFollowing = surface.following
        }
        lastOffset = offset

        var applied: CGFloat = 0
        if velocity != 0 {
            let target = min(max(offset + velocity * dt, minOffset), maxOffset)
            if abs(target - offset) > 0.01 {
                // What the bench means to move: the shift recorder takes any other move as a shift.
                ChatShiftRecorder.driven(by: target - offset)
                if case .flick = step.drive {
                    // Animations stay on, as under UIKit's own glide: the list may answer this write
                    // with a spring of its own (`ChatTranscriptList.glideBack`).
                    scrollView.contentOffset.y = target
                } else {
                    UIView.performWithoutAnimation { scrollView.contentOffset.y = target }
                }
                applied = scrollView.contentOffset.y - offset
                stats.traveled += Double(abs(applied))
            }
        }
        // Where each row on screen must be when the next frame is laid out: here, less the move.
        if checksAnchors {
            let center = (bandTop + bandBottom) / 2
            expects = rows.map { row in
                let y = row.frame.minY - offset - applied
                return Expect(id: row.id, y: y, fromCenter: abs(y + row.frame.height / 2 - center))
            }
            .sorted { $0.fromCenter < $1.fromCenter }
            expectApplied = applied
        } else {
            expects = []
        }
        stepFrames += 1
        if done { advance(scrollView, list, now: now) }
    }

    private var lastOffset: CGFloat = 0
    private var lastFollowing = true
    private var lastFromBottom: CGFloat = 0
    private var topResting = false
    private var topStill = 0
    private var topWaitMs = 0.0
    private var goesToTop = false
    private var lastOldest: String?

    private static func kind(of key: String) -> String {
        String(key.prefix { $0 != "-" }.prefix(16))
    }

    /// The `kinds` pass taps disclosure `key` of row `id` and watches the row from this frame on.
    private func beginTap(_ key: String, _ id: String, open: Bool, rows: [VisibleRow], offset: CGFloat, list: ChatTranscriptList, now: CFTimeInterval) {
        let following = port.surface?.following ?? false
        watch = nil
        if let row = rows.first(where: { $0.id == id }) {
            beginWatch(row, among: rows, offset: offset, base: 0, kind: Self.kind(of: key), following: following)
        }
        let content = port.scrollView?.contentSize.height ?? 0
        let route = list.benchToggle(key, row: id)
        watch?.route = route
        kindTap = KindTap(key: key, id: id, open: open, since: now, route: route, following: following, content: content)
    }

    /// One `tap` line: what the rows did in the 1.3 s after a tap of the `kinds` pass.
    private func emitTap(_ tap: KindTap, when: String, step: String) {
        var seen: [String: Any] = ["kind": Self.kind(of: tap.key), "act": tap.open ? "open" : "close", "when": when, "route": tap.route,
                                   "following0": tap.following, "following1": port.surface?.following ?? false, "seen": watch != nil]
        // The content's height at the tap and now: what the tap (and a stream beside it) opened or closed.
        seen["content0"] = num(Double(tap.content), 1)
        seen["content1"] = num(Double(port.scrollView?.contentSize.height ?? 0), 1)
        if let watched = watch {
            seen["row"] = String(watched.id.prefix(14))
            seen["y0"] = num(Double(watched.y0), 1)
            seen["endPt"] = num(Double(watched.end), 1)
            seen["worstPt"] = num(Double(watched.worst), 1)
            seen["drawnWorstPt"] = num(Double(watched.drawnWorst), 1)
            seen["lineStepPt"] = num(Double(watched.lineStep), 1)
            seen["aboveWorstPt"] = num(Double(watched.aboveWorst), 1)
            seen["aboveStepPt"] = num(Double(watched.aboveStep), 1)
            seen["belowStepPt"] = num(Double(watched.belowStep), 1)
            seen["cellStepPt"] = num(Double(watched.cellStep), 1)
            seen["frames"] = watched.frames
            seen["lost"] = watched.lostFrames
            seen["height0"] = num(Double(watched.height0), 1)
            seen["height1"] = num(Double(port.list?.cell(for: watched.id)?.frame.height ?? 0), 1)
            if watched.stepAtMs >= 0 { seen["why"] = String(watched.why.prefix(200)) }
        }
        let line: [String: Any] = ["phase": "tap", "pass": "kinds", "step": step, "watch": seen,
                                   "atMs": num((CACurrentMediaTime() - startedAt) * 1000, 0)]
        results.append(line)
        emit(Self.line(line))
    }

    /// Starts watching `row` (`Watch`), with the row above it and the rows under it. `base`: the
    /// screen place its y is counted from.
    private func beginWatch(_ row: VisibleRow, among rows: [VisibleRow], offset: CGFloat, base: CGFloat, kind: String, following: Bool) {
        let above = rows.filter { $0.frame.minY < row.frame.minY - 0.5 }.max { $0.frame.minY < $1.frame.minY }
        var watched = Watch(id: row.id, y0: row.frame.minY - offset - base, aboveID: above?.id, aboveY0: (above?.frame.minY ?? 0) - offset - base,
                            kind: kind, height0: row.frame.height, following0: following)
        watched.lastDrawn = watched.y0
        for other in rows where other.frame.minY > row.frame.minY {
            watched.lastBelow[other.id] = other.frame.minY - offset - base
            if let cell = port.list?.cell(for: other.id) { watched.cells.append((cell, other.frame.minY - offset - base)) }
        }
        watched.find = lastFind
        lastFind = ""
        watch = watched
    }

    /// The reader's own row (the first that starts under the header) is watched through the step, when the
    /// chat does not follow: where it goes is what the reader sees move.
    private func watchReader(_ rows: [VisibleRow], offset: CGFloat, bandTop: CGFloat, following: Bool) {
        guard !following, let reader = rows.filter({ $0.frame.minY - offset >= bandTop - 0.5 }).min(by: { $0.frame.minY < $1.frame.minY }) else { return }
        beginWatch(reader, among: rows, offset: offset, base: bandTop, kind: "reader", following: following)
    }

    /// One frame of the watched row: its place as laid out and as drawn against where it began, the
    /// row above it, and the largest step any row under it was drawn to take since the last frame.
    private func noteWatch(_ scrollView: ChatTranscriptCollectionView, _ list: ChatTranscriptList, offset: CGFloat) {
        guard var watched = watch else { return }
        defer { watch = watched }
        watched.frames += 1
        guard let cell = list.cell(for: watched.id) else {
            watched.lostFrames += 1
            return
        }
        // The reader's own row is watched from the header's bottom (the band moves when the window turns).
        let base = watched.kind == "reader" ? port.headerBottom() - scrollView.frame.minY : 0
        let y = cell.frame.minY - offset - base
        watched.end = y - watched.y0
        watched.worst = max(watched.worst, abs(y - watched.y0))
        let drawnOffset = (scrollView.layer.presentation() ?? scrollView.layer).bounds.minY
        func drawn(_ cell: UICollectionViewCell) -> CGFloat { (cell.layer.presentation() ?? cell.layer).frame.minY - drawnOffset - base }
        let drawnY = drawn(cell)
        watched.drawnWorst = max(watched.drawnWorst, abs(drawnY - watched.y0))
        var step: CGFloat = 0
        if let before = watched.lastDrawn {
            step = abs(drawnY - before)
            watched.lineStep = max(watched.lineStep, step)
        }
        watched.lastDrawn = drawnY
        if let aboveID = watched.aboveID, let above = list.cell(for: aboveID) {
            let at = drawn(above)
            watched.aboveWorst = max(watched.aboveWorst, abs(at - watched.aboveY0))
            if let before = watched.aboveLast { watched.aboveStep = max(watched.aboveStep, abs(at - before)) }
            watched.aboveLast = at
        }
        var below: [String: CGFloat] = [:]
        for id in list.visibleRowIDs {
            guard let other = list.cell(for: id), other.frame.minY > cell.frame.minY else { continue }
            let at = drawn(other)
            below[id] = at
            if let before = watched.lastBelow[id] {
                step = max(step, abs(at - before))
                watched.belowStep = max(watched.belowStep, abs(at - before))
            }
        }
        watched.lastBelow = below
        // A cell let go (its row was taken out and fades, or it left the screen) is followed no more.
        watched.cells.removeAll { $0.cell.superview == nil || $0.cell.isHidden || $0.cell.alpha < 0.5 }
        for at in watched.cells.indices {
            let now = drawn(watched.cells[at].cell)
            let moved = abs(now - watched.cells[at].last)
            if moved > watched.cellStep {
                watched.cellStep = moved
                watched.cellStepAtMs = (CACurrentMediaTime() - stepStart) * 1000
            }
            watched.cells[at].last = now
        }
        if step > 20, step >= max(watched.lineStep, watched.belowStep) - 0.01 {
            watched.stepAtMs = (CACurrentMediaTime() - stepStart) * 1000
            watched.why = ChatShiftRecorder.recentCauses()
        }
    }

    /// How the rows as drawn moved since the last frame (a row on screen in both): counted in the step's
    /// `moveFrames`, and a move against the one before it is a turn back. Whether they moved.
    @discardableResult
    private func noteRowMotion(_ rows: [VisibleRow], offset: CGFloat, elapsedMs: Double) -> Bool {
        var drawn: [String: CGFloat] = [:]
        for row in rows { drawn[row.id] = row.frame.minY - offset }
        defer { drawnBefore = drawn }
        guard !drawnBefore.isEmpty else { return false }
        // The topmost row both frames have: rows above a growing one do not move with it.
        guard let common = drawn.filter({ drawnBefore[$0.key] != nil }).min(by: { $0.value < $1.value }),
              let before = drawnBefore[common.key] else {
            stats.cuts += 1
            stats.lastMoveMs = elapsedMs
            return true
        }
        let move = common.value - before
        guard abs(move) > 0.5 else { return false }
        stats.moveFrames += 1
        stats.movedPt += Double(abs(move))
        stats.lastMoveMs = elapsedMs
        if lastRowMove * move < 0 { stats.turns += 1 }
        lastRowMove = move
        return true
    }

    /// The newest turn's answer in the store, in UTF-8 bytes (its longest message).
    private static func answerBytes(_ store: AgentChatStore) -> Int {
        var most = 0
        for item in store.turns.last?.items ?? [] {
            if case .message(_, let markdown) = item { most = max(most, markdown.utf8.count) }
        }
        return most
    }

    /// The sizes of the 4,000-word answer's ten parts, from the newest turn's prompt
    /// (`StressCodexMac.fourKAnswer`), or nil when that turn is not one.
    private static func partMarks(_ store: AgentChatStore) -> [Int]? {
        guard let prompt = store.turns.last?.prompt, let bar = prompt.lastIndex(of: "|") else { return nil }
        let marks = prompt[prompt.index(after: bar)...].split(separator: ",").compactMap { Int($0) }
        return marks.count == 10 ? marks : nil
    }

    /// The stress Mac's stream switch (CmuxMobileLive `StressCodexMac.streamNotification`).
    private static let streamNotification = Notification.Name("cmux.stress.stream")

    private func waitUntilLoaded(_ scrollView: ChatTranscriptCollectionView, _ list: ChatTranscriptList, _ now: CFTimeInterval) {
        let store = list.store
        let loaded = !store.turns.isEmpty && !store.isLoadingHistory && port.isPositioned()
            && scrollView.contentSize.height > scrollView.bounds.height
        readyFrames = loaded ? readyFrames + 1 : 0
        if now - startedAt > 90 { return finish(error: "the transcript did not load in 90 s (turns \(store.turns.count))") }
        // Loaded and still for a second, and the push has had two seconds to land.
        guard readyFrames >= 60, now - startedAt > 2 else { return }
        port.animateJumps()
        plan(screen: scrollView.bounds.height)
        lastHeight = scrollView.contentSize.height
        lastCounts = [store.turns.count, store.turnsOnDisk, store.newerOnDisk, list.layout.items.count]
        let screen = scrollView.window?.windowScene?.screen
        let start: [String: Any] = [
            "start": true, "speed": num(Double(speed), 0), "edgeS": num(edgeSeconds, 0), "passes": passes,
            "screen": "\(Int(scrollView.bounds.width))x\(Int(scrollView.bounds.height))",
            "fps": screen?.maximumFramesPerSecond ?? 0,
            "turns": store.turns.count, "earlier": store.hasEarlierHistory, "rows": list.layout.items.count,
            "contentHeight": num(Double(scrollView.contentSize.height), 0),
            "list": ChatListEngine.isSteady ? "steady" : "classic", "indicator": Self.indicatorName(list),
            "reduceMotion": ChatStreamPace.reducesMotion, "memMB": num(Self.footprintMB(), 0),
            "roomEdge": ChatListLength.glidesBack ? "glide" : "snap", "cellFit": ChatListEngine.fitsCell ? "cell" : "content", "openLand": ChatListEngine.opensResting ? "resting" : ChatListEngine.landsOpenTogether ? "together" : "apart",
            "steer": Int(ProcessInfo.processInfo.environment["CMUX_MOBILE_STRESS_STEER"] ?? "") ?? 0,
            "lateRows": ChatTranscriptList.measuresNear ? "near" : "budget", "syncRows": ChatTranscriptList.steadySyncRows,
            "discloseRows": ChatTranscriptList.springsDisclosedRows ? "spring" : "cut",
            "relayoutHold": ChatTranscriptList.holdsReaderOnRelayout ? "reader" : "none",
            "readerClamp": ChatTranscriptController.clampsToLiveHeight ? "live" : "heard",
            "followSteps": ChatTranscriptList.followSteps, "relayoutLand": ChatTranscriptList.landsRelayout ? "atOnce" : "rise",
            "seenRows": ChatTranscriptList.measuresSeen ? "measured" : "late",
            "foldLand": ChatEventSwitches.foldRises ? "rise" : "once", "findClose": ChatEventSwitches.findResignsFirst ? "resign" : "remove",
            "editedCard": ChatTranscriptBuilder.reservesEditedCard ? "reserved" : "late",
            "zeroFixes": UserDefaults.standard.string(forKey: "devswitch.zero.fixes") ?? "unset",
            "zeroApplied": UserDefaults.standard.stringArray(forKey: "cmuxMobile.zeroTrial.applied") ?? [],
            "streamTail": ProcessInfo.processInfo.environment["CMUX_MOBILE_CHAT_STREAM_TAIL"] ?? "unset",
            "streamEnd": ProcessInfo.processInfo.environment["CMUX_MOBILE_CHAT_STREAM_END"] ?? "unset",
            "pace": ProcessInfo.processInfo.environment["CMUX_MOBILE_CHAT_PACE"] ?? "unset",
            "followMotion": ProcessInfo.processInfo.environment["CMUX_MOBILE_CHAT_BENCH_FOLLOW_MOTION"] ?? "unset",
            "systemReduceMotion": UIAccessibility.isReduceMotionEnabled,
            "truth": ChatShiftRecorder.isWanted,
        ]
        results.append(start)
        emit(Self.line(start))
        stepIndex = 0
        startStep(now: now)
    }

    private func startStep(now: CFTimeInterval) {
        stats = Stats()
        stats.cpuStart = Self.cpuSeconds(CLOCK_PROCESS_CPUTIME_ID)
        stats.mainCpuStart = Self.cpuSeconds(CLOCK_THREAD_CPUTIME_ID)
        stepStart = now
        stepStartWall = CACurrentMediaTime()
        trace = nil
        if let store = port.list?.store { stats.bytesStart = Self.answerBytes(store) }
        stats.wallStart = CACurrentMediaTime()
        stats.upStart = ProcessInfo.processInfo.systemUptime
        stepFrames = 0
        watch = nil
        Self.tracesFollow = stepIndex >= 0 && stepIndex < steps.count && ["followfine", "firstblock", "stream4kburst"].contains(steps[stepIndex].pass)
        Self.backWrites = []
        Self.chaseStep = 0
        Self.chaseTicks = 0
        Self.chaseDtMs = 0
        edgeFrames = 0
        edgeWaitRun = 0
        jumped = false
        touchAt = nil
        lastDelta = 0
        drawnBefore = [:]
        lastRowMove = 0
        stillFrames = 0
        pass = steps[stepIndex].pass
        if !steps[stepIndex].quiet { ChatPerfSignal.event("chat.bench", "\(pass) \(steps[stepIndex].name)") }
        switch steps[stepIndex].drive {
        case .jump(let toTop) where toTop: setMarker(true)
        case .jumpTouched, .statusBar: setMarker(true)
        default: setMarker(false)
        }
    }

    /// A red square in the window's corner while a jump to the top's step runs (a recording's own clock: the
    /// frame sheets cut their frames from the first red frame). Only with `CMUX_MOBILE_CHAT_BENCH_MARKER=1`.
    private var marker: UIView?

    private func setMarker(_ on: Bool) {
        guard ProcessInfo.processInfo.environment["CMUX_MOBILE_CHAT_BENCH_MARKER"] == "1", let window = port.scrollView?.window else { return }
        let view = marker ?? UIView(frame: CGRect(x: 0, y: 0, width: 8, height: 8))
        if marker == nil {
            view.backgroundColor = .red
            view.isUserInteractionEnabled = false
            marker = view
        }
        if view.superview !== window { window.addSubview(view) }
        window.bringSubviewToFront(view)
        view.isHidden = !on
    }

    private func advance(_ scrollView: ChatTranscriptCollectionView, _ list: ChatTranscriptList, now: CFTimeInterval) {
        let step = steps[stepIndex]
        // The finger lifts, or the fling comes to rest: the list spills and trims as it does then.
        if scrollView.benchTracking { release(scrollView, list, decelerate: false) }
        if scrollView.benchDecelerating, !step.keepsMomentum {
            scrollView.benchDecelerating = false
            list.scrollViewDidEndDecelerating(scrollView)
        }
        if !step.quiet { report(step, list) }
        stepIndex += 1
        guard stepIndex < steps.count else { return finish(error: nil) }
        startStep(now: now)
    }

    /// The scroll indicator in use (`ChatIndicatorMode`, as the list was built for it).
    private static func indicatorName(_ list: ChatTranscriptList) -> String {
        list.knob?.isOn == true ? "app" : list.length != nil ? "length" : "pages"
    }

    private func beginDrag(_ scrollView: ChatTranscriptCollectionView, _ list: ChatTranscriptList) {
        scrollView.benchDecelerating = false
        scrollView.benchTracking = true
        list.scrollViewWillBeginDragging(scrollView)
    }

    private func release(_ scrollView: ChatTranscriptCollectionView, _ list: ChatTranscriptList, decelerate: Bool) {
        scrollView.benchTracking = false
        scrollView.benchDecelerating = decelerate
        list.scrollViewDidEndDragging(scrollView, willDecelerate: decelerate)
    }

    /// A fling's frames: the finger is down for the first three, then the page glides.
    private func flingFrame(_ scrollView: ChatTranscriptCollectionView, _ list: ChatTranscriptList) {
        if stepFrames == 0 { beginDrag(scrollView, list) }
        if stepFrames == 3 { release(scrollView, list, decelerate: true) }
    }

    // MARK: Checks

    private struct VisibleRow {
        var id: String
        var frame: CGRect
        var drawn: Bool
    }

    private func visibleRows(_ scrollView: ChatTranscriptCollectionView, _ list: ChatTranscriptList) -> [VisibleRow] {
        list.visibleRowIDs.compactMap { id in
            guard let cell = list.cell(for: id) else { return nil }
            let drawn = !cell.isHidden && cell.alpha > 0.01 && cell.contentView.alpha > 0.01
            return VisibleRow(id: id, frame: cell.frame, drawn: drawn)
        }
    }

    /// Each row placed last frame is where the bench left it, or the frame counts as a shift (the
    /// row nearest the middle of the screen says by how much). Rows that disagree with it changed
    /// height on screen.
    private func checkAnchors(_ rows: [VisibleRow], offset: CGFloat, bandTop: CGFloat, bandBottom: CGFloat, step: Step,
                              now: CFTimeInterval, contentDelta: CGFloat, paged: Bool, running: Bool, following: Bool) {
        guard !expects.isEmpty else { return }
        // A following transcript rises with its newest row: that is the follow, not a shift.
        if following {
            stats.followFrames += 1
            var byID: [String: VisibleRow] = [:]
            for row in rows { byID[row.id] = row }
            // The lowest row on screen both frames: how far the page moved under the reader.
            let lowest = expects.filter { byID[$0.id] != nil }.max { $0.y < $1.y }
            if let lowest, let row = byID[lowest.id] {
                let moved = Double(row.frame.minY - offset - lowest.y)
                frameMoved = moved
                // The page and its rows went up by more than the follow chase drew this frame: a landing
                // at once, a move of UIKit's own. (Rows a fold's spring moves are laid out at its end in
                // its first frame while the page stands: not this. Nor a page held under rows put in above.)
                let chase = Double(Self.chaseStep)
                stats.chaseStepWorst = max(stats.chaseStepWorst, abs(chase))
                if Self.chaseDtMs > 25 { stats.chaseLate += 1 }
                let over = min(-moved, Double(offset - lastOffset)) - max(0, chase)
                if Self.tracesFollow, over > 1 {
                    stats.followOver += 1
                    stats.followOverWorst = max(stats.followOverWorst, over)
                    if stats.followOvers.count < 8 {
                        stats.followOvers.append(["pt": num(moved, 1), "dOff": num(Double(offset - lastOffset), 1), "chasePt": num(chase, 1), "ticks": Self.chaseTicks,
                                                  "grewPt": num(Double(contentDelta), 1),
                                                  "atMs": num((now - stepStart) * 1000, 0), "why": String(ChatShiftRecorder.recentCauses().prefix(160))])
                    }
                }
                stats.followWorst = max(stats.followWorst, abs(moved))
                // The turn has ended (a step that waits for it): the rows' moves from here on.
                if case .until(.idle, _) = step.drive, !running {
                    let end = stats.endAt ?? now
                    stats.endAt = end
                    stats.endFrames += 1
                    if abs(moved) >= 0.5 {
                        stats.endMoves += 1
                        stats.endMoveWorst = max(stats.endMoveWorst, abs(moved))
                        stats.endMoveSum += abs(moved)
                        if stats.endMoveList.count < 80 { stats.endMoveList.append([num((now - end) * 1000, 0), num(moved, 1)]) }
                    }
                }
                if abs(moved) > 40 { stats.followSnaps += 1 }
                if moved > 1, lastFollowMove < -1 { stats.followJitters += 1 }
                if abs(moved) > 1 { lastFollowMove = moved }
                if moved > 0.5 {
                    stats.followBack += 1
                    stats.followBackWorst = max(stats.followBackWorst, moved)
                    // The first ones, and what the list said in their frames.
                    if stats.followBacks.count < 14 {
                        stats.followBacks.append(["pt": num(moved, 1), "grewPt": num(Double(contentDelta), 1), "atMs": num((now - stepStart) * 1000, 0),
                                                  "dOff": num(Double(offset - lastOffset), 1), "by": String(Self.backWrites.joined(separator: " || ").prefix(900)),
                                                  "tail": rows.max { $0.frame.minY < $1.frame.minY }.flatMap { port.list?.row($0.id)?.costKind } ?? "?",
                                                  "row": String(lowest.id.prefix(3)), "why": String(ChatShiftRecorder.recentCauses().prefix(160))])
                    }
                }
                stats.followMoved += abs(moved)
                stats.followGrew += Double(max(contentDelta, 0))
                switch abs(moved) {
                case ..<0.5: break
                case ..<4: stats.followSmall += 1
                case ..<12: stats.followMid += 1
                default: stats.followLarge += 1
                }
                if abs(moved) >= 12, stats.followBig.count < 5 || abs(moved) > abs((stats.followBig.last?["pt"] as? NSNumber)?.doubleValue ?? 0) {
                    stats.followBig.append(["pt": num(moved, 1), "grewPt": num(Double(contentDelta), 1), "atMs": num((now - stepStart) * 1000, 0),
                                            "chasePt": num(Double(Self.chaseStep), 1), "chaseMs": num(Self.chaseDtMs, 1), "chaseTicks": Self.chaseTicks,
                                            "tail": rows.max { $0.frame.minY < $1.frame.minY }.flatMap { port.list?.row($0.id)?.costKind } ?? "?"])
                    stats.followBig.sort { abs(($0["pt"] as? NSNumber)?.doubleValue ?? 0) > abs(($1["pt"] as? NSNumber)?.doubleValue ?? 0) }
                    if stats.followBig.count > 5 { stats.followBig.removeLast() }
                }
            }
            return
        }
        // Jump to top going on: an older page went in above and the reader was put on its first
        // row. That is the jump, not a shift. A frame in which no page went in still counts.
        let oldest = port.list?.oldestTurnShown
        let wentToTop = (goesToTop || port.goesToTop()) && oldest != lastOldest
        goesToTop = port.goesToTop()
        lastOldest = oldest
        if wentToTop {
            stats.topFollowFrames += 1
            return
        }
        var byID: [String: VisibleRow] = [:]
        for row in rows { byID[row.id] = row }
        var first: (expect: Expect, moved: CGFloat)?
        var spread: CGFloat = 0
        for expect in expects {
            guard let row = byID[expect.id] else { continue }
            let y = row.frame.minY - offset
            guard y < bandBottom, y + row.frame.height > bandTop else { continue }
            let moved = y - expect.y
            if let first { spread = max(spread, abs(moved - first.moved)) } else { first = (expect, moved) }
        }
        guard let first else {
            stats.anchorLost += 1
            return
        }
        stats.anchorFrames += 1
        if spread > 0.5 {
            stats.resizes += 1
            stats.resizeWorst = max(stats.resizeWorst, Double(spread))
        }
        guard abs(first.moved) > 0.5 else { return }
        let record = ShiftRecord(
            pt: Double(first.moved), id: first.expect.id, kind: port.list?.row(first.expect.id)?.costKind ?? "?",
            phase: step.name, pass: pass, atMs: (now - stepStart) * 1000, contentDelta: Double(contentDelta),
            paged: paged, running: running, applied: Double(expectApplied), counts: lastFrameCounts)
        stats.note(record)
        allShifts.append(record)
        allShifts.sort { abs($0.pt) > abs($1.pt) }
        if allShifts.count > 10 { allShifts.removeLast() }
    }

    /// A gap between two rows up to this tall is the list's own spacing, not a blank band.
    private static let rowGap: CGFloat = 40

    /// The share of the transcript's visible band, where the content reaches, that no drawn row covers
    /// (the rows' own spacing aside: only a hole taller than ``rowGap`` counts).
    private func checkBlank(_ rows: [VisibleRow], offset: CGFloat, bandTop: CGFloat, bandBottom: CGFloat, height: CGFloat) {
        if let list = port.list, let view = port.scrollView {
            if let frame = list.edgeSpinners.frame(.top), frame.intersects(view.bounds) { stats.spinnerTop += 1 }
            if let frame = list.edgeSpinners.frame(.bottom), frame.intersects(view.bounds) { stats.spinnerBottom += 1 }
        }
        var top = max(offset + bandTop, 0), bottom = min(offset + bandBottom, height)
        // The content starts at the list's first row and ends at its last, as it does at 0 and at
        // `height` on a list as long as its rows: with room kept for turns not held
        // (`ChatListLength`), the room past the first or last row on screen is the same inset, not
        // a band without rows. Room with neither on screen still counts.
        if let layout = port.list?.layout, layout.room.before > 0 || layout.room.after > 0 {
            if let first = layout.items.first?.id, rows.contains(where: { $0.id == first }) { top = max(top, layout.room.before) }
            if let last = layout.items.last?.id, rows.contains(where: { $0.id == last }) { bottom = min(bottom, height - layout.room.after) }
        }
        guard bottom - top > 40 else { return }
        // Two rows drawn on the same points, on screen: one is drawn over the other.
        var covered: CGFloat = 0
        var under: (maxY: CGFloat, id: String)?
        var pair = ""
        for row in rows.filter(\.drawn).sorted(by: { $0.frame.minY < $1.frame.minY }) {
            if let under, min(under.maxY, row.frame.maxY, offset + bandBottom) - max(row.frame.minY, offset + bandTop) > covered {
                covered = min(under.maxY, row.frame.maxY, offset + bandBottom) - max(row.frame.minY, offset + bandTop)
                pair = "\(under.id) over \(row.id)"
            }
            if under == nil || row.frame.maxY > under!.maxY { under = (row.frame.maxY, row.id) }
        }
        if covered > 2 {
            stats.overlapFrames += 1
            if Double(covered) > stats.overlapWorst { (stats.overlapWorst, stats.overlapAt) = (Double(covered), String(pair.suffix(120))) }
        }
        var holes: CGFloat = 0
        var cursor = top
        // Where the frame's largest hole is: above the first row drawn, between two, or under the last.
        var largest: (pt: CGFloat, at: String) = (0, "")
        var first = true
        for row in rows.filter(\.drawn).sorted(by: { $0.frame.minY < $1.frame.minY }) {
            let start = min(max(row.frame.minY, top), bottom)
            if start - cursor > Self.rowGap {
                holes += start - cursor
                if start - cursor > largest.pt { largest = (start - cursor, first ? "top" : "between") }
            }
            cursor = max(cursor, min(row.frame.maxY, bottom))
            first = false
        }
        if bottom - cursor > Self.rowGap {
            holes += bottom - cursor
            if bottom - cursor > largest.pt { largest = (bottom - cursor, first ? "all" : "bottom") }
        }
        let blank = Double(holes / (bottom - top))
        if blank > 0.05 { stats.blankFrames += 1 }
        if blank > stats.blankWorst { stats.blankAt = "\(largest.at) \(Int(largest.pt)) pt of \(Int(bottom - top))" }
        stats.blankWorst = max(stats.blankWorst, blank)
    }

    /// The list's first row is whole on screen under the header (or fills it), drawn.
    private func firstRowOnScreen(_ rows: [VisibleRow], _ list: ChatTranscriptList, offset: CGFloat, bandTop: CGFloat, bandBottom: CGFloat) -> Bool {
        guard let firstID = list.layout.items.first?.id, let row = rows.first(where: { $0.id == firstID }), row.drawn else { return false }
        let y = row.frame.minY - offset
        return y >= bandTop - 1 && y < bandBottom
    }

    // MARK: Output

    private func report(_ step: Step, _ list: ChatTranscriptList) {
        let store = list.store
        let wall = max(stats.seconds, 0.001)
        var line: [String: Any] = [
            "phase": step.name, "pass": pass, "frames": stats.frames, "s": num(stats.seconds),
            "hitch": ["over20": stats.over20, "over33": stats.over33, "over100": stats.over100,
                      "worstMs": num(stats.worstFrameMs, 1)] as [String: Any],
            "shift": ["frames": stats.shifts, "totalPt": num(stats.shiftTotal, 1), "worstPt": num(stats.shiftWorst, 1),
                      "checked": stats.anchorFrames, "lost": stats.anchorLost, "following": stats.followFrames,
                      "toTop": stats.topFollowFrames] as [String: Any],
            "resize": ["frames": stats.resizes, "worstPt": num(stats.resizeWorst, 1)] as [String: Any],
            "blank": ["frames": stats.blankFrames, "worst": num(stats.blankWorst), "at": stats.blankAt] as [String: Any],
            "overlap": ["frames": stats.overlapFrames, "worstPt": num(stats.overlapWorst, 0), "at": stats.overlapAt] as [String: Any],
            "spinner": ["top": stats.spinnerTop, "bottom": stats.spinnerBottom] as [String: Any],
            "height": ["jumps": stats.heightJumps, "totalPt": num(stats.heightJumpTotal, 0), "worstPt": num(stats.heightJumpWorst, 0),
                       "paged": stats.heightPaged, "stream": stats.heightStream] as [String: Any],
            "slow": ["paged": stats.slowPaged, "working": stats.slowWorking, "held": stats.slowHeld, "asleep": stats.slowAsleep,
                     "atMs": stats.slowAt, "counts": stats.slowCounts.mapValues { num($0, 1) }] as [String: Any],
            "traveledPt": num(stats.traveled, 0), "pageEvents": stats.pageEvents,
            "turns": ["memory": store.turns.count, "memoryMax": stats.turnsMax, "diskOlder": store.turnsOnDisk, "diskNewer": store.newerOnDisk,
                      "inOrder": Self.historyInOrder(store.turns), "history": Self.historyCount(store.turns)] as [String: Any],
            "rows": Int(gauges["chat.rows"] ?? 0), "rowsWaiting": Int(gauges["chat.rowsWaiting"] ?? 0),
            "measureMs": num(stats.measureMs, 1), "heldPt": num(stats.heldPt, 1),
            "memMaxMB": num(stats.memMaxMB, 0), "memEndMB": num(Self.footprintMB(), 1),
            "cpuPct": num((Self.cpuSeconds(CLOCK_PROCESS_CPUTIME_ID) - stats.cpuStart) / wall * 100, 0),
            "mainCpuPct": num((Self.cpuSeconds(CLOCK_THREAD_CPUTIME_ID) - stats.mainCpuStart) / wall * 100, 0),
            "mainCpuMs": num((Self.cpuSeconds(CLOCK_THREAD_CPUTIME_ID) - stats.mainCpuStart) * 1000, 1),
        ]
        if stats.edgeWaitFrames > 0 || stats.reachedEdge != nil {
            let edge: [String: Any] = ["reached": stats.reachedEdge ?? false, "stalled": stats.stalled, "waitFrames": stats.edgeWaitFrames,
                                       "waitMs": num(stats.edgeWaitMs, 0), "longestWaitMs": num(stats.edgeWaitLongestMs, 0)]
            line["edge"] = edge
        }
        line["grab"] = ["count": stats.grabs, "worstPt": num(stats.grabWorstPt, 0)] as [String: Any]
        if case .restAtTop = step.drive {
            line["topWait"] = ["pages": stats.restPages, "restFrames": stats.restFrames, "longestWaitMs": num(stats.restLongestMs, 0),
                               "stalled": stats.stalled, "endFollowing": port.surface?.following ?? false,
                               "endFromBottomPt": num(stats.endFromBottomPt ?? 0, 0)] as [String: Any]
        }
        var toTop: Bool?
        if case .jump(let top) = step.drive { toTop = top }
        if case .statusBar = step.drive { toTop = true }
        if case .jumpTouched = step.drive { toTop = true }
        if let toTop {
            var jump: [String: Any] = ["landed": stats.landMs != nil, "reversals": stats.reversals, "turns": stats.turns,
                                       "moveFrames": stats.moveFrames, "movedPt": num(stats.movedPt, 0), "cuts": stats.cuts,
                                       "lastMoveMs": num(stats.lastMoveMs, 0)]
            if let ms = stats.landMs { jump["landMs"] = num(ms, 0) }
            if toTop, let first = stats.landedOnFirstTurn { jump["firstTurn"] = first }
            if toTop, let route = stats.topRoute { jump["firstPage"] = route }

            if let end = stats.endFromTopPt { jump["endFromTopPt"] = num(end, 0) }
            if let following = stats.endFollowing { jump["endFollowing"] = following }
            if let route = stats.tapRoute { jump["route"] = route }
            // What was still to come when the step ended (a jump that rests short of the chat's first turn).
            jump["more"] = ["earlier": store.hasEarlierHistory, "loading": store.isLoadingEarlier, "waiting": list.steadyWaitingTurns] as [String: Any]
            line["jump"] = jump
        }
        if case .zigzag = step.drive { line["reversals"] = stats.reversals }
        if let knob = stats.knob { line["knob"] = knob }
        if case .flick = step.drive {
            var pull: [String: Any] = ["roomBefore": num(stats.pullRoom, 0), "intoRoomPt": num(stats.pullMost, 0), "framesInRoom": stats.pullFrames]
            if let ms = stats.pullBackMs { pull["backMs"] = num(ms, 0) }
            line["pull"] = pull
        }
        line["truth"] = ["frames": Int(stats.counts["chat.shift.frames"] ?? 0), "totalPt": num(stats.counts["chat.shift.pt"] ?? 0, 1),
                         "worstPt": num(stats.truthWorst, 1), "inFrames": Int(stats.counts["chat.shift.inFrames"] ?? 0),
                         "inPt": num(stats.counts["chat.shift.inPt"] ?? 0, 1), "inWorstPt": num(stats.truthInWorst, 1),
                         "animPt": num(stats.counts["chat.shift.animPt"] ?? 0, 1), "streamPt": num(stats.counts["chat.shift.streamPt"] ?? 0, 1),
                         "checked": Int(stats.counts["chat.shift.checked"] ?? 0), "dropped": Int(stats.counts["chat.shift.dropped"] ?? 0),
                         "events": stats.truthEvents] as [String: Any]
        if stats.followFrames > 0 || stats.pinSeen > 0 {
            let follow: [String: Any] = ["frames": stats.followFrames, "offPinFrames": stats.pinFrames, "offPinWorstPt": num(stats.pinWorst, 1),
                                         "moveWorstPt": num(stats.followWorst, 1), "snaps": stats.followSnaps, "jitters": stats.followJitters,
                                         "pinFrames": stats.pinSeen,
                                         "leftPin": stats.pinLeft, "leftPinWorstPt": num(stats.pinLeftWorst, 1)]
            line["follow"] = follow
            var moves: [String: Any] = ["back": stats.followBack, "backWorstPt": num(stats.followBackWorst, 1), "to4": stats.followSmall,
                                        "to12": stats.followMid, "over12": stats.followLarge, "movedPt": num(stats.followMoved, 0),
                                        "grewPt": num(stats.followGrew, 0)]
            if !stats.followBig.isEmpty { moves["big"] = stats.followBig }
            if !stats.followBacks.isEmpty { moves["backs"] = stats.followBacks }
            moves["over"] = stats.followOver
            moves["overWorstPt"] = num(stats.followOverWorst, 1)
            moves["chaseLate"] = stats.chaseLate
            moves["chaseStepWorstPt"] = num(stats.chaseStepWorst, 1)
            moves["endRoomMaxPt"] = num(stats.endRoomMax, 1)
            if !stats.followOvers.isEmpty { moves["overs"] = stats.followOvers }
            line["followMoves"] = moves
            if !stats.pinTrace.isEmpty { line["pinTrace"] = ["bottom3": stats.pinTrace, "moved3": stats.moveTrace] as [String: Any] }
        }
        line["chase"] = ["ticks": Self.chaseLog.ticks, "late": Self.chaseLog.late, "worstPt": num(Self.chaseLog.worst, 1),
                         "worstLatePt": num(Self.chaseLog.worstLate, 1)] as [String: Any]
        Self.chaseLog = (0, 0, 0, 0)
        line["upS"] = [num(stats.upStart, 3), num(ProcessInfo.processInfo.systemUptime, 3)]
        var watches = false
        switch step.drive {
        case .toggle, .showAll, .zoom, .rotate, .until, .act: watches = true
        default: break
        }
        if pass.hasPrefix("ev") || pass.hasPrefix("worst") {
            var event: [String: Any] = ["met": stats.eventAtMs != nil, "following0": watch?.following0 ?? true,
                                        "following1": port.surface?.following ?? false,
                                        "bytes": Self.answerBytes(store) - stats.bytesStart, "running": store.isRunning,
                                        "pictureMaxMB": num(stats.pictureMaxMB, 1), "subagents": store.subagents.count,
                                        "lastStatus": store.turns.last.map { String(describing: $0.status) } ?? ""]
            if let at = stats.eventAtMs { event["atMs"] = num(at, 0) }
            if !stats.eventDid.isEmpty { event["did"] = stats.eventDid }
            if stats.endAt != nil {
                event["afterEnd"] = ["frames": stats.endFrames, "seen": stats.endSeen, "moves": stats.endMoves, "worstPt": num(stats.endMoveWorst, 1),
                                     "sumPt": num(stats.endMoveSum, 1), "idleTail": num(Self.idleTail, 1),
                                     "list": stats.endMoveList] as [String: Any]
            }
            line["event"] = event
            if ChatShiftRecorder.keepsNotes {
                line["notes"] = ChatShiftRecorder.noteLog
                ChatShiftRecorder.noteLog = []
            }
        }
        if watches {
            var seen: [String: Any] = ["kind": "none"]
            if let watched = watch {
                seen = ["kind": watched.kind, "route": watched.route, "row": String(watched.id.prefix(14)), "y0": num(Double(watched.y0), 1),
                        "endPt": num(Double(watched.end), 1), "worstPt": num(Double(watched.worst), 1), "drawnWorstPt": num(Double(watched.drawnWorst), 1),
                        "lineStepPt": num(Double(watched.lineStep), 1), "aboveWorstPt": num(Double(watched.aboveWorst), 1),
                        "belowStepPt": num(Double(watched.belowStep), 1), "frames": watched.frames, "lost": watched.lostFrames,
                        "height0": num(Double(watched.height0), 1), "height1": num(Double(list.cell(for: watched.id)?.frame.height ?? 0), 1),
                        "following0": watched.following0, "following1": port.surface?.following ?? false]
                if watched.stepAtMs >= 0 {
                    seen["stepAtMs"] = num(watched.stepAtMs, 0)
                    seen["why"] = String(watched.why.prefix(220))
                }
                if !watched.find.isEmpty { seen["find"] = watched.find }
                seen["cellStepPt"] = num(Double(watched.cellStep), 1)
                seen["cellStepAtMs"] = num(watched.cellStepAtMs, 0)
            }
            if watch == nil, !lastFind.isEmpty { seen["find"] = lastFind }
            if case .rotate = step.drive, let refused = Self.rotateRefused { seen["refused"] = String(refused.prefix(160)) }
            if let view = port.scrollView { seen["screen"] = "\(Int(view.bounds.width))x\(Int(view.bounds.height))" }
            line["watch"] = seen
        }
        var traces = false
        switch step.drive {
        case .sendTurn, .touches: traces = true
        default: break
        }
        if traces, let seen = trace {
            if let raw = seen.startRaw { line["profileStart"] = ChatFrameSampler.inclusive(raw, top: 44) }
            if let raw = seen.endRaw { line["profileEnd"] = ChatFrameSampler.inclusive(raw, top: 44) }
            line["trace"] = ["f": seen.frames, "ev": seen.events, "rows": list.layout.items.count,
                             "heavy": zip(seen.heavy, seen.heavyRaw).map { frame, raw -> [String: Any] in
                                 var frame = frame
                                 if let raw { frame["stacks"] = ChatFrameSampler.summary(raw, top: 10) }
                                 return frame
                             }] as [String: Any]
        }
        if case .part = step.drive {
            let bytes = Self.answerBytes(store)
            line["stream"] = ["bytes": bytes - stats.bytesStart, "bytesEnd": bytes, "running": store.isRunning] as [String: Any]
        }
        // With `ChatFrameSampler` on: the app's functions by the samples under each, over the whole step.
        var streams = false
        if case .part = step.drive { streams = true }
        if streams || step.name.hasPrefix("turnEnd"), let raw = ChatFrameSampler.take(from: stats.wallStart, to: CACurrentMediaTime()) {
            line["profile"] = ChatFrameSampler.inclusiveByApp(raw)
        }
        if !stats.worstShifts.isEmpty {
            let worst: [[String: Any]] = stats.worstShifts.prefix(3).map { $0.json }
            line["worstShifts"] = worst
        }
        var counts: [String: Any] = [:]
        for (name, value) in stats.counts { counts[String(name.dropFirst(5))] = num(value, 1) }
        line["counts"] = counts
        if !stats.seedMissKinds.isEmpty { line["seedMissKinds"] = stats.seedMissKinds }
        if !stats.worstFrames.isEmpty { line["worstFrames"] = stats.worstFrames }
        line["frameCpu"] = ["over8": stats.cpuOver8, "over12": stats.cpuOver12, "over16": stats.cpuOver16,
                            "worstMs": num(stats.worstCpuMs, 1), "frames": stats.cpuFrames.map { frame -> [String: Any] in
                                var frame = frame
                                if let cpu = (frame["cpuMs"] as? NSNumber)?.doubleValue, let raw = stats.cpuRaw[cpu] {
                                    frame["stacks"] = ChatFrameSampler.summary(raw)
                                }
                                return frame
                            }] as [String: Any]
        if !stats.cpu16Frames.isEmpty {
            line["cpu16Frames"] = zip(stats.cpu16Frames, stats.cpu16Raw).map { frame, raw -> [String: Any] in
                var frame = frame
                if let raw { frame["stacks"] = ChatFrameSampler.summary(raw) }
                return frame
            }
        }
        if stats.textMs > 0 {
            line["text"] = ["ms": num(stats.textMs, 1), "worstMs": num(stats.textWorstMs, 1),
                            "over4": stats.textOver4, "over8": stats.textOver8] as [String: Any]
        }
        line["span"] = ["tickMs": num(stats.tickMs, 1), "tickCpuMs": num(stats.tickCpuMs, 1),
                        "afterMs": num(stats.afterMs, 1), "afterCpuMs": num(stats.afterCpuMs, 1),
                        "afterOver4": stats.afterOver4, "afterOver8": stats.afterOver8, "afterOver16": stats.afterOver16,
                        "afterCpuOver4": stats.afterCpuOver4, "afterCpuOver8": stats.afterCpuOver8,
                        "afterWorstMs": num(stats.afterWorstMs, 1), "afterCpuWorstMs": num(stats.afterCpuWorstMs, 1)] as [String: Any]
        if ChatRowCost.isEnabled { line["rowCost"] = ChatRowCost.take() }
        if ChatTextProbe.isEnabled { line["textProbe"] = ChatTextProbe.take() }
        line["rowText"] = ChatRowText.mode.rawValue
        if let pictures = gauges["chat.textPictureMB"] { line["textPictureMB"] = num(pictures, 1) }
        if !stats.sampledFrames.isEmpty {
            line["sampledFrames"] = zip(stats.sampledFrames, stats.sampledRaw).map { frame, raw -> [String: Any] in
                var frame = frame
                frame["stacks"] = ChatFrameSampler.summary(raw)
                return frame
            }
        }
        results.append(line)
        emit(Self.line(line))
    }

    private func finish(error: String?) {
        guard link != nil else { return }
        link?.invalidate()
        link = nil
        NotificationCenter.default.removeObserver(self)
        port.scrollView?.benchTracking = false
        port.scrollView?.benchDecelerating = false
        NotificationCenter.default.post(name: Self.streamNotification, object: nil, userInfo: ["on": false])
        var summary: [String: Any] = ["summary": true, "ok": error == nil, "memMaxMB": num(memMaxMB, 0)]
        if runCounts["reloadTail"] != nil || runCounts["reloadChecked"] != nil { summary["reloadCheck"] = runCounts.mapValues { num($0, 0) } }
        if let error { summary["error"] = error }
        for name in passes {
            let lines = results.filter { $0["pass"] as? String == name }
            func sum(_ group: String, _ key: String) -> Int {
                lines.reduce(0) { $0 + (($1[group] as? [String: Any])?[key] as? Int ?? 0) }
            }
            func most(_ group: String, _ key: String) -> Double {
                lines.reduce(0) { max($0, (($1[group] as? [String: Any])?[key] as? NSNumber)?.doubleValue ?? 0) }
            }
            func land(_ phase: String) -> Any {
                let jump = lines.first { $0["phase"] as? String == phase }?["jump"] as? [String: Any]
                return jump?["landMs"] ?? NSNull()
            }
            var totals: [String: Any] = [
                "frames": lines.reduce(0) { $0 + ($1["frames"] as? Int ?? 0) },
                "shiftFrames": sum("shift", "frames"), "shiftWorstPt": num(most("shift", "worstPt"), 1),
                "truthShiftFrames": sum("truth", "frames"), "truthShiftWorstPt": num(most("truth", "worstPt"), 1),
                "resizeFrames": sum("resize", "frames"),
                "over20": sum("hitch", "over20"), "over33": sum("hitch", "over33"), "over100": sum("hitch", "over100"),
                "worstFrameMs": num(most("hitch", "worstMs"), 1),
                "blankFrames": sum("blank", "frames"), "blankWorst": num(most("blank", "worst")),
                "heightJumps": sum("height", "jumps"),
                "grabs": sum("grab", "count"), "grabWorstPt": num(most("grab", "worstPt"), 0),
                "edgeWaitMs": num(most("edge", "waitMs"), 0),
                "jumpToTopMs": land("jumpToTop"), "jumpToBottomMs": land("jumpToBottom"),
                "jumpToBottomMidFlingMs": land("jumpToBottomMidFling"),
            ]
            if name == "toptap" {
                // Each tap: whether it came to rest on the list's first row, and the times the rows turned back.
                var taps: [String: Any] = [:]
                for line in lines {
                    guard let phase = line["phase"] as? String, let jump = line["jump"] as? [String: Any] else { continue }
                    taps[phase] = ["landed": jump["landed"] ?? false, "turns": jump["turns"] ?? 0, "lastMoveMs": jump["lastMoveMs"] ?? 0,
                                   "endFollowing": jump["endFollowing"] ?? false]
                }
                totals["taps"] = taps
            }
            summary[name] = totals
        }
        let worst: [[String: Any]] = allShifts.map { $0.json }
        summary["worstShifts"] = worst
        // The shift recorder over the whole run, the steps between phases too.
        summary["truth"] = ["frames": Int(truthFrames), "totalPt": num(truthPt, 1), "worstPt": num(truthWorst, 1),
                            "inFrames": Int(truthInFrames), "inWorstPt": num(truthInWorst, 1), "events": truthEvents] as [String: Any]
        summary["counts"] = runCounts.mapValues { num($0, 1) }
        // Which switches the run had, read by the app at its start and again now.
        summary["switchesAtStart"] = switchesAtStart
        summary["switchesAtEnd"] = ChatEventSwitches.benchRecord()
        summary["seedMissKinds"] = runMissKinds
        summary["openTrace"] = openTraces
        summary["seedMissRows"] = seedMissRows
        results.append(summary)
        emit(Self.line(summary))
        if let jsonURL, let data = try? JSONSerialization.data(withJSONObject: results, options: [.sortedKeys, .prettyPrinted]) {
            try? data.write(to: jsonURL, options: .atomic)
        }
        emit("done")
    }

    private static func line(_ object: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }

    private func emit(_ text: String) {
        let line = "CHATBENCH " + text
        NSLog("%@", line)
        let data = Data((line + "\n").utf8)
        for path in [logURL?.path(percentEncoded: false), liveLog].compactMap({ $0 }) {
            if let handle = FileHandle(forWritingAtPath: path) {
                handle.seekToEndOfFile()
                handle.write(data)
                try? handle.close()
            } else {
                FileManager.default.createFile(atPath: path, contents: data)
            }
        }
    }

    // MARK: The process

    /// The seeded history turns have ids that count up (`StressCodexMac.fixedTurnID`): the number of each held in memory.
    private static func historyNumbers(_ turns: [AgentTurn]) -> [Int] {
        turns.compactMap { historyNumber($0.id) }
    }

    private static func historyNumber(_ turnID: String) -> Int? {
        guard turnID.hasPrefix("0199c0de-b0b0-7000-8000-") else { return nil }
        return Int(turnID.suffix(12), radix: 16)
    }

    /// Those in memory are in the chat's order, none twice (paging in either direction keeps it).
    private static func historyInOrder(_ turns: [AgentTurn]) -> Bool {
        let numbers = historyNumbers(turns)
        return zip(numbers, numbers.dropFirst()).allSatisfy { $0 < $1 }
    }

    private static func historyCount(_ turns: [AgentTurn]) -> Int { historyNumbers(turns).count }

    private static func footprintMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return result == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : 0
    }

    private static func cpuSeconds(_ clock: clockid_t) -> Double {
        Double(clock_gettime_nsec_np(clock)) / 1e9
    }
}

/// A number as JSON prints it: `places` decimals, never a binary fraction's tail.
private func num(_ value: Double, _ places: Int = 2) -> NSNumber {
    guard value.isFinite else { return 0 }
    return NSDecimalNumber(string: String(format: "%.\(places)f", value))
}
#endif
