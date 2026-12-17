#if DEBUG || CMUX_BENCH_HOOKS
public import CmuxNextActions
import CmuxNextCompat
public import CmuxNextSettings
import CmuxNextSignposts
import CmuxNextWakeups
import Foundation

/// One action run timed stage by stage, from the key to the pixels of its result (`debug.action_stages`, bench builds).
///
/// Aziz, 2026-12-06: every shortcut and every workspace, pane and tab layout action is "blazing fast at all times, even
/// when the app is under stress". A large session (1,451 workspaces, about 200 working agents) showed the handlers
/// cheap and the wait elsewhere, and nothing measured where: the key's wait for the main thread, the frame that first
/// shows the new chrome, the daemon's answer, the content (a prompt, a page, a chat) and the keyboard's move. This
/// names each of them for one run, on one clock (`CLOCK_UPTIME_RAW`, the key events' and the watchdog's).
///
/// The stages, in milliseconds after the main thread took the run (``Stage``):
/// - `dispatched`: the registry started the action (the key router's decision is before it);
/// - `handler`: the synchronous dispatch returned;
/// - `local`: the app's own state held the result (``Probes/changed``). `local_in_turn` says it held when the
///   handler returned, `local_in_pass` that it held by the end of the action's own main run loop pass (a handler may
///   leave the swap to a block of the same pass, before its commit): either way the action applied locally first, it
///   did not wait for the daemon;
/// - `commit`: the end of the first main run loop pass after which the state held the result: a lower bound for the
///   result's Core Animation commit, and with `local_in_turn` the main thread's whole time for the action's own turn;
/// - `chrome`: the first display frame at which the state held the result: the frame that shows the new chrome;
/// - `work_done`: every task the handlers reported for the run ended (the daemon answered its commands);
/// - `ack`: the daemon's objects replaced the stand-ins in the app's state (``Probes/acked``);
/// - `content`: the content was ready (``Probes/content``: a prompt drawn, a page painted, a chat's page ready);
/// - `focus`: the keyboard was where the action leaves it (``Probes/focused``);
/// - `live`: nothing stood in for the content any more (``Probes/standIn`` nil): the first pixels of a run may be a
///   picture the app keeps on purpose (what showed before, a launch image), so the time to live content is its own
///   number, and `stand_in_at_chrome` says what the chrome frame showed.
/// `input_wait_ms` is the time the request waited for the main thread before all of them (`sent_at`, the client's
/// clock): what a key pressed during a stall waits in the event queue.
///
/// Each stage reached is also an `action.stage` signpost event inside one `action.stages` interval, so a trace of a
/// bench build shows the stages beside the always-on `action.perform` and `action.commit`.
///
/// The run reads its probes after the handler returns, after each main run loop pass and at each display frame. A
/// probe only reads: it must change nothing.
@MainActor
public final class ActionStageRun {
    /// A stage of a run, in the order a fast run reaches them.
    public enum Stage: String, CaseIterable, Sendable {
        case dispatched, handler, local, commit, chrome
        case workDone = "work_done"
        case ack, content, focus, live
    }

    /// What the run reads to find its stages. A nil probe is a stage the action does not have: it is reported null
    /// and not waited for.
    public struct Probes {
        /// The app's own state holds the action's result (the new tab is the pane's selected tab, the window shows
        /// the other workspace, the pane is gone).
        public var changed: @MainActor () -> Bool
        /// The daemon's objects replaced the stand-ins the action made.
        public var acked: (@MainActor () -> Bool)?
        /// The content the action shows is ready.
        public var content: (@MainActor () -> Bool)?
        /// The keyboard is where the action leaves it.
        public var focused: (@MainActor () -> Bool)?
        /// `CLOCK_UPTIME_RAW` nanoseconds at which the registry started the run's action, once known (the action
        /// budget's sample, written at the commit after the run).
        public var dispatchedAt: (@MainActor () -> UInt64?)?
        /// What stands in for the content now, if anything (a kept picture of what showed before, a launch image), read
        /// at the `chrome` frame and when the run ends: `stand_in_at_chrome`, `stand_in_at_end`. Nil: the content itself
        /// or its own loading state shows.
        public var standIn: (@MainActor () -> String?)?

