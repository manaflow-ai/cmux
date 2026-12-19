// DEBUG and Demo builds only (compiled out of Release): the agent chat transcript's scroll bench.
#if DEBUG && os(iOS)
import CmuxMobileMarkdown
import CmuxMobileSupport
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
/// `giantstream` is one answer of giant blocks, followed and then read beside: each phase's `counts` say
/// what showing more of it cost, `reloadMs` over `reloads`;
/// `topwait` is a reader who drags to the top of what is loaded and waits there for each older page
/// (`topwaitstream`: beside a streaming turn; `topwaitband`: pulled past the top; each first in a launch of its own): its `topWait` says how many pages went in above them and whether the chat follows at
/// the end, and every phase's `grab` counts the times the chat took up following with the reader far from the
/// newest row (`CMUX_MOBILE_STRESS_PAGE_MS` makes the stress Mac's older pages slow);
/// `toptap` is a tap on the status bar, from the newest row, from the middle of the history and while a
/// turn streams: its `jump` says whether the tap reached the list's first row (`landed`), how often the
/// rows turned back on the way (`turns`), and when they last moved (`lastMoveMs`); with `CMUX_MOBILE_CHAT_BENCH_UIKIT_TOP=1` the tap is UIKit's
/// own scroll to the top, as before the fix).
/// What the stress Mac spent before the bench's chat could open (writing its chats' histories), so a
/// launch's time to rows can be told apart from it.
public enum ChatBenchClock {
    nonisolated(unsafe) public static var mockSetupMs: Double = 0
    /// The memory the stress Mac's journal took when it was written (a fixture's history), in MB.
    nonisolated(unsafe) public static var mockMemMB: Double = 0
    /// When the bench's chat was asked to open (`CACurrentMediaTime`; the shell's `ChatBenchLaunch`), after the stress
    /// Mac wrote its journal: the open's time to rows counts from here.
    nonisolated(unsafe) public static var openAskedAt: CFTimeInterval = 0
}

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
        /// Jump to top's one-screen motion is running, or the jump waits for the store.
        var topBusy: () -> Bool
        /// Jump to top was asked and holds the reader where they are until the store is free.
        var topHolding: () -> Bool
        /// The rows on screen that fold a long body behind Show more (`ChatLongFold`), closed or open.
        var foldables: () -> [String] = { [] }
        /// Whether the row's long body is open (Show less).
        var foldOpen: (String) -> Bool = { _ in false }
        /// A tap on the row's Show more (or Show less), as the person's tap does.
        var toggleFold: (String) -> Void = { _ in }
        /// The composer takes focus (the keyboard comes up) or lets go of it.
        var keyboard: (Bool) -> Void = { _ in }
    }

    /// Posted (DEBUG) by the `open` pass to the app's shell (`ChatBenchLaunch`): `userInfo["leave"]` true goes
    /// back to the Workspaces list, false opens a stress chat again (`["chat"]`: which of the seeded chats).
    public static let reopenNotification = Notification.Name("cmux.chatbench.reopen")

    static var isRequested: Bool { ProcessInfo.processInfo.environment["CMUX_MOBILE_CHAT_BENCH"] == "1" }

    /// The disclosure a long body's Show more opens (the transcript's `code-` key, as a long prompt's and a
    /// code card's: `ChatRowLookup.fold` keys its heights by it).
    static func foldKey(_ id: String) -> String { "code-\(id)" }

    /// Whether `row`'s fold is a `ChatLongBody`, whose Show more and Show less snap in one frame.
    static func snapsFold(_ row: ChatRow) -> Bool {
        switch row.kind {
        case .incoming(let incoming, _, _): return incoming.isNotice
        case .steer(let message): return message.incoming?.isNotice == true
        default: return false
        }
    }

    /// Whether the bench counts `row` as a long body that should open with Show more: a long prompt, another
    /// agent's or acpmux's long message, a long paragraph, a long code block.
    static func isLongBody(_ row: ChatRow) -> Bool {
        switch row.kind {
        case .prompt(let text, _, _, _): return text.utf8.count > 1_500
        case .incoming(let incoming, _, _): return ChatLongFold.foldsLine(incoming)
        case .steer(let message):
            guard let incoming = message.incoming else { return message.text.utf8.count > 1_500 }
            return ChatLongFold.foldsLine(incoming)
        case .block(_, let block):
            switch block.kind {
            case .paragraph(let text), .quote(let text): return text.utf8.count > 3_000
            case .code(_, let code, _): return code.utf8.count > 3_000
            default: return false
            }
        default: return false
        }
    }

    /// A transcript is about to show (its `viewWillAppear`): the `open` pass that waits for one measures it
    /// from its first frame, not from the end of the push.
    static func appearing(_ port: Port) {
        guard let current, current.awaitsTranscript else { return }
        current.rebind(port)
    }

    /// The `open` pass left the chat and waits for the next transcript to show.
    private var awaitsTranscript: Bool { openPhase == .opening && !openBound }

    private func rebind(_ port: Port) {
        self.port = port
        openBound = true
    }
    private static var current: ChatScrollBench?

    /// Once per launch: the first transcript shown.
    static func start(_ port: Port) {
        if let current, current.awaitsTranscript {
            current.rebind(port)
            return
        }
        guard current == nil else { return }
        let bench = ChatScrollBench(port: port)
        current = bench
        ChatFrameSampler.startIfRequested()
        // Labels the window shows before their text is set (a long message's pieces, `fillsNearWindow`).
        NativeMarkdownView.onBlank = { ChatPerfSignal.count("chat.blankLabels", Double($0)) }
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
        /// `taps` taps on the status bar, `every` seconds apart, through UIKit's handler as `statusBar`
        /// (Aziz, 2026-12-15: Jump to top tapped again and again hung the app and it was killed).
        case statusBarBurst(taps: Int, every: Double)
        /// Jump to top, and a finger that touches the list 0.12 s into the jump and holds it for 0.6 s.
        case jumpTouched
        /// The stress Mac streams turns into the chat (or stops): waits for the first one.
        case stream(on: Bool)
        /// The stress Mac streams one long answer after another (`StressCodexMac.Stream.long`).
        case streamLong
        /// The stress Mac streams one answer of giant blocks (`StressCodexMac.Stream.giant`).
        case streamGiant
        /// The stress Mac appends the shared `stream` fixture to one answer, a piece every `pauseMs`
        /// (`StressCodexMac.Stream.fixture`; the old-vs-Metal transcript baseline).
        case streamFixture(pauseMs: Double)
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
        /// Up the chat a little at a time, and each long body that folds (Show more) on screen opened and
        /// closed again, `taps` of them (the `expand` pass): the tapped row's top and the rows above it must
        /// not move on screen.
        case expandScan(taps: Int)
        /// The keyboard comes up (or goes down) from the composer (the `keyboard` pass): the rows just
        /// above the composer must move with it, never behind or ahead of it.
        case keyboard(up: Bool)
        /// The chat is left for the Workspaces list and opened again (the `open` pass): how long until its
        /// rows stand in place, frames it showed without them, and how far its rows moved after.
        /// `chat`: which seeded chat opens (0: the bench's own, warm; others: never opened before).
        case reopen(chat: Int)
    }

    private enum OpenPhase { case idle, leaving, opening, watching }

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
        /// Every frame's length and its main-thread CPU time, in ms (the baseline's percentiles and its raw lists).
        var frameList: [Double] = []
        var cpuList: [Double] = []
        /// The display's refresh interval in the step (the link's `targetTimestamp - timestamp`), at its shortest.
        var refreshMs = 0.0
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
        /// The chat took up following with the reader more than 80 pt from the newest row and no jump
        /// asked for: times it did, and how far the reader was from the newest row at the worst.
        var grabs = 0, grabWorstPt = 0.0
        /// The `topwait` pass: pages that went in above the resting reader, the frames they rested, the
        /// longest wait for a page, and how far the offset is from the newest row at the end.
        var restPages = 0, restFrames = 0, restLongestMs = 0.0
        var endFromBottomPt: Double?
        /// The `knob` pass: where the indicator was put, and what showed there.
        var knob: [String: Any]?
        /// The jump landed on the oldest turn this phone holds (none on disk before it, none waiting
        /// above the list for its heights). Turns still on the Mac do not count: the jump never goes to them.
        var landedOnOldestHeld: Bool?
        /// After a Jump to top was asked in this pass: frames the list rested with its first row on screen while
        /// the oldest turn held was not in it (`short`), times another row became the list's first after the
        /// landing (`inserts`), frames the jump held the reader in place (`hold`) and frames rows moved in them.
        var topShort = 0, topInserts = 0, topHold = 0, topHoldMoves = 0
        /// Where the oldest turn held was when Jump to top was asked: `disk` (this phone's), `memory` (in the store).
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
        var pinFrames = 0, pinWorst = 0.0, followWorst = 0.0, followSnaps = 0, followJitters = 0
        var seedMissKinds: [String: Int] = [:]
        var worstFrames: [[String: Any]] = []
        /// Frames by the main thread's own CPU time in them (what a loaded host cannot add to): a
        /// frame over 8 ms of it misses a 120 Hz frame, over 16 ms a 60 Hz one.
        var cpuOver8 = 0, cpuOver12 = 0, cpuOver16 = 0
        var worstCpuMs = 0.0
        var cpuFrames: [[String: Any]] = []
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
        /// The tallest row drawn on screen in the step (a giant card or answer block shown whole).
        var tallestRowPt = 0.0
        /// The tallest row's kind (`costKind`) and its text's bytes, to tell which row it is across builds.
        var tallestRow = ""
        /// The `expand` pass: Show more and Show less taps, how far the tapped row's top moved on screen while its
        /// body opened or closed, how far a row above it did, and the most a body grew.
        var expandTaps = 0, expandTopDrift = 0.0, expandAboveDrift = 0.0, expandGrowPt = 0.0, expandDriftFrames = 0
        /// A snapped Show more or Show less (`snapsFold`): the most frames its row's cell took to take its new
        /// height, and the frames (from the second on) in which the row below was not at its gap under it as
        /// drawn (verifier 003: a collapse left a blank gap for 4 to 8 frames, then the rows below slid up).
        var expandResizeLagFrames = 0, expandBelowLagFrames = 0, expandBelowLagPt = 0.0
        /// The `keyboard` pass: how far the row just above the composer moved against the composer's top, at
        /// worst, and in how many frames by more than a point.
        var keyboardDrift = 0.0, keyboardDriftFrames = 0
        /// The `open` pass: from the open asked to its rows standing in place, frames on screen without them,
        /// and how far a row moved on screen after it first stood.
        var openMs: Double?, openBlankFrames = 0, openShift = 0.0, openShiftFrames = 0, openChat = 0
        /// The leave before it (the pop to the list): its worst frame and frames over 100 ms.
        var leaveWorstMs = 0.0, leaveOver100 = 0
        /// The open's largest move: which row, from where to where in the band, how long after the rows
        /// stood, and whether the list's content height or offset changed with it (a row resized, or the
        /// list scrolled) so a shift can be told from a measuring slip (verifier 001, P4).
        var openShiftRow = "", openShiftFrom = 0.0, openShiftTo = 0.0, openShiftAtMs = 0.0, openShiftHeight = 0.0,
            openShiftOffset = 0.0, openShiftRows = 0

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

    private var port: Port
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
    /// `statusBarBurst`: the taps made so far, and when the last one was.
    private var burstTaps = 0
    private var burstLast: CFTimeInterval = 0
    /// Each row's place on screen last frame, and the rows' last move (`noteRowMotion`).
    private var drawnBefore: [String: CGFloat] = [:]
    private var lastRowMove: CGFloat = 0
    private var stillFrames = 0
    private var gauges: [String: Double] = [:]
    private var results: [[String: Any]] = []
    private var allShifts: [ShiftRecord] = []
    private var memMaxMB = 0.0
    private let speed: CGFloat
    private let edgeSeconds: Double
    private let logURL: URL?
    private let jsonURL: URL?
    private let liveLog: String?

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
        let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
        // The display's top rate (120 Hz on ProMotion), as a finger's scroll runs it.
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        self.link = link
        startedAt = CACurrentMediaTime()
        watchMotionLog()
        emit("waiting")
    }

    @objc private func perfGauge(_ note: Notification) {
        guard let name = note.userInfo?["name"] as? String, let value = note.userInfo?["value"] as? Double else { return }
        gauges[name] = value
    }

    private var frameCounts: [String: Double] = [:]
    private var frameCpuStart = 0.0
    /// The step's first frame carries its setup (seeding a pass took 2.7 s of main-thread CPU): not a frame's work
    /// (verifier 005: SE and Pro Max `expand.worstCpuMs` 2711 and 2855).
    private var setupFrame = false
    private var frameWallStart: CFTimeInterval = 0
    private var awakeSince = 0.0
    private var frameAwake = 0.0
    private var lastFollowMove = 0.0
    private var seedMissRows: [[String: String]] = []
    private var lastFrameCounts: [String: Double] = [:]

    @objc private func perfEvent(_ note: Notification) {
        guard let name = note.userInfo?["name"] as? String, let detail = note.userInfo?["detail"] as? String else { return }
        if name == "chat.seedMiss" { stats.seedMissKinds[detail, default: 0] += 1 }
        if name == "chat.edgeBlock" {
            emit(Self.line(["phase": "block", "change": detail, "step": stepIndex >= 0 ? steps[stepIndex].name : "",
                            "atMs": num((CACurrentMediaTime() - startedAt) * 1000, 0)]))
        }
        if name == "chat.composerPrimary" {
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
        if name == "chat.resized", stats.seedMissKinds.count < 60 { stats.seedMissKinds["r " + detail, default: 0] += 1 }
    }

    @objc private func perfCount(_ note: Notification) {
        guard let name = note.userInfo?["name"] as? String, let by = note.userInfo?["by"] as? Double else { return }
        stats.counts[name, default: 0] += by
        frameCounts[name, default: 0] += by
        switch name {
        case "chat.measureMs": stats.measureMs += by
        case "chat.heldPt": stats.heldPt += by
        default: break
        }
    }

    private func plan(screen: CGFloat) {
        for (index, name) in passes.enumerated() {
            if name == "expand" {
                // Long bodies behind Show more (acpmux's notices, another agent's long message, a giant answer
                // block): each opened and closed on screen, the tapped row's top held.
                if index > 0 {
                    steps.append(Step(pass: name, name: "toBottom", drive: .jump(toTop: false), seconds: 8, quiet: true))
                    steps.append(Step(pass: name, name: "settle", drive: .rest, seconds: 1, quiet: true))
                }
                steps.append(Step(pass: name, name: "showMoreAndLess", drive: .expandScan(taps: 6), seconds: 60))
                steps.append(Step(pass: name, name: "restAfterExpand", drive: .rest, seconds: 1))
                continue
            }
            if name == "keyboard" {
                // The keyboard up and down at the newest row (following), and again a screen up the chat.
                steps += [
                    Step(pass: name, name: "toBottom", drive: .jump(toTop: false), seconds: 8, quiet: true),
                    Step(pass: name, name: "settle", drive: .rest, seconds: 1, quiet: true),
                    Step(pass: name, name: "keyboardUpAtNewest", drive: .keyboard(up: true), seconds: 1.5),
                    Step(pass: name, name: "keyboardDownAtNewest", drive: .keyboard(up: false), seconds: 1.5),
                    Step(pass: name, name: "dragUp", drive: .drag(velocity: -2 * screen / 3), seconds: 1.5, quiet: true),
                    Step(pass: name, name: "settleUp", drive: .rest, seconds: 1, quiet: true),
                    Step(pass: name, name: "keyboardUpReading", drive: .keyboard(up: true), seconds: 1.5),
                    Step(pass: name, name: "keyboardDownReading", drive: .keyboard(up: false), seconds: 1.5),
                ]
                continue
            }
            if name == "open" {
                // Leave the chat and open it again, five times (warm), and two chats never opened before (cold).
                for cycle in 0..<5 {
                    steps.append(Step(pass: name, name: "reopenWarm\(cycle)", drive: .reopen(chat: 0), seconds: 25))
                }
                for chat in 1...2 {
                    steps.append(Step(pass: name, name: "openCold\(chat)", drive: .reopen(chat: chat), seconds: 25))
                    steps.append(Step(pass: name, name: "backToBench\(chat)", drive: .reopen(chat: 0), seconds: 25, quiet: true))
                }
                continue
            }
            if name == "openstill" {
                // Nothing is asked: the chat as it opened, left alone (what moves by itself, `watchMoves`).
                steps.append(Step(pass: name, name: "leftAlone", drive: .rest, seconds: edgeSeconds))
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
            if name == "fixfling" {
                // The old-vs-Metal transcript baseline (a shared fixture as the chat, `CMUX_MOBILE_STRESS_FIXTURE`):
                // flings from the newest row to the chat's first and back, each at most `edgeSeconds`.
                if index > 0 {
                    steps.append(Step(pass: name, name: "toBottom", drive: .jump(toTop: false), seconds: 8, quiet: true))
                    steps.append(Step(pass: name, name: "settle", drive: .rest, seconds: 1, quiet: true))
                }
                steps += [
                    Step(pass: name, name: "flingUpToTop", drive: .flingToEdge(up: true), seconds: edgeSeconds),
                    Step(pass: name, name: "pauseAtTop", drive: .rest, seconds: 1.5, quiet: true),
                    Step(pass: name, name: "flingDownToBottom", drive: .flingToEdge(up: false), seconds: edgeSeconds),
                ]
                continue
            }
            if name == "fixstream" {
                // The baseline's streaming: the `stream` fixture appended to a new answer at 30 pieces a second and
                // as fast as the stress Mac sends (a piece a millisecond at most), the reader at the newest row
                // (following) and then two screens up reading (`shift` says whether what they read moved).
                let firehose = Double(ProcessInfo.processInfo.environment["CMUX_MOBILE_CHAT_BENCH_FIREHOSE_MS"] ?? "") ?? 1
                for (label, pauseMs) in [("stream30", 1000.0 / 30), ("firehose", firehose)] {
                    steps += [
                        Step(pass: name, name: "\(label)On", drive: .streamFixture(pauseMs: pauseMs), seconds: 20, quiet: true),
                        Step(pass: name, name: "toBottom", drive: .jump(toTop: false), seconds: 8, quiet: true),
                        Step(pass: name, name: "\(label)Follow", drive: .rest, seconds: 12),
                        Step(pass: name, name: "dragUp", drive: .drag(velocity: -2 * screen / 3), seconds: 3, quiet: true),
                        Step(pass: name, name: "\(label)Reading", drive: .rest, seconds: 12),
                        Step(pass: name, name: "streamOff", drive: .stream(on: false), seconds: 1, quiet: true),
                    ]
                }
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
            if name == "jumpholddrag" || name == "jumpholdtwice" {
                // Jump to top, then a drag or a second tap at once. Where the store is busy with a page off disk
                // the jump holds the reader in place, and the drag or the tap ends the hold there; anything that
                // arrives after must move nothing.
                steps.append(Step(pass: name, name: "jumpToTop", drive: .jump(toTop: true), seconds: 0.4))
                steps.append(name == "jumpholddrag"
                    ? Step(pass: name, name: "dragInHold", drive: .drag(velocity: -300), seconds: 0.5)
                    : Step(pass: name, name: "secondTap", drive: .jump(toTop: true), seconds: 0.3))
                steps.append(Step(pass: name, name: "afterHoldEnded", drive: .rest, seconds: 4))
                continue
            }
            if name == "jumprapid" {
                // Jump to top tapped again and again (Aziz, 2026-12-15: "hitting jump to top in consecutive fashion
                // in chief makes the app hang and crash"): ten taps on the status bar 0.15 s apart, from the newest
                // row with the turns in memory; again once the list rests at the top; from the newest row after
                // the chat's older pages went to this phone's disk; at 0.1 s apart from the middle; and while a
                // turn streams. Each burst must end with the reader on the oldest turn held, the frames short.
                func burst(_ phase: String, every: Double) -> Step {
                    Step(pass: name, name: phase, drive: .statusBarBurst(taps: 10, every: every), seconds: 20)
                }
                func rest(_ seconds: Double) -> Step { Step(pass: name, name: "rest", drive: .rest, seconds: seconds, quiet: true) }
                let toBottom = Step(pass: name, name: "toBottom", drive: .jump(toTop: false), seconds: 8, quiet: true)
                steps += [
                    burst("burstFromNewest", every: 0.15), rest(1),
                    burst("burstAtTop", every: 0.15), rest(1),
                    Step(pass: name, name: "flingUpToTop", drive: .flingToEdge(up: true), seconds: edgeSeconds, quiet: true),
                    Step(pass: name, name: "flingDownToBottom", drive: .flingToEdge(up: false), seconds: edgeSeconds, quiet: true), rest(1),
                    burst("burstFromDisk", every: 0.15), rest(1),
                    toBottom, rest(1),
                    Step(pass: name, name: "dragUp", drive: .drag(velocity: -2 * screen), seconds: 2, quiet: true), rest(0.5),
                    burst("burstFromMiddleFast", every: 0.1), rest(1),
                    Step(pass: name, name: "streamOn", drive: .stream(on: true), seconds: 20, quiet: true),
                    toBottom, rest(1),
                    burst("burstStreaming", every: 0.15), rest(1),
                    Step(pass: name, name: "streamOff", drive: .stream(on: false), seconds: 0.2, quiet: true),
                ]
                continue
            }
            if name == "jumptop" {
                // Jump to top from the newest row while older pages are still on the Mac: the jump lands on the
                // oldest turn this phone holds and asks the Mac for nothing.
                steps.append(Step(pass: name, name: "jumpToTop", drive: .jump(toTop: true), seconds: 12))
                // The rest after it: no page goes in above the reader until they scroll themselves.
                steps.append(Step(pass: name, name: "restAtOldestHeld", drive: .rest, seconds: edgeSeconds))
                continue
            }
            if ["jumpmid", "jumpnear", "jumpdisk", "jumpkept", "jumpstream"].contains(name) {
                // One Jump to top per run, after the setup that makes its case, with a rest after it: what
                // the frame sheets read. `mid`: from the middle of the loaded rows. `near`: from a little
                // below the chat's top (a whole short chat is loaded: `--history 20`). `disk`: the oldest
                // page read has gone to this phone's disk (a fling to the first turn and back). `kept`: after
                // a rest of 3 s (once the first page read ahead; nothing is now). `stream`: from the middle while a turn streams.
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
                // `jumptouchkept`: the same after a rest of 3 s.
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


    // MARK: Show more, the keyboard, and opening the chat again

    /// One frame of the `expand` pass: a Show more on screen opened and closed again while its row's top
    /// and the rows above it are watched; with none on screen, the reader goes up the chat. Returns the
    /// frame's velocity.
    private func expandFrame(_ scrollView: ChatTranscriptCollectionView, _ list: ChatTranscriptList, _ rows: [VisibleRow],
                             offset: CGFloat, bandTop: CGFloat, bandBottom: CGFloat, minOffset: CGFloat,
                             now: CFTimeInterval, taps: Int, done: inout Bool) -> CGFloat {
        if stepFrames == 0 {
            expandTarget = nil
            expandDone = []
        }
        if let id = expandTarget {
            guard let row = rows.first(where: { $0.id == id }) else {
                // Scrolled away under it (it should not): counted as the worst drift there is.
                stats.expandTopDrift = max(stats.expandTopDrift, 999)
                expandDone.insert(id)
                expandTarget = nil
                return 0
            }
            let y = row.frame.minY - offset
            let drift = Double(abs(y - expandY0))
            stats.expandTopDrift = max(stats.expandTopDrift, drift)
            if drift > 1 { stats.expandDriftFrames += 1 }
            for other in rows {
                guard let y0 = expandAbove[other.id] else { continue }
                stats.expandAboveDrift = max(stats.expandAboveDrift, Double(abs(other.frame.minY - offset - y0)))
            }
            stats.expandGrowPt = max(stats.expandGrowPt, Double(abs(row.frame.height - expandHeight0)))
            if expandSnaps {
                expandTapFrames += 1
                if !expandResized, abs(row.frame.height - expandHeight0) > 1 {
                    expandResized = true
                    stats.expandResizeLagFrames = max(stats.expandResizeLagFrames, expandTapFrames)
                } else if !expandResized, expandTapFrames > 30 {
                    // Never took a new height in half a second.
                    expandResized = true
                    stats.expandResizeLagFrames = max(stats.expandResizeLagFrames, 99)
                }
                if expandTapFrames >= 2, let below = expandBelow, let next = rows.first(where: { $0.id == below.id }) {
                    let lag = Double(abs(next.shown.minY - row.shown.maxY - below.gap))
                    if lag > 1 {
                        stats.expandBelowLagFrames += 1
                        stats.expandBelowLagPt = max(stats.expandBelowLagPt, lag)
                    }
                }
            }
            if now - expandAt >= 1.2 {
                if expandOpening, port.foldOpen(id) {
                    // Show less, from where the open left it.
                    expandOpening = false
                    expandAt = now
                    expandY0 = y
                    expandHeight0 = row.frame.height
                    expandAbove = Dictionary(rows.filter { $0.frame.maxY - offset <= y && $0.frame.maxY - offset > bandTop }
                        .map { ($0.id, $0.frame.minY - offset) }, uniquingKeysWith: { first, _ in first })
                    watchSnap(id, row, rows)
                    port.toggleFold(id)
                    stats.expandTaps += 1
                } else {
                    expandDone.insert(id)
                    expandTarget = nil
                    if expandDone.count >= taps { done = true }
                }
            }
            return 0
        }
        let foldables = Set(port.foldables())
        let candidate = rows
            .filter { foldables.contains($0.id) && !expandDone.contains($0.id) && !port.foldOpen($0.id) && $0.drawn }
            .filter { $0.frame.minY - offset > bandTop + 8 && $0.frame.minY - offset < bandBottom - 160 }
            .min { $0.frame.minY < $1.frame.minY }
        if let row = candidate {
            if scrollView.benchTracking { release(scrollView, list, decelerate: false) }
            let y = row.frame.minY - offset
            expandTarget = row.id
            expandOpening = true
            expandAt = now
            expandY0 = y
            expandHeight0 = row.frame.height
            expandAbove = Dictionary(rows.filter { $0.frame.maxY - offset <= y && $0.frame.maxY - offset > bandTop }
                .map { ($0.id, $0.frame.minY - offset) }, uniquingKeysWith: { first, _ in first })
            watchSnap(row.id, row, rows)
            port.toggleFold(row.id)
            stats.expandTaps += 1
            return 0
        }
        if !scrollView.benchTracking { beginDrag(scrollView, list) }
        let store = list.store
        let more = store.hasEarlierHistory || store.turnsOnDisk > 0 || store.isLoadingEarlier || list.steadyWaitingTurns > 0
        if offset <= minOffset + 0.5, !more { done = true }
        return -900
    }

    private func noteTallest(_ row: VisibleRow) {
        guard Double(row.frame.height) > stats.tallestRowPt else { return }
        stats.tallestRowPt = Double(row.frame.height)
        let kind = port.list?.row(row.id)
        stats.tallestRow = (kind?.costKind ?? "?") + " " + row.id.suffix(24)
    }

    /// Before a Show more or Show less tap: whether it snaps, and the row below it as drawn now.
    private func watchSnap(_ id: String, _ row: VisibleRow, _ rows: [VisibleRow]) {
        expandSnaps = port.list?.row(id).map(Self.snapsFold) ?? false
        expandTapFrames = 0
        expandResized = false
        expandBelow = rows.filter { $0.id != id && $0.frame.minY >= row.frame.maxY - 0.5 }.min { $0.frame.minY < $1.frame.minY }
            .map { ($0.id, $0.shown.minY - row.shown.maxY) }
    }

    /// One frame of the `keyboard` pass: the row just above the composer when the keyboard was asked for keeps
    /// its distance to the composer's top in every frame of the keyboard's motion.
    private func keyboardFrame(_ rows: [VisibleRow], offset: CGFloat, bandBottom: CGFloat, up: Bool) {
        if stepFrames == 0 {
            let anchor = rows.filter { $0.drawn && $0.frame.maxY - offset <= bandBottom + 1 }.max { $0.frame.maxY < $1.frame.maxY }
            keyboardAnchor = anchor?.id
            keyboardGap = anchor.map { bandBottom - ($0.frame.maxY - offset) } ?? 0
            port.keyboard(up)
            return
        }
        guard let id = keyboardAnchor else { return }
        guard let row = rows.first(where: { $0.id == id }) else {
            stats.keyboardDrift = max(stats.keyboardDrift, 999)
            keyboardAnchor = nil
            return
        }
        let drift = Double(abs(bandBottom - (row.frame.maxY - offset) - keyboardGap))
        stats.keyboardDrift = max(stats.keyboardDrift, drift)
        if drift > 1 { stats.keyboardDriftFrames += 1 }
    }

    /// The `open` pass's frames: leave the chat, ask for it again, and watch the new transcript from its first
    /// frame on screen until its rows have stood for a second and a half.
    private func reopenTick(_ link: CADisplayLink, chat: Int) {
        let now = link.timestamp
        let interval = lastTimestamp > 0 ? now - lastTimestamp : 0
        lastTimestamp = now
        switch openPhase {
        case .idle:
            if stepFrames == 0 { stats = Stats(); stepStart = now }
            stepFrames += 1
            openPhase = .leaving
            openLeftAt = now
            openBound = false
            port.keyboard(false)
            NotificationCenter.default.post(name: Self.reopenNotification, object: nil, userInfo: ["leave": true])
            return
        case .leaving:
            let leaveMs = interval * 1000
            stats.leaveWorstMs = max(stats.leaveWorstMs, leaveMs)
            if leaveMs > 100 { stats.leaveOver100 += 1 }
            // The list shows for a moment, as a person's back and tap take.
            guard now - openLeftAt >= 0.7 else { return }
            openPhase = .opening
            openAskedAt = now
            openBound = false
            stats.openChat = chat
            NotificationCenter.default.post(name: Self.reopenNotification, object: nil, userInfo: ["leave": false, "chat": chat])
            return
        case .opening, .watching:
            break
        }
        // Every frame from the open asked on, the push's own too: a page that shows its transcript a frame
        // or more after the push started is measured from the push, not from its transcript.
        let ms = interval * 1000
        stats.frames += 1
        stats.seconds += interval
        if ms > 20 { stats.over20 += 1 }
        if ms > 33.4 { stats.over33 += 1 }
        if ms > 100 { stats.over100 += 1 }
        stats.worstFrameMs = max(stats.worstFrameMs, ms)
        guard openBound, let scrollView = port.scrollView, let list = port.list, scrollView.window != nil else {
            // A frame of the open with no transcript on screen yet shows no rows either.
            if openPhase == .opening { stats.openBlankFrames += 1 }
            if now - openAskedAt > 20 {
                openPhase = .idle
                return finish(error: "the chat did not open again in 20 s")
            }
            return
        }
        scrollView.layoutIfNeeded()
        let offset = scrollView.contentOffset.y
        let bandTop = port.headerBottom() - scrollView.frame.minY
        let bandBottom = port.stackTop() - scrollView.frame.minY
        let rows = visibleRows(scrollView, list).filter { $0.drawn && $0.frame.maxY - offset > bandTop && $0.frame.minY - offset < bandBottom }
        for row in rows { noteTallest(row) }
        // Where a row is in the window: a row's place in the scroll view moved 47 pt on a cold open while
        // the scroll view itself moved back by as much, and nothing moved on screen (verifier 006).
        func screenY(_ row: VisibleRow) -> CGFloat { scrollView.convert(CGPoint(x: 0, y: row.frame.minY), to: nil).y }
        if openPhase == .opening {
            if port.isPositioned(), !rows.isEmpty {
                stats.openMs = (now - openAskedAt) * 1000
                openStood = Dictionary(rows.map { ($0.id, screenY($0)) }, uniquingKeysWith: { first, _ in first })
                openStoodHeight = scrollView.contentSize.height
                openStoodOffset = offset
                openPhase = .watching
                openWatchAt = now
            } else {
                stats.openBlankFrames += 1
            }
            return
        }
        for row in rows {
            guard let y0 = openStood[row.id] else { continue }
            let y = screenY(row)
            let moved = Double(abs(y - y0))
            if moved > stats.openShift {
                stats.openShiftRow = row.id
                stats.openShiftFrom = Double(y0)
                stats.openShiftTo = Double(y)
                stats.openShiftAtMs = (now - openWatchAt) * 1000
                stats.openShiftHeight = Double(scrollView.contentSize.height - openStoodHeight)
                stats.openShiftOffset = Double(offset - openStoodOffset)
                stats.openShiftRows = rows.filter { openStood[$0.id] != nil && abs(screenY($0) - openStood[$0.id]!) > 1 }.count
            }
            stats.openShift = max(stats.openShift, moved)
            if moved > 1 { stats.openShiftFrames += 1 }
        }
        stats.memMaxMB = max(stats.memMaxMB, Self.footprintMB())
        if now - openWatchAt >= 1.5 {
            openPhase = .idle
            advance(scrollView, list, now: now)
        }
    }

    // MARK: Frames

    @objc private func tick(_ link: CADisplayLink) {
        if stepIndex >= 0, case .reopen(let chat) = steps[stepIndex].drive { return reopenTick(link, chat: chat) }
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

        // What is pending is laid out first, as the frame's commit would: rows and offset agree.
        let layoutBegan = CACurrentMediaTime()
        scrollView.layoutIfNeeded()
        let layoutMs = (CACurrentMediaTime() - layoutBegan) * 1000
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
        for row in rows where row.drawn { noteTallest(row) }
        // Turns that came or went, and rows the list took in or let go (a page's rows go in a few frames after its turns).
        let counts = [store.turns.count, store.turnsOnDisk, store.newerOnDisk, list.layout.items.count]
        let paged = counts != lastCounts
        let height = scrollView.contentSize.height
        let contentDelta = height - lastHeight
        let step = steps[stepIndex]
        noteTop(rows, list, offset: offset, bandTop: bandTop, bandBottom: bandBottom)
        watchMoves(scrollView, list, rows, now: now)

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
        let cpuMs = setupFrame ? 0 : (Self.cpuSeconds(CLOCK_THREAD_CPUTIME_ID) - frameCpuStart) * 1000
        if stepFrames > 0 {
            stats.frameList.append(ms)
            stats.cpuList.append(cpuMs)
        }
        let refresh = (link.targetTimestamp - link.timestamp) * 1000
        if refresh > 1 { stats.refreshMs = stats.refreshMs > 0 ? min(stats.refreshMs, refresh) : refresh }
        setupFrame = false
        let tickAt = CACurrentMediaTime()
        if cpuMs > 8 { stats.cpuOver8 += 1 }
        if cpuMs > 12 { stats.cpuOver12 += 1 }
        if cpuMs > 16 { stats.cpuOver16 += 1 }
        stats.worstCpuMs = max(stats.worstCpuMs, cpuMs)
        if cpuMs > 8, stats.cpuFrames.count < 5 || cpuMs > ((stats.cpuFrames.last?["cpuMs"] as? NSNumber)?.doubleValue ?? 0) {
            var frame: [String: Any] = ["cpuMs": num(cpuMs, 1), "ms": num(ms, 0), "paged": paged, "atMs": num((now - stepStart) * 1000, 0)]
            for (name, value) in frameCounts { frame[String(name.dropFirst(5))] = num(value, 1) }
            if cpuMs > 12, let raw = ChatFrameSampler.take(from: frameWallStart, to: tickAt) { stats.cpuRaw[(cpuMs * 10).rounded() / 10] = raw }
            stats.cpuFrames.append(frame)
            stats.cpuFrames.sort { (($0["cpuMs"] as? NSNumber)?.doubleValue ?? 0) > (($1["cpuMs"] as? NSNumber)?.doubleValue ?? 0) }
            if stats.cpuFrames.count > 5 { stats.cpuFrames.removeLast() }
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
            if off > 2 { stats.pinFrames += 1 }
        }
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
        case .rest, .restAtTop, .flingToEdge(up: true): watchesGrab = true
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
        case .expandScan(let taps):
            checksAnchors = false
            velocity = expandFrame(scrollView, list, rows, offset: offset, bandTop: bandTop, bandBottom: bandBottom,
                                   minOffset: minOffset, now: now, taps: taps, done: &done)
        case .keyboard(let up):
            checksAnchors = false
            keyboardFrame(rows, offset: offset, bandBottom: bandBottom, up: up)
        case .reopen:
            break
        case .streamLong:
            checksAnchors = false
            if stepFrames == 0 {
                NotificationCenter.default.post(name: Self.streamNotification, object: nil, userInfo: ["on": true, "long": true])
            }
            if store.isRunning, elapsed > 1 { done = true }
        case .streamFixture(let pauseMs):
            checksAnchors = false
            if stepFrames == 0 {
                NotificationCenter.default.post(name: Self.streamNotification, object: nil, userInfo: ["on": true, "fixtureMs": pauseMs])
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
                topAsked = toTop
                topLandedFirst = nil
                if toTop {
                    stats.topRoute = store.oldestOnDisk ? "disk" : "memory"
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
                    if toTop { stats.landedOnOldestHeld = store.turnsOnDisk == 0 && list.steadyWaitingTurns == 0 }
                    done = true
                }
            }
        case .jumpTouched:
            if !jumped {
                checksAnchors = false
                jumped = true
                jumpAt = now
                stats.topRoute = store.oldestOnDisk ? "disk" : "memory"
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
                    stats.landedOnOldestHeld = store.turnsOnDisk == 0 && list.steadyWaitingTurns == 0
                }
                // Done once the rows have stood still for a second and a half (or the step's time is up:
                // they never did).
                if stillFrames >= 90 { done = true }
            }
        case .statusBarBurst(let taps, let every):
            checksAnchors = false
            if burstTaps < taps {
                if burstTaps == 0 || now - burstLast >= every {
                    if burstTaps == 0 {
                        jumpAt = now
                        stats.topRoute = store.oldestOnDisk ? "disk" : "memory"
                    }
                    burstTaps += 1
                    burstLast = now
                    stillFrames = 0
                    scrollView.benchTracking = false
                    scrollView.benchDecelerating = false
                    stats.tapRoute = port.statusBarTap()
                }
            } else {
                let moved = noteRowMotion(rows, offset: offset, elapsedMs: (now - jumpAt) * 1000)
                stillFrames = moved || port.topBusy() ? 0 : stillFrames + 1
                if stats.landMs == nil, !port.topBusy(), firstRowOnScreen(rows, list, offset: offset, bandTop: bandTop, bandBottom: bandBottom) {
                    stats.landMs = (now - jumpAt) * 1000
                    stats.landedOnOldestHeld = store.turnsOnDisk == 0 && list.steadyWaitingTurns == 0
                }
                // Done once the rows have stood still for a second and a half after the last tap.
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
                UIView.performWithoutAnimation { scrollView.contentOffset.y = target }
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
    // The `open` pass.
    private var openPhase = OpenPhase.idle
    private var openBound = false
    private var openLeftAt: CFTimeInterval = 0
    private var openAskedAt: CFTimeInterval = 0
    private var openWatchAt: CFTimeInterval = 0
    private var openStood: [String: CGFloat] = [:]
    private var openStoodHeight: CGFloat = 0
    private var openStoodOffset: CGFloat = 0
    // The `expand` pass.
    private var expandTarget: String?
    private var expandOpening = false
    private var expandAt: CFTimeInterval = 0
    private var expandY0: CGFloat = 0
    private var expandHeight0: CGFloat = 0
    private var expandAbove: [String: CGFloat] = [:]
    private var expandSnaps = false
    private var expandTapFrames = 0
    private var expandResized = false
    /// The gap between the tapped row and the row below as drawn when tapped, and that row's id.
    private var expandBelow: (id: String, gap: CGFloat)?
    private var expandDone: Set<String> = []
    // The `keyboard` pass.
    private var keyboardAnchor: String?
    private var keyboardGap: CGFloat = 0
    private var lastFromBottom: CGFloat = 0
    private var topResting = false
    private var topStill = 0
    private var topWaitMs = 0.0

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

    /// The stress Mac's stream switch (CmuxMobileLive `StressCodexMac.streamNotification`).
    private static let streamNotification = Notification.Name("cmux.stress.stream")

    private static let earlyMs = ProcessInfo.processInfo.environment["CMUX_MOBILE_CHAT_BENCH_EARLY_MS"].flatMap(Double.init)
    private var firstLoadedAt: CFTimeInterval?
    /// A Jump to top was asked in this pass, and the list's first row when it landed (nil: not landed yet).
    private var topAsked = false
    private var topLandedFirst: String?

    /// What a Jump to top must never show (`Stats.topShort` and the rest), each frame after one was asked.
    private func noteTop(_ rows: [VisibleRow], _ list: ChatTranscriptList, offset: CGFloat, bandTop: CGFloat, bandBottom: CGFloat) {
        guard topAsked else { return }
        let store = list.store
        if port.topHolding() {
            stats.topHold += 1
            // By the rows as drawn (a page going in above moves the offset and no row).
            var drawn: [String: CGFloat] = [:]
            for row in rows { drawn[row.id] = row.frame.minY - offset }
            if drawn.contains(where: { id, y in topHoldDrawn[id].map { abs($0 - y) > 0.5 } ?? false }) { stats.topHoldMoves += 1 }
            topHoldDrawn = drawn
            return
        }
        topHoldDrawn = [:]
        guard !port.topBusy(), firstRowOnScreen(rows, list, offset: offset, bandTop: bandTop, bandBottom: bandBottom) else { return }
        let first = list.layout.items.first?.id
        if store.turnsOnDisk > 0 || list.steadyWaitingTurns > 0 {
            stats.topShort += 1
        } else if let landed = topLandedFirst {
            if landed != first, first != "session-start" || landed != list.layout.items.dropFirst().first?.id { stats.topInserts += 1 }
        }
        topLandedFirst = first
    }
    private var topHoldDrawn: [String: CGFloat] = [:]

    /// `CMUX_MOBILE_CHAT_BENCH_MOVES=1`: each frame in which a row on screen is drawn somewhere else than the
    /// frame before, from the first frame with a row for `CMUX_MOBILE_CHAT_BENCH_MOVES_MS` (4000) and while a Jump to
    /// top holds: which rows, by how much, and what changed with them (the offset, the content's height, the
    /// insets, a row's own height). The transcript's motion log (`ChatMotionLog`: every write of the offset
    /// with its callers, each content and inset change, the follow's chase) goes into the same lines, so a
    /// move reads beside the code that made it. Nothing here touches the list.
    private static let watchesMoves = ProcessInfo.processInfo.environment["CMUX_MOBILE_CHAT_BENCH_MOVES"] == "1"
    private static let watchMs = ProcessInfo.processInfo.environment["CMUX_MOBILE_CHAT_BENCH_MOVES_MS"].flatMap(Double.init) ?? 4000
    private var watchDrawn: [String: CGRect] = [:]
    private var watchBefore: (offset: CGFloat, content: CGFloat, top: CGFloat, bottom: CGFloat) = (0, 0, 0, 0)
    private var watchLines = 0
    private var watchFrame = 0

    /// The motion log's lines from the bench's start (the composer taking its place comes before the rows).
    private func watchMotionLog() {
        guard Self.watchesMoves, ChatMotionLog.sink == nil else { return }
        watchSinks = true
        ChatMotionLog.sink = { [weak self] line in
            guard let self, self.watchLines < 600 else { return }
            self.watchLines += 1
            let now = CACurrentMediaTime()
            self.watch(Self.line(["motion": line, "sinceRowsMs": num(self.watchSince.map { (now - $0) * 1000 } ?? -1, 1),
                                  "atMs": num((now - self.startedAt) * 1000, 1), "frame": self.watchFrame, "hold": self.port.topHolding()]))
        }
    }

    private func watchMoves(_ scrollView: ChatTranscriptCollectionView, _ list: ChatTranscriptList, _ rows: [VisibleRow], now: CFTimeInterval) {
        guard Self.watchesMoves else { return }
        // From the first frame that has a row drawn (before the bench counts the chat as loaded).
        if watchSince == nil, rows.contains(where: \.drawn) { watchSince = now }
        guard let since = watchSince else { return }
        let sinceMs = (now - since) * 1000
        let holding = port.topHolding()
        guard sinceMs <= Self.watchMs || holding else {
            if watchSinks { ChatMotionLog.sink = nil; watchSinks = false }
            watchDrawn = [:]
            return
        }
        watchFrame += 1
        let offset = scrollView.contentOffset.y
        var drawn: [String: CGRect] = [:]
        for row in rows where row.drawn { drawn[row.id] = row.frame.offsetBy(dx: 0, dy: -offset) }
        let state = (offset: offset, content: scrollView.contentSize.height, top: scrollView.contentInset.top, bottom: scrollView.contentInset.bottom)
        defer { watchDrawn = drawn; watchBefore = state }
        guard !watchDrawn.isEmpty else { return }
        let moved = drawn.compactMap { id, frame -> (id: String, y: CGFloat, dy: CGFloat, dh: CGFloat)? in
            guard let before = watchDrawn[id] else { return nil }
            let dy = frame.minY - before.minY, dh = frame.height - before.height
            return abs(dy) > 0.5 || abs(dh) > 0.5 ? (id, frame.minY, dy, dh) : nil
        }.sorted { $0.y < $1.y }
        let came = drawn.keys.filter { watchDrawn[$0] == nil }.count, went = watchDrawn.keys.filter { drawn[$0] == nil }.count
        guard !moved.isEmpty || came > 0 || went > 0, watchLines < 600 else { return }
        watchLines += 1
        watch(Self.line([
            "rowMove": true, "sinceRowsMs": num(sinceMs, 1), "atMs": num((now - startedAt) * 1000, 1),
            "sinceLoadedMs": num(firstLoadedAt.map { (now - $0) * 1000 } ?? -1, 1), "frame": watchFrame, "hold": holding,
            "step": stepIndex >= 0 ? steps[stepIndex].name : "open", "moved": moved.count, "shown": drawn.count, "came": came, "went": went,
            "rows": moved.prefix(8).map { "\($0.id.suffix(14)) y \(Int($0.y)) dy \(num(Double($0.dy), 1)) dh \(num(Double($0.dh), 1))" },
            "offset": num(Double(state.offset), 1), "dOffset": num(Double(state.offset - watchBefore.offset), 1),
            "content": num(Double(state.content), 1), "dContent": num(Double(state.content - watchBefore.content), 1),
            "listContent": num(Double(list.layout.contentHeight), 1),
            "insetTop": num(Double(state.top), 1), "dInsetTop": num(Double(state.top - watchBefore.top), 1),
            "insetBottom": num(Double(state.bottom), 1), "dInsetBottom": num(Double(state.bottom - watchBefore.bottom), 1),
            "stackTop": num(Double(port.stackTop()), 1), "headerBottom": num(Double(port.headerBottom()), 1),
            "following": port.surface?.following ?? false,
        ]))
    }
    private var watchSince: CFTimeInterval?
    private var watchSinks = false
    private var watchLog: [String] = []

    private func watch(_ line: String) {
        emit(line)
        watchLog.append(line)
    }
    private var openRowsMs: Double?
    /// From the process's start to the chat's rows first standing (a cold launch straight into the chat).
    private var launchToRowsMs: Double?

    /// How long ago this process started, in ms (its `kinfo_proc` start time).
    private static func processAgeMs() -> Double? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0 else { return nil }
        let start = info.kp_proc.p_un.__p_starttime
        let started = Double(start.tv_sec) + Double(start.tv_usec) / 1_000_000
        return (Date().timeIntervalSince1970 - started) * 1000
    }
    private var openWorstMs: Double = 0
    /// From the open asked (`ChatBenchClock.openAskedAt`) to the first frame the bench saw with a row drawn, and to the
    /// rows standing at the newest (loaded and positioned).
    private var openFirstRowsMs: Double?
    private var openAskedToRowsMs: Double?
    private var openLastFrame: CFTimeInterval = 0

    private func waitUntilLoaded(_ scrollView: ChatTranscriptCollectionView, _ list: ChatTranscriptList, _ now: CFTimeInterval) {
        let store = list.store
        let loaded = !store.turns.isEmpty && !store.isLoadingHistory && port.isPositioned()
            && scrollView.contentSize.height > scrollView.bounds.height
        readyFrames = loaded ? readyFrames + 1 : 0
        // The open's own cost: when its rows first stood, and its longest frame until the steps start.
        if openFirstRowsMs == nil, ChatBenchClock.openAskedAt > 0,
           visibleRows(scrollView, list).contains(where: { $0.drawn && $0.frame.maxY > scrollView.contentOffset.y }) {
            openFirstRowsMs = (now - ChatBenchClock.openAskedAt) * 1000
        }
        if loaded, openRowsMs == nil {
            if ChatBenchClock.openAskedAt > 0 { openAskedToRowsMs = (now - ChatBenchClock.openAskedAt) * 1000 }
            openRowsMs = (now - startedAt) * 1000
            launchToRowsMs = Self.processAgeMs()
        }
        if openLastFrame > 0 { openWorstMs = max(openWorstMs, (now - openLastFrame) * 1000) }
        openLastFrame = now
        let loadLimit = ProcessInfo.processInfo.environment["CMUX_MOBILE_CHAT_BENCH_LOAD_S"].flatMap(Double.init) ?? 90
        if now - startedAt > loadLimit { return finish(error: "the transcript did not load in \(Int(loadLimit)) s (turns \(store.turns.count))") }
        if loaded, firstLoadedAt == nil { firstLoadedAt = now }
        if Self.watchesMoves { watchMoves(scrollView, list, visibleRows(scrollView, list), now: now) }
        if let early = Self.earlyMs {
            // `CMUX_MOBILE_CHAT_BENCH_EARLY_MS=N`: the steps start N ms after the chat first showed its rows (a tap
            // in the first moments of a chat), not after it has been still for a second.
            guard let at = firstLoadedAt, (now - at) * 1000 >= early else { return }
        } else {
            // Loaded and still for a second, and the push has had two seconds to land.
            guard readyFrames >= 60, now - startedAt > 2 else { return }
        }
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
            "openRowsMs": num(openRowsMs ?? 0, 0), "openWorstFrameMs": num(openWorstMs, 1),
            "launchToRowsMs": num(launchToRowsMs ?? 0, 0), "mockSetupMs": num(ChatBenchClock.mockSetupMs, 0),
            "launchToRowsAppMs": num(max(0, (launchToRowsMs ?? 0) - ChatBenchClock.mockSetupMs), 0),
            "mockMemMB": num(ChatBenchClock.mockMemMB, 0),
            "openAskedToFirstRowsMs": num(openFirstRowsMs ?? 0, 0), "openAskedToRowsMs": num(openAskedToRowsMs ?? 0, 0),
            "openAskedToAppearMs": num(ChatBenchClock.openAskedAt > 0 ? (startedAt - ChatBenchClock.openAskedAt) * 1000 : 0, 0),
        ]
        results.append(start)
        emit(Self.line(start))
        stepIndex = 0
        startStep(now: now)
    }

    private func startStep(now: CFTimeInterval) {
        stats = Stats()
        setupFrame = true
        stats.cpuStart = Self.cpuSeconds(CLOCK_PROCESS_CPUTIME_ID)
        stats.mainCpuStart = Self.cpuSeconds(CLOCK_THREAD_CPUTIME_ID)
        stepStart = now
        stepFrames = 0
        edgeFrames = 0
        edgeWaitRun = 0
        jumped = false
        touchAt = nil
        burstTaps = 0
        burstLast = 0
        lastDelta = 0
        drawnBefore = [:]
        lastRowMove = 0
        stillFrames = 0
        pass = steps[stepIndex].pass
        if !steps[stepIndex].quiet { ChatPerfSignal.event("chat.bench", "\(pass) \(steps[stepIndex].name)") }
        switch steps[stepIndex].drive {
        case .jump(let toTop) where toTop: setMarker(true)
        case .jumpTouched, .statusBar, .statusBarBurst: setMarker(true)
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
        /// Where the cell draws this frame (its presentation layer's frame), mid-animation included.
        var shown: CGRect = .zero
    }

    private func visibleRows(_ scrollView: ChatTranscriptCollectionView, _ list: ChatTranscriptList) -> [VisibleRow] {
        list.visibleRowIDs.compactMap { id in
            guard let cell = list.cell(for: id) else { return nil }
            let drawn = !cell.isHidden && cell.alpha > 0.01 && cell.contentView.alpha > 0.01
            return VisibleRow(id: id, frame: cell.frame, drawn: drawn, shown: cell.layer.presentation()?.frame ?? cell.frame)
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
                stats.followWorst = max(stats.followWorst, abs(moved))
                if abs(moved) > 40 { stats.followSnaps += 1 }
                if moved > 1, lastFollowMove < -1 { stats.followJitters += 1 }
                if abs(moved) > 1 { lastFollowMove = moved }
            }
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
                      "checked": stats.anchorFrames, "lost": stats.anchorLost, "following": stats.followFrames] as [String: Any],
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
            "memMaxMB": num(stats.memMaxMB, 0),
            "cpuPct": num((Self.cpuSeconds(CLOCK_PROCESS_CPUTIME_ID) - stats.cpuStart) / wall * 100, 0),
            "mainCpuPct": num((Self.cpuSeconds(CLOCK_THREAD_CPUTIME_ID) - stats.mainCpuStart) / wall * 100, 0),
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
        if case .statusBarBurst = step.drive { toTop = true }
        if case .jumpTouched = step.drive { toTop = true }
        if let toTop {
            var jump: [String: Any] = ["landed": stats.landMs != nil, "reversals": stats.reversals, "turns": stats.turns,
                                       "moveFrames": stats.moveFrames, "movedPt": num(stats.movedPt, 0), "cuts": stats.cuts,
                                       "lastMoveMs": num(stats.lastMoveMs, 0)]
            if let ms = stats.landMs { jump["landMs"] = num(ms, 0) }
            if toTop, let oldest = stats.landedOnOldestHeld { jump["oldestHeld"] = oldest }
            if toTop, let route = stats.topRoute { jump["oldestAt"] = route }

            if let end = stats.endFromTopPt { jump["endFromTopPt"] = num(end, 0) }
            if let following = stats.endFollowing { jump["endFollowing"] = following }
            if let route = stats.tapRoute { jump["route"] = route }
            // What was still to come when the step ended: turns on the Mac the jump left there, and pages on their way.
            jump["more"] = ["earlier": store.hasEarlierHistory, "loading": store.isLoadingEarlier, "waiting": list.steadyWaitingTurns] as [String: Any]
            line["jump"] = jump
        }
        if topAsked {
            line["top"] = ["shortFrames": stats.topShort, "insertsAbove": stats.topInserts, "holdFrames": stats.topHold,
                           "holdMoves": stats.topHoldMoves] as [String: Any]
        }
        if case .zigzag = step.drive { line["reversals"] = stats.reversals }
        if let knob = stats.knob { line["knob"] = knob }
        if stats.followFrames > 0 {
            let follow: [String: Any] = ["frames": stats.followFrames, "offPinFrames": stats.pinFrames, "offPinWorstPt": num(stats.pinWorst, 1),
                                         "moveWorstPt": num(stats.followWorst, 1), "snaps": stats.followSnaps, "jitters": stats.followJitters]
            line["follow"] = follow
        }
        if !stats.worstShifts.isEmpty {
            let worst: [[String: Any]] = stats.worstShifts.prefix(3).map { $0.json }
            line["worstShifts"] = worst
        }
        var counts: [String: Any] = [:]
        for (name, value) in stats.counts { counts[String(name.dropFirst(5))] = num(value, 1) }
        line["counts"] = counts
        line["tallestRowPt"] = num(stats.tallestRowPt, 0)
        line["tallestRow"] = stats.tallestRow
        switch step.drive {
        case .expandScan:
            line["expand"] = ["taps": stats.expandTaps, "topDriftPt": num(stats.expandTopDrift, 1), "aboveDriftPt": num(stats.expandAboveDrift, 1),
                              "driftFrames": stats.expandDriftFrames, "growPt": num(stats.expandGrowPt, 0),
                              "resizeLagFrames": stats.expandResizeLagFrames, "belowLagFrames": stats.expandBelowLagFrames,
                              "belowLagPt": num(stats.expandBelowLagPt, 1)] as [String: Any]
        case .keyboard:
            line["keyboard"] = ["driftPt": num(stats.keyboardDrift, 1), "driftFrames": stats.keyboardDriftFrames] as [String: Any]
        case .reopen(let chat):
            line["open"] = ["ms": stats.openMs.map { num($0, 0) } ?? NSNull(), "blankFrames": stats.openBlankFrames,
                            "shiftPt": num(stats.openShift, 1), "shiftFrames": stats.openShiftFrames, "chat": chat,
                            "memMB": num(stats.memMaxMB, 0),
                            "leaveWorstMs": num(stats.leaveWorstMs, 1), "leaveOver100": stats.leaveOver100,
                            "shiftRow": stats.openShiftRow, "shiftFrom": num(stats.openShiftFrom, 1), "shiftTo": num(stats.openShiftTo, 1),
                            "shiftAtMs": num(stats.openShiftAtMs, 0), "shiftContentDelta": num(stats.openShiftHeight, 1),
                            "shiftOffsetDelta": num(stats.openShiftOffset, 1), "shiftRowsMoved": stats.openShiftRows] as [String: Any]
        default:
            break
        }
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
        if !stats.sampledFrames.isEmpty {
            line["sampledFrames"] = zip(stats.sampledFrames, stats.sampledRaw).map { frame, raw -> [String: Any] in
                var frame = frame
                frame["stacks"] = ChatFrameSampler.summary(raw)
                return frame
            }
        }
        line["memMB"] = num(Self.footprintMB(), 0)
        line["mockMemMB"] = num(ChatBenchClock.mockMemMB, 0)
        line["frameStats"] = Self.frameStats(stats.frameList, refreshMs: stats.refreshMs)
        line["cpuStats"] = Self.frameStats(stats.cpuList, refreshMs: 0)
        emit(Self.line(line))
        // The raw lists in the whole run's report only (a phase made of several steps is summed from them).
        line["frameMsRaw"] = stats.frameList.map { num($0, 2) }
        line["cpuMsRaw"] = stats.cpuList.map { num($0, 2) }
        line["refreshMs"] = num(stats.refreshMs, 3)
        results.append(line)
    }

    /// Percentiles of frame lengths (or CPU times), frames over a 120 Hz and a 60 Hz budget, and the hitch time
    /// ratio: ms a second that frames came late by, a frame over 1.5 refreshes late by its length less one refresh.
    static func frameStats(_ list: [Double], refreshMs: Double) -> [String: Any] {
        guard !list.isEmpty else { return ["frames": 0] }
        let sorted = list.sorted()
        func pct(_ p: Double) -> NSNumber { num(sorted[min(sorted.count - 1, Int((p * Double(sorted.count - 1)).rounded()))], 2) }
        var out: [String: Any] = ["frames": list.count, "p50": pct(0.5), "p95": pct(0.95), "p99": pct(0.99), "max": num(sorted.last!, 2),
                                  "over8ms": list.filter { $0 > 8.34 }.count, "over16ms": list.filter { $0 > 16.7 }.count]
        if refreshMs > 0 {
            let seconds = list.reduce(0, +) / 1000
            let late = list.filter { $0 > refreshMs * 1.5 }.reduce(0) { $0 + $1 - refreshMs }
            out["hitchRatioMsPerS"] = num(seconds > 0 ? late / seconds : 0, 2)
            out["refreshMs"] = num(refreshMs, 3)
        }
        return out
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
        // What a Jump to top showed that it must not, over the whole run, as a label a UI test reads
        // (`ChatJumpTopLandsUITests`): frames rested short of the oldest turn held, rows put in above after.
        func top(_ key: String) -> Int { results.reduce(0) { $0 + (($1["top"] as? [String: Any])?[key] as? Int ?? 0) } }
        if let window = port.scrollView?.window {
            let mark = UILabel(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
            mark.alpha = 0.01
            mark.isAccessibilityElement = true
            mark.accessibilityIdentifier = "chat-bench-top"
            mark.accessibilityLabel = "short \(top("shortFrames")) inserts \(top("insertsAbove")) holdMoves \(top("holdMoves")) ok \(error == nil ? 1 : 0)"
            window.addSubview(mark)
            // Each burst of taps on the status bar (`jumprapid`), for `ChatJumpTopRapidUITests`: whether it landed
            // on the oldest turn held, and its worst frame. One `phase landed oldestHeld worstMs` group a burst.
            let bursts = results.compactMap { line -> String? in
                guard let phase = line["phase"] as? String, phase.hasPrefix("burst"), let jump = line["jump"] as? [String: Any] else { return nil }
                let worst = ((line["hitch"] as? [String: Any])?["worstMs"] as? NSNumber)?.doubleValue ?? -1
                let landed = (jump["landed"] as? Bool) == true ? 1 : 0
                let oldest = (jump["oldestHeld"] as? Bool) == true ? 1 : 0
                return "\(phase) \(landed) \(oldest) \(Int(worst.rounded()))"
            }
            if !bursts.isEmpty {
                let rapid = UILabel(frame: CGRect(x: 2, y: 0, width: 1, height: 1))
                rapid.alpha = 0.01
                rapid.isAccessibilityElement = true
                rapid.accessibilityIdentifier = "chat-bench-rapid"
                rapid.accessibilityLabel = bursts.joined(separator: "; ")
                window.addSubview(rapid)
            }
            if Self.watchesMoves {
                // The recorded moves, for a UI test to attach (`CMUX_MOBILE_CHAT_BENCH_MOVES=1`).
                let moves = UILabel(frame: CGRect(x: 1, y: 0, width: 1, height: 1))
                moves.alpha = 0.01
                moves.isAccessibilityElement = true
                moves.accessibilityIdentifier = "chat-bench-moves"
                var text = "", kept = 0
                for line in watchLog where text.utf8.count + line.utf8.count < 120_000 { text += line + "\n"; kept += 1 }
                moves.accessibilityLabel = "lines \(watchLog.count) kept \(kept)\n" + text
                window.addSubview(moves)
            }
        }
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
            func values(_ group: String, _ key: String) -> [Double] {
                lines.compactMap { (($0[group] as? [String: Any])?[key] as? NSNumber)?.doubleValue }
            }
            totals["tallestRowPt"] = num(lines.reduce(0) { max($0, ($1["tallestRowPt"] as? NSNumber)?.doubleValue ?? 0) }, 0)
            totals["worstCpuMs"] = num(most("frameCpu", "worstMs"), 1)
            totals["cpuOver16"] = sum("frameCpu", "over16")
            if name == "expand" {
                totals["expandTaps"] = sum("expand", "taps")
                totals["expandTopDriftPt"] = num(most("expand", "topDriftPt"), 1)
                totals["expandAboveDriftPt"] = num(most("expand", "aboveDriftPt"), 1)
                totals["expandGrowPt"] = num(most("expand", "growPt"), 0)
                totals["expandResizeLagFrames"] = num(most("expand", "resizeLagFrames"), 0)
                totals["expandBelowLagFrames"] = sum("expand", "belowLagFrames")
                totals["expandBelowLagPt"] = num(most("expand", "belowLagPt"), 1)
            }
            if name == "keyboard" {
                totals["keyboardDriftPt"] = num(most("keyboard", "driftPt"), 1)
                totals["keyboardDriftFrames"] = sum("keyboard", "driftFrames")
            }
            if name == "open" {
                let warm = lines.filter { ($0["phase"] as? String)?.hasPrefix("reopenWarm") == true }
                let cold = lines.filter { ($0["phase"] as? String)?.hasPrefix("openCold") == true }
                func ms(_ lines: [[String: Any]]) -> [Double] {
                    lines.compactMap { (($0["open"] as? [String: Any])?["ms"] as? NSNumber)?.doubleValue }.sorted()
                }
                func median(_ v: [Double]) -> Any { v.isEmpty ? NSNull() : num(v[v.count / 2], 0) }
                totals["openWarmMs"] = median(ms(warm))
                totals["openWarmMaxMs"] = ms(warm).last.map { num($0, 0) } ?? NSNull()
                totals["openColdMs"] = median(ms(cold))
                totals["openColdMaxMs"] = ms(cold).last.map { num($0, 0) } ?? NSNull()
                totals["openBlankFrames"] = sum("open", "blankFrames")
                totals["openShiftPt"] = num(most("open", "shiftPt"), 1)
                totals["openShiftFrames"] = sum("open", "shiftFrames")
                totals["openOpened"] = values("open", "ms").count
                // Frames over 100 ms on the warm opens alone (a chat opened again) and on the cold ones (a
                // workspace whose page is built on the open).
                func over100(_ lines: [[String: Any]]) -> Int {
                    lines.reduce(0) { $0 + ((($1["hitch"] as? [String: Any])?["over100"] as? NSNumber)?.intValue ?? 0) }
                }
                totals["openWarmOver100"] = over100(warm)
                totals["openColdOver100"] = over100(cold)
                // The leaves to the list before each open (the pop).
                totals["leaveOver100"] = sum("open", "leaveOver100")
                totals["leaveWorstMs"] = num(most("open", "leaveWorstMs"), 1)
            }
            if name == "jumprapid" {
                // Each burst: whether it came to rest on the oldest turn held, how long it took, and its worst frame.
                var bursts: [String: Any] = [:]
                for line in lines {
                    guard let phase = line["phase"] as? String, phase.hasPrefix("burst"), let jump = line["jump"] as? [String: Any] else { continue }
                    let hitch = line["hitch"] as? [String: Any]
                    bursts[phase] = ["landed": jump["landed"] ?? false, "landMs": jump["landMs"] ?? NSNull(), "oldestHeld": jump["oldestHeld"] ?? NSNull(),
                                     "worstFrameMs": hitch?["worstMs"] ?? 0, "over100": hitch?["over100"] ?? 0]
                }
                totals["bursts"] = bursts
            }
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
