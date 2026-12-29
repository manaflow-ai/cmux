import AppKit
import CmuxNextCompat
import CoreFoundation
import Foundation
import os

/// ``ResizeStepTimes``' steps and the unified log they write while someone streams its debug messages (subsystem
/// `com.cmuxterm.app.next`, category `live-resize`), in every build, Release too:
///
/// ```sh
/// log stream --level debug --style ndjson \
///   --predicate 'subsystem == "com.cmuxterm.app.next" AND category == "live-resize"'
/// ```
///
/// Each line reads `<kind> step=<n> <phase> ms=<ms>[ detail] at=<ticks>`, where `at` is the line's own
/// `mach_continuous_time` (``ResizeStepLines``: the lines are written off the main thread, so the log's own timestamp is
/// when the writer got to them, and a reader takes `at` instead):
/// - the step's phases (`set_frame`, `tick`, `root_super_layout`, `pane_layout`, `pane_content.<view>`, ...);
/// - `input_age` / `input_wait`: how long the newest and the oldest pointer event the step shows waited for it;
/// - `step_precommit` (just before Core Animation's commit observer) and `step_commit` (just after it, with the step's
///   line count and the main thread's time queuing them, `log_us`); `step_cut` when the next step began first. Both are
///   beforeWaiting observers: from macOS 26 the step's transaction has committed earlier, at the next run's entry,
///   before that run's timers and sources;
/// - `step_ca_display` and `step_ca_commit`: inside the step's own Core Animation commit (after AppKit's layout and
///   display, before its pre-commit handlers) and just after it, before the run's timers (``ResizeCommitMarks``);
/// - `gesture` at a gesture's first step, with the mode it runs in (``ResizeStepTimes/gestureMode``) or what started a
///   spring;
/// - `turn`: every main run-loop turn's busy time while a gesture is on (a step in the last 250 ms), `stepped=1` for the
///   turn of a step: the other turns are the work between steps (Chromium's tasks, timers);
/// - facts reported later for a step (``ResizeStepTimes/note(_:ms:step:value:detail:)``: the resize fence's outcome);
/// - `log_dropped` when more lines waited for the writer than it holds (``ResizeStepLines``): how many went, and the
///   steps and times of the first and last.
///
/// DEBUG and bench builds also keep every step, phase and gesture in the flight recorder (`PerfRecorder`), streamed or
/// not, with each step a `motion.resize_step` signpost and each gesture's display ticks (``ResizeGestureTicks``); the
/// `turn` lines stay log-only (the recorder has its own busy spans).
@MainActor
enum ResizeStepLog {
    static let osLog = OSLog(subsystem: "com.cmuxterm.app.next", category: "live-resize")
    static let logger = Logger(osLog)
    /// Writes the lines off the main thread, in order.
    static let writer = ResizeStepLines.logging(to: logger)

    /// Someone streams the log's debug messages. `OSLog.isEnabled(type:)` is `os_log_type_enabled` (macOS 10.12), never
    /// `Logger.isEnabled(type:)`: the SDK declares that one with Logger's macOS 11 availability, but libswiftos exports it
    /// only from macOS 26, so a strong reference stops dyld before main on macOS 14 and 15 (`macho_minos.py` checks).
    static var isStreaming: Bool { osLog.isEnabled(type: .debug) }

    /// The step being timed: from its start until its run-loop turn has committed (``committed(_:)``).
    struct Step {
        let kind: ResizeStepTimes.StepKind
        let id: UInt64
        let start: UInt64
        /// The lines queued in this step and the main thread's time queuing them (the logging's own cost on it).
        var lines = 0
        var logNanos: UInt64 = 0
        var precommitted = false
        /// The step's `motion.resize_step` signpost (flight recorder builds).
        var signpost: Any?
    }

    /// The flight recorder takes the steps (DEBUG and bench builds, once started).
    static var isRecorded: Bool { ResizeStepTimes.live.perfSink?.isRecorded == true }
    /// The gesture on now (its number, kind and steps so far), for the recorder.
    private(set) static var gesture: UInt32 = 0
    private static var gestures: UInt32 = 0
    private static var gestureSteps = 0
    private static var gestureOpen = false

    static var step: Step?
    private static var steps: UInt64 = 0
    private static var lastKind: ResizeStepTimes.StepKind = .window
    private static var lastStepAt: UInt64 = 0
    private static var turnStepped = false
    /// A divider's pointer events since its last step (`NSEvent.timestamp`, uptime seconds): the oldest and the newest.
    private static var pendingInput: (oldest: TimeInterval, newest: TimeInterval)?
    /// The main run loop's runs, innermost last: when each one's current turn began (nil while it sleeps, or while a
    /// run nested in it has the thread).
    private static var runs: [UInt64?] = []
    private static var observers: [MainRunLoopObserver] = []
    /// A gesture is on while its last step began this recently: its turns are logged.
    private static let gestureNanos: UInt64 = 250_000_000