        public init(changed: @escaping @MainActor () -> Bool, acked: (@MainActor () -> Bool)? = nil,
                    content: (@MainActor () -> Bool)? = nil, focused: (@MainActor () -> Bool)? = nil,
                    dispatchedAt: (@MainActor () -> UInt64?)? = nil, standIn: (@MainActor () -> String?)? = nil) {
            self.changed = changed
            self.acked = acked
            self.content = content
            self.focused = focused
            self.dispatchedAt = dispatchedAt
            self.standIn = standIn
        }
    }

    private var probes: Probes?
    private var start: UInt64 = 0
    private var marks: [Stage: UInt64] = [:]
    private var localInTurn = false
    private var localInPass = false
    private var passCount = 0
    private var workPending = false
    private var workFailure: String?
    private var ticks = 0
    private var framesToChrome: Int?
    private var standInAtChrome: String?
    private var refresh: Double?
    private var continuation: CheckedContinuation<Bool, Never>?
    private var passes: MainRunLoopObserver?
    private let deadline = DemandTimer(owner: "debug.action_stages.deadline")
    private lazy var frames = FrameClient(owner: "debug.action_stages.frames", isAnimation: false, on: .app) { [weak self] tick in
        self?.frame(tick)
        return true
    }

    public init() {}

    /// Runs `perform` (the action, dispatched as a person's key or run; it returns the tasks its handlers reported,
    /// or nil when nothing ran: the reply is then `{id, ok: false, refused: true}`) and waits until every stage
    /// `probes` has is reached, or `timeoutMilliseconds`.
    ///
    /// - Parameters:
    ///   - id: The run's name in the reply and the signposts (the bench's row).
    ///   - sentAt: Seconds since boot (`CLOCK_UPTIME_RAW`) at which the client sent the request, or nil.
    ///   - timeoutMilliseconds: The wait for the stages after the handler returned.
    ///   - probes: What to read.
    ///   - perform: The action.
    /// - Returns: `{id, ok, timed_out, input_wait_ms, local_in_turn, local_in_pass, stages_ms, frames_to_chrome, refresh_ms,
    ///   work_failure, stand_in_at_chrome, stand_in_at_end, missing}`; `ok` is false when a stage the probes have was not reached.
    public func run(id: String, sentAt: Double?, timeoutMilliseconds: Double, probes: Probes,
                    perform: @MainActor () -> [ActionWork]?) async -> JSONValue {
        guard self.probes == nil else { return .object(["error": .string("a staged run is already running")]) }
        let begun = ActionBudgetMonitor.now()
        (start, marks, localInTurn, workFailure, ticks, framesToChrome, standInAtChrome) = (begun, [:], false, nil, 0, nil, nil)
        (localInPass, passCount) = (false, 0)
        self.probes = probes
        let signposter = Signposter.action
        let interval = signposter.begin(.actionStages, "id=\(id)")
        guard let work = perform() else {
            // Nothing ran (a refused action, a key nothing took): no stage to wait for.
            signposter.end(.actionStages, interval, message: "refused")
            self.probes = nil
            return .object(["id": .string(id), "ok": .bool(false), "refused": .bool(true)])
        }
        mark(.handler)
        if probes.changed() {
            mark(.local)
            localInTurn = true
        }
        readLate()
        workPending = !work.isEmpty
        // task-owner: awaits the tasks this run's handlers reported, then marks `work_done`; it ends with them, and a
        // run that ended first (its deadline) is not marked (`start` differs).
        let waiting = workPending ? Task { @MainActor [weak self] in
            var failure: String?
            for task in work { if let failed = await task.value, failure == nil { failure = failed.message } }
            self?.workEnded(failure, of: begun)
        } : nil
        passes = MainRunLoopObserver(activities: .beforeWaiting, order: .max, drawsNothingAfterCommit: true) { [weak self] _ in
            self?.afterPass()
        }
        frames.activate()
        let timedOut = await withCheckedContinuation { (waiter: CheckedContinuation<Bool, Never>) in
            continuation = waiter
            deadline.schedule(after: .seconds(max(timeoutMilliseconds, 1) / 1_000)) { @MainActor [weak self] in self?.end(timedOut: true) }
        }
        waiting?.cancel()
        if let at = probes.dispatchedAt?(), at >= begun { marks[.dispatched] = at }
        let reply = report(id: id, sentAt: sentAt, timedOut: timedOut)
        for stage in Stage.allCases {
            guard let ms = milliseconds(stage) else { continue }
            signposter.event(.actionStage, "id=\(id) stage=\(stage.rawValue) ms=\(String(format: "%.2f", ms))")
        }
        signposter.end(.actionStages, interval)
        self.probes = nil
        return reply
    }

