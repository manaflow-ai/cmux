public import CmuxNextCompat
public import CmuxNextWakeups

/// Launch work that waits until the first window's first frame is committed,
/// so it never delays that frame (perf-launch-memory): the updater, SSH and
/// server-reach starts, and the warm-ups for later tabs.
///
/// The app (`AppDelegate`) opens it from the first window's `CATransaction` completion.
/// A launch that shows no window (an agent launch, a daemon that never
/// answers) still opens it after `backstop`, so the work always runs.
@MainActor
public final class FirstFrameGate {
    private var waiters: [@MainActor () -> Void] = []
    /// Work that runs ahead of `waiters` when the gate opens (``whenOpenFirst(_:)``).
    private var firstWaiters: [@MainActor () -> Void] = []
    public private(set) var isOpen = false
    private let backstop: DemandTimer

    /// - Parameter backstop: The deadline that opens the gate when no frame
    ///   comes; tests inject a manual clock.
    public init(backstop: DemandTimer = DemandTimer(owner: "FirstFrameGate.backstop")) {
        self.backstop = backstop
    }

    /// Runs `work` once the gate is open: at once when it already is, else in
    /// the order the work was added.
    public func whenOpen(_ work: @escaping @MainActor () -> Void) {
        if isOpen { work() } else { waiters.append(work) }
    }

    /// Runs `work` once the gate is open, as ``whenOpen(_:)`` does, but inside ``open()`` ahead of all
    /// ``whenOpen(_:)`` work, also work added before it: for the step the shown page waits on (Chromium's
    /// framework map and launch prep under a restored chat), which otherwise began only after the updater,
    /// the feeds and the later tabs' warm-ups added at launch had run on main.
    public func whenOpenFirst(_ work: @escaping @MainActor () -> Void) {
        if isOpen { work() } else { firstWaiters.append(work) }
    }

    /// Runs `steps` in order after the gate opens, one per run-loop pass, each
    /// after that pass's frame commit (`AfterFrameCommit`): none runs inside the
    /// first frame's commit, and input and display get a pass between two steps.
    /// `stop` is read before each step (an app that is terminating).
    public func afterOpen(stop: @escaping @MainActor () -> Bool = { false }, _ steps: [@MainActor () -> Void]) {
        whenOpen { Self.runOnePerPass(steps[...], stop: stop) }
    }

    /// ``afterOpen(stop:_:)`` with each step named: `mark("after_open.NAME_start")` before it and
    /// `mark("after_open.NAME_done")` after it (launch_tti_check.py keeps after_open.* in each round).
    public func afterOpen(stop: @escaping @MainActor () -> Bool = { false }, mark: @escaping @MainActor (String) -> Void,
                          _ steps: KeyValuePairs<String, @MainActor () -> Void>) {
        afterOpen(stop: stop, steps.map { name, step in { mark("after_open.\(name)_start"); step(); mark("after_open.\(name)_done") } })
    }

    private static func runOnePerPass(_ steps: ArraySlice<@MainActor () -> Void>, stop: @escaping @MainActor () -> Bool) {
        guard let step = steps.first else { return }
        AfterFrameCommit().run {
            if stop() { return }
            step()
            runOnePerPass(steps.dropFirst(), stop: stop)
        }
    }

    /// Opens the gate (first call only) and runs the waiting work: ``whenOpenFirst(_:)`` work first, then
    /// ``whenOpen(_:)`` work, each in the order it was added.
    public func open() {
        guard !isOpen else { return }
        isOpen = true
        backstop.cancel()
        let waiting = firstWaiters + waiters
        firstWaiters.removeAll()
        waiters.removeAll()
        for work in waiting { work() }
    }

    /// Opens the gate after `delay` unless a frame opened it first.
    public func armBackstop(after delay: Duration) {
        guard !isOpen else { return }
        backstop.schedule(after: delay) { @MainActor [weak self] in self?.open() }
    }

    /// Returns once the gate is open (at once when it already is).
    public func opened() async {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in whenOpen { done.resume() } }
    }

    /// Returns once the gate is open, as ``opened()`` does, resumed ahead of all ``whenOpen(_:)`` work
    /// (``whenOpenFirst(_:)``): a waiter off the main actor starts at once when the frame is in.
    public func openedFirst() async {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in whenOpenFirst { done.resume() } }
    }
}

/// One view's launch work held for the turn after the first frame's commit (as ``FirstFrameGate/afterOpen``'s
/// steps), so it neither delays that frame nor runs inside its commit; `runNow` makes it sooner, when the
/// person or an action needs it. Work given while some is held is dropped: the held work reads the view's
/// latest state when it runs (Home's first conversation host, ~90 ms on main: TopHomePageView).
@MainActor
public final class FirstFrameHold {
    private var held: (@MainActor () -> Void)?

    public init() {}

    /// Runs `work` at once when `gate` is nil or open; else holds it until the turn after the gate opens.
    public func run(after gate: FirstFrameGate?, _ work: @escaping @MainActor () -> Void) {
        guard held == nil else { return }
        guard let gate, !gate.isOpen else { return work() }
        held = work
        gate.whenOpen { AfterFrameCommit().run { [weak self] in self?.runNow() } }
    }

    /// Runs the held work now, once (nothing when none is held).
    public func runNow() {
        let work = held
        held = nil
        work?()
    }
}
