public import AppKit
import CmuxNextSignposts

/// The main-thread time of each resize step, by phase. A step is a window live resize's `ShellWindow.setFrame` (one per
/// mouse event, with cmux's own layout inside it) or a divider drag's frame tick (`LayoutRootView.advanceFrame`, which
/// writes the drag's newest pointer and lays the panes out); either one lasts until its run-loop turn has committed its
/// Core Animation transaction. Inside a step each part is its own entry: the root's `layout()` and its screens' fit, each
/// pane's layout by its content, the sidebar, the overlay sync, the Home transcript.
///
/// Two readers. DEBUG and bench builds keep the times (`debug.layout_counters` `resize_steps`; a divider step's phases
/// under `divider.`). Every build, Release too, writes them to the unified log while someone streams its debug messages
/// (``ResizeStepLog``). With nobody streaming a Release build times nothing and installs no observer: a live resize reads
/// one flag of the log per call (`Logger.isEnabled`). DEBUG and bench builds also keep every step in the flight
/// recorder (`PerfRecorder`, `debug.perf` and the launch's jsonl), streamed or not.
@MainActor
public struct ResizeStepTimes {
    /// One phase's milliseconds per step: at least the last ``capacity`` steps (trimmed back to them once twice as
    /// many are kept, so an append never shifts the list); ``report()`` reads the last ``capacity``.
    public private(set) var phases: [String: [Double]] = [:]
    public static let capacity = 2_048
    /// A divider's or spring's phase under its kind (`divider.<phase>`), and a phase named by a type
    /// (``typePhase(_:_:)``), each made once: a step's phases then build no string.
    private var kindPhases: [StepKind: [String: String]] = [:]
    private var typePhases: [ObjectIdentifier: String] = [:]

    public init() {}

    /// The times of every window's resize steps (`debug.layout_counters` `resize_steps`).
    public static var live = ResizeStepTimes()

    /// What a step resizes.
    public enum StepKind: String, Sendable {
        /// A window live resize (its corner or an edge).
        case window
        /// A pane divider, column edge or row edge drag.
        case divider
        /// A pane spring's frame: a split, a close, a zoom, an equalize, a released drag's landing.
        case spring

        /// The flight recorder's kind.
        var perf: PerfStepKind {
            switch self {
            case .window: .window
            case .divider: .divider
            case .spring: .spring
            }
        }
    }

    /// The mode a gesture runs in, on its `gesture` line and record (the in-tree pages lines set it; empty here).
    public static var gestureMode: @MainActor () -> String = { "" }

    /// Whether steps are timed: always in DEBUG and bench builds (which keep the times), in Release only while the log
    /// streams. Tests force it (``recordingOverride``) to check what a Release build with nobody streaming does.
    public static var isRecording: Bool {
        if let recordingOverride { return recordingOverride }
        #if DEBUG || CMUX_BENCH_HOOKS
        return true
        #else
        return ResizeStepLog.isStreaming
        #endif
    }

    /// Tests only: forces ``isRecording``.
    static var recordingOverride: Bool?

    /// Begins a step of `kind` when steps are timed and `condition` holds (built only then), and returns its start; else
    /// nil, and the caller measures nothing. `input` is the `NSEvent.timestamp` of the pointer event the step shows (a
    /// window step's current event); a divider step takes the events ``noteInput(_:)`` kept since the last one. `cause`
    /// says what started a spring (`split`, `close`, `zoom`, `reflow`); it names the gesture a spring's first step begins.
    public static func beginStep(_ kind: StepKind, if condition: @autoclosure () -> Bool = true,
                                 input: @autoclosure () -> Double? = nil, cause: @autoclosure () -> String = "") -> UInt64? {
        guard let hook = live.stepWillLayOut else {
            guard isRecording, condition() else { return nil }
            return ResizeStepLog.begin(kind, input: input(), cause: cause)
        }
        // A hook runs at every step, timed or not, after the step opened (its time is the step's) and before the step's
        // layout. A step begun inside a pass is counted, never hooked again (``pass(_:_:)``).
        guard condition() else { return nil }
        if live.passDepth > 0 { live.nestedInPass += 1 }
        let start = isRecording ? ResizeStepLog.begin(kind, input: input(), cause: cause) : nil
        if live.passDepth == 0 { hook(kind) }
        return start
    }