    private func mark(_ stage: Stage) {
        if marks[stage] == nil { marks[stage] = ActionBudgetMonitor.now() }
    }

    private func milliseconds(_ stage: Stage) -> Double? {
        marks[stage].map { Double(Int64(bitPattern: $0 &- start)) / 1_000_000 }
    }

    /// The stages after `local`: read only once the state holds the result (before it the keyboard is still where
    /// it was, and the content shown is the old one's).
    private func readLate() {
        guard let probes, marks[.local] != nil else { return }
        if marks[.ack] == nil, probes.acked?() == true { mark(.ack) }
        if marks[.content] == nil, probes.content?() == true { mark(.content) }
        if marks[.focus] == nil, probes.focused?() == true { mark(.focus) }
        // A picture can come after the first read (a launch image read off the main thread, a hold that starts at the
        // daemon's answer): `live` counts only once the content is ready where that is probed, and a picture that
        // shows again takes the mark back.
        if let standIn = probes.standIn {
            if standIn() != nil {
                marks[.live] = nil
            } else if marks[.live] == nil, probes.content == nil || marks[.content] != nil {
                mark(.live)
            }
        }
    }

    /// The end of a main run loop pass, after its commit.
    private func afterPass() {
        guard let probes else { return }
        passCount += 1
        if marks[.local] == nil {
            guard probes.changed() else { return }
            // The pass that made the change is the one that committed it. The first pass is the action's own: a
            // handler that leaves the change to a block of the same pass (before its commit) did not wait.
            mark(.local)
            marks[.commit] = marks[.local]
            localInPass = passCount == 1
        } else {
            mark(.commit)
        }
        readLate()
        endIfReached()
    }

    private func frame(_ tick: FrameTick) {
        guard let probes else { return }
        if let interval = tick.refreshInterval { refresh = interval }
        ticks += 1
        if marks[.local] == nil, probes.changed() { mark(.local) }
        if marks[.local] != nil, marks[.chrome] == nil {
            mark(.chrome)
            framesToChrome = ticks
            standInAtChrome = probes.standIn?()
        }
        readLate()
        endIfReached()
    }

    private func workEnded(_ failure: String?, of run: UInt64) {
        guard probes != nil, start == run else { return }
        workPending = false
        workFailure = failure
        mark(.workDone)
        readLate()
        endIfReached()
    }

    /// The stages the probes have that the run has not reached.
    private var missing: [Stage] {
        guard let probes else { return [] }
        var wanted: [Stage] = [.local, .commit, .chrome]
        if probes.acked != nil { wanted.append(.ack) }
        if probes.content != nil { wanted.append(.content) }
        if probes.focused != nil { wanted.append(.focus) }
        if probes.standIn != nil { wanted.append(.live) }
        if workPending { wanted.append(.workDone) }
        return wanted.filter { marks[$0] == nil }
    }

    private func endIfReached() {
        if missing.isEmpty { end(timedOut: false) }
    }

    private func end(timedOut: Bool) {
        guard let waiter = continuation else { return }
        continuation = nil
        deadline.cancel()
        frames.deactivate()
        passes = nil
        waiter.resume(returning: timedOut)
    }

    private func report(id: String, sentAt: Double?, timedOut: Bool) -> JSONValue {
        var stages: [String: JSONValue] = [:]
        for stage in Stage.allCases {
            stages[stage.rawValue] = milliseconds(stage).map { .number(($0 * 1_000).rounded() / 1_000) } ?? .null
        }
        let unreached = missing
        let waited = sentAt.map { Double(start) / 1_000_000 - $0 * 1_000 }
        return .object([
            "id": .string(id), "ok": .bool(unreached.isEmpty), "timed_out": .bool(timedOut),
            "input_wait_ms": waited.map { .number(($0 * 1_000).rounded() / 1_000) } ?? .null,
            "local_in_turn": .bool(localInTurn), "local_in_pass": .bool(localInTurn || localInPass), "stages_ms": .object(stages),
            "frames_to_chrome": framesToChrome.map { .number(Double($0)) } ?? .null,
            "refresh_ms": refresh.map { .number($0 * 1_000) } ?? .null,
            "work_failure": workFailure.map(JSONValue.string) ?? .null,
            "stand_in_at_chrome": standInAtChrome.map(JSONValue.string) ?? .null,
            "stand_in_at_end": probes?.standIn?().map(JSONValue.string) ?? .null,
            "missing": .array(unreached.map { .string($0.rawValue) }),
        ])
    }
}
#endif