    static func begin(_ kind: ResizeStepTimes.StepKind, input: TimeInterval?, cause: () -> String = { "" }) -> UInt64 {
        if step != nil { end("step_cut") }
        installObservers()
        steps &+= 1
        let begun = DispatchTime.now().uptimeNanoseconds
        let newGesture = begun &- lastStepAt >= gestureNanos || !gestureOpen && isRecorded
        let now = ProcessInfo.processInfo.systemUptime
        // The pointer event the step shows: a window step's current event, a divider's newest kept one.
        let shown = input ?? (kind == .divider ? pendingInput?.newest : nil)
        let recorded = isRecorded
        if newGesture {
            // The mode this gesture runs in, from the app itself (a harness checks it rather than infer it).
            let mode = kind == .spring ? "cause=" + cause() : ResizeStepTimes.gestureMode()
            write(kind, "gesture", 0, step: steps, detail: mode.isEmpty ? "" : " " + mode)
            if recorded { beginGesture(kind, mode: mode) }
        }
        var opened = Step(kind: kind, id: steps, start: begun)
        if recorded {
            gestureSteps += 1
            let pointer = NSEvent.mouseLocation
            ResizeStepTimes.live.perfSink?.recordStep(time: begun, kind: kind.perf, id: steps, gesture: gesture,
                                                      inputAgeMs: shown.map { max(0, now - $0) * 1_000 } ?? -1,
                                                      pointerX: pointer.x, pointerY: pointer.y)
            opened.signpost = ResizeStepTimes.live.perfSink?.beginStepSignpost(kind: kind.perf, step: steps, gesture: gesture)
        }
        step = opened
        // Where the step's transaction really commits (`step_ca_display`, `step_ca_commit`): before the run's timers
        // and sources, which the beforeWaiting marks below come after.
        if isStreaming || recorded { ResizeCommitMarks.shared.arm(kind: kind, step: steps, gesture: gesture, start: begun) }
        lastKind = kind
        lastStepAt = begun
        turnStepped = true
        if let input { write(kind, "input_age", (now - input) * 1_000) }
        if kind == .divider, let pending = pendingInput {
            write(kind, "input_age", (now - pending.newest) * 1_000)
            write(kind, "input_wait", (now - pending.oldest) * 1_000)
        }
        pendingInput = nil
        return begun
    }

    /// A new gesture (flight recorder builds): the one before it ends, this one's record says whether it is the first
    /// since an activation, and its display ticks start.
    private static func beginGesture(_ kind: ResizeStepTimes.StepKind, mode: String) {
        endGesture()
        gestures &+= 1
        gesture = gestures
        gestureSteps = 0
        gestureOpen = true
        ResizeStepTimes.live.perfSink?.gestureBegan(gesture, kind: kind.perf, mode: mode)
        ResizeGestureTicks.shared.start(gesture: gesture)
    }

    /// Whether the gesture on now is over at `now` (no step began for 250 ms).
    static func gestureIsOver(at now: UInt64) -> Bool { !gestureOpen || now &- lastStepAt >= gestureNanos }

    /// Ends the gesture on now in the recorder (its ticks stop on their own, ``ResizeGestureTicks``).
    static func endGesture() {
        guard gestureOpen else { return }
        gestureOpen = false
        ResizeStepTimes.live.perfSink?.gestureEnded(gesture, kind: lastKind.perf, steps: gestureSteps)
    }

    /// A page's new size, with the step and gesture on now (``ResizeStepTimes/notePage(_:width:height:)``).
    static func recordPage(_ page: Int32, width: Double, height: Double) {
        ResizeStepTimes.live.perfSink?.recordPage(time: DispatchTime.now().uptimeNanoseconds, kind: step?.kind.perf ?? .none,
                                                  pageID: UInt64(max(0, page)), gesture: gestureOpen ? gesture : 0, width: width, height: height)
    }

    /// A step's Core Animation commit phase (``ResizeCommitMarks``): into the recorder and, while it streams, the log.
    /// `at`: when the commit displayed or ended (uptime ns), the record's time.
    static func commitMark(_ kind: ResizeStepTimes.StepKind, step id: UInt64, gesture: UInt32, phase: String, ms: Double, at: UInt64) {
        if isRecorded {
            ResizeStepTimes.live.perfSink?.recordPhase(time: at, kind: kind.perf, id: id, gesture: gesture, ms: ms, value: 0, label: phase)
        }
        log(kind, phase, ms, step: id)
    }

    static func noteInput(_ timestamp: TimeInterval) {
        pendingInput = (pendingInput?.oldest ?? timestamp, timestamp)
    }

    /// One phase: into the flight recorder (DEBUG and bench builds, `value` its number) and, while the log streams, a
    /// debug-level line (``log(_:_:_:step:detail:)``). `step` defaults to the open step, else the last one: a phase
    /// outside any step (a divider's mouse event, whose time the drag's next step shows) is filed under the step
    /// before it, so a reader that keys phases by step keeps it.
    static func write(_ kind: ResizeStepTimes.StepKind, _ phase: String, _ ms: Double, step id: UInt64? = nil, value: Double = 0,
                      detail: @autoclosure () -> String = "") {
        if isRecorded, phase != "gesture" {
            ResizeStepTimes.live.perfSink?.recordPhase(time: DispatchTime.now().uptimeNanoseconds, kind: kind.perf,
                                                       id: id ?? step?.id ?? steps, gesture: gesture, ms: ms, value: value, label: phase)
        }
        log(kind, phase, ms, step: id, detail: detail())
    }