    /// A window live resize's step around `setFrame` (`ShellWindow`, one per mouse event): the step begins with the
    /// current event's time, `setFrame` runs, and its time is the step's `set_frame` phase, with the frame it set. Out
    /// of a live resize, or with steps not timed, only `setFrame` runs.
    public static func windowStep(_ window: NSWindow, _ setFrame: () -> Void) {
        guard window.inLiveResize else { return setFrame() }
        let start = beginStep(.window, input: NSApp.currentEvent?.timestamp)
        setFrame()
        if let start {
            recordLive("set_frame", since: start,
                       detail: " x=\(Int(window.frame.minX)) w=\(Int(window.frame.width)) h=\(Int(window.frame.height))")
        }
        // BENCH (page-sync arm A): ``stepDidLayOut`` after the step's layout, before its commit; not for a step inside a
        // pass. The hook is copied out first: it writes `live` (its pass), which must not overlap a read of it.
        if live.passDepth == 0, let hook = live.stepDidLayOut { hook(.window) }
    }

    /// Runs `body` as phase `phase` of the open step, or of a live resize of `window`, when steps are timed (else it only
    /// runs `body`): ``startIfLive(_:)`` and ``recordLive(_:kind:since:detail:)`` in one call.
    public static func live<T>(_ phase: @autoclosure () -> String, in window: NSWindow?, _ body: () throws -> T) rethrows -> T {
        let start = startIfLive(window?.inLiveResize)
        defer { recordLive(phase(), since: start) }
        return try body()
    }

    /// Runs at the start of every resize step, after it opened and before its layout (every build; nil: none). The CEF
    /// host runs the message pump work CEF already asked for here (`CEFMessagePump.runIfDueAtStep`, lever 4e).
    public var stepWillLayOut: (@MainActor (StepKind) -> Void)?

    /// Runs at the end of every window resize step's layout, once each page has its new size and before the step's
    /// Core Animation commit (every build; nil: none). The CEF host runs the message pump work CEF already asked for
    /// here (`CEFMessagePump.runIfDueAtStepEnd`, page-sync arm A).
    public var stepDidLayOut: (@MainActor (StepKind) -> Void)?

    /// Passes running now (``pass(_:_:)``), and the steps and timed phases that ran inside one: a pass's callbacks that
    /// reached cmux's views mid-step. Counted, logged, never hidden.
    var passDepth = 0
    public internal(set) var nestedInPass = 0

    /// Runs `body`, another component's work inside a step (a CEF message pump pass), as the phase `name`: the line
    /// says how long it took and how many steps and timed phases ran inside it (`nested=`). `body` returns the line's
    /// detail when it ran (` key=value` pairs), nil when it had nothing to do (no line).
    public static func pass(_ name: @autoclosure () -> String, _ body: () -> String?) {
        let start = DispatchTime.now().uptimeNanoseconds
        let nestedBefore = live.nestedInPass
        live.passDepth += 1
        let detail = body()
        live.passDepth -= 1
        guard let detail else { return }
        let nested = live.nestedInPass - nestedBefore
        recordLive(name(), since: isRecording ? start : nil, detail: detail + " nested=\(nested)")
    }

    /// Keeps a divider's pointer event (its `NSEvent.timestamp`) for the drag's next step, which reports how long the
    /// newest and the oldest one waited (`input_age`, `input_wait`).
    public static func noteInput(_ timestamp: Double) {
        guard isRecording else { return }
        ResizeStepLog.noteInput(timestamp)
    }

    /// ``start()`` inside a step, or in a live resize while steps are timed; else nil, and the caller measures nothing.
    public static func startIfLive(_ inLiveResize: Bool?) -> UInt64? {
        if ResizeStepLog.step != nil { return start() }
        return inLiveResize == true && isRecording ? start() : nil
    }

    /// ``start()`` while steps are timed (a divider's mouse event, outside any step), else nil.
    public static func startIfRecording() -> UInt64? {
        isRecording ? start() : nil
    }

    /// Records under `phase` (built only when there is a start) the time since `start`: into ``live`` in DEBUG and bench
    /// builds, and to the log while it streams. `kind` names a phase outside any step (a divider's mouse event); inside
    /// one, the step's kind.
    /// `detail` (built only while the log streams) follows the time on the phase's line, as ` key=value` pairs.
    public static func recordLive(_ phase: @autoclosure () -> String, kind: StepKind? = nil, since start: UInt64?,
                                  detail: @autoclosure () -> String = "") {
        guard let start else { return }
        let ms = Double(DispatchTime.now().uptimeNanoseconds &- start) / 1_000_000
        let kind = ResizeStepLog.step?.kind ?? kind ?? .window
        let name = phase()
        // A timed phase inside a pass (``pass(_:_:)``): cmux's layout ran from inside another component's work.
        let inPass = live.passDepth > 0
        if inPass { live.nestedInPass += 1 }
        keep(kind, name, ms)
        if ResizeStepLog.isStreaming || ResizeStepLog.isRecorded {
            ResizeStepLog.write(kind, name, ms, detail: detail() + (inPass ? " in_pass=1" : ""))
        }
    }