    /// One debug-level line, while the log streams, queued for ``writer`` to write off the main thread; the time queuing
    /// it is added to the open step's `log_us`. `step` defaults to the open step, else the last one.
    static func log(_ kind: ResizeStepTimes.StepKind, _ phase: String, _ ms: Double, step id: UInt64? = nil,
                    detail: @autoclosure () -> String = "") {
        guard isStreaming else { return }
        let begun = DispatchTime.now().uptimeNanoseconds
        let number = id ?? step?.id ?? steps
        writer.post(kind: kind.rawValue, step: number, phase: phase, ms: ms, detail: detail())
        let spent = DispatchTime.now().uptimeNanoseconds &- begun
        step?.lines += 1
        step?.logNanos &+= spent
    }

    /// Ends the open step under `phase`: the time since its start, its line count and the log's own cost.
    static func end(_ phase: String) {
        guard let open = step else { return }
        step = nil
        let ms = Double(DispatchTime.now().uptimeNanoseconds &- open.start) / 1_000_000
        ResizeStepTimes.keep(open.kind, phase, ms)
        let logMicros = Double(open.logNanos) / 1_000
        write(open.kind, phase, ms, step: open.id, detail: String(format: " lines=%ld log_us=%.1f", open.lines, logMicros))
        if let signpost = open.signpost { ResizeStepTimes.live.perfSink?.endStepSignpost(signpost) }
    }

    /// Before Core Animation's commit observer: the step's work up to the commit (its layout and display passes).
    static func precommit() {
        guard let open = step, !open.precommitted else { return }
        step?.precommitted = true
        let ms = Double(DispatchTime.now().uptimeNanoseconds &- open.start) / 1_000_000
        ResizeStepTimes.keep(open.kind, "step_precommit", ms)
        write(open.kind, "step_precommit", ms)
    }

    /// After Core Animation's commit (before waiting, or as a run exits): the step ends, and the turn's busy time is
    /// logged during a gesture. With nobody streaming any more (Release), the observers go.
    static func committed(_ activity: CFRunLoopActivity) {
        end("step_commit")
        let now = DispatchTime.now().uptimeNanoseconds
        if let begun = runs.last ?? nil {
            if now &- lastStepAt < gestureNanos {
                log(lastKind, "turn", Double(now &- begun) / 1_000_000, step: steps, detail: turnStepped ? " stepped=1" : " stepped=0")
            }
            turnStepped = false
        }
        if activity == .exit {
            if !runs.isEmpty { runs.removeLast() }
            // The run this one was nested in has the thread again.
            if !runs.isEmpty { runs[runs.count - 1] = now }
        } else if !runs.isEmpty {
            runs[runs.count - 1] = nil
        }
        if !ResizeStepTimes.isRecording { removeObservers() }
    }

    /// A run starts or wakes: its turn begins. A nested run's start ends its outer run's turn for now.
    static func turnBegan(_ activity: CFRunLoopActivity) {
        let now = DispatchTime.now().uptimeNanoseconds
        if activity == .entry {
            if let outer = runs.last ?? nil, now &- lastStepAt < gestureNanos {
                log(lastKind, "turn", Double(now &- outer) / 1_000_000, step: steps, detail: turnStepped ? " stepped=1 nested=1" : " stepped=0 nested=1")
                turnStepped = false
            }
            if !runs.isEmpty { runs[runs.count - 1] = nil }
            runs.append(now)
        } else if runs.isEmpty {
            runs.append(now)
        } else {
            runs[runs.count - 1] = now
        }
    }

    /// The step's marks on the main run loop: a run's turn beginning (first of all), just before Core Animation's commit
    /// observer (order 2,000,000) and just after it. Installed at the first step; removed when a Release build stops
    /// being streamed.
    private static func installObservers() {
        guard observers.isEmpty else { return }
        observers = [
            MainRunLoopObserver(activities: [.entry, .afterWaiting], order: CFIndex.min + 1) { turnBegan($0) },
            MainRunLoopObserver(activities: [.beforeWaiting, .exit], order: 1_999_999) { _ in precommit() },
            MainRunLoopObserver(activities: [.beforeWaiting, .exit], order: 2_000_100, drawsNothingAfterCommit: true) {
                committed($0)
            },
        ]
    }

    private static func removeObservers() {
        for observer in observers { observer.invalidate() }
        observers.removeAll()
        runs.removeAll()
        ResizeCommitMarks.shared.disarm()
    }

    /// Tests only: no step open, no observers.
    static func reset() {
        step = nil
        pendingInput = nil
        gestureOpen = false
        removeObservers()
    }
}