    /// One fact of a step that is not a time of its own: a resize fence's wait and outcome (`CEFResizeFences`). `step`:
    /// the step it belongs to (a fence's page reports in a later turn); the open one by default. `value` is the fact's
    /// number for the flight recorder (a page's fence outcome: 1 presented; a release: 1 expired).
    public static func note(_ phase: @autoclosure () -> String, ms: Double, step: UInt64? = nil, value: Double = 0,
                            detail: @autoclosure () -> String = "") {
        guard ResizeStepLog.isStreaming || ResizeStepLog.isRecorded else { return }
        ResizeStepLog.write(ResizeStepLog.step?.kind ?? .window, phase(), ms, step: step, value: value, detail: detail())
    }

    /// The open step's number, while one is open and the log streams or the flight recorder records (for a fact
    /// reported later, ``note(_:ms:step:value:detail:)``).
    public static var openStep: UInt64? { ResizeStepLog.isStreaming || ResizeStepLog.isRecorded ? ResizeStepLog.step?.id : nil }

    /// A resize sent Chromium page `page` its new size (`CEFHostView.setFrameSize`): the flight recorder's page trail,
    /// with the step and gesture on now (DEBUG and bench builds).
    public static func notePage(_ page: Int32, width: Double, height: Double) {
        guard ResizeStepLog.isRecorded else { return }
        ResizeStepLog.recordPage(page, width: width, height: height)
    }

    /// The time now, to pass to ``record(_:since:)`` after the phase's work. Two calls instead of one closure-taking
    /// `mutating` method: a phase measured inside another on the same value (the root's `layout()` inside
    /// `ShellWindow.setFrame`) then never holds the value across the inner one, which was a Swift exclusivity trap.
    public static func start() -> UInt64 { DispatchTime.now().uptimeNanoseconds }

    /// Records the time since `start` under `phase` (DEBUG and bench builds; else nothing).
    public mutating func record(_ phase: String, since start: UInt64) {
        record(phase, ms: Double(DispatchTime.now().uptimeNanoseconds &- start) / 1_000_000)
    }

    mutating func record(_ phase: String, ms: Double) {
        #if DEBUG || CMUX_BENCH_HOOKS
        // In place: a copy out of the dictionary and back copied the whole list on every step.
        phases[phase, default: []].append(ms)
        if let count = phases[phase]?.count, count >= 2 * Self.capacity { phases[phase]?.removeFirst(count - Self.capacity) }
        #endif
    }

    /// Into ``live`` (DEBUG and bench builds): a divider step's phases under `divider.`, a spring's under `spring.`.
    static func keep(_ kind: StepKind, _ phase: String, _ ms: Double) {
        #if DEBUG || CMUX_BENCH_HOOKS
        live.record(kind == .window ? phase : live.kindPhase(kind, phase), ms: ms)
        #endif
    }

    /// `<kind>.<phase>`, made once per pair (at most 1,024 kept; past that it is made each time).
    private mutating func kindPhase(_ kind: StepKind, _ phase: String) -> String {
        if let known = kindPhases[kind]?[phase] { return known }
        let name = kind.rawValue + "." + phase
        if kindPhases[kind, default: [:]].count < 1_024 { kindPhases[kind, default: [:]][phase] = name }
        return name
    }

    /// `<prefix>.<the type of value>` (`none` for nil), made once per type: a step's phase named by a view's content
    /// type demangles no type name per step. `prefix` must be the same for a type at every call.
    public static func typePhase(_ prefix: StaticString, _ value: Any?) -> String {
        let type = value.map { Swift.type(of: $0) as Any.Type } ?? Void.self
        if let known = live.typePhases[ObjectIdentifier(type)] { return known }
        let name = "\(prefix).\(value == nil ? "none" : String(describing: type))"
        if live.typePhases.count < 1_024 { live.typePhases[ObjectIdentifier(type)] = name }
        return name
    }

    /// Per phase: steps, p50, p95, max and the ten slowest steps' indexes and times.
    public func report() -> [String: [String: Any]] {
        phases.mapValues { kept in
            let values = Array(kept.suffix(Self.capacity))
            let sorted = values.sorted()
            func pct(_ p: Double) -> Double { sorted.isEmpty ? 0 : sorted[min(sorted.count - 1, Int(Double(sorted.count - 1) * p))] }
            let slowest = values.enumerated().sorted { $0.element > $1.element }.prefix(10).map { [Double($0.offset), $0.element] }
            return ["steps": values.count, "p50_ms": pct(0.5), "p95_ms": pct(0.95), "max_ms": sorted.last ?? 0,
                    "total_ms": values.reduce(0, +), "slowest": slowest]
        }
    }

    public mutating func reset() { phases.removeAll(keepingCapacity: true) }
}
